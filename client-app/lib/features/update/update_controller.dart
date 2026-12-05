import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shorebird_code_push/shorebird_code_push.dart';

import '../../core/app_build_info.dart';
import '../../core/app_settings.dart';
import '../../core/pinned_http_client.dart';

/// Computes standard 256-bit SHA-2 digest hex dynamically without static constant tables.
String computeSha256Hex(List<int> input) {
  final primes = <int>[];
  int cand = 2;
  while (primes.length < 64) {
    bool isPrime = true;
    for (int d = 2; d * d <= cand; d++) {
      if (cand % d == 0) {
        isPrime = false;
        break;
      }
    }
    if (isPrime) primes.add(cand);
    cand++;
  }

  final h = List<int>.generate(8, (i) {
    final frac = math.sqrt(primes[i]) % 1.0;
    return (frac * 4294967296.0).floor() & 0xFFFFFFFF;
  });
  final k = List<int>.generate(64, (i) {
    final frac = math.pow(primes[i], 1.0 / 3.0) % 1.0;
    return (frac * 4294967296.0).floor() & 0xFFFFFFFF;
  });

  int rotr(int x, int n) => ((x >>> n) | (x << (32 - n))) & 0xFFFFFFFF;

  final bitLen = input.length * 8;
  final paddedLen = ((input.length + 9 + 63) ~/ 64) * 64;
  final data = Uint8List(paddedLen);
  data.setRange(0, input.length, input);
  data[input.length] = 0x80;
  final bd = ByteData.sublistView(data);
  bd.setUint32(paddedLen - 8, (bitLen ~/ 4294967296) & 0xFFFFFFFF, Endian.big);
  bd.setUint32(paddedLen - 4, bitLen & 0xFFFFFFFF, Endian.big);

  final w = List<int>.filled(64, 0);
  for (int off = 0; off < paddedLen; off += 64) {
    for (int i = 0; i < 16; i++) {
      w[i] = bd.getUint32(off + i * 4, Endian.big);
    }
    for (int i = 16; i < 64; i++) {
      final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xFFFFFFFF;
    }

    int a = h[0], b = h[1], c = h[2], d = h[3];
    int e = h[4], f = h[5], g = h[6], hh = h[7];
    for (int i = 0; i < 64; i++) {
      final sigma1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xFFFFFFFF) & g);
      final temp1 = (hh + sigma1 + ch + k[i] + w[i]) & 0xFFFFFFFF;
      final sigma0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (sigma0 + maj) & 0xFFFFFFFF;
      hh = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xFFFFFFFF;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xFFFFFFFF;
    }
    h[0] = (h[0] + a) & 0xFFFFFFFF;
    h[1] = (h[1] + b) & 0xFFFFFFFF;
    h[2] = (h[2] + c) & 0xFFFFFFFF;
    h[3] = (h[3] + d) & 0xFFFFFFFF;
    h[4] = (h[4] + e) & 0xFFFFFFFF;
    h[5] = (h[5] + f) & 0xFFFFFFFF;
    h[6] = (h[6] + g) & 0xFFFFFFFF;
    h[7] = (h[7] + hh) & 0xFFFFFFFF;
  }

  return h.map((v) => v.toRadixString(16).padLeft(8, '0')).join();
}

/// Helper executed in a background isolate to hash a downloaded APK without stalling UI.
String _sha256FilePathSync(String filePath) {
  final bytes = File(filePath).readAsBytesSync();
  return computeSha256Hex(bytes);
}

class HotUpdateConfig {
  const HotUpdateConfig({
    this.hotVersion = 1,
    this.updatedAt = '',
    this.changelog = '',
    this.vadPeakThreshold = 220,
    this.vadRmsThreshold = 75.0,
    this.vadHangoverMs = 600,
    this.quickCommands = const [],
    this.announcement = '',
  });

  final int hotVersion;
  final String updatedAt;
  final String changelog;
  final int vadPeakThreshold;
  final double vadRmsThreshold;
  final int vadHangoverMs;
  final List<String> quickCommands;
  final String announcement;

  factory HotUpdateConfig.fromJson(Map<String, dynamic> json) {
    final vad = (json['vad'] as Map<String, dynamic>?) ?? const {};
    final rawCmds = (json['quick_commands'] as List<dynamic>?) ?? const [];
    return HotUpdateConfig(
      hotVersion: (json['hot_version'] as num?)?.toInt() ?? 1,
      updatedAt: (json['updated_at'] as String?) ?? '',
      changelog: (json['changelog'] as String?) ?? '',
      vadPeakThreshold:
          (vad['speech_peak_threshold'] as num?)?.toInt() ?? 220,
      vadRmsThreshold:
          (vad['speech_rms_threshold'] as num?)?.toDouble() ?? 75.0,
      vadHangoverMs: (vad['hangover_ms'] as num?)?.toInt() ?? 600,
      quickCommands: rawCmds
          .map((e) => e.toString().trim())
          .where((s) => s.isNotEmpty)
          .toList(),
      announcement: (json['announcement'] as String?) ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
        'hot_version': hotVersion,
        'updated_at': updatedAt,
        'changelog': changelog,
        'vad': {
          'speech_peak_threshold': vadPeakThreshold,
          'speech_rms_threshold': vadRmsThreshold,
          'hangover_ms': vadHangoverMs,
        },
        'quick_commands': quickCommands,
        'announcement': announcement,
      };
}

class UpdateDecisionInfo {
  const UpdateDecisionInfo({
    required this.action,
    required this.reason,
    required this.reasonText,
    required this.installMethod,
    required this.latestVersion,
    required this.latestBuild,
    required this.nativeVersion,
    required this.packageAvailable,
    this.downloadUrl = '',
    this.sha256 = '',
    this.sizeBytes = 0,
    this.altstoreSourceUrl = '',
    this.altstoreDeepLink = '',
    this.hotVersion = 1,
    this.hotBundleUrl = '',
    this.hotSha256 = '',
    this.changelog = '',
    this.otaBuildId = '',
  });

