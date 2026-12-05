import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vibehelper_client/features/stream/pcm_voice_gate.dart';
import 'package:vibehelper_client/features/stream/remote_direct_ime.dart';
import 'package:vibehelper_client/features/update/update_controller.dart';
import 'package:vibehelper_client/protocol/messages.dart';

Uint8List _makePcmChunk(int amplitude, {int samples = 160}) {
  final bd = ByteData(samples * 2);
  for (int i = 0; i < samples; i++) {
    final val = (i.isEven ? amplitude : -amplitude).clamp(-32767, 32767);
    bd.setInt16(i * 2, val, Endian.little);
  }
  return bd.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('PcmVoiceGate silence skipping', () {
    test('drops silent frames, keeps pre-roll on speech onset, and preserves hangover', () {
      final gate = PcmVoiceGate(
        speechPeakThreshold: 500,
        speechRmsThreshold: 180,
        hangoverMs: 400,
        maxPrerollChunks: 1,
      );
      final t0 = DateTime(2026, 11, 26, 22, 0, 0);

      // 1. Sustained ambient noise (amplitude 80) -> skipped, latest chunk kept in preroll
      final r1 = gate.processChunk(_makePcmChunk(80), now: t0);
      final r2 = gate.processChunk(
        _makePcmChunk(95),
        now: t0.add(const Duration(milliseconds: 80)),
      );
      expect(r1, isEmpty);
      expect(r2, isEmpty);
      expect(gate.skippedSilenceChunks, 2);
      expect(gate.isVoiceActive, false);

      // 2. Speech starts (amplitude 1800) -> emits 1 preroll chunk + current chunk
      final speechChunk = _makePcmChunk(1800);
      final r3 = gate.processChunk(
        speechChunk,
        now: t0.add(const Duration(milliseconds: 160)),
      );
      expect(r3.length, 2);
      expect(ByteData.sublistView(r3.first).getInt16(0, Endian.little), 95);
      expect(ByteData.sublistView(r3.last).getInt16(0, Endian.little), 1800);
      expect(gate.isVoiceActive, true);

      // 3. Brief pause within hangover (250ms < 400ms) -> still forwarded
      final r4 = gate.processChunk(
        _makePcmChunk(60),
        now: t0.add(const Duration(milliseconds: 410)),
      );
      expect(r4.length, 1);
      expect(gate.isVoiceActive, true);

      // 4. Pause past hangover (500ms > 400ms) -> skipped cleanly
      final r5 = gate.processChunk(
        _makePcmChunk(60),
        now: t0.add(const Duration(milliseconds: 660)),
      );
      expect(r5, isEmpty);
      expect(gate.isVoiceActive, false);
      expect(gate.skippedSilenceChunks, 3);
    });
  });

  group('Pure-Dart SHA256 & AppUpdateController', () {
    test('computeSha256Hex matches standard NIST vector for "abc"', () {
      expect(
        computeSha256Hex(utf8.encode('abc')),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
    });

    test('auto-applies hot_update bundle and reports reinstall updates cleanly', () async {
      final prevHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevHttpOverrides);

      SharedPreferences.setMockInitialValues({});
      String mode = 'hot_update';

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final base = 'http://127.0.0.1:${server.port}';
        if (req.uri.path == '/api/updates/check') {
          if (mode == 'hot_update') {
            req.response
              ..statusCode = 200
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({
                'ok': true,
                'platform': 'android',
                'action': 'hot_update',
                'reason': 'hot_bundle_updated',
                'reason_text': '免重装热更新可用',
                'install_method': 'apk_in_app',
                'latest_version': '0.7.0',
                'latest_build': 7,
                'native_version': 8,
                'package_available': false,
                'hot_version': 3,
                'hot_bundle_url': '$base/api/updates/hot-bundle',
                'hot_sha256': 'abc',
                'changelog': '调高语音门限',
              }));
          } else {
            req.response
              ..statusCode = 200
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({
                'ok': true,
                'platform': 'ios',
                'action': 'reinstall',
                'reason': 'native_changed',
                'reason_text': '包含灵动岛动画原生改动，需要通过 AltStore 重新安装',
                'install_method': 'altstore',
                'latest_version': '0.8.0',
                'latest_build': 9,
                'native_version': 9,
                'package_available': true,
                'download_url': '$base/api/updates/download/ios',
                'sha256': 'deadbeef',
                'size_bytes': 1048576,
                'altstore_source_url': '$base/api/updates/altstore.json',
                'altstore_deep_link': 'altstore://source?url=encoded',
                'hot_version': 3,
                'changelog': '后台灵动岛动画',
              }));
          }
        } else if (req.uri.path == '/api/updates/hot-bundle') {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({
              'ok': true,
              'data': {
                'hot_version': 3,
                'updated_at': '2026-11-26T22:00:00Z',
                'changelog': '调高语音门限',
                'vad': {
                  'speech_peak_threshold': 720,
                  'speech_rms_threshold': 240,
                  'hangover_ms': 600,
                },
              },
            }));
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);

      final ctrl = container.read(appUpdateProvider.notifier);
      final base = 'http://127.0.0.1:${server.port}';

      // 1. Auto hot update applied cleanly and persisted
      final dec1 = await ctrl.checkForUpdates(
        overrideBaseUrl: base,
        overridePlatform: 'android',
      );
      expect(dec1, isNotNull);
      final st1 = container.read(appUpdateProvider);
      expect(st1.hotConfig.hotVersion, 3);
      expect(st1.hotConfig.vadPeakThreshold, 720);
      expect(st1.hotConfig.vadHangoverMs, 600);
      expect(st1.decision?.reason, 'hot_updated');

      // 2. Native change detected -> surfaced as reinstall with AltStore URL
      mode = 'reinstall';
      final dec2 = await ctrl.checkForUpdates(
        overrideBaseUrl: base,
        overridePlatform: 'ios',
      );
      expect(dec2?.isReinstall, true);
      expect(dec2?.reason, 'native_changed');
      expect(dec2?.installMethod, 'altstore');
      expect(dec2?.altstoreDeepLink, 'altstore://source?url=encoded');
    });
  });

  group('Remote screen protocol messages', () {
    test('parseHostMessage parses pointer_feedback and encodes remote_screen source', () {
      final parsed = parseHostMessage(jsonEncode({
        'type': 'pointer_feedback',
        'text_input': true,
        'reason': 'xfixes_ibeam',
        'x_norm': 0.25,
        'y_norm': 0.75,
        'timestamp': 12345,
      }));
      expect(parsed, isA<PointerFeedbackMessage>());
      final fb = parsed! as PointerFeedbackMessage;
      expect(fb.textInput, true);
      expect(fb.reason, 'xfixes_ibeam');
      expect(fb.xNorm, 0.25);
      expect(fb.yNorm, 0.75);

      final inj = InjectTextMessage(
        text: '测试中文输入',
        autoEnter: true,
        source: 'remote_screen',
        targetWindowId: null,
      );
      final encoded = jsonDecode(inj.encode()) as Map<String, dynamic>;
      expect(encoded['source'], 'remote_screen');
      expect(encoded['auto_enter'], true);
      expect(encoded['target_window_id'], isNull);
    });

    test('InjectTextMessage, InputKeyMessage, SyncDraftMessage & DraftUpdateMessage preserve session targeting', () {
      final inj = InjectTextMessage(
        text: '仅发给会话A',
        targetWindowId: 'win-1',
        sessionId: 'antigravity:sess-a',
        sessionTitle: 'Session A',
      );
      final injJson = jsonDecode(inj.encode()) as Map<String, dynamic>;
      expect(injJson['session_id'], 'antigravity:sess-a');
      expect(injJson['session_title'], 'Session A');

      final keyMsg = InputKeyMessage(
        key: 'vh:interrupt',
        targetWindowId: 'win-1',
        sessionId: 'antigravity:sess-a',
        sessionTitle: 'Session A',
      );
      final keyJson = jsonDecode(keyMsg.encode()) as Map<String, dynamic>;
      expect(keyJson['session_id'], 'antigravity:sess-a');
      expect(keyJson['session_title'], 'Session A');

      final draftSync = SyncDraftMessage(
        targetWindowId: 'win-1',
        sessionId: 'antigravity:sess-a',
        sessionTitle: 'Session A',
        text: 'draft',
      );
      final draftJson = jsonDecode(draftSync.encode()) as Map<String, dynamic>;
      expect(draftJson['session_id'], 'antigravity:sess-a');
      expect(draftJson['session_title'], 'Session A');

      final parsedDraft = parseHostMessage(jsonEncode({
        'type': 'draft_update',
        'target_window_id': 'win-1',
        'session_id': 'antigravity:sess-b',
        'text': 'from B',
        'method': 'cdp',
      }));
      expect(parsedDraft, isA<DraftUpdateMessage>());
      expect((parsedDraft! as DraftUpdateMessage).sessionId, 'antigravity:sess-b');
    });

    test('RemoteDirectImeHelper streams committed ASCII/Chinese, Enter, Backspace and defers composing', () {
      const s = RemoteDirectImeHelper.sentinel;

      // Idle sentinel
      expect(RemoteDirectImeHelper.processValue(RemoteDirectImeHelper.sentinelValue()), isNull);

      // Mid-Pinyin composition is deferred until IME commits
      final composing = RemoteDirectImeHelper.processValue(
        const TextEditingValue(
          text: '${s}nihao',
          selection: TextSelection.collapsed(offset: 6),
          composing: TextRange(start: 1, end: 6),
        ),
      );
      expect(composing, isNull);

      // Single ASCII char
      final ascii = RemoteDirectImeHelper.processValue(
        const TextEditingValue(text: '${s}a', selection: TextSelection.collapsed(offset: 2)),
      );
      expect(ascii?.text, 'a');
      expect(ascii?.autoEnter, false);
      expect(ascii?.resetToSentinel, true);

      // Committed Chinese phrase
      final zh = RemoteDirectImeHelper.processValue(
        const TextEditingValue(text: '${s}你好世界', selection: TextSelection.collapsed(offset: 5)),
      );
      expect(zh?.text, '你好世界');
      expect(zh?.autoEnter, false);

      // Backspace deletes sentinel -> sends controlKey 'backspace'
      final bs = RemoteDirectImeHelper.processValue(
        const TextEditingValue(text: '', selection: TextSelection.collapsed(offset: 0)),
      );
      expect(bs?.controlKey, 'backspace');
      expect(bs?.resetToSentinel, true);

      // Standalone newline -> sends controlKey 'enter'
      final enterOnly = RemoteDirectImeHelper.processValue(
        const TextEditingValue(text: '$s\n', selection: TextSelection.collapsed(offset: 2)),
      );
      expect(enterOnly?.controlKey, 'enter');

      // Text + trailing newline -> injects body with autoEnter=true
      final withEnter = RemoteDirectImeHelper.processValue(
        const TextEditingValue(text: '${s}ls\n', selection: TextSelection.collapsed(offset: 4)),
      );
      expect(withEnter?.text, 'ls');
      expect(withEnter?.autoEnter, true);
    });

    test('StartStreamMessage & StreamStateMessage preserve monitor_index and system_audio fields', () {
      final start = StartStreamMessage(
        transport: 'webrtc',
        mode: 'screen',
        monitorIndex: 1,
        includeSystemAudio: true,
      );
      final encoded = jsonDecode(start.encode()) as Map<String, dynamic>;
      expect(encoded['monitor_index'], 1);
      expect(encoded['include_system_audio'], true);

      final parsed = parseHostMessage(jsonEncode({
        'type': 'stream_state',
        'status': 'streaming',
        'transport': 'webrtc',
        'mode': 'screen',
        'system_audio_active': true,
      }));
      expect(parsed, isA<StreamStateMessage>());
      final stMsg = parsed! as StreamStateMessage;
      expect(stMsg.systemAudioActive, true);
      expect(stMsg.status, 'streaming');
    });

    test('AppUpdateState badgeStatus & shorebirdNextPatchNumber clarify all layers', () {
      const baseDecision = UpdateDecisionInfo(
        action: 'none',
        reason: 'up_to_date',
        reasonText: 'ok',
        installMethod: 'apk_in_app',
        latestVersion: '0.7.117',
        latestBuild: 117,
        nativeVersion: 10,
        packageAvailable: true,
      );

      final parsed = UpdateDecisionInfo.fromJson({
        'action': 'none',
        'reason': 'up_to_date',
        'latest_version': '0.7.117',
        'latest_build': 117,
        'native_version': 10,
        'ota_build_id': '2ac5bee',
      });
      expect(parsed.otaBuildId, '2ac5bee');

      const sIdle = AppUpdateState(decision: baseDecision, shorebirdAvailable: true, shorebirdPatchNumber: 4, shorebirdPatchStatus: 'upToDate');
      expect(sIdle.badgeStatus, 'upToDate');

      expect(sIdle.copyWith(checking: true).badgeStatus, 'syncing');
      expect(sIdle.copyWith(shorebirdPatchStatus: 'outdated').badgeStatus, 'outdated');
      expect(sIdle.copyWith(shorebirdPatchStatus: 'unreachable').badgeStatus, 'unreachable');

      final sRestart = sIdle.copyWith(shorebirdPatchStatus: 'restartRequired', shorebirdNextPatchNumber: 5);
      expect(sRestart.badgeStatus, 'restartRequired');
      expect(sRestart.shorebirdNextPatchNumber, 5);
      expect(sRestart.copyWith(clearShorebirdNextPatchNumber: true).shorebirdNextPatchNumber, isNull);

      final sHot = sIdle.copyWith(
        decision: UpdateDecisionInfo.fromJson({'action': 'hot_update', 'reason': 'hot_bundle_updated'}),
      );
      expect(sHot.badgeStatus, 'hotUpdated');

      final sReinstall = sIdle.copyWith(
        shorebirdPatchStatus: 'restartRequired',
        decision: UpdateDecisionInfo.fromJson({'action': 'reinstall', 'reason': 'native_changed'}),
      );
      expect(sReinstall.badgeStatus, 'reinstall');
    });
  });
}
