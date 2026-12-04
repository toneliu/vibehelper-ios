import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:vibehelper_client/protocol/messages.dart';
import 'package:vibehelper_client/core/host_alert_notifier.dart';
import 'package:vibehelper_client/features/mobile/host_process_sheet.dart';

void main() {
  test('parseHostMessage decodes host_alert', () {
    final raw = jsonEncode({
      'type': 'host_alert',
      'timestamp': 1700000000000,
      'key': 'gpu0_temp',
      'level': 'critical',
      'title': 'box GPU 温度过高',
      'body': 'RTX 93°C，阈值 85°C。',
      'value': 93,
      'threshold': 85.0,
    });
    final msg = parseHostMessage(raw);
    expect(msg, isA<HostAlertMessage>());
    final alert = msg! as HostAlertMessage;
    expect(alert.type, 'host_alert');
    expect(alert.key, 'gpu0_temp');
    expect(alert.level, 'critical');
    expect(alert.isCritical, isTrue);
    expect(alert.title, 'box GPU 温度过高');
    expect(alert.body, contains('93'));
    expect(alert.value, 93.0);
    expect(alert.threshold, 85.0);
    expect(alert.timestamp, 1700000000000);

    final roundTrip = alert.toJson();
    expect(roundTrip['type'], 'host_alert');
    expect(roundTrip['key'], 'gpu0_temp');
    expect(roundTrip['value'], 93.0);
  });

  test('host_alert with missing optional fields uses defaults', () {
    final msg = parseHostMessage(jsonEncode({'type': 'host_alert', 'key': 'mem', 'title': 'x'}));
    expect(msg, isA<HostAlertMessage>());
    final alert = msg! as HostAlertMessage;
    expect(alert.level, 'warning');
    expect(alert.isCritical, isFalse);
    expect(alert.body, '');
    expect(alert.value, isNull);
    expect(alert.threshold, isNull);
  });

  test('alert notification ids are stable buckets in 1200..1249', () {
    for (final key in ['disk', 'mem', 'gpu0_temp', 'gpu0_mem', 'gpu1_temp']) {
      final id = HostAlertNotifier.notificationIdFor(key);
      expect(id, inInclusiveRange(1200, 1249));
      expect(HostAlertNotifier.notificationIdFor(key), id);
    }
  });

  test('rate / byte formatting is human readable', () {
    expect(formatHostRate(0), '0 B/s');
    expect(formatHostRate(512), '512 B/s');
    expect(formatHostRate(1536), '1.5 KB/s');
    expect(formatHostRate(5 * 1024 * 1024), '5.0 MB/s');
    expect(formatHostBytes(3 * 1024 * 1024 * 1024), '3.0 GB');
  });
}