  final String action; // 'none' | 'hot_update' | 'reinstall' | 'reinstall_unavailable'
  final String reason;
  final String reasonText;
  final String installMethod; // 'apk_in_app' | 'altstore' | 'zip_download'
  final String latestVersion;
  final int latestBuild;
  final int nativeVersion;
  final bool packageAvailable;
  final String downloadUrl;
  final String sha256;
  final int sizeBytes;
  final String altstoreSourceUrl;
  final String altstoreDeepLink;
  final int hotVersion;
  final String hotBundleUrl;
  final String hotSha256;
  final String changelog;
  final String otaBuildId;

  bool get isReinstall => action == 'reinstall';
  bool get isHotUpdate => action == 'hot_update';
  bool get hasActionableUpdate =>
      action == 'reinstall' || action == 'hot_update';

  factory UpdateDecisionInfo.fromJson(Map<String, dynamic> json) =>
      UpdateDecisionInfo(
        action: (json['action'] as String?) ?? 'none',
        reason: (json['reason'] as String?) ?? '',
        reasonText: (json['reason_text'] as String?) ?? '',
        installMethod: (json['install_method'] as String?) ?? '',
        latestVersion: (json['latest_version'] as String?) ?? '',
        latestBuild: (json['latest_build'] as num?)?.toInt() ?? 0,
        nativeVersion: (json['native_version'] as num?)?.toInt() ?? 0,
        packageAvailable: (json['package_available'] as bool?) ?? false,
        downloadUrl: (json['download_url'] as String?) ?? '',
        sha256: (json['sha256'] as String?) ?? '',
        sizeBytes: (json['size_bytes'] as num?)?.toInt() ?? 0,
        altstoreSourceUrl: (json['altstore_source_url'] as String?) ?? '',
        altstoreDeepLink: (json['altstore_deep_link'] as String?) ?? '',
        hotVersion: (json['hot_version'] as num?)?.toInt() ?? 1,
        hotBundleUrl: (json['hot_bundle_url'] as String?) ?? '',
        hotSha256: (json['hot_sha256'] as String?) ?? '',
        changelog: (json['changelog'] as String?) ?? '',
        otaBuildId: (json['ota_build_id'] as String?) ??
            (json['build_id'] as String?) ??
            '',
      );
}

class AppUpdateState {
  const AppUpdateState({
    this.checking = false,
    this.downloading = false,
    this.patchingCodePush = false,
    this.downloadProgress,
    this.clientVersion = AppBuildInfo.appVersion,
    this.clientBuild = AppBuildInfo.buildNumber,
    this.hotConfig = const HotUpdateConfig(),
    this.decision,
    this.bannerDismissed = false,
    this.shorebirdAvailable = false,
    this.shorebirdPatchNumber,
    this.shorebirdNextPatchNumber,
    this.shorebirdPatchStatus = '',
    this.statusMessage,
    this.error,
  });

  final bool checking;
  final bool downloading;
  final bool patchingCodePush;
  final double? downloadProgress;
  final String clientVersion;
  final int clientBuild;
  final HotUpdateConfig hotConfig;
  final UpdateDecisionInfo? decision;
  final bool bannerDismissed;
  final bool shorebirdAvailable;
  final int? shorebirdPatchNumber;
  final int? shorebirdNextPatchNumber;
  final String shorebirdPatchStatus; // '' | 'upToDate' | 'outdated' | 'restartRequired' | 'unreachable'
  final String? statusMessage;
  final String? error;

  bool get hasShorebirdPatchAction =>
      shorebirdPatchStatus == 'outdated' ||
      shorebirdPatchStatus == 'restartRequired';

  bool get shorebirdUnreachable => shorebirdPatchStatus == 'unreachable';

  /// Unified priority status badge across native installer, Shorebird OTA, and hot config layers.
  String get badgeStatus {
    if (checking || downloading || patchingCodePush) return 'syncing';
    if (decision != null && decision!.isReinstall) return 'reinstall';
    if (shorebirdPatchStatus == 'restartRequired') return 'restartRequired';
    if (shorebirdPatchStatus == 'outdated') return 'outdated';
    if (shorebirdUnreachable) return 'unreachable';
    if (decision != null &&
        (decision!.isHotUpdate || decision!.reason == 'hot_updated')) {
      return 'hotUpdated';
    }
    return 'upToDate';
  }

  AppUpdateState copyWith({
    bool? checking,
    bool? downloading,
    bool? patchingCodePush,
    double? downloadProgress,
    bool clearProgress = false,
    String? clientVersion,
    int? clientBuild,
    HotUpdateConfig? hotConfig,
    UpdateDecisionInfo? decision,
    bool clearDecision = false,
    bool? bannerDismissed,
    bool? shorebirdAvailable,
    int? shorebirdPatchNumber,
    bool clearShorebirdPatchNumber = false,
    int? shorebirdNextPatchNumber,
    bool clearShorebirdNextPatchNumber = false,
    String? shorebirdPatchStatus,
    String? statusMessage,
    bool clearStatus = false,
    String? error,
    bool clearError = false,
  }) {
    return AppUpdateState(
      checking: checking ?? this.checking,
      downloading: downloading ?? this.downloading,
      patchingCodePush: patchingCodePush ?? this.patchingCodePush,
      downloadProgress:
          clearProgress ? null : (downloadProgress ?? this.downloadProgress),
      clientVersion: clientVersion ?? this.clientVersion,
      clientBuild: clientBuild ?? this.clientBuild,
      hotConfig: hotConfig ?? this.hotConfig,
      decision: clearDecision ? null : (decision ?? this.decision),
      bannerDismissed: bannerDismissed ?? this.bannerDismissed,
      shorebirdAvailable: shorebirdAvailable ?? this.shorebirdAvailable,
      shorebirdPatchNumber: clearShorebirdPatchNumber
          ? null
          : (shorebirdPatchNumber ?? this.shorebirdPatchNumber),
      shorebirdNextPatchNumber: clearShorebirdNextPatchNumber
          ? null
          : (shorebirdNextPatchNumber ?? this.shorebirdNextPatchNumber),
      shorebirdPatchStatus: shorebirdPatchStatus ?? this.shorebirdPatchStatus,
      statusMessage:
          clearStatus ? null : (statusMessage ?? this.statusMessage),
      error: clearError ? null : (error ?? this.error),
    );
  }
}

class AppUpdateController extends StateNotifier<AppUpdateState> {
  AppUpdateController(this._ref) : super(const AppUpdateState()) {
    unawaited(_init());
  }

