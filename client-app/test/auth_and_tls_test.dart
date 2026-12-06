import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vibehelper_client/core/app_settings.dart';
import 'package:vibehelper_client/core/device_traits.dart';
import 'package:vibehelper_client/core/pinned_http_client.dart';
import 'package:vibehelper_client/features/connection/connection_controller.dart';
import 'package:vibehelper_client/features/mobile/host_security_sheet.dart';

void main() {
  group('normalizeWsUrl', () {
    test('preserves https:// and wss:// as wss://', () {
      expect(normalizeWsUrl('https://home.ddns.net'), 'wss://home.ddns.net:8765/ws');
      expect(normalizeWsUrl('https://home.ddns.net:9443'), 'wss://home.ddns.net:9443/ws');
      expect(normalizeWsUrl('wss://home.ddns.net:8765'), 'wss://home.ddns.net:8765/ws');
      expect(normalizeWsUrl('wss://home.ddns.net:8765/ws'), 'wss://home.ddns.net:8765/ws');
    });

    test('normalizes bare IP, port, http:// and ws:// cleanly', () {
      expect(normalizeWsUrl('192.168.1.50'), 'ws://192.168.1.50:8765/ws');
      expect(normalizeWsUrl('192.168.1.50:9000'), 'ws://192.168.1.50:9000/ws');
      expect(normalizeWsUrl('http://10.0.0.2:8765'), 'ws://10.0.0.2:8765/ws');
      expect(normalizeWsUrl('ws://10.0.0.2:8765/ws'), 'ws://10.0.0.2:8765/ws');
    });
  });

  group('HostProfile', () {
    test('backward-compatible serialization with and without auth/TLS fields', () {
      final legacy = HostProfile.fromJson(const {
        'id': 'h1',
        'name': 'Home',
        'ws_url': '192.168.1.9:8765',
        'token': 'abc',
      });
      expect(legacy.wsUrl, 'ws://192.168.1.9:8765/ws');
      expect(legacy.deviceId, '');
      expect(legacy.tlsCertSha256, '');
      expect(legacy.isTls, isFalse);

      final paired = HostProfile(
        id: 'h2',
        name: 'Office',
        wsUrl: 'wss://office.example.com:8765/ws',
        token: 'vhdev_xyz',
        deviceId: 'dev-1234',
        tlsCertSha256: 'AA:BB:CC',
        authMode: 'paired',
      );
      final roundTrip = HostProfile.fromJson(paired.toJson());
      expect(roundTrip.isTls, isTrue);
      expect(roundTrip.hasPinnedCert, isTrue);
      expect(roundTrip.deviceId, 'dev-1234');
      expect(roundTrip.tlsCertSha256, 'AA:BB:CC');
      expect(roundTrip.authMode, 'paired');
    });
  });

  group('sha256ColonHex', () {
    test('matches NIST FIPS 180-4 test vectors', () {
      // SHA-256("") = e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
      expect(
        sha256ColonHex(const <int>[]).replaceAll(':', '').toLowerCase(),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      // SHA-256("abc") = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
      expect(
        sha256ColonHex(utf8.encode('abc')).replaceAll(':', '').toLowerCase(),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
    });
  });

  group('DeviceTraits & Device Presence', () {
    test('inferAppleModelFromScreen & suggestedDeviceName work accurately', () {
      expect(
        DeviceTraitsCollector.inferAppleModelFromScreen(
          shortPx: 1206,
          longPx: 2622,
          shortLogical: 402,
        ),
        'iPhone 16 Pro',
      );
      expect(
        DeviceTraitsCollector.inferAppleModelFromScreen(
          shortPx: 1668,
          longPx: 2420,
          shortLogical: 834,
        ),
        'iPad Pro 11" (M4)',
      );

      const traits = ClientDeviceTraits(
        model: 'iPhone 16 Pro',
        osVersion: 'iOS 18.3 (22D72)',
        screen: '402x874 @3.0x (1206x2622)',
        hostname: 'my-iphone',
        locale: 'zh-Hans-CN · CST',
        appVersion: 'v0.7.51+51',
        installId: 'A3F9-82C1',
      );
      expect(traits.suggestedDeviceName('VibeHelper Client'), 'iPhone 16 Pro');
      expect(traits.suggestedDeviceName('主力机'), '主力机');
      final hdr = traits.toBase64Header();
      final decoded = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(hdr))),
      ) as Map<String, dynamic>;
      expect(decoded['model'], 'iPhone 16 Pro');
      expect(decoded['install_id'], 'A3F9-82C1');
    });

    test('AuthorizedDeviceItem & HostSecurityStatus parse traits and online fields', () {
      final status = HostSecurityStatus.fromJson({
        'auth_required': true,
        'current_device_id': 'dev-111',
        'devices': [
          {
            'id': 'dev-111',
            'name': 'iPhone 16 Pro',
            'platform': 'ios',
            'created_at': '2026-12-06T03:00:00Z',
            'last_used_at': '2026-12-06T04:50:00Z',
            'last_ip': '192.168.1.42',
            'revoked': false,
            'online': true,
            'ws_connections': 1,
            'network_scope': 'lan',
            'model': 'iPhone 16 Pro',
            'os_version': 'iOS 18.3 (22D72)',
            'screen': '402x874 @3.0x (1206x2622)',
            'install_id': 'A3F9-82C1',
            'auth_method': 'pairing_code',
            'token_hint': 'deadbeef',
          },
        ],
      });
      expect(status.currentDeviceId, 'dev-111');
      expect(status.devices.length, 1);
      final d = status.devices.first;
      expect(d.online, isTrue);
      expect(d.wsConnections, 1);
      expect(d.networkScope, 'lan');
      expect(d.osVersion, 'iOS 18.3 (22D72)');
      expect(d.installId, 'A3F9-82C1');
      expect(d.tokenHint, 'deadbeef');
    });

    test('formatDeviceTime formats today/yesterday/relative times', () {
      final now = DateTime.utc(2026, 12, 6, 12, 0).toLocal();
      final threeMinAgo = now.subtract(const Duration(minutes: 3)).toUtc().toIso8601String();
      expect(formatDeviceTime(threeMinAgo, now: now), contains('3 分钟前'));
      expect(formatDeviceTime('', now: now), '未知');
    });

    testWidgets('HostSecurityPage renders 本机, 在线/离线, trait chips and 最后在线',
        (tester) async {
      final nowUtc = DateTime.now().toUtc();
      final status = HostSecurityStatus(
        authRequired: true,
        currentDeviceId: 'dev-me',
        devices: [
          AuthorizedDeviceItem(
            id: 'dev-me',
            name: 'iPhone 16 Pro',
            platform: 'ios',
            createdAt: nowUtc.subtract(const Duration(hours: 4)).toIso8601String(),
            lastUsedAt: nowUtc.toIso8601String(),
            lastIp: '192.168.1.88',
            online: true,
            wsConnections: 1,
            networkScope: 'lan',
            model: 'iPhone 16 Pro',
            osVersion: 'iOS 18.3 (22D72)',
            screen: '402x874 @3.0x (1206x2622)',
            appVersion: 'v0.7.51+51',
            installId: 'A3F9-82C1',
            authMethod: 'pairing_code',
          ),
          AuthorizedDeviceItem(
            id: 'dev-other',
            name: '备用安卓机',
            platform: 'android',
            createdAt: nowUtc.subtract(const Duration(days: 2)).toIso8601String(),
            lastUsedAt: nowUtc.subtract(const Duration(minutes: 15)).toIso8601String(),
            lastIp: '100.80.1.9',
            online: false,
            wsConnections: 0,
            networkScope: 'tailscale',
            model: 'Xiaomi 14 Pro',
            osVersion: 'Android 15 (API 35)',
            installId: 'B91E-04D2',
            authMethod: 'master_password',
            nameCustomized: true,
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            hostActionProvider.overrideWith((ref) => _FakeHostActionController(ref, status)),
          ],
          child: const MaterialApp(
            home: HostSecurityPage(hostName: 'TestHost'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text('已授权设备 (2 台 · 1 台在线)'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      expect(find.text('已授权设备 (2 台 · 1 台在线)'), findsOneWidget);
      expect(find.text('本机'), findsOneWidget);
      expect(find.text('● 在线'), findsOneWidget);
      expect(find.text('○ 离线'), findsOneWidget);
      expect(find.text('iPhone 16 Pro'), findsOneWidget);
      expect(find.text('特征 #A3F9-82C1'), findsOneWidget);
      expect(find.text('Xiaomi 14 Pro'), findsOneWidget);
      expect(find.textContaining('最后在线：'), findsOneWidget);
    });
  });
}

class _FakeHostActionController extends HostActionController {
  _FakeHostActionController(super.ref, this.status);

  final HostSecurityStatus status;

  @override
  Future<HostSecurityStatus> fetchHostSecurity() async => status;
}
