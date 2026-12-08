import 'package:flutter/material.dart';

import '../mobile/dev_ports_sheet.dart';

enum MiniAppKind {
  port,
  staticApp,
  url;

  String get wireValue => switch (this) {
        MiniAppKind.port => 'port',
        MiniAppKind.staticApp => 'static',
        MiniAppKind.url => 'url',
      };

  static MiniAppKind fromWire(String? raw) {
    return switch ((raw ?? '').trim().toLowerCase()) {
      'static' => MiniAppKind.staticApp,
      'url' => MiniAppKind.url,
      _ => MiniAppKind.port,
    };
  }
}

class MiniAppEntry {
  const MiniAppEntry({
    required this.id,
    required this.name,
    required this.kind,
    this.port = 0,
    this.path = '',
    this.entry = '',
    this.subpath = '/',
    this.url = '',
    this.icon = '',
    this.color = '',
    this.description = '',
    this.bridgeEnabled = true,
    this.autoDiscovered = false,
    this.pinned = true,
    this.updatedAt = 0,
  });

  final String id;
  final String name;
  final MiniAppKind kind;
  final int port;
  final String path;
  final String entry;
  final String subpath;
  final String url;
  final String icon;
  final String color;
  final String description;
  final bool bridgeEnabled;
  final bool autoDiscovered;
  final bool pinned;
  final int updatedAt;

  bool get effectiveBridgeEnabled => kind != MiniAppKind.url && bridgeEnabled;

  String get subtitle {
    return switch (kind) {
      MiniAppKind.port =>
        subpath == '/' ? '端口 :$port' : '端口 :$port$subpath',
      MiniAppKind.staticApp => _basename(path),
      MiniAppKind.url => Uri.tryParse(url)?.host ?? url,
    };
  }

  IconData get iconData {
    switch (icon.trim().toLowerCase()) {
      case 'schedule':
      case 'clock':
        return Icons.schedule_rounded;
      case 'folder':
      case 'folder_zip':
        return Icons.folder_special_rounded;
      case 'html':
      case 'code':
        return Icons.code_rounded;
      case 'widgets':
        return Icons.widgets_rounded;
      case 'language':
      case 'web':
        return Icons.language_rounded;
      case 'terminal':
        return Icons.terminal_rounded;
      case 'analytics':
      case 'chart':
        return Icons.analytics_outlined;
      case 'bolt':
        return Icons.bolt_rounded;
      case 'smart_toy':
        return Icons.smart_toy_outlined;
      default:
        return switch (kind) {
          MiniAppKind.port => Icons.developer_board_rounded,
          MiniAppKind.staticApp => Icons.widgets_rounded,
          MiniAppKind.url => Icons.public_rounded,
        };
    }
  }

  Color get tintColor {
    final hex = color.trim().replaceFirst('#', '');
    if (hex.length == 6 || hex.length == 8) {
      final parsed = int.tryParse(hex, radix: 16);
      if (parsed != null) {
        return Color(hex.length == 6 ? (0xFF000000 | parsed) : parsed);
      }
    }
    return switch (kind) {
      MiniAppKind.port => const Color(0xFF4F7CFF),
      MiniAppKind.staticApp => const Color(0xFF10B981),
      MiniAppKind.url => const Color(0xFF8B5CF6),
    };
  }

