import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import '../protocol/messages.dart';
import 'overlay_notifier.dart';

/// Shows a system notification for Host resource alerts (`host_alert` pushes),
/// gated by the user preference [prefKey] (default enabled).
class HostAlertNotifier {
  HostAlertNotifier._();

  static const String prefKey = 'vh_host_alerts_enabled_v1';

  static Future<bool> isEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(prefKey) ?? true;
    } catch (_) {
      return true;
    }
  }

  static Future<void> setEnabled(bool enabled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(prefKey, enabled);
    } catch (_) {}
  }

  /// Notification id bucket per alert key so repeated alerts of one kind replace each other.
  static int notificationIdFor(String key) => 1200 + (key.hashCode % 50).abs();

  static Future<void> handle(HostAlertMessage alert) async {
    try {
      if (!await isEnabled()) return;
      final title = alert.isCritical ? '⚠️ ${alert.title}' : alert.title;
      await OverlayNotifier.showSystemNotification(
        title: title,
        body: alert.body,
        id: notificationIdFor(alert.key),
      );
    } catch (_) {
      // Notifications are best-effort; never disturb the socket pipeline.
    }
  }
}
