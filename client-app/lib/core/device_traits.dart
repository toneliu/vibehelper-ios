import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_build_info.dart';

/// Pure-Dart device characteristics sent during pairing, WebSocket auth,
/// and Security page HTTP requests (Shorebird mixed-mode AOT safe — no FFI).
class ClientDeviceTraits {
  const ClientDeviceTraits({
    this.model = '',
    this.osVersion = '',
    this.screen = '',
    this.hostname = '',
    this.locale = '',
    this.appVersion = '',
    this.installId = '',
  });

  final String model;
  final String osVersion;
  final String screen;
  final String hostname;
  final String locale;
  final String appVersion;
  final String installId;

  Map<String, String> toJson() => {
        if (model.isNotEmpty) 'model': model,
        if (osVersion.isNotEmpty) 'os_version': osVersion,
        if (screen.isNotEmpty) 'screen': screen,
        if (hostname.isNotEmpty) 'hostname': hostname,
        if (locale.isNotEmpty) 'locale': locale,
        if (appVersion.isNotEmpty) 'app_version': appVersion,
        if (installId.isNotEmpty) 'install_id': installId,
      };

  String toBase64Header() =>
      base64Url.encode(utf8.encode(jsonEncode(toJson())));

  static const Set<String> _genericNames = {
    '',
    'vibehelper client',
    'vibehelper',
    'mobile device',
    '未命名设备',
    'unknown',
  };

  /// Returns a friendly device name for registration/auth when the user hasn't
  /// explicitly configured a custom client name in settings.
  String suggestedDeviceName(String configuredName) {
    final clean = configuredName.trim();
    if (clean.isNotEmpty && !_genericNames.contains(clean.toLowerCase())) {
      return clean;
    }
    if (model.isNotEmpty) return model;
    if (hostname.isNotEmpty) return hostname;
    return clean.isNotEmpty ? clean : 'Mobile Device';
  }
}

class DeviceTraitsCollector {
  DeviceTraitsCollector._();

  static const String _installIdPrefKey = 'vh_client_install_id';
  static ClientDeviceTraits? _cached;

  @visibleForTesting
  static void resetCacheForTest() {
    _cached = null;
  }

  static String _randomInstallId() {
    final rng = Random.secure();
    String hex4() => rng.nextInt(0x10000).toRadixString(16).toUpperCase().padLeft(4, '0');
    return '${hex4()}-${hex4()}';
  }

