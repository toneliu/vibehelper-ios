import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vibehelper_client/features/stream/trackpad_surface.dart';

Future<List<TrackpadPointerEvent>> _pumpSurface(
  WidgetTester tester, {
  ValueNotifier<Offset>? cursor,
}) async {
  final events = <TrackpadPointerEvent>[];
  await tester.pumpWidget(
    MaterialApp(
      home: Center(
        child: SizedBox(
          width: 400,
          height: 225,
          child: TrackpadSurface(
            enabled: true,
            aspectRatio: 16 / 9,
            cursor: cursor,
            acceleration: 0.0,
            sensitivity: 1.0,
            onPointer: events.add,
            child: const ColoredBox(color: Colors.black),
          ),
        ),
      ),
    ),
  );
  await tester.pump(); // post-frame calibration move
  return events;
}

List<String> _actions(List<TrackpadPointerEvent> events) =>
    events.map((e) => e.action).toList();

void main() {
  group('trackpad helpers', () {
    test('gain grows with speed and respects acceleration=0', () {
      final slow = trackpadGain(sensitivity: 1.0, acceleration: 1.0, speedPxPerMs: 0.1);
      final fast = trackpadGain(sensitivity: 1.0, acceleration: 1.0, speedPxPerMs: 3.0);
      expect(fast, greaterThan(slow));
      expect(
        trackpadGain(sensitivity: 1.5, acceleration: 0.0, speedPxPerMs: 5.0),
        1.5,
      );
    });

    test('fitContainRect letterboxes correctly', () {
      final r = fitContainRect(const Size(400, 400), 16 / 9);
      expect(r.width, 400);
      expect(r.height, closeTo(225, 0.01));
      expect(r.top, closeTo(87.5, 0.01));
    });
  });

  group('TrackpadSurface gestures', () {
    testWidgets('calibrates then single tap sends click after double-tap window',
        (tester) async {
      final events = await _pumpSurface(tester);
      expect(_actions(events), ['move']);
      await tester.tapAt(tester.getCenter(find.byType(TrackpadSurface)));
      await tester.pump(const Duration(milliseconds: 50));
      expect(_actions(events), ['move']);
      await tester.pump(TrackpadSurface.doubleTapWindow);
      expect(_actions(events), ['move', 'click']);
      expect(events.last.xNorm, closeTo(0.5, 1e-9));
    });

    testWidgets('double tap sends a single double_click', (tester) async {
      final events = await _pumpSurface(tester);
      final c = tester.getCenter(find.byType(TrackpadSurface));
      await tester.tapAt(c);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tapAt(c);
      await tester.pump(const Duration(milliseconds: 400));
      expect(_actions(events), ['move', 'double_click']);
    });

    testWidgets('one-finger slide moves cursor relatively and flushes final move',
        (tester) async {
      final cursor = ValueNotifier(const Offset(0.5, 0.5));
      final events = await _pumpSurface(tester, cursor: cursor);
      final start = tester.getCenter(find.byType(TrackpadSurface));
      final g = await tester.startGesture(start);
      for (var i = 0; i < 10; i++) {
        await g.moveBy(const Offset(10, 0), timeStamp: Duration(milliseconds: 20 * (i + 1)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      await g.up(timeStamp: const Duration(milliseconds: 230));
      await tester.pump(const Duration(milliseconds: 400));
      expect(events.where((e) => e.action == 'click'), isEmpty);
      expect(events.last.action, 'move');
      // Moved ~92px of a 400px-wide surface with gain 1.0 (first 8px are slop).
      expect(cursor.value.dx, greaterThan(0.65));
      expect(cursor.value.dx, lessThan(0.8));
      expect(events.last.xNorm, closeTo(cursor.value.dx, 1e-9));
      expect(cursor.value.dy, closeTo(0.5, 1e-9));
    });

    testWidgets('tap then slide performs a left-button drag', (tester) async {
      final events = await _pumpSurface(tester);
      final c = tester.getCenter(find.byType(TrackpadSurface));
      await tester.tapAt(c);
      await tester.pump(const Duration(milliseconds: 80));
      final g = await tester.startGesture(c);
      await g.moveBy(const Offset(0, 30));
      await tester.pump(const Duration(milliseconds: 20));
      await g.moveBy(const Offset(0, 30));
      await g.up();
      await tester.pump(const Duration(milliseconds: 400));
      final acts = _actions(events);
      expect(acts.first, 'move');
      expect(acts[1], 'down');
      expect(acts.last, 'up');
      expect(acts.where((a) => a == 'click' || a == 'double_click'), isEmpty);
    });

    testWidgets('long press sends right_click', (tester) async {
      final events = await _pumpSurface(tester);
      final g = await tester.startGesture(tester.getCenter(find.byType(TrackpadSurface)));
      await tester.pump(const Duration(milliseconds: 600));
      await g.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(_actions(events), ['move', 'right_click']);
      expect(events.last.button, 'right');
    });

    testWidgets('two-finger tap right-clicks and two-finger slide scrolls',
        (tester) async {
      final events = await _pumpSurface(tester);
      final c = tester.getCenter(find.byType(TrackpadSurface));

      final a = await tester.startGesture(c - const Offset(20, 0), pointer: 11);
      final b = await tester.startGesture(c + const Offset(20, 0), pointer: 12);
      await tester.pump(const Duration(milliseconds: 60));
      await a.up();
      await b.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(_actions(events), ['move', 'right_click']);

      events.clear();
      final a2 = await tester.startGesture(c - const Offset(20, 0), pointer: 21);
      final b2 = await tester.startGesture(c + const Offset(20, 0), pointer: 22);
      for (var i = 0; i < 6; i++) {
        await a2.moveBy(const Offset(0, 12));
        await b2.moveBy(const Offset(0, 12));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await a2.up();
      await b2.up();
      await tester.pump(const Duration(milliseconds: 400));
      final scrolls = events.where((e) => e.action == 'scroll').toList();
      expect(scrolls, isNotEmpty);
      // Fingers moving down => content scrolls up (negative deltaY), like the scroll mode.
      expect(scrolls.every((e) => e.deltaY < 0), isTrue);
      expect(events.where((e) => e.action == 'right_click'), isEmpty);
    });
  });
}
