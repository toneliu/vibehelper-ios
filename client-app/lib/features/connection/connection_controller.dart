import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/app_build_info.dart';
import '../../core/app_settings.dart';
import '../../core/pinned_http_client.dart';
import '../../core/vibe_socket_client.dart';
import '../../protocol/messages.dart';
import '../reader/window_content_controller.dart';

const String _vhInstallIdPrefKey = 'vh_client_install_id';
const Set<String> _genericClientDeviceNames = {
  '',
  'vibehelper client',
  'vibehelper',
  'mobile device',
  'iphone / ipad',
  'android mobile',
  'iphone',
  'ipad',
  'android',
  '未命名设备',
  'unknown',
};

Map<String, String>? _cachedDeviceTraits;
final Expando<Map<String, dynamic>> _authorizedDeviceExtra =
    Expando<Map<String, dynamic>>('_authorizedDeviceExtra');
final Expando<String> _securityCurrentDeviceExpando =
    Expando<String>('_securityCurrentDeviceId');

@visibleForTesting
void resetDeviceTraitsCacheForTest() {
  _cachedDeviceTraits = null;
}

String _randomDeviceInstallId() {
  final rng = Random.secure();
  String hex4() =>
      rng.nextInt(0x10000).toRadixString(16).toUpperCase().padLeft(4, '0');
  return '${hex4()}-${hex4()}';
}

Future<String> _getOrCreateDeviceInstallId() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final existing = (prefs.getString(_vhInstallIdPrefKey) ?? '').trim();
    if (existing.isNotEmpty) return existing;
    final generated = _randomDeviceInstallId();
    await prefs.setString(_vhInstallIdPrefKey, generated);
    return generated;
  } catch (_) {
    return _randomDeviceInstallId();
  }
}

/// Infers an Apple hardware family label from physical & logical screen dimensions.
String inferAppleModelFromScreen({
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
    (960, 2079) => 'iPhone (放大视图 960×2079)',
    (1242, 2688) => 'iPhone XS Max / 11 Pro Max',
    (828, 1792) => 'iPhone XR / 11',
    (1125, 2436) => 'iPhone X / XS / 11 Pro',
    (750, 1334) => 'iPhone SE',
    _ => shortPx > 0 ? 'iPhone ($shortPx×$longPx)' : 'iPhone',
  };
}