  static Future<String> _getOrCreateInstallId() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final existing = (prefs.getString(_installIdPrefKey) ?? '').trim();
      if (existing.isNotEmpty) return existing;
      final generated = _randomInstallId();
      await prefs.setString(_installIdPrefKey, generated);
      return generated;
    } catch (_) {
      return _randomInstallId();
    }
  }

  /// Infers an Apple hardware family label from physical & logical screen dimensions.
  static String inferAppleModelFromScreen({
    required int shortPx,
    required int longPx,
    required int shortLogical,
  }) {
    final isIpad = shortLogical >= 600;
    if (isIpad) {
      return switch ((shortPx, longPx)) {
        (2064, 2752) => 'iPad Pro 13"',
        (2048, 2732) => 'iPad Pro 12.9" / Air 13"',
        (1668, 2420) => 'iPad Pro 11" (M4)',
        (1668, 2388) => 'iPad Pro 11"',
        (1640, 2360) => 'iPad Air / iPad 10.9"',
        (1620, 2160) => 'iPad 10.2"',
        (1536, 2048) => 'iPad / iPad mini',
        (1488, 2266) => 'iPad mini',
        _ => shortLogical > 0 ? 'iPad (${shortLogical}pt)' : 'iPad',
      };
    }
    return switch ((shortPx, longPx)) {
      (1320, 2868) => 'iPhone 16 Pro Max',
      (1206, 2622) => 'iPhone 16 Pro',
      (1290, 2796) => 'iPhone 15/16 Plus · 14/15 Pro Max',
      (1179, 2556) => 'iPhone 15/16 · 14/15 Pro',
      (1284, 2778) => 'iPhone 12/13 Pro Max · 14 Plus',
      (1170, 2532) => 'iPhone 12/13/14 · 13/14 Pro',
      (1080, 2340) => 'iPhone 12/13 mini',
      (1242, 2688) => 'iPhone XS Max / 11 Pro Max',
      (828, 1792) => 'iPhone XR / 11',
      (1125, 2436) => 'iPhone X / XS / 11 Pro',
      (750, 1334) => 'iPhone SE',
      _ => shortPx > 0 ? 'iPhone ($shortPx×$longPx)' : 'iPhone',
    };
  }

  static String _formatAppleOsVersion(String raw, {required bool isIpad}) {
    final prefix = isIpad ? 'iPadOS' : 'iOS';
    final match = RegExp(
      r'Version\s+([0-9.]+)\s*\(Build\s+([^)]+)\)',
      caseSensitive: false,
    ).firstMatch(raw);
    if (match != null) {
      return '$prefix ${match.group(1)} (${match.group(2)})';
    }
    final cleaned = raw.trim();
    if (cleaned.isEmpty) return prefix;
    return cleaned.startsWith(prefix) ? cleaned : '$prefix $cleaned';
  }

  static Map<String, String> parseAndroidGetpropOutput(String raw) {
    final result = <String, String>{};
    final lineRe = RegExp(r'^\[([^\]]+)\]: \[(.*)\]$');
    for (final line in raw.split('\n')) {
      final m = lineRe.firstMatch(line.trim());
      if (m != null) {
        final val = m.group(2)!.trim();
        if (val.isNotEmpty) {
          result[m.group(1)!] = val;
        }
      }
    }
    return result;
  }

  static ({String model, String osVersion}) _parseAndroidProps(
    Map<String, String> props,
    String fallbackOsVersion,
  ) {
    final market = props['ro.product.marketname'] ??
        props['ro.vendor.oplus.market.name'] ??
        props['ro.config.marketing_name'] ??
        props['ro.vivo.market.name'] ??
        '';
    final brand = (props['ro.product.brand'] ?? props['ro.product.manufacturer'] ?? '').trim();
    final rawModel = (props['ro.product.model'] ?? '').trim();

    String model = '';
    if (market.isNotEmpty) {
      model = (rawModel.isNotEmpty &&
              !market.toLowerCase().contains(rawModel.toLowerCase()))
          ? '$market ($rawModel)'
          : market;
    } else if (rawModel.isNotEmpty) {
      if (brand.isNotEmpty &&
          !rawModel.toLowerCase().startsWith(brand.toLowerCase())) {
        final niceBrand = brand.length <= 3
            ? brand.toUpperCase()
            : '${brand[0].toUpperCase()}${brand.substring(1)}';
        model = '$niceBrand $rawModel';
      } else {
        model = rawModel;
      }
    } else if (brand.isNotEmpty) {
      model = brand;
    }

    final rel = (props['ro.build.version.release'] ?? '').trim();
    final sdk = (props['ro.build.version.sdk'] ?? '').trim();
    final miOs = (props['ro.mi.os.version.name'] ?? '').trim();
    final oplusOs = (props['ro.build.version.oplusrom'] ?? '').trim();

    final osParts = <String>[
      if (rel.isNotEmpty) 'Android $rel' else 'Android',
      if (sdk.isNotEmpty) '(API $sdk)',
      if (miOs.isNotEmpty) '· $miOs' else if (oplusOs.isNotEmpty) '· $oplusOs',
    ];
    final osVer = osParts.length > 1
        ? osParts.join(' ')
        : (fallbackOsVersion.trim().isNotEmpty ? fallbackOsVersion.trim() : 'Android');

    return (model: model, osVersion: osVer);
  }

  static Future<ClientDeviceTraits> collect() async {
    String screen = '';
    int shortPx = 0;
    int longPx = 0;
    int shortLogical = 0;
    String localeTag = '';

    try {
      final dispatcher = WidgetsBinding.instance.platformDispatcher;
      localeTag = dispatcher.locale.toLanguageTag();
      final views = dispatcher.views;
      if (views.isNotEmpty) {
        final view = views.first;
        final physW = view.physicalSize.width.round();
        final physH = view.physicalSize.height.round();
        final dpr = view.devicePixelRatio > 0 ? view.devicePixelRatio : 1.0;
        if (physW > 0 && physH > 0) {
          shortPx = min(physW, physH);
          longPx = max(physW, physH);
          final logW = (physW / dpr).round();
          final logH = (physH / dpr).round();
          shortLogical = min(logW, logH);
          final longLogical = max(logW, logH);
          final dprStr = (dpr - dpr.roundToDouble()).abs() < 0.05
              ? dpr.toStringAsFixed(1)
              : dpr.toStringAsFixed(2);
          screen = '${shortLogical}x$longLogical @${dprStr}x (${shortPx}x$longPx)';
        }
      }
    } catch (_) {}

    final cached = _cached;
    if (cached != null && (cached.screen.isNotEmpty || screen.isEmpty)) {
      return cached;
    }

    final installId = await _getOrCreateInstallId();
    var hostname = '';
    if (!kIsWeb) {
      try {
        final rawHost = Platform.localHostname.trim();
        if (rawHost.isNotEmpty && rawHost.toLowerCase() != 'localhost') {
          hostname = rawHost;
        }
      } catch (_) {}
    }

    final tz = DateTime.now().timeZoneName.trim();
    final locale = [
      if (localeTag.isNotEmpty) localeTag,
      if (tz.isNotEmpty) tz,
    ].join(' · ');

    final appVersion =
        'v${AppBuildInfo.appVersion}+${AppBuildInfo.buildNumber}'
        '${AppBuildInfo.buildId.isNotEmpty && AppBuildInfo.buildId != 'local' ? ' (${AppBuildInfo.buildId})' : ''}';

    var model = '';
    var osVersion = '';

    if (!kIsWeb && Platform.isAndroid) {
      try {
        final proc = await Process.run('getprop', const [])
            .timeout(const Duration(milliseconds: 600));
        if (proc.exitCode == 0 && proc.stdout is String) {
          final parsed = _parseAndroidProps(
            parseAndroidGetpropOutput(proc.stdout as String),
            Platform.operatingSystemVersion,
          );
          model = parsed.model;
          osVersion = parsed.osVersion;
        }
      } catch (_) {}
      if (model.isEmpty) model = 'Android 设备';
      if (osVersion.isEmpty) osVersion = 'Android';
    } else if (!kIsWeb && Platform.isIOS) {
      final isIpad = shortLogical >= 600;
      model = inferAppleModelFromScreen(
        shortPx: shortPx,
        longPx: longPx,
        shortLogical: shortLogical,
      );
      osVersion = _formatAppleOsVersion(
        Platform.operatingSystemVersion,
        isIpad: isIpad,
      );
    } else if (!kIsWeb) {
      final osLabel = switch (Platform.operatingSystem) {
        'macos' => 'macOS',
        'windows' => 'Windows',
        'linux' => 'Linux',
        final other => other,
      };
      model = hostname.isNotEmpty ? '$osLabel ($hostname)' : osLabel;
      final rawOs = Platform.operatingSystemVersion.trim();
      osVersion = rawOs.isNotEmpty ? '$osLabel · ${rawOs.split('\n').first}' : osLabel;
    }

    final traits = ClientDeviceTraits(
      model: model,
      osVersion: osVersion,
      screen: screen,
      hostname: hostname,
      locale: locale,
      appVersion: appVersion,
      installId: installId,
    );
    _cached = traits;
    return traits;
  }
}
