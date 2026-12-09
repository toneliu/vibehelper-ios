import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

typedef MiniAppWindowEventHandler = void Function(
  String method,
  Map<String, dynamic> args,
);

/// Native OS multi-window bridge (`MiniAppActivity` on Android).
/// Allows each Mini-App to open in its own Recents task card / split-screen /
/// HyperOS freeform window, while delegating Bridge requests back to Flutter.
class MiniAppWindowBridge {
  MiniAppWindowBridge._();

  static const MethodChannel _channel =
      MethodChannel('vibehelper/miniapp_window');

  static bool get isMultiWindowSupported => !kIsWeb && Platform.isAndroid;

  static void setEventHandler(MiniAppWindowEventHandler? handler) {
    if (!isMultiWindowSupported) return;
    if (handler == null) {
      _channel.setMethodCallHandler(null);
      return;
    }
    _channel.setMethodCallHandler((call) async {
      final raw = call.arguments;
      final map = raw is Map
          ? Map<String, dynamic>.from(
              raw.map((k, v) => MapEntry(k.toString(), v)),
            )
          : <String, dynamic>{};
      handler(call.method, map);
    });
  }

  static Future<bool> openWindow({
    required String appId,
    required String title,
    required String subtitle,
    required String kind,
    required int port,
    required String launchUrl,
    required String hostHttpBase,
    required String hostToken,
    required String tlsCertSha256,
    required bool bridgeEnabled,
    required String tintColor,
    required bool pinned,
    required bool isDark,
    bool forceReload = false,
  }) async {
    if (!isMultiWindowSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('openWindow', {
        'appId': appId,
        'title': title,
        'subtitle': subtitle,
        'kind': kind,
        'port': port,
        'launchUrl': launchUrl,
        'hostHttpBase': hostHttpBase,
        'hostToken': hostToken,
        'tlsCertSha256': tlsCertSha256,
        'bridgeEnabled': bridgeEnabled,
        'tintColor': tintColor,
        'pinned': pinned,
        'isDark': isDark,
        'forceReload': forceReload,
      });
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<bool> focusWindow(String appId) async {
    if (!isMultiWindowSupported) return false;
    try {
      return (await _channel.invokeMethod<bool>('focusWindow', {
            'appId': appId,
          })) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<bool> closeWindow(String appId) async {
    if (!isMultiWindowSupported) return false;
    try {
      return (await _channel.invokeMethod<bool>('closeWindow', {
            'appId': appId,
          })) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<bool> reloadWindow(String appId) async {
    if (!isMultiWindowSupported) return false;
    try {
      return (await _channel.invokeMethod<bool>('reloadWindow', {
            'appId': appId,
          })) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<List<Map<String, dynamic>>> listWindows() async {
    if (!isMultiWindowSupported) return const [];
    try {
      final raw = await _channel.invokeMethod<List<dynamic>>('listWindows');
      if (raw == null) return const [];
      return raw
          .whereType<Map>()
          .map((m) => Map<String, dynamic>.from(
              m.map((k, v) => MapEntry(k.toString(), v))))
          .toList();
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    }
  }

  static Future<void> resolveBridge({
    required String appId,
    required String reqId,
    required bool ok,
    String? dataJson,
    String? error,
  }) async {
    if (!isMultiWindowSupported || reqId.isEmpty) return;
    try {
      await _channel.invokeMethod<void>('resolveBridge', {
        'appId': appId,
        'reqId': reqId,
        'ok': ok,
        'dataJson': dataJson,
        'error': error,
      });
    } on MissingPluginException {
    } on PlatformException {
    }
  }
}
