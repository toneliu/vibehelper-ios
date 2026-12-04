import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A pointer action emitted by [TrackpadSurface], in normalized remote coordinates.
class TrackpadPointerEvent {
  const TrackpadPointerEvent({
    required this.action,
    required this.xNorm,
    required this.yNorm,
    this.button = 'left',
    this.deltaX = 0.0,
    this.deltaY = 0.0,
  });

  /// 'move' | 'click' | 'double_click' | 'right_click' | 'down' | 'up' | 'scroll'
  final String action;
  final double xNorm;
  final double yNorm;
  final String button;
  final double deltaX;
  final double deltaY;

  @override
  String toString() => 'TrackpadPointerEvent($action, '
      '${xNorm.toStringAsFixed(3)}, ${yNorm.toStringAsFixed(3)}, '
      'button=$button, dx=$deltaX, dy=$deltaY)';
}

enum TrackpadFeedback { click, doubleClick, rightClick, dragStart }

/// Persisted trackpad tuning (sensitivity & pointer acceleration).
class TrackpadPrefs {
  static const String sensitivityKey = 'vh_trackpad_sensitivity_v1';
  static const String accelerationKey = 'vh_trackpad_accel_v1';
  static const double defaultSensitivity = 1.3;
  static const double defaultAcceleration = 1.0;
  static const double minSensitivity = 0.4;
  static const double maxSensitivity = 3.0;
  static const double maxAcceleration = 2.5;

  static Future<(double, double)> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final s = prefs.getDouble(sensitivityKey) ?? defaultSensitivity;
      final a = prefs.getDouble(accelerationKey) ?? defaultAcceleration;
      return (
        s.clamp(minSensitivity, maxSensitivity).toDouble(),
        a.clamp(0.0, maxAcceleration).toDouble(),
      );
    } catch (_) {
      return (defaultSensitivity, defaultAcceleration);
    }
  }

  static Future<void> save(double sensitivity, double acceleration) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(sensitivityKey, sensitivity);
      await prefs.setDouble(accelerationKey, acceleration);
    } catch (_) {}
  }
}

/// Pointer-acceleration gain: slow finger movement stays precise, fast flicks travel far.
double trackpadGain({
  required double sensitivity,
  required double acceleration,
  required double speedPxPerMs,
}) {
  final boost = (speedPxPerMs * 0.8).clamp(0.0, 2.5);
  return sensitivity * (1.0 + acceleration * boost);
}

/// `BoxFit.contain` rectangle of content with [aspect] inside [box].
Rect fitContainRect(Size box, double aspect) {
  final safeAspect = aspect <= 0 ? 16 / 9 : aspect;
  final boxAspect = box.width / math.max(1.0, box.height);
  if (boxAspect > safeAspect) {
    final h = box.height;
    final w = h * safeAspect;
    return Rect.fromLTWH((box.width - w) / 2, 0, w, h);
  }
  final w = box.width;
  final h = w / math.max(0.01, safeAspect);
  return Rect.fromLTWH(0, (box.height - h) / 2, w, h);
}

/// Laptop-style relative trackpad layered over the remote video.
///
/// Gestures (when [enabled]):
/// - one-finger slide: move the virtual cursor (with acceleration)
/// - tap: left click · double tap: double click · long press: right click
/// - tap then slide (double-tap-and-hold): left-button drag
/// - two-finger slide: scroll · two-finger tap: right click
///
/// Uses a raw [Listener] (no gesture arena), keeps the cursor in a [ValueNotifier]
/// so cursor movement only repaints the cursor layer instead of the whole page.
class TrackpadSurface extends StatefulWidget {
  const TrackpadSurface({
    super.key,
    required this.enabled,
    required this.aspectRatio,
    required this.onPointer,
    required this.child,
    this.cursor,
    this.sensitivity = TrackpadPrefs.defaultSensitivity,
    this.acceleration = TrackpadPrefs.defaultAcceleration,
    this.cursorColor = const Color(0xFF4F8CFF),
    this.onFeedback,
  });

  final bool enabled;
  final double aspectRatio;
  final void Function(TrackpadPointerEvent event) onPointer;
  final Widget child;

  /// Optional externally-owned cursor so the position survives rebuilds/mode switches.
  final ValueNotifier<Offset>? cursor;
  final double sensitivity;
  final double acceleration;
  final Color cursorColor;

  /// Visual feedback hook (e.g. ripple) at the cursor's local position.
  final void Function(TrackpadFeedback kind, Offset localPosition)? onFeedback;

  static const Duration tapMaxDuration = Duration(milliseconds: 280);
  static const Duration doubleTapWindow = Duration(milliseconds: 260);
  static const Duration longPressDelay = Duration(milliseconds: 520);
  static const Duration moveThrottle = Duration(milliseconds: 16);
  static const double slopPx = 8.0;
  static const double doubleTapSlopPx = 48.0;
  static const double scrollStepPx = 18.0;

  @override
  State<TrackpadSurface> createState() => _TrackpadSurfaceState();
}