  MiniAppEntry copyWith({
    String? id,
    String? name,
    MiniAppKind? kind,
    int? port,
    String? path,
    String? entry,
    String? subpath,
    String? url,
    String? icon,
    String? color,
    String? description,
    bool? bridgeEnabled,
    bool? autoDiscovered,
    bool? pinned,
    int? updatedAt,
  }) {
    return MiniAppEntry(
      id: id ?? this.id,
      name: name ?? this.name,
      kind: kind ?? this.kind,
      port: port ?? this.port,
      path: path ?? this.path,
      entry: entry ?? this.entry,
      subpath: subpath ?? this.subpath,
      url: url ?? this.url,
      icon: icon ?? this.icon,
      color: color ?? this.color,
      description: description ?? this.description,
      bridgeEnabled: bridgeEnabled ?? this.bridgeEnabled,
      autoDiscovered: autoDiscovered ?? this.autoDiscovered,
      pinned: pinned ?? this.pinned,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  factory MiniAppEntry.fromJson(Map<String, dynamic> json) {
    final kind = MiniAppKind.fromWire(json['kind'] as String?);
    final rawBridge = json['bridge_enabled'];
    final bridge = kind != MiniAppKind.url &&
        (rawBridge is bool ? rawBridge : true);
    final rawSub = ((json['subpath'] as String?) ?? '/').trim();
    return MiniAppEntry(
      id: ((json['id'] as String?) ?? '').trim(),
      name: ((json['name'] as String?) ?? '').trim(),
      kind: kind,
      port: (json['port'] as num?)?.toInt() ?? 0,
      path: ((json['path'] as String?) ?? '').trim(),
      entry: ((json['entry'] as String?) ?? '').trim(),
      subpath: rawSub.isEmpty ? '/' : (rawSub.startsWith('/') ? rawSub : '/$rawSub'),
      url: ((json['url'] as String?) ?? '').trim(),
      icon: ((json['icon'] as String?) ?? '').trim(),
      color: ((json['color'] as String?) ?? '').trim(),
      description: ((json['description'] as String?) ?? '').trim(),
      bridgeEnabled: bridge,
      autoDiscovered: (json['auto_discovered'] as bool?) ?? false,
      pinned: (json['pinned'] as bool?) ?? true,
      updatedAt: (json['updated_at'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'kind': kind.wireValue,
        'port': port,
        'path': path,
        if (entry.isNotEmpty) 'entry': entry,
        'subpath': subpath,
        'url': url,
        'icon': icon,
        'color': color,
        if (description.isNotEmpty) 'description': description,
        'bridge_enabled': effectiveBridgeEnabled,
        'auto_discovered': autoDiscovered,
        'pinned': pinned,
        'updated_at': updatedAt,
      };

  static String _basename(String p) {
    final parts = p.split(RegExp(r'[\\/]+')).where((e) => e.isNotEmpty).toList();
    return parts.isEmpty ? p : parts.last;
  }
}

final RegExp _loopbackUriHostPattern = RegExp(
  r'^(?:127\.0\.0\.1|localhost|0\.0\.0\.0|\[::1\]|::1)$',
  caseSensitive: false,
);

bool isLoopbackHostname(String host) =>
    _loopbackUriHostPattern.hasMatch(host.trim().toLowerCase());

/// Parses a quick-launch string (`5173`, `:5173`, `http://127.0.0.1:8000/docs`,
/// `localhost:3000`, `https://example.com`, or `example.com`) into an ad-hoc [MiniAppEntry].
MiniAppEntry? parseQuickLaunchInput(String rawInput) {
  final raw = rawInput.trim();
  if (raw.isEmpty) return null;

  // Bare port or `:port(/subpath)?`
  final portMatch = RegExp(r'^:?(\d{1,5})(/.*)?$').firstMatch(raw);
  if (portMatch != null) {
    final port = int.tryParse(portMatch.group(1) ?? '') ?? 0;
    if (port < 1 || port > 65535) return null;
    final sub = portMatch.group(2) ?? '/';
    return MiniAppEntry(
      id: 'adhoc:port:$port$sub',
      name: '端口 :$port',
      kind: MiniAppKind.port,
      port: port,
      subpath: sub.startsWith('/') ? sub : '/$sub',
      bridgeEnabled: true,
      pinned: false,
    );
  }

  final hasScheme = raw.contains('://');
  final parsed = Uri.tryParse(hasScheme ? raw : 'http://$raw');
  if (parsed == null || parsed.host.isEmpty) return null;

  if (isLoopbackHostname(parsed.host)) {
    final port = parsed.hasPort
        ? parsed.port
        : (parsed.scheme.toLowerCase() == 'https' ? 443 : 80);
    if (port < 1 || port > 65535) return null;
    final subPath = parsed.path.isEmpty ? '/' : parsed.path;
    final fullSub = parsed.hasQuery ? '$subPath?${parsed.query}' : subPath;
    return MiniAppEntry(
      id: 'adhoc:port:$port$subPath',
      name: '端口 :$port',
      kind: MiniAppKind.port,
      port: port,
      subpath: fullSub,
      bridgeEnabled: true,
      pinned: false,
    );
  }

  final externalUri = hasScheme ? parsed : Uri.tryParse('https://$raw');
  if (externalUri == null ||
      (externalUri.scheme != 'http' && externalUri.scheme != 'https')) {
    return null;
  }
  return MiniAppEntry(
    id: 'adhoc:url:${externalUri.toString().hashCode.toUnsigned(32)}',
    name: externalUri.host,
    kind: MiniAppKind.url,
    url: externalUri.toString(),
    bridgeEnabled: false,
    pinned: false,
  );
}

/// Builds the launch URI for [app]. External URLs NEVER receive `vh_token`.
Uri? buildMiniAppLaunchUri(
  MiniAppEntry app, {
  required String? hostHttpBase,
  required String hostToken,
}) {
  switch (app.kind) {
    case MiniAppKind.port:
      return buildDevProxyPreviewUri(
        hostHttpBase: hostHttpBase,
        hostToken: hostToken,
        port: app.port,
        subpath: app.subpath,
      );
    case MiniAppKind.staticApp:
      final rawBase = hostHttpBase?.trim() ?? '';
      if (rawBase.isEmpty || app.id.trim().isEmpty) return null;
      final base = Uri.tryParse(rawBase);
      if (base == null || !base.hasScheme || base.host.isEmpty) return null;
      final basePath = base.path.endsWith('/')
          ? base.path.substring(0, base.path.length - 1)
          : base.path;
      final encodedId = Uri.encodeComponent(app.id.trim());
      final qp = <String, String>{};
      final tok = hostToken.trim();
      if (tok.isNotEmpty) {
        qp['vh_token'] = tok;
      }
      return base.replace(
        path: '$basePath/api/miniapps/static/$encodedId/',
        queryParameters: qp.isEmpty ? null : qp,
      );
    case MiniAppKind.url:
      final uri = Uri.tryParse(app.url.trim());
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty) {
        return null;
      }
      return uri;
  }
}

/// Rewrites any loopback `http(s)://(127.0.0.1|localhost|...):<port>/...` URL
/// intercepted during WebView navigation into a Host DevProxy URL.
Uri? resolveLoopbackRedirectUri(
  String rawUrl, {
  required String? hostHttpBase,
  required String hostToken,
}) {
  final uri = Uri.tryParse(rawUrl.trim());
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  if (!isLoopbackHostname(uri.host)) return null;

  final port = uri.hasPort ? uri.port : (scheme == 'https' ? 443 : 80);
  if (port < 1 || port > 65535) return null;

  final base = Uri.tryParse((hostHttpBase ?? '').trim());
  if (base != null && base.host.isNotEmpty) {
    final basePort = base.hasPort ? base.port : (base.scheme == 'https' ? 443 : 80);
    // Avoid hijacking VibeHelper Host's own direct loopback address when accessed locally.
    if (isLoopbackHostname(base.host) && basePort == port) {
      return null;
    }
  }

  final path = uri.path.isEmpty ? '/' : uri.path;
  final sub = uri.hasQuery ? '$path?${uri.query}' : path;
  return buildDevProxyPreviewUri(
    hostHttpBase: hostHttpBase,
    hostToken: hostToken,
    port: port,
    subpath: sub,
  );
}

/// Strict origin check ensuring `window.VibeBridge` is ONLY active for
/// trusted Host `/api/dev-proxy/*` and `/api/miniapps/static/*` origins.
bool isTrustedMiniAppBridgeUrl(
  String? currentUrl, {
  required String? hostHttpBase,
  required MiniAppEntry app,
}) {
  if (!app.effectiveBridgeEnabled) return false;
  final curRaw = (currentUrl ?? '').trim();
  final baseRaw = (hostHttpBase ?? '').trim();
  if (curRaw.isEmpty || baseRaw.isEmpty) return false;

  final cur = Uri.tryParse(curRaw);
  final base = Uri.tryParse(baseRaw);
  if (cur == null || base == null || cur.host.isEmpty || base.host.isEmpty) {
    return false;
  }

  final curScheme = cur.scheme.toLowerCase();
  final baseScheme = base.scheme.toLowerCase();
  if (curScheme != baseScheme) return false;
  if (cur.host.toLowerCase() != base.host.toLowerCase()) return false;

  final curPort = cur.hasPort ? cur.port : (curScheme == 'https' ? 443 : 80);
  final basePort = base.hasPort ? base.port : (baseScheme == 'https' ? 443 : 80);
  if (curPort != basePort) return false;

  final basePath = base.path.endsWith('/')
      ? base.path.substring(0, base.path.length - 1)
      : base.path;
  final p = cur.path;
  return p.startsWith('$basePath/api/dev-proxy/') ||
      p.startsWith('$basePath/api/miniapps/static/');
}
