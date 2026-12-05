import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../core/theme.dart';
import '../../core/zoomable_viewport.dart';
import '../connection/connection_controller.dart';
import '../reader/window_content_controller.dart';
import '../stream/trackpad_surface.dart';
import '../stream/webrtc_stream_controller.dart';
import 'mobile_host_tab.dart';

/// Standalone 「控屏」 tab widget extracted from [MobileVibePage].
class MobileScreenTab extends StatefulWidget {
  const MobileScreenTab({
    super.key,
    required this.palette,
    required this.connected,
    required this.contentState,
    required this.streamState,
    required this.renderer,
    required this.hostOs,
    required this.screenSubMode,
    required this.screenImmersive,
    required this.screenLandscape,
    required this.screenShowShortcutBar,
    required this.screenKeyboardOpen,
    required this.screenTouchMode,
    required this.stickyModifiers,
    required this.trackpadCursor,
    required this.trackpadSensitivity,
    required this.trackpadAcceleration,
    required this.screenInputCtrl,
    required this.screenInputFocus,
    required this.tapRipplePos,
    required this.tapRippleColor,
    required this.tapRippleSeq,
    required this.onSelectSubMode,
    required this.onCycleQuality,
    required this.onToggleTransport,
    required this.onToggleStreamMode,
    required this.onCycleMonitor,
    required this.onOpenSystemAudioVolume,
    required this.onRefresh,
    required this.onToggleKeyboard,
    required this.onCycleTouchMode,
    required this.onCaptureAndAnnotate,
    required this.onOpenClipboard,
    required this.onToggleLandscape,
    required this.onToggleImmersive,
    required this.onOpenMore,
    required this.onToggleStickyModifier,
    required this.onSendShortcutKey,
    required this.onSnapshotTap,
    required this.onPointer,
    required this.onTriggerRipple,
  });

  final VibePalette palette;
  final bool connected;
  final WindowContentState contentState;
  final RemoteStreamState streamState;
  final RTCVideoRenderer renderer;
  final String hostOs;
  final int screenSubMode; // 0: snapshot, 1: live stream
  final bool screenImmersive;
  final bool screenLandscape;
  final bool screenShowShortcutBar;
  final bool screenKeyboardOpen;
  final String screenTouchMode; // 'tap' | 'trackpad' | 'scroll' | 'drag'
  final Set<String> stickyModifiers;
  final ValueNotifier<Offset> trackpadCursor;
  final double trackpadSensitivity;
  final double trackpadAcceleration;
  final TextEditingController screenInputCtrl;
  final FocusNode screenInputFocus;
  final Offset? tapRipplePos;
  final Color tapRippleColor;
  final int tapRippleSeq;

  final ValueChanged<int> onSelectSubMode;
  final VoidCallback onCycleQuality;
  final VoidCallback onToggleTransport;
  final VoidCallback onToggleStreamMode;
  final VoidCallback onCycleMonitor;
  final VoidCallback onOpenSystemAudioVolume;
  final VoidCallback onRefresh;
  final VoidCallback onToggleKeyboard;
  final VoidCallback onCycleTouchMode;
  final VoidCallback onCaptureAndAnnotate;
  final VoidCallback onOpenClipboard;
  final VoidCallback onToggleLandscape;
  final VoidCallback onToggleImmersive;
  final VoidCallback onOpenMore;
  final ValueChanged<String> onToggleStickyModifier;
  final void Function(String key, List<String> modifiers) onSendShortcutKey;
  final void Function(double xNorm, double yNorm) onSnapshotTap;
  final void Function({
    required String action,
    String button,
    required double xNorm,
    required double yNorm,
    double deltaX,
    double deltaY,
  }) onPointer;
  final void Function(Offset localPos, Color color) onTriggerRipple;

  @override
  State<MobileScreenTab> createState() => _MobileScreenTabState();
}