  static const MethodChannel _channel = MethodChannel('vibehelper/updater');
  static const String _hotPrefKey = 'vh_hot_bundle_v1';
  static const int shorebirdRelayPort = 45873;

  final Ref _ref;
  final ShorebirdUpdater _shorebird = ShorebirdUpdater();
  late final ShorebirdHostRelayBridge _relayBridge =
      ShorebirdHostRelayBridge(_resolveActiveHostTarget);
  String? _lastAutoCheckedHostId;

  ShorebirdHostTarget? _resolveActiveHostTarget() {
    final activeHost = _ref.read(settingsProvider).activeHost;
    final baseUrl = _httpBaseFromWs(activeHost.wsUrl);
    if (baseUrl == null || baseUrl.isEmpty) return null;
    return (
      baseUrl: baseUrl,
      token: activeHost.token.trim(),
      pinnedCertSha256: activeHost.tlsCertSha256,
    );
  }

  String get _currentPlatform {
    if (kIsWeb) return 'web';
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'macos';
    return 'linux';
  }

  Future<void> _init() async {
    await _loadCachedHotConfig();
    await _loadNativeBuildInfo();
    await _initShorebirdInfo();
  }

  Future<void> _initShorebirdInfo() async {
    if (kIsWeb || !(Platform.isAndroid || Platform.isIOS)) return;
    try {
      final avail = _shorebird.isAvailable;
      if (!mounted) return;
      if (!avail) {
        state = state.copyWith(shorebirdAvailable: false);
        return;
      }
      final patch = await _shorebird.readCurrentPatch();
      final nextPatch = await _shorebird.readNextPatch();
      if (!mounted) return;
      state = state.copyWith(
        shorebirdAvailable: true,
        shorebirdPatchNumber: patch?.number,
        clearShorebirdPatchNumber: patch == null,
        shorebirdNextPatchNumber: nextPatch?.number,
        clearShorebirdNextPatchNumber: nextPatch == null,
      );
    } catch (_) {
      // Safe no-op in non-Shorebird builds / headless tests
    }
  }