String _formatAppleOsVersion(String raw, {required bool isIpad}) {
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

Map<String, String> parseAndroidGetpropOutput(String raw) {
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

(String, String) _parseAndroidDeviceProps(
  Map<String, String> props,
  String fallbackOsVersion,
) {
  final market = props['ro.product.marketname'] ??
      props['ro.vendor.oplus.market.name'] ??
      props['ro.config.marketing_name'] ??
      props['ro.vivo.market.name'] ??
      '';
  final brand =
      (props['ro.product.brand'] ?? props['ro.product.manufacturer'] ?? '')
          .trim();
  final rawModel = (props['ro.product.model'] ?? '').trim();

  var model = '';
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
      : (fallbackOsVersion.trim().isNotEmpty
          ? fallbackOsVersion.trim()
          : 'Android');

  return (model, osVer);
}

String encodeDeviceTraitsHeader(Map<String, String> traits) =>
    base64Url.encode(utf8.encode(jsonEncode(traits)));

String resolveSuggestedDeviceName(
  String configuredName,
  Map<String, String> traits,
) {
  final clean = configuredName.trim();
  if (clean.isNotEmpty &&
      !_genericClientDeviceNames.contains(clean.toLowerCase())) {
    return clean;
  }
  final model = (traits['model'] ?? '').trim();
  if (model.isNotEmpty) return model;
  final hostname = (traits['hostname'] ?? '').trim();
  if (hostname.isNotEmpty) return hostname;
  return clean.isNotEmpty ? clean : 'Mobile Device';
}

Future<Map<String, String>> collectClientDeviceTraits() async {
  var screen = '';
  var shortPx = 0;
  var longPx = 0;
  var shortLogical = 0;
  var localeTag = '';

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

  final cached = _cachedDeviceTraits;
  if (cached != null &&
      ((cached['screen'] ?? '').isNotEmpty || screen.isEmpty)) {
    return cached;
  }

  final installId = await _getOrCreateDeviceInstallId();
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
        final (m, ov) = _parseAndroidDeviceProps(
          parseAndroidGetpropOutput(proc.stdout as String),
          Platform.operatingSystemVersion,
        );
        model = m;
        osVersion = ov;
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
    osVersion =
        rawOs.isNotEmpty ? '$osLabel · ${rawOs.split('\n').first}' : osLabel;
  }

  final out = <String, String>{
    if (model.isNotEmpty) 'model': model,
    if (osVersion.isNotEmpty) 'os_version': osVersion,
    if (screen.isNotEmpty) 'screen': screen,
    if (hostname.isNotEmpty) 'hostname': hostname,
    if (locale.isNotEmpty) 'locale': locale,
    if (appVersion.isNotEmpty) 'app_version': appVersion,
    if (installId.isNotEmpty) 'install_id': installId,
  };
  _cachedDeviceTraits = out;
  return out;
}

AuthorizedDeviceItem withAuthorizedDeviceTraits(
  AuthorizedDeviceItem item,
  Map<String, dynamic> extra,
) {
  _authorizedDeviceExtra[item] = Map<String, dynamic>.from(extra);
  return item;
}

HostSecurityStatus withSecurityCurrentDeviceId(
  HostSecurityStatus status,
  String currentDeviceId,
) {
  _securityCurrentDeviceExpando[status] = currentDeviceId;
  return status;
}

class UploadFileResult {
  const UploadFileResult({
    required this.ok,
    this.filename = '',
    this.kind = 'file',
    this.pasted = false,
    this.savedPath,
    this.sizeBytes = 0,
    this.elapsedMs = 0,
    this.message,
  });

  final bool ok;
  final String filename;
  final String kind; // 'image' | 'file'
  final bool pasted;
  final String? savedPath;
  final int sizeBytes;
  final int elapsedMs;
  final String? message;
}

class ProjectListResponse {
  const ProjectListResponse({
    this.projects = const [],
    this.defaultRootDir = '',
  });

  final List<ProjectItem> projects;
  final String defaultRootDir;
}

class HostHealthProbe {
  const HostHealthProbe({
    required this.profileId,
    this.online = false,
    this.rttMs,
    this.version = '',
    this.buildId = '',
    this.osName = '',
    this.displayServer = '',
    this.windowCount = 0,
    this.agentStatus = 'idle',
    this.activeSessionTitle = '',
    this.cdpActiveCount = 0,
    this.error,
  });

  final String profileId;
  final bool online;
  final int? rttMs;
  final String version;
  final String buildId;
  final String osName;
  final String displayServer;
  final int windowCount;
  final String agentStatus;
  final String activeSessionTitle;
  final int cdpActiveCount;
  final String? error;
}

class ModelQuotaItem {
  const ModelQuotaItem({
    required this.model,
    this.remainingPercent,
    this.resetAt = '',
    this.resetIn = '',
    this.source = 'vscdb_cache',
    this.isFresh = false,
  });

  final String model;
  final double? remainingPercent;
  final String resetAt;
  final String resetIn;
  final String source;
  final bool isFresh;

  factory ModelQuotaItem.fromJson(Map<String, dynamic> json) => ModelQuotaItem(
        model: (json['model'] as String?) ?? '',
        remainingPercent: (json['remaining_percent'] as num?)?.toDouble(),
        resetAt: (json['reset_at'] as String?) ?? '',
        resetIn: (json['reset_in'] as String?) ?? '',
        source: (json['source'] as String?) ?? 'vscdb_cache',
        isFresh: (json['is_fresh'] as bool?) ?? false,
      );
}

class ModelUsageSummary {
  const ModelUsageSummary({
    required this.model,
    this.turns = 0,
    this.estTokens = 0,
  });

  final String model;
  final int turns;
  final int estTokens;

  factory ModelUsageSummary.fromJson(Map<String, dynamic> json) =>
      ModelUsageSummary(
        model: (json['model'] as String?) ?? '',
        turns: (json['turns'] as num?)?.toInt() ?? 0,
        estTokens: (json['est_tokens'] as num?)?.toInt() ?? 0,
      );
}

class HostUsageReport {
  const HostUsageReport({
    this.quotas = const [],
    this.todayTurns = 0,
    this.todayTools = 0,
    this.todaySessions = 0,
    this.todayEstTokens = 0,
    this.byModel = const [],
    this.currentSessionId = '',
    this.currentTitle = '',
    this.currentModel = '',
    this.currentModelSource = '',
    this.currentTurns = 0,
    this.currentTools = 0,
    this.currentInputTokens = 0,
    this.currentOutputTokens = 0,
    this.currentCacheReadTokens = 0,
    this.currentContextTokens = 0,
    this.currentEstTokens = 0,
    this.currentExactTokens = false,
    this.totalSessions = 0,
    this.hasLiveCdpQuota = false,
    this.note = '',
    this.error,
  });

  final List<ModelQuotaItem> quotas;
  final int todayTurns;
  final int todayTools;
  final int todaySessions;
  final int todayEstTokens;
  final List<ModelUsageSummary> byModel;
  final String currentSessionId;
  final String currentTitle;
  final String currentModel;
  final String currentModelSource;
  final int currentTurns;
  final int currentTools;
  final int currentInputTokens;
  final int currentOutputTokens;
  final int currentCacheReadTokens;
  final int currentContextTokens;
  final int currentEstTokens;
  final bool currentExactTokens;
  final int totalSessions;
  final bool hasLiveCdpQuota;
  final String note;
  final String? error;

  factory HostUsageReport.fromJson(Map<String, dynamic> json) {
    final rawQuotas = (json['quotas'] as List<dynamic>?) ?? const [];
    final today = (json['today'] as Map<String, dynamic>?) ?? const {};
    final rawByModel = (today['by_model'] as List<dynamic>?) ?? const [];
    final curr = (json['current_session'] as Map<String, dynamic>?) ?? const {};
    return HostUsageReport(
      quotas: rawQuotas
          .whereType<Map<String, dynamic>>()
          .map(ModelQuotaItem.fromJson)
          .toList(),
      todayTurns: (today['turns'] as num?)?.toInt() ?? 0,
      todayTools: (today['tool_calls'] as num?)?.toInt() ?? 0,
      todaySessions: (today['sessions'] as num?)?.toInt() ?? 0,
      todayEstTokens: (today['est_tokens'] as num?)?.toInt() ?? 0,
      byModel: rawByModel
          .whereType<Map<String, dynamic>>()
          .map(ModelUsageSummary.fromJson)
          .toList(),
      currentSessionId: (curr['session_id'] as String?) ?? '',
      currentTitle: (curr['title'] as String?) ?? '',
      currentModel: (curr['model'] as String?) ?? '',
      currentModelSource: (curr['model_source'] as String?) ?? '',
      currentTurns: (curr['turns'] as num?)?.toInt() ?? 0,
      currentTools: (curr['tool_calls'] as num?)?.toInt() ?? 0,
      currentInputTokens: (curr['input_tokens'] as num?)?.toInt() ?? 0,
      currentOutputTokens: (curr['output_tokens'] as num?)?.toInt() ?? 0,
      currentCacheReadTokens: (curr['cache_read_tokens'] as num?)?.toInt() ?? 0,
      currentContextTokens:
          (curr['latest_context_tokens'] as num?)?.toInt() ?? 0,
      currentEstTokens: (curr['est_tokens'] as num?)?.toInt() ?? 0,
      currentExactTokens: (curr['is_exact_tokens'] as bool?) ?? false,
      totalSessions: (json['total_sessions'] as num?)?.toInt() ?? 0,
      hasLiveCdpQuota: (json['has_live_cdp_quota'] as bool?) ?? false,
      note: (json['note'] as String?) ?? '',
    );
  }
}

class HostIdeApp {
  const HostIdeApp({
    required this.id,
    required this.name,
    this.installed = false,
    this.exePath = '',
    this.running = false,
    this.cdpPort = 9222,
    this.cdpActive = false,
    this.cdpPages = 0,
    this.supportsCdp = true,
    this.appKind = 'cdp',
    this.supportsAccounts = false,
    this.activeAccountId = '',
    this.activeAccountLabel = '',
    this.currentUsername = '',
    this.accountCount = 0,
  });

  final String id;
  final String name;
  final bool installed;
  final String exePath;
  final bool running;
  final int cdpPort;
  final bool cdpActive;
  final int cdpPages;
  final bool supportsCdp;
  final String appKind;
  final bool supportsAccounts;
  final String activeAccountId;
  final String activeAccountLabel;
  final String currentUsername;
  final int accountCount;

  bool get isCli => !supportsCdp || appKind == 'cli';

  factory HostIdeApp.fromJson(Map<String, dynamic> json) => HostIdeApp(
        id: (json['id'] as String?) ?? '',
        name: (json['name'] as String?) ?? '',
        installed: (json['installed'] as bool?) ?? false,
        exePath: (json['exe_path'] as String?) ?? '',
        running: (json['running'] as bool?) ?? false,
        cdpPort: (json['cdp_port'] as num?)?.toInt() ?? 9222,
        cdpActive: (json['cdp_active'] as bool?) ?? false,
        cdpPages: (json['cdp_pages'] as num?)?.toInt() ?? 0,
        supportsCdp: (json['supports_cdp'] as bool?) ?? true,
        appKind: (json['app_kind'] as String?) ?? 'cdp',
        supportsAccounts: (json['supports_accounts'] as bool?) ?? false,
        activeAccountId: (json['active_account_id'] as String?) ?? '',
        activeAccountLabel: (json['active_account_label'] as String?) ?? '',
        currentUsername: (json['current_username'] as String?) ?? '',
        accountCount: (json['account_count'] as num?)?.toInt() ?? 0,
      );
}

class IdeAccountItem {
  const IdeAccountItem({
    required this.id,
    required this.ideId,
    required this.label,
    this.detectedUsername = '',
    this.hasKeyringSecret = false,
    this.hasTokenFile = false,
    this.snapshotFiles = 0,
    this.isActive = false,
    this.createdAt = '',
    this.updatedAt = '',
    this.lastUsedAt = '',
  });

  final String id;
  final String ideId;
  final String label;
  final String detectedUsername;
  final bool hasKeyringSecret;
  final bool hasTokenFile;
  final int snapshotFiles;
  final bool isActive;
  final String createdAt;
  final String updatedAt;
  final String lastUsedAt;

  bool get hasPersistentCredential => hasKeyringSecret || hasTokenFile;

  factory IdeAccountItem.fromJson(Map<String, dynamic> json) => IdeAccountItem(
        id: (json['id'] as String?) ?? '',
        ideId: (json['ide_id'] as String?) ?? 'antigravity',
        label: (json['label'] as String?) ?? '',
        detectedUsername: (json['detected_username'] as String?) ?? '',
        hasKeyringSecret: (json['has_keyring_secret'] as bool?) ?? false,
        hasTokenFile: (json['has_token_file'] as bool?) ?? false,
        snapshotFiles: (json['snapshot_files'] as num?)?.toInt() ?? 0,
        isActive: (json['is_active'] as bool?) ?? false,
        createdAt: (json['created_at'] as String?) ?? '',
        updatedAt: (json['updated_at'] as String?) ?? '',
        lastUsedAt: (json['last_used_at'] as String?) ?? '',
      );
}

class AuthorizedDeviceItem {
  const AuthorizedDeviceItem({
    required this.id,
    required this.name,
    this.platform = 'unknown',
    this.createdAt = '',
    this.lastUsedAt = '',
    this.lastIp = '',
    this.revoked = false,
  });

  final String id;
  final String name;
  final String platform;
  final String createdAt;
  final String lastUsedAt;
  final String lastIp;
  final bool revoked;

  factory AuthorizedDeviceItem.fromJson(Map<String, dynamic> json) =>
      withAuthorizedDeviceTraits(
        AuthorizedDeviceItem(
          id: (json['id'] as String?) ?? '',
          name: (json['name'] as String?) ?? '未命名设备',
          platform: (json['platform'] as String?) ?? 'unknown',
          createdAt: (json['created_at'] as String?) ?? '',
          lastUsedAt: (json['last_used_at'] as String?) ?? '',
          lastIp: (json['last_ip'] as String?) ?? '',
          revoked: (json['revoked'] as bool?) ?? false,
        ),
        json,
      );
}

extension AuthorizedDeviceItemTraits on AuthorizedDeviceItem {
  Map<String, dynamic> get _extra =>
      _authorizedDeviceExtra[this] ?? const <String, dynamic>{};

  bool get online => (_extra['online'] as bool?) ?? false;
  int get wsConnections => (_extra['ws_connections'] as num?)?.toInt() ?? 0;
  String get networkScope => (_extra['network_scope'] as String?) ?? '';
  String get model => (_extra['model'] as String?) ?? '';
  String get osVersion => (_extra['os_version'] as String?) ?? '';
  String get screen => (_extra['screen'] as String?) ?? '';
  String get hostname => (_extra['hostname'] as String?) ?? '';
  String get locale => (_extra['locale'] as String?) ?? '';
  String get appVersion => (_extra['app_version'] as String?) ?? '';
  String get installId => (_extra['install_id'] as String?) ?? '';
  String get authMethod => (_extra['auth_method'] as String?) ?? '';
  String get tokenHint => (_extra['token_hint'] as String?) ?? '';
  bool get nameCustomized => (_extra['name_customized'] as bool?) ?? false;
}

class HostSecurityStatus {
  const HostSecurityStatus({
    this.authRequired = false,
    this.requireAuth = false,
    this.hasMasterPassword = false,
    this.hasLegacyToken = false,
    this.tlsEnabled = false,
    this.tlsCertSha256 = '',
    this.tlsCertMode = 'self_signed',
    this.tlsCertFile = '',
    this.tlsKeyFile = '',
    this.tlsExtraSans = const [],
    this.activePairCode = '',
    this.activePairExpiresInS = 0,
    this.devices = const [],
    this.error,
  });

  final bool authRequired;
  final bool requireAuth;
  final bool hasMasterPassword;
  final bool hasLegacyToken;
  final bool tlsEnabled;
  final String tlsCertSha256;
  final String tlsCertMode;
  final String tlsCertFile;
  final String tlsKeyFile;
  final List<String> tlsExtraSans;
  final String activePairCode;
  final int activePairExpiresInS;
  final List<AuthorizedDeviceItem> devices;
  final String? error;

  factory HostSecurityStatus.fromJson(Map<String, dynamic> json) {
    final rawDevs = (json['devices'] as List<dynamic>?) ?? const [];
    final rawSans = (json['tls_extra_sans'] as List<dynamic>?) ?? const [];
    final pair = json['active_pairing_code'];
    final pairMap = pair is Map<String, dynamic> ? pair : null;
    return withSecurityCurrentDeviceId(
      HostSecurityStatus(
        authRequired: (json['auth_required'] as bool?) ?? false,
        requireAuth: (json['require_auth'] as bool?) ?? false,
        hasMasterPassword: (json['has_master_password'] as bool?) ?? false,
        hasLegacyToken: (json['has_legacy_token'] as bool?) ?? false,
        tlsEnabled: (json['tls_enabled'] as bool?) ?? false,
        tlsCertSha256: (json['tls_cert_sha256'] as String?) ?? '',
        tlsCertMode: (json['tls_cert_mode'] as String?) ?? 'self_signed',
        tlsCertFile: (json['tls_cert_file'] as String?) ?? '',
        tlsKeyFile: (json['tls_key_file'] as String?) ?? '',
        tlsExtraSans: rawSans
            .map((e) => e.toString())
            .where((e) => e.isNotEmpty)
            .toList(),
        activePairCode: (pairMap?['code'] as String?) ?? '',
        activePairExpiresInS: (pairMap?['expires_in_s'] as num?)?.toInt() ?? 0,
        devices: rawDevs
            .whereType<Map<String, dynamic>>()
            .map(AuthorizedDeviceItem.fromJson)
            .toList(),
      ),
      (json['current_device_id'] as String?) ?? '',
    );
  }
}

extension HostSecurityStatusTraits on HostSecurityStatus {
  String get currentDeviceId => _securityCurrentDeviceExpando[this] ?? '';
}

class PairHostResult {
  const PairHostResult({
    required this.ok,
    this.deviceId = '',
    this.deviceToken = '',
    this.tlsCertSha256 = '',
    this.hostName = '',
    this.message = '',
  });

  final bool ok;
  final String deviceId;
  final String deviceToken;
  final String tlsCertSha256;
  final String hostName;
  final String message;
}

class IdeAccountsSnapshot {
  const IdeAccountsSnapshot({
    required this.ideId,
    this.supported = true,
    this.keyringSupported = false,
    this.hasTokenFile = false,
    this.hasActiveCredential = false,
    this.currentUsername = '',
    this.activeAccountId = '',
    this.activeAccountLabel = '',
    this.accounts = const [],
  });

  final String ideId;
  final bool supported;
  final bool keyringSupported;
  final bool hasTokenFile;
  final bool hasActiveCredential;
  final String currentUsername;
  final String activeAccountId;
  final String activeAccountLabel;
  final List<IdeAccountItem> accounts;

  factory IdeAccountsSnapshot.fromJson(Map<String, dynamic> json) {
    final rawList = (json['accounts'] as List<dynamic>?) ?? const [];
    return IdeAccountsSnapshot(
      ideId: (json['ide_id'] as String?) ?? 'antigravity',
      supported: (json['supported'] as bool?) ?? false,
      keyringSupported: (json['keyring_supported'] as bool?) ?? false,
      hasTokenFile: (json['has_token_file'] as bool?) ?? false,
      hasActiveCredential: (json['has_active_credential'] as bool?) ?? false,
      currentUsername: (json['current_username'] as String?) ?? '',
      activeAccountId: (json['active_account_id'] as String?) ?? '',
      activeAccountLabel: (json['active_account_label'] as String?) ?? '',
      accounts: rawList
          .whereType<Map<String, dynamic>>()
          .map(IdeAccountItem.fromJson)
          .toList(),
    );
  }
}

class InjectionRecord {
  const InjectionRecord({
    required this.text,
    required this.timestamp,
    required this.ok,
    this.targetWindowTitle,
    this.shortcutUsed,
    this.elapsedMs,
    this.errorMessage,
  });

  final String text;
  final DateTime timestamp;
  final bool ok;
  final String? targetWindowTitle;
  final String? shortcutUsed;
  final int? elapsedMs;
  final String? errorMessage;
}

final socketClientProvider = Provider<VibeSocketClient>((ref) {
  authDeviceMetaCollector ??= collectClientDeviceTraits;
  authSuggestedNameResolver ??= resolveSuggestedDeviceName;
  final client = VibeSocketClient();
  ref.onDispose(() {
    unawaited(client.dispose());
  });
  return client;
});

final socketSnapshotProvider = StreamProvider<SocketSnapshot>((ref) async* {
  final client = ref.watch(socketClientProvider);
  yield client.snapshot;
  yield* client.stateStream;
});

class InjectionHistoryNotifier extends StateNotifier<List<InjectionRecord>> {
  InjectionHistoryNotifier() : super(const []);

  void add(InjectionRecord record) {
    state = [record, ...state].take(25).toList();
  }

  void clear() {
    state = const [];
  }
}

final injectionHistoryProvider =
    StateNotifierProvider<InjectionHistoryNotifier, List<InjectionRecord>>(
  (ref) => InjectionHistoryNotifier(),
);

class HostActionController {
  HostActionController(this._ref, {this.probeOverride});

  final Ref _ref;
  final Future<HostHealthProbe> Function(HostProfile profile, Duration timeout)?
      probeOverride;
  Future<bool>? _autoConnectInFlight;
  String? lastInjectError;

  VibeSocketClient get _client => _ref.read(socketClientProvider);

  (String?, String?) _resolveActiveSession({
    String? overrideSessionId,
    String? overrideSessionTitle,
  }) {
    final wc = _ref.read(windowContentProvider);
    final rawId = overrideSessionId ??
        (wc.awaitingNewSession
            ? null
            : (wc.selectedSessionId ?? wc.content?.activeSessionId));
    final sid = (rawId != null && rawId.trim().isNotEmpty) ? rawId.trim() : null;
    if (sid == null) return (null, null);
    String? title = (overrideSessionTitle != null && overrideSessionTitle.trim().isNotEmpty)
        ? overrideSessionTitle.trim()
        : null;
    if (title == null) {
      final sessions = wc.content?.sessions ?? const <AgentSessionItem>[];
      for (final s in sessions) {
        if (s.id == sid && s.title.trim().isNotEmpty) {
          title = s.title.trim();
          break;
        }
      }
    }
    return (sid, title);
  }

  Future<bool> connectFromSettings({
    Duration connectTimeout = const Duration(seconds: 6),
  }) async {
    await _ref.read(settingsProvider.notifier).ready;
    final settings = _ref.read(settingsProvider);
    final active = settings.activeHost;
    if (active.wsUrl.trim().isEmpty) return false;
    await _client.connect(
      wsUrl: active.wsUrl,
      token: active.token,
      clientName: settings.clientName,
      tlsCertSha256: active.tlsCertSha256,
      connectTimeout: connectTimeout,
    );
    return _client.snapshot.isConnected;
  }

  Future<bool> autoConnectOnStartup({bool allowFallback = true}) {
    return _ensureConnected(isResume: false, allowFallback: allowFallback);
  }

  Future<bool> reconnectOnResume({bool allowFallback = true}) {
    return _ensureConnected(isResume: true, allowFallback: allowFallback);
  }

  Future<bool> _ensureConnected({
    required bool isResume,
    required bool allowFallback,
  }) {
    final inFlight = _autoConnectInFlight;
    if (inFlight != null) return inFlight;

    final future = _runEnsureConnected(
      isResume: isResume,
      allowFallback: allowFallback,
    );
    _autoConnectInFlight = future;
    return future.whenComplete(() {
      if (identical(_autoConnectInFlight, future)) {
        _autoConnectInFlight = null;
      }
    });
  }

  Future<bool> _runEnsureConnected({
    required bool isResume,
    required bool allowFallback,
  }) async {
    await _ref.read(settingsProvider.notifier).ready;
    if (_client.isManualDisconnect) return false;

    final snap = _client.snapshot;
    if (snap.isConnected) {
      if (!isResume) return true;
      final alive = await _client.verifyAlive(
        timeout: const Duration(milliseconds: 2000),
        reconnectImmediately: false,
      );
      if (alive || _client.isManualDisconnect || _client.snapshot.isConnected) {
        return _client.snapshot.isConnected;
      }
    } else if (!isResume &&
        (snap.phase == ConnectionPhase.connecting ||
            snap.phase == ConnectionPhase.authenticating)) {
      return false;
    }

    final settings = _ref.read(settingsProvider);
    final active = settings.activeHost;
    final profiles = settings.hostProfiles;
    if (active.wsUrl.trim().isEmpty && profiles.isEmpty) return false;

    final otherProfiles = allowFallback && profiles.length > 1
        ? profiles
            .where((p) => p.id != active.id && p.wsUrl.trim().isNotEmpty)
            .toList()
        : const <HostProfile>[];

    Future<List<HostHealthProbe>>? probeFuture;
    if (otherProfiles.isNotEmpty) {
      probeFuture = Future.wait(
        otherProfiles.map((p) async {
          try {
            return await probeHostHealth(
              p,
              timeout: const Duration(seconds: 3),
            );
          } catch (e) {
            return HostHealthProbe(
              profileId: p.id,
              online: false,
              error: e.toString(),
            );
          }
        }),
      );
      unawaited(probeFuture.then<void>((_) {}, onError: (_) {}));
    }

    final initialActiveId = active.id;
    final primaryTimeout = otherProfiles.isNotEmpty
        ? const Duration(seconds: 4)
        : const Duration(seconds: 6);
    if (active.wsUrl.trim().isNotEmpty) {
      await _client.connect(
        wsUrl: active.wsUrl,
        token: active.token,
        clientName: settings.clientName,
        tlsCertSha256: active.tlsCertSha256,
        connectTimeout: primaryTimeout,
      );
      if (_client.snapshot.isConnected) return true;
    }

    if (probeFuture == null || _client.isManualDisconnect) {
      return _client.snapshot.isConnected;
    }

    final epochAfterActive = _client.connectEpoch;
    final probes = await probeFuture;
    if (_client.isManualDisconnect ||
        _client.snapshot.isConnected ||
        _client.connectEpoch != epochAfterActive ||
        _ref.read(settingsProvider).activeHost.id != initialActiveId) {
      return _client.snapshot.isConnected;
    }

    final indexedOnline = <({int idx, HostProfile profile, int rtt})>[];
    for (int i = 0; i < otherProfiles.length; i++) {
      final probe = probes[i];
      if (probe.online) {
        indexedOnline.add((
          idx: i,
          profile: otherProfiles[i],
          rtt: probe.rttMs ?? 999999,
        ));
      }
    }
    if (indexedOnline.isEmpty) return false;

    indexedOnline.sort((a, b) {
      final cmp = a.rtt.compareTo(b.rtt);
      return cmp != 0 ? cmp : a.idx.compareTo(b.idx);
    });

    for (final entry in indexedOnline) {
      if (_client.isManualDisconnect) return false;
      final candidate = entry.profile;
      await _ref.read(settingsProvider.notifier).selectHostProfile(candidate.id);
      await _client.connect(
        wsUrl: candidate.wsUrl,
        token: candidate.token,
        clientName: _ref.read(settingsProvider).clientName,
        tlsCertSha256: candidate.tlsCertSha256,
        connectTimeout: const Duration(seconds: 4),
      );
      if (_client.snapshot.isConnected) return true;
      if (_client.isManualDisconnect ||
          _ref.read(settingsProvider).activeHost.id != candidate.id) {
        return _client.snapshot.isConnected;
      }
    }

    if (_ref.read(settingsProvider).activeHost.id != initialActiveId) {
      await _ref.read(settingsProvider.notifier).selectHostProfile(initialActiveId);
    }
    return false;
  }

  Future<void> disconnect() => _client.disconnect();

  Future<InjectResultMessage?> injectText({
    required String text,
    required String? targetWindowId,
    String? targetWindowTitle,
    String? sessionId,
    String? sessionTitle,
    String source = 'stt_final',
    bool? autoEnter,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return null;
    lastInjectError = null;
    if (!_client.snapshot.isConnected) {
      lastInjectError = '尚未连接到被控端';
      _ref.read(injectionHistoryProvider.notifier).add(
            InjectionRecord(
              text: trimmed,
              timestamp: DateTime.now(),
              ok: false,
              targetWindowTitle: targetWindowTitle,
              errorMessage: '尚未连接到被控端',
            ),
          );
      return null;
    }

    final (resolvedSid, resolvedTitle) = source == 'remote_screen'
        ? (sessionId, sessionTitle)
        : _resolveActiveSession(
            overrideSessionId: sessionId,
            overrideSessionTitle: sessionTitle,
          );
    final settings = _ref.read(settingsProvider);
    final req = InjectTextMessage(
      requestId: _client.nextRequestId(),
      timestamp: DateTime.now().millisecondsSinceEpoch,
      targetWindowId: targetWindowId,
      sessionId: resolvedSid,
      sessionTitle: resolvedTitle,
      text: trimmed,
      autoEnter: autoEnter ?? settings.autoEnter,
      pasteShortcut: settings.pasteShortcut,
      restoreClipboard: settings.restoreClipboard,
      enterDelayMs: settings.enterDelayMs,
      source: source,
    );

    try {
      final resp = await _client.sendAndWait(req);
      if (resp is InjectResultMessage && resp.ok) {
        lastInjectError = null;
        _ref.read(injectionHistoryProvider.notifier).add(
              InjectionRecord(
                text: trimmed,
                timestamp: DateTime.now(),
                ok: true,
                targetWindowTitle: targetWindowTitle,
                shortcutUsed: resp.shortcutUsed,
                elapsedMs: resp.elapsedMs,
              ),
            );
        return resp;
      }
      final errText = resp is ErrorMessage ? resp.message : '文本注入失败';
      lastInjectError = errText;
      _ref.read(injectionHistoryProvider.notifier).add(
            InjectionRecord(
              text: trimmed,
              timestamp: DateTime.now(),
              ok: false,
              targetWindowTitle: targetWindowTitle,
              errorMessage: errText,
            ),
          );
      return null;
    } catch (e) {
      lastInjectError = e.toString();
      _ref.read(injectionHistoryProvider.notifier).add(
            InjectionRecord(
              text: trimmed,
              timestamp: DateTime.now(),
              ok: false,
              targetWindowTitle: targetWindowTitle,
              errorMessage: e.toString(),
            ),
          );
      return null;
    }
  }

  void sendSttPartial(String text, {bool isFinal = false}) {
    if (!_client.snapshot.isConnected) return;
    _client.send(
      SttPartialMessage(
        timestamp: DateTime.now().millisecondsSinceEpoch,
        text: text,
        isFinal: isFinal,
      ),
    );
  }

  void syncDraft({
    required String text,
    String? targetWindowId,
    String? sessionId,
    String? sessionTitle,
  }) {
    if (!_client.snapshot.isConnected) return;
    final (resolvedSid, resolvedTitle) = _resolveActiveSession(
      overrideSessionId: sessionId,
      overrideSessionTitle: sessionTitle,
    );
    _client.send(
      SyncDraftMessage(
        requestId: _client.nextRequestId(),
        timestamp: DateTime.now().millisecondsSinceEpoch,
        targetWindowId: targetWindowId,
        sessionId: resolvedSid,
        sessionTitle: resolvedTitle,
        text: text,
      ),
    );
  }

  void sendControlKey({
    required String key,
    List<String> modifiers = const [],
    String? targetWindowId,
    String? sessionId,
    String? sessionTitle,
  }) {
    if (!_client.snapshot.isConnected) return;
    final keyLow = key.toLowerCase();
    final needsSession = targetWindowId != null &&
        keyLow != 'vh:new_session' &&
        !keyLow.startsWith('vh:switch_session:') &&
        !keyLow.startsWith('vh:create_project');
    final (resolvedSid, resolvedTitle) = needsSession
        ? _resolveActiveSession(
            overrideSessionId: sessionId,
            overrideSessionTitle: sessionTitle,
          )
        : (sessionId, sessionTitle);
    _client.send(
      InputKeyMessage(
        requestId: _client.nextRequestId(),
        timestamp: DateTime.now().millisecondsSinceEpoch,
        key: key,
        modifiers: modifiers,
        targetWindowId: targetWindowId,
        sessionId: resolvedSid,
        sessionTitle: resolvedTitle,
      ),
    );
  }

  /// Upload a local image or file to the Host and paste it directly into the target dialog box.
  Future<UploadFileResult> uploadFileToDialog({
    required String filePath,
    Uint8List? fileBytes,
    required String filename,
    String? targetWindowId,
    String? sessionId,
    String? sessionTitle,
    bool autoPaste = true,
    bool autoEnter = false,
  }) async {
    if (!_client.snapshot.isConnected) {
      return const UploadFileResult(ok: false, message: '尚未连接到被控端');
    }
    final settings = _ref.read(settingsProvider);
    final wsUri = Uri.tryParse(settings.wsUrl.trim());
    if (wsUri == null || wsUri.host.isEmpty) {
      return const UploadFileResult(ok: false, message: '被控端地址无效');
    }

    final (resolvedSid, resolvedTitle) = _resolveActiveSession(
      overrideSessionId: sessionId,
      overrideSessionTitle: sessionTitle,
    );
    final scheme = wsUri.scheme == 'wss' ? 'https' : 'http';
    final query = <String, String>{
      'filename': filename,
      'auto_paste': autoPaste ? 'true' : 'false',
      'auto_enter': autoEnter ? 'true' : 'false',
      if (targetWindowId != null && targetWindowId.isNotEmpty)
        'target_window_id': targetWindowId,
      if (resolvedSid != null && resolvedSid.isNotEmpty)
        'session_id': resolvedSid,
      if (resolvedTitle != null && resolvedTitle.isNotEmpty)
        'session_title': resolvedTitle,
    };
    final uploadUri = Uri(
      scheme: scheme,
      host: wsUri.host,
      port: wsUri.hasPort ? wsUri.port : (scheme == 'https' ? 443 : 8765),
      path: '/api/upload',
      queryParameters: query,
    );

    final httpClient = _createHostClient(
      pinnedCertSha256: settings.activeHost.tlsCertSha256,
      timeout: const Duration(seconds: 10),
    );
    try {
      final bytes = (fileBytes != null && fileBytes.isNotEmpty)
          ? fileBytes
          : await File(filePath).readAsBytes();
      final req = await httpClient.postUrl(uploadUri);
      applyAuthHeaders(req, settings.token);
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close().timeout(const Duration(seconds: 45));
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        return UploadFileResult(
          ok: decoded['ok'] == true,
          filename: (decoded['filename'] as String?) ?? filename,
          kind: (decoded['kind'] as String?) ?? 'file',
          pasted: decoded['pasted'] == true,
          savedPath: decoded['saved_path'] as String?,
          sizeBytes: (decoded['size_bytes'] as num?)?.toInt() ?? bytes.length,
          elapsedMs: (decoded['elapsed_ms'] as num?)?.toInt() ?? 0,
          message: decoded['message'] as String?,
        );
      }
      return UploadFileResult(ok: false, message: '服务器返回异常: HTTP ${resp.statusCode}');
    } catch (e) {
      return UploadFileResult(ok: false, message: '上传失败: $e');
    } finally {
      httpClient.close(force: true);
    }
  }

  HttpClient _createHostClient({
    String? pinnedCertSha256,
    Duration timeout = const Duration(seconds: 6),
    bool allowUntrustedForProbe = false,
    void Function(String sha256Colon)? onPeerCertSha256,
  }) {
    final pin = pinnedCertSha256 ?? _ref.read(settingsProvider).activeHost.tlsCertSha256;
    return createPinnedHttpClient(
      pinnedCertSha256: pin,
      connectionTimeout: timeout,
      allowUntrustedForProbe: allowUntrustedForProbe,
      onPeerCertSha256: onPeerCertSha256,
    );
  }

  Uri? _buildHostHttpUri(
    String wsUrl,
    String path, [
    Map<String, String>? query,
  ]) {
    final wsUri = Uri.tryParse(wsUrl.trim());
    if (wsUri == null || wsUri.host.isEmpty) return null;
    final scheme = wsUri.scheme == 'wss' ? 'https' : 'http';
    return Uri(
      scheme: scheme,
      host: wsUri.host,
      port: wsUri.hasPort ? wsUri.port : (scheme == 'https' ? 443 : 8765),
      path: path,
      queryParameters: (query != null && query.isNotEmpty) ? query : null,
    );
  }

  Future<HostHealthProbe> probeHostHealth(
    HostProfile profile, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (probeOverride != null) {
      return probeOverride!(profile, timeout);
    }
    final uri = _buildHostHttpUri(profile.wsUrl, '/api/health');
    if (uri == null) {
      return HostHealthProbe(
        profileId: profile.id,
        online: false,
        error: '地址无效',
      );
    }
    final sw = Stopwatch()..start();
    final httpClient = _createHostClient(
      pinnedCertSha256: profile.tlsCertSha256,
      timeout: timeout,
    );
    try {
      final req = await httpClient.getUrl(uri);
      applyAuthHeaders(req, profile.token);
      final resp = await req.close().timeout(timeout);
      final body = await resp.transform(utf8.decoder).join();
      sw.stop();
      if (resp.statusCode != 200) {
        return HostHealthProbe(
          profileId: profile.id,
          online: false,
          error: 'HTTP ${resp.statusCode}',
        );
      }
      final data = jsonDecode(body);
      if (data is! Map<String, dynamic>) {
        return HostHealthProbe(profileId: profile.id, online: false);
      }
      final info = data['host_info'] as Map<String, dynamic>?;
      return HostHealthProbe(
        profileId: profile.id,
        online: data['status'] == 'ok',
        rttMs: sw.elapsedMilliseconds,
        version: (data['version'] as String?) ?? '',
        buildId: (data['build_id'] as String?) ?? '',
        osName: (info?['os'] as String?) ?? '',
        displayServer: (info?['display_server'] as String?) ?? '',
        windowCount: (data['window_count'] as num?)?.toInt() ?? 0,
        agentStatus: (data['agent_status'] as String?) ?? 'idle',
        activeSessionTitle: (data['active_session_title'] as String?) ?? '',
        cdpActiveCount: (data['cdp_active_count'] as num?)?.toInt() ?? 0,
      );
    } catch (e) {
      return HostHealthProbe(
        profileId: profile.id,
        online: false,
        error: e.toString(),
      );
    } finally {
      httpClient.close(force: true);
    }
  }

  Future<List<HostIdeApp>?> fetchHostApps() async {
    final settings = _ref.read(settingsProvider);
    final uri = _buildHostHttpUri(settings.wsUrl, '/api/host/apps');
    if (uri == null) return null;
    final httpClient = _createHostClient(timeout: const Duration(seconds: 5));
    try {
      final req = await httpClient.getUrl(uri);
      applyAuthHeaders(req, settings.token);
      final resp = await req.close().timeout(const Duration(seconds: 10));
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic> && decoded['ok'] == true) {
        final list = (decoded['data'] as List<dynamic>?) ?? const [];
        return list
            .whereType<Map<String, dynamic>>()
            .map(HostIdeApp.fromJson)
            .toList();
      }
    } catch (_) {
      return null;
    } finally {
      httpClient.close(force: true);
    }
    return null;
  }

  Future<(bool ok, String message)> launchHostIde(
    String ideId, {
    bool restart = false,
    String? workspacePath,
  }) async {
    final settings = _ref.read(settingsProvider);
    final uri = _buildHostHttpUri(settings.wsUrl, '/api/host/launch-ide');
    if (uri == null) return (false, 'Host 地址无效');
    final httpClient = _createHostClient(timeout: const Duration(seconds: 5));
    try {
      final req = await httpClient.postUrl(uri);
      applyAuthHeaders(req, settings.token);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({
        'ide_id': ideId,
        'restart_if_running': restart,
        if (workspacePath != null && workspacePath.trim().isNotEmpty)
          'workspace_path': workspacePath.trim(),
      }));
      final resp = await req.close().timeout(const Duration(seconds: 12));
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        return (
          decoded['ok'] == true,
          (decoded['message'] as String?) ?? '操作完成',
        );
      }
      return (false, '返回格式异常');
    } catch (e) {
      return (false, '启动 IDE 请求失败: $e');
    } finally {
      httpClient.close(force: true);
    }
  }

  Future<(bool ok, String? windowId, String message)> focusHostIde(
    String ideId,
  ) async {
    final settings = _ref.read(settingsProvider);
    final uri = _buildHostHttpUri(settings.wsUrl, '/api/host/focus-ide');
    if (uri == null) return (false, null, 'Host 地址无效');
    final httpClient = _createHostClient(timeout: const Duration(seconds: 4));
    try {
      final req = await httpClient.postUrl(uri);
      applyAuthHeaders(req, settings.token);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({'ide_id': ideId}));
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final win = decoded['window'] as Map<String, dynamic>?;
        return (
          decoded['ok'] == true,
          win?['id'] as String?,
          (decoded['message'] as String?) ?? '',
        );
      }
      return (false, null, '返回格式异常');
    } catch (e) {
      return (false, null, '切换 IDE 失败: $e');
    } finally {
      httpClient.close(force: true);
    }
  }

  Future<HostUsageReport> fetchHostUsage({
    String? sessionId,
    String? windowId,
  }) async {
    final settings = _ref.read(settingsProvider);
    final query = <String, String>{
      if (sessionId != null && sessionId.trim().isNotEmpty)
        'session_id': sessionId.trim(),
      if (windowId != null && windowId.trim().isNotEmpty)
        'window_id': windowId.trim(),
    };
    final uri = _buildHostHttpUri(settings.wsUrl, '/api/host/usage', query);
    if (uri == null) {
      return const HostUsageReport(error: 'Host 地址无效，请先在「主机」页配置连接');
    }
    final httpClient = _createHostClient(timeout: const Duration(seconds: 4));
    try {
      final req = await httpClient.getUrl(uri);
      applyAuthHeaders(req, settings.token);
      final resp = await req.close().timeout(const Duration(seconds: 8));
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        if (decoded['ok'] == true && decoded['data'] is Map<String, dynamic>) {
          return HostUsageReport.fromJson(
            decoded['data'] as Map<String, dynamic>,
          );
        }
        return HostUsageReport(
          error: (decoded['message'] as String?) ?? '查询失败',
        );
      }
      return const HostUsageReport(error: '返回格式异常');
    } catch (e) {
      return HostUsageReport(error: '连接宿主机查询失败: $e');
    } finally {
      httpClient.close(force: true);
    }
  }

  Future<
      ({
        String activeModel,
        List<String> models,
        String source,
        String activePermissionMode,
        List<({String id, String label, String zh})> permissionModes,
      })> fetchHostModels({String? windowId}) async {
    final settings = _ref.read(settingsProvider);
    final query = <String, String>{
      if (windowId != null && windowId.trim().isNotEmpty)
        'window_id': windowId.trim(),
    };
    final uri = _buildHostHttpUri(settings.wsUrl, '/api/host/models', query);
    if (uri == null) {
      return (
        activeModel: '',
        models: const <String>[],
        source: '',
        activePermissionMode: '',
        permissionModes: const <({String id, String label, String zh})>[],
      );
    }
    final httpClient = _createHostClient(timeout: const Duration(seconds: 4));
    try {
      final req = await httpClient.getUrl(uri);
      applyAuthHeaders(req, settings.token);
      final resp = await req.close().timeout(const Duration(seconds: 8));
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic> &&
          decoded['ok'] == true &&
          decoded['data'] is Map<String, dynamic>) {
        final data = decoded['data'] as Map<String, dynamic>;
        final rawList = data['models'];
        final models = rawList is List
            ? rawList
                .map((e) => e.toString().trim())
                .where((e) => e.isNotEmpty)
                .toList()
            : const <String>[];
        final rawPerms = data['permission_modes'];
        final permissionModes = <({String id, String label, String zh})>[];
        if (rawPerms is List) {
          for (final item in rawPerms) {
            if (item is! Map) continue;
            final id = (item['id'] as String?)?.trim() ?? '';
            if (id.isEmpty) continue;
            final label = (item['label'] as String?)?.trim() ?? id;
            final zh = (item['zh'] as String?)?.trim() ?? label;
            permissionModes.add((id: id, label: label, zh: zh));
          }
        }
        return (
          activeModel: (data['active_model'] as String?)?.trim() ?? '',
          models: models,
          source: (data['model_source'] as String?)?.trim() ?? '',
          activePermissionMode:
              (data['active_permission_mode'] as String?)?.trim() ?? '',
          permissionModes: permissionModes,
        );
      }
    } catch (_) {
    } finally {
      httpClient.close(force: true);
    }
    return (
      activeModel: '',
      models: const <String>[],
      source: '',
      activePermissionMode: '',
      permissionModes: const <({String id, String label, String zh})>[],
    );
  }

  Future<ProjectListResponse?> fetchProjects() async {
    final settings = _ref.read(settingsProvider);
    final uri = _buildHostHttpUri(settings.wsUrl, '/api/projects');
    if (uri == null) return null;
    final httpClient = _createHostClient(timeout: const Duration(seconds: 5));
    try {
      final req = await httpClient.getUrl(uri);
      applyAuthHeaders(req, settings.token);
      final resp = await req.close().timeout(const Duration(seconds: 10));
      final body = await resp.transform(utf8.decoder).join();
      if (resp.statusCode != 200) return null;
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic> && decoded['ok'] == true) {
        final rawList = (decoded['projects'] as List<dynamic>?) ?? const [];
        final projects = rawList
            .whereType<Map<String, dynamic>>()
            .map(ProjectItem.fromJson)
            .toList();
        return ProjectListResponse(
          projects: projects,
          defaultRootDir:
              (decoded['default_root_dir'] as String?)?.trim() ?? '',
        );
      }
    } catch (_) {
      return null;
    } finally {
      httpClient.close(force: true);
    }
    return null;
  }

  Future<(bool ok, ProjectItem? project, String message)> createProject({
    required String name,
    String? parentDir,
    String? path,
    String description = '',
    bool initGit = true,
    bool createReadme = true,
    bool openInIde = true,
    String ideId = 'antigravity',
  }) async {
    final settings = _ref.read(settingsProvider);
    final uri = _buildHostHttpUri(settings.wsUrl, '/api/projects');
    if (uri == null) return (false, null, 'Host 地址无效');
    final httpClient = _createHostClient(timeout: const Duration(seconds: 5));
    try {
      final req = await httpClient.postUrl(uri);
      applyAuthHeaders(req, settings.token);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({
        'name': name.trim(),
        if (parentDir != null && parentDir.trim().isNotEmpty)
          'parent_dir': parentDir.trim(),
        if (path != null && path.trim().isNotEmpty) 'path': path.trim(),
        'description': description.trim(),
        'init_git': initGit,
        'create_readme': createReadme,
        'open_in_ide': openInIde,
        'ide_id': ideId,
      }));
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final ok = resp.statusCode == 200 && decoded['ok'] == true;
        final rawProj = decoded['project'];
        final proj = rawProj is Map<String, dynamic>
            ? ProjectItem.fromJson(rawProj)
            : null;
        final ideLaunch = decoded['ide_launch'];
        String msg = (decoded['message'] as String?) ?? '';
        if (ok && msg.isEmpty) {
          msg = ideLaunch is Map<String, dynamic> &&
                  (ideLaunch['message'] as String?)?.isNotEmpty == true
              ? '已创建项目「${proj?.name ?? name}」，${ideLaunch['message']}'
              : '已创建项目「${proj?.name ?? name}」';
        }
        return (ok, proj, msg.isNotEmpty ? msg : (ok ? '项目已创建' : '创建失败'));
      }
      return (false, null, '返回格式异常');
    } catch (e) {
      return (false, null, '创建项目失败: $e');
    } finally {
      httpClient.close(force: true);
    }
  }

  Future<(bool ok, String message)> assignSessionProject({
    required String sessionId,
    required String projectId,
    String projectName = '',
    String projectPath = '',
  }) async {
    final settings = _ref.read(settingsProvider);
    final uri = _buildHostHttpUri(settings.wsUrl, '/api/projects/assign');
    if (uri == null) return (false, 'Host 地址无效');
    final httpClient = _createHostClient(timeout: const Duration(seconds: 5));
    try {
      final req = await httpClient.postUrl(uri);
      applyAuthHeaders(req, settings.token);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({
        'session_id': sessionId,
        'project_id': projectId,
        if (projectName.isNotEmpty) 'project_name': projectName,
        if (projectPath.isNotEmpty) 'project_path': projectPath,
      }));
      final resp = await req.close().timeout(const Duration(seconds: 10));
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final ok = resp.statusCode == 200 && decoded['ok'] == true;
        final msg = (decoded['message'] as String?) ??
            (ok
                ? (projectId.isEmpty ? '已恢复自动识别项目' : '已更新会话归属项目')
                : '归类失败');
        return (ok, msg);
      }
      return (false, '返回格式异常');
    } catch (e) {
      return (false, '更新项目归属失败: $e');
    } finally {
      httpClient.close(force: true);
    }
  }

  Future<(bool ok, String message)> deleteSession({
    required String sessionId,
  }) async {
    final settings = _ref.read(settingsProvider);
    final uri = _buildHostHttpUri(settings.wsUrl, '/api/sessions/delete');
    if (uri == null) return (false, 'Host 地址无效');
    final httpClient = _createHostClient(timeout: const Duration(seconds: 5));
    try {
      final req = await httpClient.postUrl(uri);
      applyAuthHeaders(req, settings.token);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({'session_id': sessionId}));
      final resp = await req.close().timeout(const Duration(seconds: 12));
      final body = await resp.transform(utf8.decoder).join();
      if (resp.statusCode == 404) {
        return (true, '该对话已不存在，已从列表移除');
      }
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final ok = resp.statusCode == 200 && decoded['ok'] == true;
        final msg = (decoded['message'] as String?) ??
            (ok ? '已删除对话' : '删除对话失败');
        return (ok, msg);
      }
      return (false, '返回格式异常');
    } catch (e) {
      return (false, '删除对话失败: $e');
    } finally {
      httpClient.close(force: true);
    }
  }

  Future<(bool ok, String message)> openProjectInIde({
    required String projectId,
    String ideId = 'antigravity',
  }) async {
    final settings = _ref.read(settingsProvider);
    final safeId = Uri.encodeComponent(projectId);
    final uri =
        _buildHostHttpUri(settings.wsUrl, '/api/projects/$safeId/open');
    if (uri == null) return (false, 'Host 地址无效');
    final httpClient = _createHostClient(timeout: const Duration(seconds: 5));
    try {
      final req = await httpClient.postUrl(uri);
      applyAuthHeaders(req, settings.token);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({'ide_id': ideId}));
      final resp = await req.close().timeout(const Duration(seconds: 12));
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        return (
          resp.statusCode == 200 && decoded['ok'] == true,
          (decoded['message'] as String?) ?? '操作完成',
        );
      }
      return (false, '返回格式异常');
    } catch (e) {
      return (false, '打开项目失败: $e');
    } finally {
      httpClient.close(force: true);
    }
  }

  Future<bool> deleteProject(String projectId) async {
    final settings = _ref.read(settingsProvider);
    final safeId = Uri.encodeComponent(projectId);
    final uri = _buildHostHttpUri(settings.wsUrl, '/api/projects/$safeId');
    if (uri == null) return false;
    final httpClient = _createHostClient(timeout: const Duration(seconds: 5));
    try {
      final req = await httpClient.deleteUrl(uri);
      applyAuthHeaders(req, settings.token);
      final resp = await req.close().timeout(const Duration(seconds: 10));
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      return resp.statusCode == 200 &&
          decoded is Map<String, dynamic> &&
          decoded['ok'] == true;
    } catch (_) {
      return false;
    } finally {
      httpClient.close(force: true);
    }
  }

  Future<(bool ok, String message, Map<String, dynamic>? data)> _accountHttpJson(
    String method,
    String path, {
    Map<String, String>? extraQuery,
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final settings = _ref.read(settingsProvider);
    final query = <String, String>{
      if (extraQuery != null) ...extraQuery,
    };
    final uri = _buildHostHttpUri(settings.wsUrl, path, query);
    if (uri == null) return (false, 'Host 地址无效', null);
    final httpClient = _createHostClient(timeout: const Duration(seconds: 5));
    try {
      final HttpClientRequest req;
      switch (method) {
        case 'GET':
          req = await httpClient.getUrl(uri);
        case 'POST':
          req = await httpClient.postUrl(uri);
        case 'PATCH':
          req = await httpClient.patchUrl(uri);
        case 'DELETE':
          req = await httpClient.deleteUrl(uri);
        default:
          req = await httpClient.openUrl(method, uri);
      }
      applyAuthHeaders(req, settings.token);
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final resp = await req.close().timeout(timeout);
      final raw = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        final ok = resp.statusCode >= 200 &&
            resp.statusCode < 300 &&
            decoded['ok'] == true;
        final msg = (decoded['message'] as String?) ?? (ok ? '操作完成' : '请求失败');
        return (ok, msg, decoded);
      }
      return (false, '返回格式异常', null);
    } catch (e) {
      return (false, '账号请求失败: $e', null);
    } finally {
      httpClient.close(force: true);
    }
  }

  Future<IdeAccountsSnapshot?> fetchIdeAccounts({
    String ideId = 'antigravity',
  }) async {
    final (ok, _, decoded) = await _accountHttpJson(
      'GET',
      '/api/host/accounts',
      extraQuery: {'ide_id': ideId},
    );
    if (!ok || decoded == null) return null;
    return IdeAccountsSnapshot.fromJson(decoded);
  }

  Future<(bool ok, String message)> saveIdeAccount({
    String ideId = 'antigravity',
    String label = '',
    String? accountId,
  }) async {
    final (ok, msg, _) = await _accountHttpJson(
      'POST',
      '/api/host/accounts/save',
      body: {
        'ide_id': ideId,
        'label': label,
        if (accountId != null && accountId.isNotEmpty) 'account_id': accountId,
      },
    );
    return (ok, msg);
  }

  Future<(bool ok, String message)> switchIdeAccount({
    String ideId = 'antigravity',
    required String accountId,
  }) async {
    final (ok, msg, _) = await _accountHttpJson(
      'POST',
      '/api/host/accounts/switch',
      body: {
        'ide_id': ideId,
        'account_id': accountId,
      },
      timeout: const Duration(seconds: 25),
    );
    return (ok, msg);
  }

  Future<(bool ok, String message)> prepareIdeAccountLogin({
    String ideId = 'antigravity',
  }) async {
    final (ok, msg, _) = await _accountHttpJson(
      'POST',
      '/api/host/accounts/prepare-login',
      body: {'ide_id': ideId},
      timeout: const Duration(seconds: 25),
    );
    return (ok, msg);
  }

  Future<(bool ok, String message)> renameIdeAccount({
    String ideId = 'antigravity',
    required String accountId,
    required String label,
  }) async {
    final safeId = Uri.encodeComponent(accountId);
    final (ok, msg, _) = await _accountHttpJson(
      'PATCH',
      '/api/host/accounts/$safeId',
      body: {'ide_id': ideId, 'label': label},
    );
    return (ok, msg);
  }

  Future<(bool ok, String message)> deleteIdeAccount({
    String ideId = 'antigravity',
    required String accountId,
  }) async {
    final safeId = Uri.encodeComponent(accountId);
    final (ok, msg, _) = await _accountHttpJson(
      'DELETE',
      '/api/host/accounts/$safeId',
      extraQuery: {'ide_id': ideId},
    );
    return (ok, msg);
  }

  Future<PairHostResult> pairHost({
    required String wsUrl,
    String code = '',
    String password = '',
    required String deviceName,
    String expectedCertSha256 = '',
  }) async {
    final uri = _buildHostHttpUri(wsUrl, '/api/auth/pair');
    if (uri == null) {
      return const PairHostResult(ok: false, message: 'Host 地址无效');
    }
    var observedPeerSha256 = '';
    final httpClient = _createHostClient(
      pinnedCertSha256: expectedCertSha256,
      allowUntrustedForProbe: expectedCertSha256.trim().isEmpty,
      onPeerCertSha256: (fp) => observedPeerSha256 = fp,
      timeout: const Duration(seconds: 8),
    );
    try {
      final plat = Platform.isIOS
          ? 'ios'
          : (Platform.isAndroid ? 'android' : Platform.operatingSystem);
      Map<String, String> traits = const {};
      try {
        traits = await collectClientDeviceTraits();
      } catch (_) {}
      final effectiveName = resolveSuggestedDeviceName(deviceName, traits);
      final req = await httpClient.postUrl(uri);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({
        if (code.trim().isNotEmpty) 'code': code.trim(),
        if (password.isNotEmpty) 'password': password,
        'device_name': effectiveName,
        'platform': plat,
        if (traits.isNotEmpty) 'device_meta': traits,
      }));
      final resp = await req.close().timeout(const Duration(seconds: 10));
      final raw = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        if (resp.statusCode == 200 && decoded['ok'] == true) {
          final serverSha = (decoded['tls_cert_sha256'] as String?) ?? '';
          if (observedPeerSha256.isNotEmpty &&
              serverSha.isNotEmpty &&
              normalizeCertFingerprint(observedPeerSha256) !=
                  normalizeCertFingerprint(serverSha)) {
            return const PairHostResult(
              ok: false,
              message: 'TLS 证书指纹不匹配，疑似中间人劫持，已中止配对！',
            );
          }
          final pinnedSha =
              observedPeerSha256.isNotEmpty ? observedPeerSha256 : serverSha;
          return PairHostResult(
            ok: true,
            deviceId: (decoded['device_id'] as String?) ?? '',
            deviceToken: (decoded['device_token'] as String?) ?? '',
            tlsCertSha256: pinnedSha,
            hostName: (decoded['host_name'] as String?) ?? '',
            message: '配对成功，已颁发设备专用凭证',
          );
        }
        return PairHostResult(
          ok: false,
          message: (decoded['message'] as String?) ??
              '配对失败 (HTTP ${resp.statusCode})',
        );
      }
      return PairHostResult(
        ok: false,
        message: '服务器响应异常 (HTTP ${resp.statusCode})',
      );
    } catch (e) {
      return PairHostResult(ok: false, message: '配对连接失败: $e');
    } finally {
      httpClient.close(force: true);
    }
  }

  Future<HostSecurityStatus> fetchHostSecurity() async {
    final settings = _ref.read(settingsProvider);
    final uri = _buildHostHttpUri(settings.wsUrl, '/api/host/security');
    if (uri == null) return const HostSecurityStatus(error: 'Host 地址无效');
    Map<String, String> traits = const {};
    try {
      traits = await collectClientDeviceTraits();
    } catch (_) {}
    final httpClient = _createHostClient(timeout: const Duration(seconds: 5));
    try {
      final req = await httpClient.getUrl(uri);
      applyAuthHeaders(req, settings.token);
      if (traits.isNotEmpty) {
        req.headers.set('X-VH-Device-Meta', encodeDeviceTraitsHeader(traits));
      }
      final resp = await req.close().timeout(const Duration(seconds: 10));
      final raw = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        final ok = resp.statusCode >= 200 &&
            resp.statusCode < 300 &&
            decoded['ok'] == true;
        if (!ok) {
          final msg = (decoded['message'] as String?) ?? '加载安全状态失败';
          return HostSecurityStatus(error: msg);
        }
        return HostSecurityStatus.fromJson(decoded);
      }
      return const HostSecurityStatus(error: '返回格式异常');
    } catch (e) {
      return HostSecurityStatus(error: '加载安全状态失败: $e');
    } finally {
      httpClient.close(force: true);
    }
  }

  Future<(bool ok, String code, int expiresInS, String message)>
      generatePairingCode({int ttlS = 600}) async {
    final (ok, msg, decoded) = await _accountHttpJson(
      'POST',
      '/api/host/security/pair-code',
      body: {'ttl_s': ttlS},
    );
    if (!ok || decoded == null) {
      return (false, '', 0, msg);
    }
    return (
      true,
      (decoded['code'] as String?) ?? '',
      (decoded['expires_in_s'] as num?)?.toInt() ?? 0,
      '已生成 6 位配对码',
    );
  }

  Future<(bool ok, String message)> setMasterPassword({
    String? password,
    bool clear = false,
    bool? requireAuth,
  }) async {
    final (ok, msg, _) = await _accountHttpJson(
      'POST',
      '/api/host/security/password',
      body: {
        if (clear) 'clear': true,
        if (password != null && password.isNotEmpty) 'password': password,
        if (requireAuth != null) 'require_auth': requireAuth,
      },
    );
    return (ok, msg);
  }

  Future<(bool ok, String tlsCertSha256, String message)> configureHostTls({
    required bool enabled,
    String certFile = '',
    String keyFile = '',
    List<String> extraSans = const [],
    bool regenerate = false,
  }) async {
    final (ok, msg, decoded) = await _accountHttpJson(
      'POST',
      '/api/host/security/tls',
      body: {
        'tls_enabled': enabled,
        'tls_cert_file': certFile.trim(),
        'tls_key_file': keyFile.trim(),
        'tls_extra_sans': extraSans,
        'regenerate': regenerate,
      },
    );
    return (
      ok,
      (decoded?['tls_cert_sha256'] as String?) ?? '',
      msg,
    );
  }

  Future<(bool ok, String message)> revokeDevice(String deviceId) async {
    final safeId = Uri.encodeComponent(deviceId);
    final (ok, msg, _) = await _accountHttpJson(
      'POST',
      '/api/host/security/devices/$safeId/revoke',
      body: const <String, dynamic>{},
    );
    return (ok, msg);
  }
}

extension HostDeviceRenameExtension on HostActionController {
  Future<(bool ok, String message)> renameDevice(
    String deviceId,
    String newName,
  ) async {
    final safeId = Uri.encodeComponent(deviceId);
    final (ok, msg, _) = await _accountHttpJson(
      'PATCH',
      '/api/host/security/devices/$safeId',
      body: {'name': newName.trim()},
    );
    return (ok, msg);
  }
}

final hostActionProvider = Provider<HostActionController>((ref) {
  return HostActionController(ref);
});