class _TrackpadSurfaceState extends State<TrackpadSurface> {
  ValueNotifier<Offset>? _ownCursor;
  ValueNotifier<Offset> get _cursor =>
      widget.cursor ?? (_ownCursor ??= ValueNotifier(const Offset(0.5, 0.5)));

  Size _size = Size.zero;

  final Map<int, Offset> _pos = {};
  Offset _startPos = Offset.zero;
  Duration _gestureStart = Duration.zero;
  Duration _lastSampleTs = Duration.zero;
  Duration _lastMoveSentTs = Duration.zero;
  int _maxPointers = 0;
  bool _moved = false;
  bool _moveDirty = false;
  bool _dragging = false;
  bool _secondTapCandidate = false;
  bool _longPressFired = false;
  double _twoFingerTravel = 0.0;
  double _scrollAccumX = 0.0;
  double _scrollAccumY = 0.0;

  Timer? _pendingTapTimer;
  Duration _lastTapUpTs = Duration.zero;
  Offset _lastTapUpPos = Offset.zero;
  Timer? _longPressTimer;

  @override
  void initState() {
    super.initState();
    if (widget.enabled) _scheduleCalibration();
  }

  @override
  void didUpdateWidget(covariant TrackpadSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.enabled && !oldWidget.enabled) {
      _scheduleCalibration();
    } else if (!widget.enabled && oldWidget.enabled) {
      _resetGesture(releaseDrag: true);
    }
  }

  @override
  void dispose() {
    _pendingTapTimer?.cancel();
    _longPressTimer?.cancel();
    if (_dragging) _emit('up');
    _ownCursor?.dispose();
    super.dispose();
  }

  /// Warp the real remote cursor onto the virtual one so both start in sync.
  void _scheduleCalibration() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.enabled) _emit('move');
    });
  }

  Rect get _rect => fitContainRect(_size, widget.aspectRatio);

  Offset get _cursorLocal {
    final r = _rect;
    final c = _cursor.value;
    return Offset(r.left + c.dx * r.width, r.top + c.dy * r.height);
  }

  void _emit(
    String action, {
    String button = 'left',
    double deltaX = 0.0,
    double deltaY = 0.0,
  }) {
    final c = _cursor.value;
    widget.onPointer(
      TrackpadPointerEvent(
        action: action,
        xNorm: c.dx,
        yNorm: c.dy,
        button: button,
        deltaX: deltaX,
        deltaY: deltaY,
      ),
    );
  }

  void _feedback(TrackpadFeedback kind) {
    widget.onFeedback?.call(kind, _cursorLocal);
  }

  void _firePendingTapNow() {
    final t = _pendingTapTimer;
    if (t != null && t.isActive) {
      t.cancel();
      _emit('click');
      _feedback(TrackpadFeedback.click);
    }
    _pendingTapTimer = null;
  }

  void _resetGesture({bool releaseDrag = false}) {
    _longPressTimer?.cancel();
    _pos.clear();
    if (releaseDrag && _dragging) {
      _emit('up');
    }
    _dragging = false;
    _secondTapCandidate = false;
    _moved = false;
    _moveDirty = false;
    _twoFingerTravel = 0.0;
    _maxPointers = 0;
  }

  void _onDown(PointerDownEvent e) {
    if (!widget.enabled) return;
    _pos[e.pointer] = e.localPosition;
    if (_pos.length == 1) {
      _gestureStart = e.timeStamp;
      _lastSampleTs = e.timeStamp;
      _startPos = e.localPosition;
      _maxPointers = 1;
      _moved = false;
      _longPressFired = false;
      _twoFingerTravel = 0.0;
      _scrollAccumX = 0.0;
      _scrollAccumY = 0.0;

      final pending = _pendingTapTimer?.isActive ?? false;
      final quickFollowUp =
          (e.timeStamp - _lastTapUpTs) <= TrackpadSurface.doubleTapWindow &&
              (e.localPosition - _lastTapUpPos).distance <=
                  TrackpadSurface.doubleTapSlopPx;
      if (pending && quickFollowUp) {
        _pendingTapTimer?.cancel();
        _pendingTapTimer = null;
        _secondTapCandidate = true;
      } else {
        _firePendingTapNow();
        _secondTapCandidate = false;
        _longPressTimer?.cancel();
        _longPressTimer = Timer(TrackpadSurface.longPressDelay, () {
          if (!mounted || _pos.length != 1 || _moved || _maxPointers > 1) return;
          _longPressFired = true;
          HapticFeedback.mediumImpact();
          _emit('right_click', button: 'right');
          _feedback(TrackpadFeedback.rightClick);
        });
      }
    } else {
      _maxPointers = math.max(_maxPointers, _pos.length);
      _longPressTimer?.cancel();
      if (_secondTapCandidate && !_dragging) {
        _secondTapCandidate = false;
      }
    }
  }

  void _onMove(PointerMoveEvent e) {
    if (!widget.enabled) return;
    final prev = _pos[e.pointer];
    if (prev == null) return;
    final delta = e.localPosition - prev;
    _pos[e.pointer] = e.localPosition;

    if (_pos.length == 1 && _maxPointers == 1) {
      if (!_moved &&
          (e.localPosition - _startPos).distance > TrackpadSurface.slopPx) {
        _moved = true;
        _longPressTimer?.cancel();
        if (_secondTapCandidate && !_dragging) {
          _dragging = true;
          HapticFeedback.selectionClick();
          _emit('down');
          _feedback(TrackpadFeedback.dragStart);
        }
      }
      if (!_moved) return;
      final r = _rect;
      if (r.width <= 0 || r.height <= 0) return;
      final dtMs = math.max(
        1.0,
        (e.timeStamp - _lastSampleTs).inMicroseconds / 1000.0,
      );
      _lastSampleTs = e.timeStamp;
      final gain = trackpadGain(
        sensitivity: widget.sensitivity,
        acceleration: widget.acceleration,
        speedPxPerMs: delta.distance / dtMs,
      );
      final c = _cursor.value;
      _cursor.value = Offset(
        (c.dx + delta.dx * gain / r.width).clamp(0.0, 1.0),
        (c.dy + delta.dy * gain / r.height).clamp(0.0, 1.0),
      );
      if (e.timeStamp - _lastMoveSentTs >= TrackpadSurface.moveThrottle) {
        _lastMoveSentTs = e.timeStamp;
        _moveDirty = false;
        _emit('move');
      } else {
        _moveDirty = true;
      }
    } else if (_pos.length >= 2) {
      final avg = delta / _pos.length.toDouble();
      _twoFingerTravel += delta.distance;
      _scrollAccumX += avg.dx;
      _scrollAccumY += avg.dy;
      const step = TrackpadSurface.scrollStepPx;
      double stepX = 0.0;
      double stepY = 0.0;
      if (_scrollAccumY.abs() >= step) {
        stepY = -(_scrollAccumY / step).truncateToDouble();
        _scrollAccumY = _scrollAccumY.remainder(step);
      }
      if (_scrollAccumX.abs() >= step) {
        stepX = -(_scrollAccumX / step).truncateToDouble();
        _scrollAccumX = _scrollAccumX.remainder(step);
      }
      if (stepX != 0.0 || stepY != 0.0) {
        _emit('scroll', deltaX: stepX, deltaY: stepY);
      }
    }
  }

  void _onUp(PointerUpEvent e) {
    if (!widget.enabled) {
      _pos.remove(e.pointer);
      return;
    }
    _pos.remove(e.pointer);
    if (_pos.isNotEmpty) return;

    _longPressTimer?.cancel();
    if (_moveDirty) {
      _moveDirty = false;
      _lastMoveSentTs = e.timeStamp;
      _emit('move');
    }
    final duration = e.timeStamp - _gestureStart;

    if (_maxPointers >= 2) {
      if (_twoFingerTravel <= TrackpadSurface.slopPx * 2 &&
          duration <= TrackpadSurface.tapMaxDuration + const Duration(milliseconds: 80)) {
        HapticFeedback.lightImpact();
        _emit('right_click', button: 'right');
        _feedback(TrackpadFeedback.rightClick);
      }
    } else if (_dragging) {
      _emit('up');
    } else if (_secondTapCandidate && !_moved) {
      _emit('double_click');
      _feedback(TrackpadFeedback.doubleClick);
    } else if (!_moved &&
        !_longPressFired &&
        duration <= TrackpadSurface.tapMaxDuration) {
      _lastTapUpTs = e.timeStamp;
      _lastTapUpPos = e.localPosition;
      _pendingTapTimer?.cancel();
      _pendingTapTimer = Timer(TrackpadSurface.doubleTapWindow, () {
        _pendingTapTimer = null;
        if (!mounted) return;
        _emit('click');
        _feedback(TrackpadFeedback.click);
      });
    }

    _dragging = false;
    _secondTapCandidate = false;
    _moved = false;
    _twoFingerTravel = 0.0;
    _maxPointers = 0;
  }

  void _onCancel(PointerCancelEvent e) {
    _pos.remove(e.pointer);
    if (_pos.isEmpty) {
      _resetGesture(releaseDrag: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (ctx, c) {
        _size = Size(c.maxWidth, c.maxHeight);
        return Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: _onDown,
          onPointerMove: _onMove,
          onPointerUp: _onUp,
          onPointerCancel: _onCancel,
          child: Stack(
            fit: StackFit.expand,
            children: [
              widget.child,
              if (widget.enabled)
                IgnorePointer(
                  child: ValueListenableBuilder<Offset>(
                    valueListenable: _cursor,
                    builder: (_, __, ___) {
                      final pos = _cursorLocal;
                      return Stack(
                        children: [
                          Positioned(
                            left: pos.dx - 10,
                            top: pos.dy - 10,
                            child: _CursorDot(color: widget.cursorColor),
                          ),
                        ],
                      );
                    },
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _CursorDot extends StatelessWidget {
  const _CursorDot({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: color.withValues(alpha: 0.25),
        border: Border.all(color: Colors.white, width: 1.8),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.45),
            blurRadius: 4,
          ),
        ],
      ),
      child: Center(
        child: Container(
          width: 5,
          height: 5,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
      ),
    );
  }
}