  Future<void> _loadCachedHotConfig() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_hotPrefKey);
      if (raw != null && raw.isNotEmpty) {
        final map = jsonDecode(raw) as Map<String, dynamic>;
        final cfg = HotUpdateConfig.fromJson(map);
        _applyHotConfig(cfg);
      }
    } catch (_) {}
  }

  Future<void> _loadNativeBuildInfo() async {
    if (kIsWeb || !(Platform.isAndroid || Platform.isIOS)) return;
    try {
      final info = await _channel.invokeMapMethod<String, dynamic>('getAppVersion');
      if (info == null || !mounted) return;
      final ver = (info['version'] as String?) ?? state.clientVersion;
      final bld = (info['buildNumber'] as num?)?.toInt() ?? state.clientBuild;
      state = state.copyWith(clientVersion: ver, clientBuild: bld);
    } on MissingPluginException {
      // Safe no-op in headless tests / desktop
    } on PlatformException {
      // Fall back to compile-time AppBuildInfo
    }
  }

  static String? _httpBaseFromWs(String rawWsUrl) {
    final wsUri = Uri.tryParse(rawWsUrl.trim());
    if (wsUri == null || wsUri.host.isEmpty) return null;
    final scheme = wsUri.scheme == 'wss' ? 'https' : 'http';
    final port = wsUri.hasPort ? wsUri.port : (scheme == 'https' ? 443 : 8765);
    return '$scheme://${wsUri.host}:$port';
  }

  void _applyHotConfig(HotUpdateConfig cfg) {
    if (!mounted) return;
    state = state.copyWith(hotConfig: cfg);
  }

  Future<void> _saveHotConfig(HotUpdateConfig cfg) async {
    _applyHotConfig(cfg);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_hotPrefKey, jsonEncode(cfg.toJson()));
    } catch (_) {}
  }

  Future<void> syncOnConnected() async {
    final hostId = _ref.read(settingsProvider).activeHost.id;
    if (_lastAutoCheckedHostId == hostId && state.decision != null) return;
    _lastAutoCheckedHostId = hostId;
    await checkForUpdates(silent: true);
  }

  void dismissBanner() {
    state = state.copyWith(bannerDismissed: true);
  }

  Future<UpdateDecisionInfo?> checkForUpdates({
    bool silent = false,
    String? overrideBaseUrl,
    String? overrideToken,
    String? overridePlatform,
  }) async {
    if (state.checking) return state.decision;

    final activeHost = _ref.read(settingsProvider).activeHost;
    final baseUrl =
        overrideBaseUrl ?? _httpBaseFromWs(activeHost.wsUrl);
    if (baseUrl == null || baseUrl.isEmpty) {
      if (!silent) {
        state = state.copyWith(error: '当前 Host 地址无效，无法检查更新');
      }
      return null;
    }
    final token = (overrideToken ?? activeHost.token).trim();

    state = state.copyWith(
      checking: true,
      clearError: true,
      clearStatus: !silent,
    );

    final targetPlatform = overridePlatform ?? _currentPlatform;
    final client = createPinnedHttpClient(
      pinnedCertSha256: activeHost.tlsCertSha256,
      connectionTimeout: const Duration(seconds: 5),
    );
    try {
      final uri = Uri.parse('$baseUrl/api/updates/check').replace(
        queryParameters: {
          'platform': targetPlatform,
          'version': state.clientVersion,
          'build': '${state.clientBuild}',
          'native_version': '${AppBuildInfo.nativeVersion}',
          'native_fp': AppBuildInfo.nativeFingerprint,
          'dart_fp': AppBuildInfo.dartFingerprint,
          'build_id': AppBuildInfo.buildId,
          'hot_version': '${state.hotConfig.hotVersion}',
          if (token.isNotEmpty) 'token': token,
        },
      );
      final req = await client.getUrl(uri);
      applyAuthHeaders(req, token);
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final bodyStr = await utf8.decoder.bind(resp).join();
      if (!mounted) return null;
      final decoded = jsonDecode(bodyStr) as Map<String, dynamic>;
      if (resp.statusCode != 200 || decoded['ok'] != true) {
        final msg = (decoded['message'] as String?) ??
            '检查更新失败 (HTTP ${resp.statusCode})';
        state = state.copyWith(
          checking: false,
          error: silent ? null : msg,
        );
        return null;
      }

      var decision = UpdateDecisionInfo.fromJson(decoded);
      if (!kIsWeb &&
          Platform.isIOS &&
          targetPlatform == 'ios' &&
          decision.action == 'none') {
        final fallbackDecision = await _checkRemoteIosReleaseFallback(decision);
        if (fallbackDecision != null) {
          decision = fallbackDecision;
        }
        if (!mounted) return decision;
      }

      final shouldRefreshShorebird = decision.reason != 'native_changed';
      if (decision.isHotUpdate) {
        await _fetchAndApplyHotBundle(
          client: client,
          baseUrl: baseUrl,
          token: token,
          decision: decision,
        );
        if (!mounted) return decision;
      } else {
        state = state.copyWith(
          checking: shouldRefreshShorebird,
          decision: decision,
          bannerDismissed: false,
          statusMessage: decision.reasonText,
          clearError: true,
        );
      }

      if (shouldRefreshShorebird) {
        await _refreshShorebirdStatus(silent: silent);
        if (!mounted) return state.decision ?? decision;
      }
      if (mounted && state.checking) {
        state = state.copyWith(checking: false);
      }
      return state.decision ?? decision;
    } catch (e) {
      if (!mounted) return null;
      state = state.copyWith(
        checking: false,
        error: silent ? null : '检查更新异常: $e',
      );
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, dynamic>?> _fetchHttpsJson(
    HttpClient client,
    Uri uri,
  ) async {
    try {
      final req = await client.getUrl(uri);
      req.headers.set(HttpHeaders.userAgentHeader, 'VibeHelper-Client');
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final resp = await req.close().timeout(const Duration(seconds: 4));
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        return null;
      }
      final body = await utf8.decoder.bind(resp).join();
      final decoded = jsonDecode(body);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  /// Direct HTTPS fallback against GitHub Releases when Host returned `action == 'none'`.
  Future<UpdateDecisionInfo?> _checkRemoteIosReleaseFallback(
    UpdateDecisionInfo hostDecision,
  ) async {
    final srcUrl = hostDecision.altstoreSourceUrl.trim();
    if (!srcUrl.toLowerCase().startsWith('https://')) return null;
    final srcUri = Uri.tryParse(srcUrl);
    if (srcUri == null ||
        srcUri.path.endsWith('/api/updates/altstore.json')) {
      return null;
    }

    final remoteClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4);
    try {
      String remoteVer = '';
      int remoteBuild = 0;
      int remoteNativeVer = 0;
      String remoteNativeFp = '';
      String remoteSha256 = '';
      int remoteSize = 0;
      String remoteChangelog = '';
      String remoteDlUrl = '';

      if (srcUri.path.toLowerCase().endsWith('/altstore-source.json')) {
        final segs = List<String>.from(srcUri.pathSegments);
        if (segs.isNotEmpty) {
          segs[segs.length - 1] = 'manifest.json';
          final manifestUri = Uri(
            scheme: srcUri.scheme,
            host: srcUri.host,
            port: srcUri.hasPort ? srcUri.port : null,
            pathSegments: segs,
          );
          final rawManifest = await _fetchHttpsJson(remoteClient, manifestUri);
          if (rawManifest != null) {
            final pkgs = rawManifest['packages'];
            final iosPkg = (pkgs is Map<String, dynamic> &&
                    pkgs['ios'] is Map<String, dynamic>)
                ? pkgs['ios'] as Map<String, dynamic>
                : const <String, dynamic>{};
            remoteVer = ((iosPkg['version'] ?? rawManifest['version']) as String?)
                    ?.trim() ??
                '';
            remoteBuild = ((iosPkg['build_number'] ?? rawManifest['build_number'])
                        as num?)
                    ?.toInt() ??
                0;
            remoteNativeVer =
                ((iosPkg['native_version'] ?? rawManifest['native_version'])
                            as num?)
                        ?.toInt() ??
                    0;
            remoteNativeFp = ((iosPkg['native_fingerprint'] ??
                            rawManifest['native_fingerprint']) as String?)
                        ?.trim() ??
                    '';
            remoteSha256 = (iosPkg['sha256'] as String?)?.trim() ?? '';
            remoteSize = (iosPkg['size_bytes'] as num?)?.toInt() ?? 0;
            remoteChangelog = (iosPkg['changelog'] as String?)?.trim() ?? '';
            final ipaSegs = List<String>.from(srcUri.pathSegments);
            ipaSegs[ipaSegs.length - 1] = 'vibehelper-client-ios.ipa';
            remoteDlUrl = Uri(
              scheme: srcUri.scheme,
              host: srcUri.host,
              port: srcUri.hasPort ? srcUri.port : null,
              pathSegments: ipaSegs,
            ).toString();
          }
        }
      }

      if (remoteBuild <= 0 && remoteVer.isEmpty) {
        final rawAlt = await _fetchHttpsJson(remoteClient, srcUri);
        final apps = rawAlt?['apps'];
        if (apps is List && apps.isNotEmpty && apps.first is Map) {
          final app0 = apps.first as Map;
          final versions = app0['versions'];
          if (versions is List && versions.isNotEmpty && versions.first is Map) {
            final v0 = versions.first as Map;
            remoteVer = (v0['version'] as String?)?.trim() ?? '';
            final bv = v0['buildVersion'];
            remoteBuild = bv is num ? bv.toInt() : (int.tryParse('$bv') ?? 0);
            remoteSize = (v0['size'] as num?)?.toInt() ?? 0;
            remoteChangelog =
                (v0['localizedDescription'] as String?)?.trim() ?? '';
            remoteDlUrl = (v0['downloadURL'] as String?)?.trim() ?? '';
          }
        }
      }

      if (remoteBuild <= 0 && remoteVer.isEmpty) return null;
      if (state.clientBuild > 0 &&
          remoteBuild > 0 &&
          remoteBuild < state.clientBuild) {
        return null;
      }

      final nativeChanged = (remoteNativeVer > AppBuildInfo.nativeVersion) ||
          (remoteNativeFp.isNotEmpty &&
              AppBuildInfo.nativeFingerprint.isNotEmpty &&
              remoteNativeFp != AppBuildInfo.nativeFingerprint);
      // Same-build Dart/build_id differences reflect Shorebird OTA patches and
      // must not trigger an AltStore IPA reinstall.
      final buildNewer = remoteBuild > 0 && remoteBuild > state.clientBuild;
      if (!nativeChanged && !buildNewer) return null;

      return UpdateDecisionInfo(
        action: 'reinstall',
        reason: nativeChanged ? 'native_changed' : 'binary_updated',
        reasonText: nativeChanged
            ? '检测到原生代码/灵动岛/权限变更，系统判定需要下载并重新安装客户端'
            : '检测到 GitHub 新版 iOS 安装包（$remoteVer+$remoteBuild），可通过 AltStore 更新',
        installMethod: 'altstore',
        latestVersion: remoteVer.isNotEmpty ? remoteVer : hostDecision.latestVersion,
        latestBuild: remoteBuild > 0 ? remoteBuild : hostDecision.latestBuild,
        nativeVersion: remoteNativeVer > 0
            ? remoteNativeVer
            : hostDecision.nativeVersion,
        packageAvailable: true,
        downloadUrl: remoteDlUrl.isNotEmpty ? remoteDlUrl : hostDecision.downloadUrl,
        sha256: remoteSha256,
        sizeBytes: remoteSize,
        altstoreSourceUrl: hostDecision.altstoreSourceUrl,
        altstoreDeepLink: hostDecision.altstoreDeepLink,
        hotVersion: hostDecision.hotVersion,
        hotBundleUrl: hostDecision.hotBundleUrl,
        hotSha256: hostDecision.hotSha256,
        changelog: remoteChangelog.isNotEmpty
            ? remoteChangelog
            : hostDecision.changelog,
      );
    } finally {
      remoteClient.close(force: true);
    }
  }

  Future<void> _fetchAndApplyHotBundle({
    required HttpClient client,
    required String baseUrl,
    required String token,
    required UpdateDecisionInfo decision,
  }) async {
    final hotUri = decision.hotBundleUrl.isNotEmpty
        ? Uri.parse(decision.hotBundleUrl)
        : Uri.parse('$baseUrl/api/updates/hot-bundle').replace(
            queryParameters: token.isNotEmpty ? {'token': token} : null,
          );
    final req = await client.getUrl(hotUri);
    applyAuthHeaders(req, token);
    final resp = await req.close().timeout(const Duration(seconds: 6));
    final bodyStr = await utf8.decoder.bind(resp).join();
    if (!mounted) return;
    final decoded = jsonDecode(bodyStr) as Map<String, dynamic>;
    final rawBundle = decoded['data'] as Map<String, dynamic>?;
    if (resp.statusCode == 200 && rawBundle != null) {
      final cfg = HotUpdateConfig.fromJson(rawBundle);
      await _saveHotConfig(cfg);
      if (!mounted) return;
      final updatedDecision = UpdateDecisionInfo(
        action: 'none',
        reason: 'hot_updated',
        reasonText: '已免重装热更新至补丁 #${cfg.hotVersion}（${cfg.changelog}）',
        installMethod: decision.installMethod,
        latestVersion: decision.latestVersion,
        latestBuild: decision.latestBuild,
        nativeVersion: decision.nativeVersion,
        packageAvailable: decision.packageAvailable,
        downloadUrl: decision.downloadUrl,
        sha256: decision.sha256,
        sizeBytes: decision.sizeBytes,
        altstoreSourceUrl: decision.altstoreSourceUrl,
        altstoreDeepLink: decision.altstoreDeepLink,
        hotVersion: cfg.hotVersion,
        hotBundleUrl: decision.hotBundleUrl,
        hotSha256: decision.hotSha256,
        changelog: cfg.changelog,
      );
      state = state.copyWith(
        checking: false,
        decision: updatedDecision,
        statusMessage: updatedDecision.reasonText,
        clearError: true,
      );
    } else {
      if (!mounted) return;
      state = state.copyWith(
        checking: false,
        decision: decision,
        error: '热更新包拉取失败',
      );
    }
  }

  Future<void> _refreshShorebirdStatus({bool silent = true}) async {
    if (kIsWeb || !(Platform.isAndroid || Platform.isIOS)) return;
    try {
      if (!_shorebird.isAvailable) {
        if (mounted) state = state.copyWith(shorebirdAvailable: false);
        return;
      }
      await _relayBridge.ensureStarted(port: shorebirdRelayPort);
      final currentPatch = await _shorebird.readCurrentPatch();
      var nextPatch = await _shorebird.readNextPatch();
      var status = await _shorebird.checkForUpdate().timeout(
            const Duration(seconds: 12),
          );
      if (!mounted) return;
      if (status == UpdateStatus.outdated && silent) {
        try {
          await _shorebird.update().timeout(const Duration(seconds: 45));
          if (!mounted) return;
          nextPatch = await _shorebird.readNextPatch();
          status = UpdateStatus.restartRequired;
        } catch (_) {
          // Leave status as outdated so the user can retry manually
        }
      }
      var effectiveStatus = status;
      if (effectiveStatus == UpdateStatus.upToDate &&
          nextPatch != null &&
          nextPatch.number != currentPatch?.number) {
        effectiveStatus = UpdateStatus.restartRequired;
      }
      var statusName = switch (effectiveStatus) {
        UpdateStatus.outdated => 'outdated',
        UpdateStatus.restartRequired => 'restartRequired',
        UpdateStatus.upToDate => 'upToDate',
        UpdateStatus.unavailable => '',
      };
      String? msg = state.statusMessage;
      final relayErr = _relayBridge.lastUpstreamError;
      if (effectiveStatus == UpdateStatus.outdated) {
        msg = '检测到 Dart 代码热更新补丁，点击即可经 Host 免重装下载';
      } else if (effectiveStatus == UpdateStatus.restartRequired) {
        final targetNum = nextPatch?.number ?? currentPatch?.number;
        msg =
            '代码热更新补丁${targetNum != null ? ' #$targetNum ' : ''}已就绪，完全关闭并重启 App 即生效';
      } else if (effectiveStatus == UpdateStatus.upToDate &&
          relayErr != null &&
          relayErr.isNotEmpty) {
        statusName = 'unreachable';
        if (!silent) {
          msg = relayErr;
        }
      }
      state = state.copyWith(
        shorebirdAvailable: true,
        shorebirdPatchNumber: currentPatch?.number,
        clearShorebirdPatchNumber: currentPatch == null,
        shorebirdNextPatchNumber: nextPatch?.number,
        clearShorebirdNextPatchNumber: nextPatch == null,
        shorebirdPatchStatus: statusName,
        bannerDismissed: (effectiveStatus == UpdateStatus.outdated ||
                effectiveStatus == UpdateStatus.restartRequired)
            ? false
            : state.bannerDismissed,
        statusMessage: msg,
      );
    } catch (_) {
      if (!silent && mounted) {
        state = state.copyWith(
          shorebirdAvailable: true,
          shorebirdPatchStatus: 'unreachable',
          statusMessage:
              _relayBridge.lastUpstreamError ?? 'Host 热更中转暂不可用，请检查 Host 连接',
        );
      }
    }
  }

  Future<bool> downloadShorebirdPatch() async {
    if (kIsWeb || !(Platform.isAndroid || Platform.isIOS)) return false;
    if (!_shorebird.isAvailable || state.patchingCodePush) return false;
    state = state.copyWith(
      patchingCodePush: true,
      statusMessage: '正在通过 Host 下载代码热更新补丁（免重装）...',
      clearError: true,
    );
    try {
      await _relayBridge.ensureStarted(port: shorebirdRelayPort);
      await _shorebird.update().timeout(const Duration(seconds: 45));
      if (!mounted) return true;
      final cur = await _shorebird.readCurrentPatch();
      final next = await _shorebird.readNextPatch();
      if (!mounted) return true;
      if (next == null && cur == null && _relayBridge.lastUpstreamError != null) {
        state = state.copyWith(
          patchingCodePush: false,
          shorebirdPatchStatus: 'unreachable',
          error: _relayBridge.lastUpstreamError,
        );
        return false;
      }
      state = state.copyWith(
        patchingCodePush: false,
        shorebirdPatchNumber: cur?.number,
        clearShorebirdPatchNumber: cur == null,
        shorebirdNextPatchNumber: next?.number,
        clearShorebirdNextPatchNumber: next == null,
        shorebirdPatchStatus: 'restartRequired',
        statusMessage: '代码热更新补丁已安装，完全关闭并重启 App 即生效（免重装 APK/IPA）',
        clearError: true,
      );
      return true;
    } catch (e) {
      if (!mounted) return false;
      state = state.copyWith(
        patchingCodePush: false,
        error: _relayBridge.lastUpstreamError ?? '下载代码热更新补丁失败: $e',
      );
      return false;
    }
  }

  Future<bool> downloadAndInstallAndroidApk() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    final decision = state.decision;
    if (decision == null || decision.downloadUrl.isEmpty) {
      state = state.copyWith(error: '当前没有可下载的 APK 安装包');
      return false;
    }
    if (state.downloading) return false;

    state = state.copyWith(
      downloading: true,
      downloadProgress: 0.0,
      statusMessage: '正在准备下载 APK...',
      clearError: true,
    );

    final activeHost = _ref.read(settingsProvider).activeHost;
    final token = activeHost.token.trim();
    HttpClient client = createPinnedHttpClient(
      pinnedCertSha256: activeHost.tlsCertSha256,
      connectionTimeout: const Duration(seconds: 8),
    );
    try {
      final canInstall =
          await _channel.invokeMethod<bool>('canInstallPackages') ?? true;
      if (!canInstall) {
        await _channel.invokeMethod<bool>('openInstallPermissionSettings');
        state = state.copyWith(
          downloading: false,
          clearProgress: true,
          error: '请先允许 VibeHelper 安装未知应用权限，授权后再点一次「下载并安装」',
        );
        return false;
      }

      final cacheDir =
          await _channel.invokeMethod<String>('getUpdateCacheDir');
      if (cacheDir == null || cacheDir.isEmpty) {
        throw StateError('无法获取应用缓存目录');
      }
      final outPath = '$cacheDir/vibehelper-update.apk';
      final partFile = File('$outPath.part');
      final metaFile = File('$outPath.meta');
      final outFile = File(outPath);

      final expectedSha = decision.sha256.trim().toLowerCase();
      int total = decision.sizeBytes;
      int received = 0;

      if (partFile.existsSync()) {
        final existingMeta = metaFile.existsSync()
            ? (await metaFile.readAsString()).trim().toLowerCase()
            : '';
        final existingLen = await partFile.length();
        final matchesMeta =
            expectedSha.isNotEmpty && existingMeta == expectedSha;
        final validLen =
            existingLen > 0 && (total <= 0 || existingLen <= total);
        if (matchesMeta && validLen) {
          received = existingLen;
        } else {
          await partFile.delete();
        }
      }
      await metaFile.writeAsString(expectedSha);

      const int chunkBytes = 1024 * 1024; // 1 MB resumable range chunks
      const int maxZeroProgressRetries = 8;
      int consecutiveErrors = 0;
      int lastUiBytes = received;

      while (total <= 0 || received < total) {
        final int beforeAttempt = received;
        try {
          final uri = Uri.parse(decision.downloadUrl);
          final req = await client.getUrl(uri);
          applyAuthHeaders(req, token);
          final int rangeEnd = total > 0
              ? math.min(received + chunkBytes - 1, total - 1)
              : (received + chunkBytes - 1);
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=$received-$rangeEnd');
          final resp = await req.close().timeout(const Duration(seconds: 35));

          if (resp.statusCode == 416) {
            await resp.drain<void>();
            if (total > 0 && received >= total) break;
            throw const HttpException('下载失败 (HTTP 416)');
          }
          if (resp.statusCode == 401 ||
              resp.statusCode == 403 ||
              resp.statusCode == 404) {
            await resp.drain<void>();
            throw StateError('下载失败 (HTTP ${resp.statusCode})');
          }
          if (resp.statusCode != 206 && resp.statusCode != 200) {
            await resp.drain<void>();
            throw HttpException('下载失败 (HTTP ${resp.statusCode})');
          }

          final bool isPartial = resp.statusCode == 206;
          if (isPartial) {
            if (total <= 0) {
              final cr = resp.headers.value(HttpHeaders.contentRangeHeader) ?? '';
              final m = RegExp(r'bytes\s+\d+-\d+/(\d+)').firstMatch(cr);
              if (m != null) {
                total = int.tryParse(m.group(1)!) ?? total;
              }
            }
          } else {
            received = 0;
            lastUiBytes = 0;
            if (total <= 0 && resp.contentLength > 0) {
              total = resp.contentLength;
            }
          }

          final sink = partFile.openWrite(
            mode: isPartial ? FileMode.append : FileMode.write,
          );
          try {
            await for (final chunk
                in resp.timeout(const Duration(seconds: 35))) {
              sink.add(chunk);
              received += chunk.length;
              if (total > 0 &&
                  ((received - lastUiBytes) >= 128 * 1024 ||
                      received >= total)) {
                lastUiBytes = received;
                state = state.copyWith(
                  downloadProgress: (received / total).clamp(0.0, 1.0),
                  statusMessage:
                      '下载中 ${(received / (1024 * 1024)).toStringAsFixed(1)} / ${(total / (1024 * 1024)).toStringAsFixed(1)} MB',
                );
              }
            }
            await sink.flush();
          } finally {
            await sink.close();
          }

          consecutiveErrors = 0;
          if (total > 0 &&
              ((received - lastUiBytes) > 0 || received >= total)) {
            lastUiBytes = received;
            state = state.copyWith(
              downloadProgress: (received / total).clamp(0.0, 1.0),
              statusMessage:
                  '下载中 ${(received / (1024 * 1024)).toStringAsFixed(1)} / ${(total / (1024 * 1024)).toStringAsFixed(1)} MB',
            );
          }
          if (!isPartial && total <= 0) break;
        } catch (e) {
          if (e is! HttpException &&
              e is! SocketException &&
              e is! TimeoutException &&
              e is! IOException) {
            rethrow;
          }
          received = partFile.existsSync() ? await partFile.length() : 0;
          lastUiBytes = received;
          if (received > beforeAttempt) {
            consecutiveErrors = 0;
          } else {
            consecutiveErrors += 1;
          }
          if (consecutiveErrors >= maxZeroProgressRetries) {
            rethrow;
          }
          client.close(force: true);
          client = createPinnedHttpClient(
            pinnedCertSha256: activeHost.tlsCertSha256,
            connectionTimeout: const Duration(seconds: 8),
          );
          state = state.copyWith(
            downloadProgress:
                total > 0 ? (received / total).clamp(0.0, 1.0) : null,
            statusMessage:
                '网络波动，正在断点续传 (${(received / (1024 * 1024)).toStringAsFixed(1)} MB)...',
          );
          await Future<void>.delayed(
            Duration(milliseconds: math.min(2500, 400 * (consecutiveErrors + 1))),
          );
        }
      }

      if (received <= 0) {
        throw const HttpException('下载的 APK 为空');
      }
      if (expectedSha.isNotEmpty) {
        state = state.copyWith(statusMessage: '正在校验安装包完整性...');
        final actualSha = await compute(_sha256FilePathSync, partFile.path);
        if (actualSha != expectedSha) {
          if (partFile.existsSync()) await partFile.delete();
          if (metaFile.existsSync()) await metaFile.delete();
          throw HttpException('安装包校验失败（文件可能损坏）');
        }
      }
      if (outFile.existsSync()) await outFile.delete();
      await partFile.rename(outFile.path);
      if (metaFile.existsSync()) await metaFile.delete();
      state = state.copyWith(
        downloadProgress: 1.0,
        statusMessage: '校验通过，正在调起系统安装器...',
      );
      await _channel.invokeMethod<bool>('installLocalApk', {
        'filePath': outPath,
      });
      state = state.copyWith(
        downloading: false,
        statusMessage: '已调起系统安装器，请确认安装新版 VibeHelper',
      );
      return true;
    } catch (e) {
      state = state.copyWith(
        downloading: false,
        clearProgress: true,
        error: '更新失败: $e',
      );
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> openIosAltStoreUpdate() async {
    final decision = state.decision;
    if (decision == null || kIsWeb || !Platform.isIOS) return false;
    try {
      final deepLink = decision.altstoreDeepLink;
      if (deepLink.isNotEmpty) {
        final canAlt = await _channel.invokeMethod<bool>(
              'canOpenUrl',
              {'url': deepLink},
            ) ??
            false;
        if (canAlt) {
          final opened = await _channel.invokeMethod<bool>(
                'openExternalUrl',
                {'url': deepLink},
              ) ??
              false;
          if (opened) {
            state = state.copyWith(
              statusMessage: '已跳转 AltStore 添加源/刷新安装新版 IPA',
              clearError: true,
            );
            return true;
          }
        }
      }
      if (decision.downloadUrl.isNotEmpty) {
        final opened = await _channel.invokeMethod<bool>(
              'openExternalUrl',
              {'url': decision.downloadUrl},
            ) ??
            false;
        if (opened) {
          state = state.copyWith(
            statusMessage: '已在浏览器开始下载 IPA，下载后可在 AltStore 中选择安装',
            clearError: true,
          );
          return true;
        }
      }
      state = state.copyWith(
        error: '无法自动调起 AltStore，请复制下方 AltStore 源地址并在 AltStore 内粘贴',
      );
      return false;
    } catch (e) {
      state = state.copyWith(error: '跳转 AltStore 失败: $e');
      return false;
    }
  }

  Future<bool> openDirectPackageUrl() async {
    final url = state.decision?.downloadUrl ?? '';
    if (url.isEmpty || kIsWeb) return false;
    try {
      if (Platform.isIOS) {
        return await _channel.invokeMethod<bool>(
              'openExternalUrl',
              {'url': url},
            ) ??
            false;
      }
    } catch (_) {}
    return false;
  }

  /// Restarts (or closes on Android fallback) the app process so a pending
  /// Shorebird code-push patch takes effect immediately.
  Future<void> restartToApplyPatch() async {
    if (kIsWeb) return;
    try {
      final ok = await _channel.invokeMethod<bool>('restartApp');
      if (ok == true) return;
    } on MissingPluginException {
      // Fall back to closing the Android process below.
    } on PlatformException {
      // Fall back to closing the Android process below.
    }
    if (Platform.isAndroid) {
      await SystemNavigator.pop();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      exit(0);
    }
  }

  @override
  void dispose() {
    unawaited(_relayBridge.close());
    super.dispose();
  }
}

typedef ShorebirdHostTarget = ({
  String baseUrl,
  String token,
  String pinnedCertSha256,
});

/// Loopback HTTP bridge (`127.0.0.1:45873`) that dynamically forwards
/// Shorebird updater calls to the user's active authenticated Host daemon.
class ShorebirdHostRelayBridge {
  ShorebirdHostRelayBridge(this.targetResolver);

  final ShorebirdHostTarget? Function() targetResolver;

  HttpServer? _server;
  int? _boundPort;
  Future<int?>? _startFuture;
  String? lastUpstreamError;

  int? get boundPort => _boundPort;

  Future<int?> ensureStarted({
    int port = AppUpdateController.shorebirdRelayPort,
  }) async {
    if (_server != null && _boundPort != null) return _boundPort;
    return _startFuture ??= () async {
      try {
        final srv = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          port,
          shared: true,
        );
        _server = srv;
        _boundPort = srv.port;
        unawaited(srv.forEach(_handleRequest));
        return _boundPort;
      } catch (e) {
        lastUpstreamError = '启动本地热更中转服务失败: $e';
        return null;
      } finally {
        _startFuture = null;
      }
    }();
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final target = targetResolver();
    final path = request.uri.path;
    final method = request.method.toUpperCase();

    if (method == 'HEAD' || path == '/' || path == '/health') {
      final hasHost = target != null && target.baseUrl.isNotEmpty;
      request.response.statusCode =
          hasHost ? HttpStatus.ok : HttpStatus.serviceUnavailable;
      request.response.write(hasHost ? 'ok' : 'no active host');
      await request.response.close();
      return;
    }

    if (target == null || target.baseUrl.isEmpty) {
      lastUpstreamError = '未配置有效的 Host 地址';
      request.response.statusCode = HttpStatus.serviceUnavailable;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': 'no_active_host'}));
      await request.response.close();
      return;
    }

    String? upstreamPath;
    if (method == 'POST' && path == '/api/v1/patches/check') {
      upstreamPath = '/api/updates/shorebird/patches/check';
    } else if (method == 'GET' && path.startsWith('/cdn/')) {
      final rest = path.substring('/cdn/'.length);
      if (rest.isNotEmpty) {
        upstreamPath = '/api/updates/shorebird/cdn/$rest';
      }
    } else if (method == 'POST' && path == '/api/v1/patches/events') {
      upstreamPath = '/api/updates/shorebird/patches/events';
    }

    if (upstreamPath == null) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    final reqBody = method == 'POST'
        ? await request.fold<List<int>>(
            <int>[],
            (buf, chunk) => buf..addAll(chunk),
          )
        : const <int>[];

    final hostUri = Uri.parse(
      '${target.baseUrl.replaceFirst(RegExp(r'/+$'), '')}$upstreamPath'
      '${request.uri.hasQuery ? '?${request.uri.query}' : ''}',
    );
    final client = createPinnedHttpClient(
      pinnedCertSha256: target.pinnedCertSha256,
      connectionTimeout: const Duration(seconds: 8),
    );
    try {
      final upReq = await client
          .openUrl(method, hostUri)
          .timeout(const Duration(seconds: 8));
      applyAuthHeaders(upReq, target.token);
      if (_boundPort != null) {
        upReq.headers.set(
          'X-Shorebird-Relay-Base',
          'http://127.0.0.1:$_boundPort',
        );
      }
      if (method == 'POST') {
        upReq.headers.contentType = ContentType.json;
        upReq.add(reqBody);
      }
      final upResp =
          await upReq.close().timeout(const Duration(seconds: 30));
      final respBytes = await upResp.fold<List<int>>(
        <int>[],
        (buf, chunk) => buf..addAll(chunk),
      );
      if (upResp.statusCode == HttpStatus.ok) {
        lastUpstreamError = null;
      } else if (upResp.statusCode == HttpStatus.unauthorized ||
          upResp.statusCode == HttpStatus.forbidden) {
        lastUpstreamError = 'Host 鉴权失败 (HTTP ${upResp.statusCode})';
      } else {
        lastUpstreamError = 'Host 热更中转异常 (HTTP ${upResp.statusCode})';
      }

      request.response.statusCode = upResp.statusCode;
      final ctype = upResp.headers.contentType;
      if (ctype != null) {
        request.response.headers.contentType = ctype;
      }
      request.response.add(respBytes);
      await request.response.close();
    } catch (e) {
      if (upstreamPath.endsWith('/events')) {
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType.json;
        request.response.write('{}');
        await request.response.close();
        return;
      }
      lastUpstreamError = 'Host 热更中转不可达: $e';
      request.response.statusCode = HttpStatus.badGateway;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': 'relay_failed'}));
      await request.response.close();
    } finally {
      client.close(force: true);
    }
  }

  Future<void> close() async {
    final srv = _server;
    _server = null;
    _boundPort = null;
    if (srv != null) {
      await srv.close(force: true);
    }
  }
}

final appUpdateProvider =
    StateNotifierProvider<AppUpdateController, AppUpdateState>((ref) {
  return AppUpdateController(ref);
});