class _MobileScreenTabState extends State<MobileScreenTab> {
  DateTime _lastDragMoveAt = DateTime.fromMillisecondsSinceEpoch(0);
  double _scrollAccumX = 0.0;
  double _scrollAccumY = 0.0;

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final connected = widget.connected;
    final streamState = widget.streamState;
    final contentState = widget.contentState;
    final modeLabel = switch (widget.screenTouchMode) {
      'trackpad' => '触控板',
      'scroll' => '滚轮',
      'drag' => '拖拽',
      _ => '点击',
    };

    return Stack(
      children: [
        Column(
          children: [
            if (!widget.screenImmersive)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 2, 14, 8),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _screenPill(
                        p: p,
                        label: '实时画面',
                        active: widget.screenSubMode == 1,
                        onTap: () => widget.onSelectSubMode(1),
                      ),
                      const SizedBox(width: 6),
                      _screenPill(
                        p: p,
                        label: '静态快照',
                        active: widget.screenSubMode == 0,
                        onTap: () => widget.onSelectSubMode(0),
                      ),
                      const SizedBox(width: 8),
                      if (widget.screenSubMode == 1) ...[
                        if (streamState.mode != 'audio_only') ...[
                          _screenPill(
                            p: p,
                            label: '画质:${streamState.qualityPresetLabel}',
                            active: false,
                            textColor: p.success,
                            onTap: connected ? widget.onCycleQuality : null,
                          ),
                          const SizedBox(width: 6),
                        ],
                        _screenPill(
                          p: p,
                          label: streamState.isWsVideo ? 'WS极速流' : 'WebRTC',
                          active: false,
                          textColor: p.accent,
                          onTap: connected ? widget.onToggleTransport : null,
                        ),
                        const SizedBox(width: 6),
                        _screenPill(
                          p: p,
                          label: streamState.mode == 'screen' ? '整屏' : '单窗',
                          active: false,
                          onTap: connected ? widget.onToggleStreamMode : null,
                        ),
                        const SizedBox(width: 6),
                        if (streamState.mode == 'screen' &&
                            streamState.monitorCount > 1) ...[
                          _screenPill(
                            p: p,
                            label:
                                '屏${streamState.monitorIndex + 1}/${streamState.monitorCount}',
                            active: true,
                            icon: Icons.desktop_windows_rounded,
                            onTap: connected
                                ? () {
                                    HapticFeedback.selectionClick();
                                    widget.onCycleMonitor();
                                  }
                                : null,
                          ),
                          const SizedBox(width: 6),
                        ],
                        if (streamState.systemAudioEnabled) ...[
                          _screenPill(
                            p: p,
                            label: !streamState.systemAudioActive
                                ? '声音:待'
                                : (streamState.systemAudioMuted
                                    ? '声音:静音'
                                    : '声音:${(streamState.systemAudioVolume * 100).round()}%'),
                            active: streamState.systemAudioActive &&
                                !streamState.systemAudioMuted,
                            icon: streamState.systemAudioMuted
                                ? Icons.volume_off_rounded
                                : Icons.volume_up_rounded,
                            textColor: streamState.systemAudioActive
                                ? p.success
                                : p.accent,
                            onTap: connected
                                ? widget.onOpenSystemAudioVolume
                                : null,
                          ),
                          const SizedBox(width: 6),
                        ],
                      ],
                      _screenPill(
                        p: p,
                        label: '刷新',
                        active: false,
                        textColor: p.accent,
                        onTap: connected ? widget.onRefresh : null,
                      ),
                    ],
                  ),
                ),
              ),
            Expanded(
              child: Padding(
                padding: widget.screenImmersive
                    ? EdgeInsets.zero
                    : const EdgeInsets.fromLTRB(14, 0, 14, 6),
                child: widget.screenSubMode == 0
                    ? _buildSnapshotViewer(p, contentState)
                    : _buildWebRtcViewer(p, streamState),
              ),
            ),
            if (widget.screenShowShortcutBar || widget.screenKeyboardOpen)
              RemoteShortcutBar(
                palette: p,
                connected: connected,
                stickyModifiers: widget.stickyModifiers,
                onToggleStickyModifier: widget.onToggleStickyModifier,
                onSendShortcutKey: widget.onSendShortcutKey,
              ),
            if (!widget.screenImmersive || widget.screenKeyboardOpen)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 4, 14, 6),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _screenPill(
                        p: p,
                        label: widget.screenKeyboardOpen ? '键盘(开)' : '键盘',
                        active: widget.screenKeyboardOpen,
                        icon: Icons.keyboard_rounded,
                        onTap: () {
                          HapticFeedback.selectionClick();
                          widget.onToggleKeyboard();
                        },
                      ),
                      const SizedBox(width: 6),
                      _screenPill(
                        p: p,
                        label: '模式:$modeLabel',
                        active: widget.screenTouchMode != 'tap',
                        icon: switch (widget.screenTouchMode) {
                          'trackpad' => Icons.mouse_rounded,
                          'scroll' => Icons.swap_vert_rounded,
                          'drag' => Icons.open_with_rounded,
                          _ => Icons.touch_app_rounded,
                        },
                        onTap: () {
                          HapticFeedback.selectionClick();
                          widget.onCycleTouchMode();
                        },
                      ),
                      const SizedBox(width: 6),
                      _screenPill(
                        p: p,
                        label: '标注发AI',
                        active: false,
                        icon: Icons.draw_rounded,
                        textColor: p.accent,
                        onTap: connected ? widget.onCaptureAndAnnotate : null,
                      ),
                      const SizedBox(width: 6),
                      _screenPill(
                        p: p,
                        label: '剪贴板',
                        active: false,
                        icon: Icons.content_paste_rounded,
                        onTap: connected ? widget.onOpenClipboard : null,
                      ),
                      const SizedBox(width: 6),
                      _screenPill(
                        p: p,
                        label: widget.screenLandscape ? '竖屏' : '横屏',
                        active: widget.screenLandscape,
                        icon: Icons.screen_rotation_rounded,
                        onTap: widget.onToggleLandscape,
                      ),
                      const SizedBox(width: 6),
                      _screenPill(
                        p: p,
                        label: widget.screenImmersive ? '退出全屏' : '沉浸全屏',
                        active: widget.screenImmersive,
                        icon: widget.screenImmersive
                            ? Icons.fullscreen_exit_rounded
                            : Icons.fullscreen_rounded,
                        onTap: widget.onToggleImmersive,
                      ),
                      const SizedBox(width: 6),
                      _screenPill(
                        p: p,
                        label: '更多',
                        active: false,
                        icon: Icons.tune_rounded,
                        onTap: widget.onOpenMore,
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
        Positioned(
          left: 0,
          bottom: 0,
          width: 1,
          height: 1,
          child: IgnorePointer(
            child: Opacity(
              opacity: 0.0,
              child: TextField(
                controller: widget.screenInputCtrl,
                focusNode: widget.screenInputFocus,
                keyboardType: TextInputType.multiline,
                textInputAction: TextInputAction.newline,
                maxLines: null,
                autocorrect: false,
                enableSuggestions: true,
                showCursor: false,
                decoration: const InputDecoration(
                  border: InputBorder.none,
                  isCollapsed: true,
                  contentPadding: EdgeInsets.zero,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _screenPill({
    required VibePalette p,
    required String label,
    required bool active,
    Color? textColor,
    IconData? icon,
    VoidCallback? onTap,
  }) {
    final fg = active ? Colors.white : (textColor ?? p.text);
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: active ? p.accent : p.panel,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: active ? p.accent : p.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 14, color: fg),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: fg,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Rect _fitRect(Size box, double aspect) {
    final boxAspect = box.width / math.max(1.0, box.height);
    if (boxAspect > aspect) {
      final h = box.height;
      final w = h * aspect;
      return Rect.fromLTWH((box.width - w) / 2, 0, w, h);
    }
    final w = box.width;
    final h = w / math.max(0.01, aspect);
    return Rect.fromLTWH(0, (box.height - h) / 2, w, h);
  }

  Widget _buildSnapshotViewer(
    VibePalette p,
    WindowContentState st,
  ) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF050811),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: p.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: st.snapshotBytes == null
          ? Center(
              child: Text(
                '点击上方「刷新」抓取窗口快照\n轻触画面任意位置即可远程点击对应坐标',
                textAlign: TextAlign.center,
                style: TextStyle(color: p.muted, fontSize: 13),
              ),
            )
          : LayoutBuilder(
              builder: (ctx, c) {
                final box = Size(c.maxWidth, c.maxHeight);
                return ZoomableViewport(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapUp: (d) {
                      final r = _fitRect(box, st.snapshotAspectRatio);
                      if (!r.contains(d.localPosition)) return;
                      widget.onSnapshotTap(
                        (d.localPosition.dx - r.left) / r.width,
                        (d.localPosition.dy - r.top) / r.height,
                      );
                    },
                    child: Image.memory(
                      st.snapshotBytes!,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                    ),
                  ),
                );
              },
            ),
    );
  }

  Widget _buildWebRtcViewer(
    VibePalette p,
    RemoteStreamState st,
  ) {
    final panActive = widget.screenTouchMode != 'tap';
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF050811),
        borderRadius: BorderRadius.circular(widget.screenImmersive ? 0 : 16),
        border: widget.screenImmersive ? null : Border.all(color: p.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: LayoutBuilder(
        builder: (ctx, c) {
          final box = Size(c.maxWidth, c.maxHeight);
          return Stack(
            fit: StackFit.expand,
            children: [
              ZoomableViewport(
                showControls: st.isVideoStreaming,
                allowPan: !panActive,
                allowScale: widget.screenTouchMode != 'trackpad',
                child: TrackpadSurface(
                  enabled:
                      widget.screenTouchMode == 'trackpad' && st.isVideoStreaming,
                  aspectRatio: st.aspectRatio,
                  cursor: widget.trackpadCursor,
                  sensitivity: widget.trackpadSensitivity,
                  acceleration: widget.trackpadAcceleration,
                  cursorColor: p.accent,
                  onFeedback: (kind, pos) => widget.onTriggerRipple(
                    pos,
                    switch (kind) {
                      TrackpadFeedback.click => p.accent,
                      TrackpadFeedback.doubleClick => p.success,
                      TrackpadFeedback.rightClick => p.warning,
                      TrackpadFeedback.dragStart => p.danger,
                    },
                  ),
                  onPointer: (ev) => widget.onPointer(
                    action: ev.action,
                    button: ev.button,
                    xNorm: ev.xNorm,
                    yNorm: ev.yNorm,
                    deltaX: ev.deltaX,
                    deltaY: ev.deltaY,
                  ),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapUp: (d) {
                      if (!st.isVideoStreaming) return;
                      final r = _fitRect(box, st.aspectRatio);
                      if (widget.screenTouchMode == 'trackpad') return;
                      if (!r.contains(d.localPosition)) return;
                      widget.onTriggerRipple(d.localPosition, p.accent);
                      widget.onPointer(
                        action: 'click',
                        xNorm: (d.localPosition.dx - r.left) / r.width,
                        yNorm: (d.localPosition.dy - r.top) / r.height,
                      );
                    },
                    onDoubleTapDown: (d) {
                      if (!st.isVideoStreaming) return;
                      final r = _fitRect(box, st.aspectRatio);
                      if (widget.screenTouchMode == 'trackpad') return;
                      if (!r.contains(d.localPosition)) return;
                      widget.onTriggerRipple(d.localPosition, p.success);
                      widget.onPointer(
                        action: 'double_click',
                        xNorm: (d.localPosition.dx - r.left) / r.width,
                        yNorm: (d.localPosition.dy - r.top) / r.height,
                      );
                    },
                    onLongPressStart: (d) {
                      if (!st.isVideoStreaming) return;
                      final r = _fitRect(box, st.aspectRatio);
                      if (widget.screenTouchMode == 'trackpad') return;
                      if (!r.contains(d.localPosition)) return;
                      HapticFeedback.mediumImpact();
                      widget.onTriggerRipple(d.localPosition, p.warning);
                      widget.onPointer(
                        action: 'right_click',
                        button: 'right',
                        xNorm: (d.localPosition.dx - r.left) / r.width,
                        yNorm: (d.localPosition.dy - r.top) / r.height,
                      );
                    },
                    onSecondaryTapUp: (d) {
                      if (!st.isVideoStreaming) return;
                      final r = _fitRect(box, st.aspectRatio);
                      if (widget.screenTouchMode == 'trackpad') return;
                      if (!r.contains(d.localPosition)) return;
                      widget.onTriggerRipple(d.localPosition, p.warning);
                      widget.onPointer(
                        action: 'right_click',
                        button: 'right',
                        xNorm: (d.localPosition.dx - r.left) / r.width,
                        yNorm: (d.localPosition.dy - r.top) / r.height,
                      );
                    },
                    onPanStart: panActive
                        ? (d) {
                            if (!st.isVideoStreaming) return;
                            _scrollAccumX = 0.0;
                            _scrollAccumY = 0.0;
                            if (widget.screenTouchMode == 'drag') {
                              final r = _fitRect(box, st.aspectRatio);
                              if (!r.contains(d.localPosition)) return;
                              widget.onTriggerRipple(d.localPosition, p.accent);
                              widget.onPointer(
                                action: 'down',
                                xNorm: (d.localPosition.dx - r.left) / r.width,
                                yNorm: (d.localPosition.dy - r.top) / r.height,
                              );
                            }
                          }
                        : null,
                    onPanUpdate: panActive
                        ? (d) {
                            if (!st.isVideoStreaming) return;
                            final r = _fitRect(box, st.aspectRatio);
                            if (widget.screenTouchMode == 'trackpad') return;
                            if (!r.contains(d.localPosition)) return;
                            final xn = (d.localPosition.dx - r.left) / r.width;
                            final yn = (d.localPosition.dy - r.top) / r.height;
                            if (widget.screenTouchMode == 'drag') {
                              final now = DateTime.now();
                              if (now
                                      .difference(_lastDragMoveAt)
                                      .inMilliseconds >=
                                  32) {
                                _lastDragMoveAt = now;
                                widget.onPointer(
                                  action: 'move',
                                  xNorm: xn,
                                  yNorm: yn,
                                );
                              }
                            } else if (widget.screenTouchMode == 'scroll') {
                              _scrollAccumX += d.delta.dx;
                              _scrollAccumY += d.delta.dy;
                              const stepPx = 18.0;
                              double stepX = 0.0;
                              double stepY = 0.0;
                              if (_scrollAccumY.abs() >= stepPx) {
                                stepY = -(_scrollAccumY / stepPx)
                                    .truncateToDouble();
                                _scrollAccumY = _scrollAccumY.remainder(stepPx);
                              }
                              if (_scrollAccumX.abs() >= stepPx) {
                                stepX = -(_scrollAccumX / stepPx)
                                    .truncateToDouble();
                                _scrollAccumX = _scrollAccumX.remainder(stepPx);
                              }
                              if (stepX != 0.0 || stepY != 0.0) {
                                widget.onPointer(
                                  action: 'scroll',
                                  xNorm: xn,
                                  yNorm: yn,
                                  deltaX: stepX,
                                  deltaY: stepY,
                                );
                              }
                            }
                          }
                        : null,
                    onPanEnd: panActive
                        ? (d) {
                            if (!st.isVideoStreaming ||
                                widget.screenTouchMode != 'drag') {
                              return;
                            }
                            widget.onPointer(
                              action: 'up',
                              xNorm: 0.5,
                              yNorm: 0.5,
                            );
                          }
                        : null,
                    onPanCancel: panActive
                        ? () {
                            if (!st.isVideoStreaming ||
                                widget.screenTouchMode != 'drag') {
                              return;
                            }
                            widget.onPointer(
                              action: 'up',
                              xNorm: 0.5,
                              yNorm: 0.5,
                            );
                          }
                        : null,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (st.isVideoStreaming &&
                            st.isWsVideo &&
                            st.liveFrameBytes != null)
                          Image.memory(
                            st.liveFrameBytes!,
                            fit: BoxFit.contain,
                            gaplessPlayback: true,
                          )
                        else if (st.isVideoStreaming && !st.isWsVideo)
                          RTCVideoView(
                            widget.renderer,
                            objectFit: RTCVideoViewObjectFit
                                .RTCVideoViewObjectFitContain,
                            filterQuality: FilterQuality.medium,
                          )
                        else
                          Center(
                            child: Text(
                              st.phase == StreamPhase.starting
                                  ? (st.isWsVideo
                                      ? '正在拉取实时画面 (WS 极速流)...'
                                      : '正在连接 WebRTC 视频流...')
                                  : '点击上方「刷新」开启实时远程画面\n轻触=左键 · 双击=双击 · 长按=右键',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: p.muted, fontSize: 13),
                            ),
                          ),
                        if (widget.tapRipplePos != null)
                          Positioned(
                            left: widget.tapRipplePos!.dx - 16,
                            top: widget.tapRipplePos!.dy - 16,
                            child: IgnorePointer(
                              child: TweenAnimationBuilder<double>(
                                key: ValueKey(widget.tapRippleSeq),
                                tween: Tween(begin: 0.3, end: 1.35),
                                duration: const Duration(milliseconds: 340),
                                builder: (_, val, __) {
                                  final alpha =
                                      (1.0 - ((val - 0.3) / 1.05)).clamp(
                                    0.0,
                                    1.0,
                                  );
                                  return Transform.scale(
                                    scale: val,
                                    child: Container(
                                      width: 32,
                                      height: 32,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: widget.tapRippleColor
                                            .withValues(alpha: alpha * 0.25),
                                        border: Border.all(
                                          color: widget.tapRippleColor
                                              .withValues(alpha: alpha * 0.9),
                                          width: 2,
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
              if (widget.screenImmersive)
                Positioned(
                  right: 10,
                  top: 10,
                  child: Material(
                    color: Colors.black.withValues(alpha: 0.62),
                    borderRadius: BorderRadius.circular(999),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 3,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: Icon(
                              widget.screenKeyboardOpen
                                  ? Icons.keyboard_hide_rounded
                                  : Icons.keyboard_rounded,
                              size: 18,
                              color: Colors.white,
                            ),
                            onPressed: widget.onToggleKeyboard,
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(
                              Icons.screen_rotation_rounded,
                              size: 18,
                              color: Colors.white,
                            ),
                            onPressed: widget.onToggleLandscape,
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(
                              Icons.fullscreen_exit_rounded,
                              size: 18,
                              color: Colors.white,
                            ),
                            onPressed: widget.onToggleImmersive,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

/// Sticky-modifier + shortcut-key strip shown below the remote screen viewer.
class RemoteShortcutBar extends StatelessWidget {
  const RemoteShortcutBar({
    super.key,
    required this.palette,
    required this.connected,
    required this.stickyModifiers,
    required this.onToggleStickyModifier,
    required this.onSendShortcutKey,
  });

  final VibePalette palette;
  final bool connected;
  final Set<String> stickyModifiers;
  final ValueChanged<String> onToggleStickyModifier;
  final void Function(String key, List<String> modifiers) onSendShortcutKey;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    const stickyMods = <(String, String)>[
      ('Ctrl', 'ctrl'),
      ('Alt', 'alt'),
      ('Shift', 'shift'),
      ('Win+', 'meta'),
    ];
    const shortcuts = <(String, String, List<String>)>[
      ('Esc', 'esc', []),
      ('Tab', 'tab', []),
      ('⌫', 'backspace', []),
      ('↵', 'enter', []),
      ('↑', 'up', []),
      ('↓', 'down', []),
      ('←', 'left', []),
      ('→', 'right', []),
      ('Ctrl+C', 'c', ['ctrl']),
      ('Ctrl+V', 'v', ['ctrl']),
      ('Ctrl+Z', 'z', ['ctrl']),
      ('Ctrl+A', 'a', ['ctrl']),
      ('Ctrl+S', 's', ['ctrl']),
      ('Ctrl+W', 'w', ['ctrl']),
      ('Alt+Tab', 'tab', ['alt']),
      ('Win', 'meta', []),
    ];

    final totalCount = stickyMods.length + shortcuts.length;

    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: totalCount,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (_, idx) {
          if (idx < stickyMods.length) {
            final (label, modKey) = stickyMods[idx];
            final active = stickyModifiers.contains(modKey);
            return InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: connected
                  ? () {
                      HapticFeedback.selectionClick();
                      onToggleStickyModifier(modKey);
                    }
                  : null,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color:
                      active ? p.accent.withValues(alpha: 0.22) : p.panel,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: active ? p.accent : p.border,
                    width: active ? 1.3 : 1.0,
                  ),
                ),
                alignment: Alignment.center,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (active) ...[
                      Container(
                        width: 5,
                        height: 5,
                        decoration: BoxDecoration(
                          color: p.accent,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 4),
                    ],
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        fontFamily: 'monospace',
                        color: !connected
                            ? p.muted
                            : (active ? p.accent : p.text),
                      ),
                    ),
                  ],
                ),
              ),
            );
          }

          final (label, keyName, mods) = shortcuts[idx - stickyMods.length];
          return InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: connected
                ? () {
                    HapticFeedback.selectionClick();
                    onSendShortcutKey(keyName, mods);
                  }
                : null,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: p.panel,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: p.border),
              ),
              alignment: Alignment.center,
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  fontFamily: 'monospace',
                  color: connected ? p.text : p.muted,
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Horizontal quick-launch / focus strip for installed AI IDEs inside the window picker.
class MobileQuickAppStrip extends StatelessWidget {
  const MobileQuickAppStrip({
    super.key,
    required this.palette,
    required this.ideApps,
    required this.loadingApps,
    this.busyIdeId,
    required this.onFocusIde,
    required this.onLaunchIde,
    this.onBeforeFocus,
    this.onRefreshSheet,
  });

  final VibePalette palette;
  final List<HostIdeApp> ideApps;
  final bool loadingApps;
  final String? busyIdeId;
  final Future<void> Function(HostIdeApp app) onFocusIde;
  final Future<void> Function(HostIdeApp app) onLaunchIde;
  final VoidCallback? onBeforeFocus;
  final VoidCallback? onRefreshSheet;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    final installed = sortIdeApps(ideApps).where((a) => a.installed).toList();
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: p.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.apps_rounded, size: 15, color: p.accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '快捷启动 / 切换应用 (${installed.length})',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: p.text,
                  ),
                ),
              ),
              if (loadingApps)
                SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.6,
                    color: p.accent,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 36,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: installed.length,
              separatorBuilder: (_, __) => const SizedBox(width: 7),
              itemBuilder: (_, idx) {
                final app = installed[idx];
                final busy = busyIdeId == app.id;
                final dotColor = app.running
                    ? (app.cdpActive || app.isCli ? p.success : p.warning)
                    : p.muted;
                final actionLabel = app.running ? '切换' : '启动';
                return InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: busy
                      ? null
                      : () async {
                          onRefreshSheet?.call();
                          if (app.running) {
                            onBeforeFocus?.call();
                            await onFocusIde(app);
                          } else {
                            await onLaunchIde(app);
                            onRefreshSheet?.call();
                          }
                        },
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: app.running
                          ? p.accent.withValues(alpha: 0.11)
                          : p.panelAlt,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: app.running
                            ? p.accent.withValues(alpha: 0.45)
                            : p.border,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: dotColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Icon(ideIconFor(app.id), size: 15, color: p.text),
                        const SizedBox(width: 5),
                        Text(
                          app.name,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: p.text,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          busy ? '...' : actionLabel,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: app.running ? p.accent : p.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
