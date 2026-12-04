import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../core/pinned_http_client.dart';
import '../../core/theme.dart';

/// Drawing tools supported by [ScreenAnnotatePage].
enum AnnotateTool { pen, rect, oval, arrow }

/// Single vector annotation stroke using normalized image coordinates (`0.0..1.0`).
class AnnotationStroke {
  const AnnotationStroke({
    required this.tool,
    required this.color,
    required this.strokeWidthNorm,
    required this.points,
  });

  final AnnotateTool tool;
  final Color color;

  /// Stroke width normalized against `min(imageWidth, imageHeight)`.
  final double strokeWidthNorm;

  /// Normalized control points (`dx` and `dy` in `0.0..1.0`).
  final List<Offset> points;

  AnnotationStroke copyWith({
    AnnotateTool? tool,
    Color? color,
    double? strokeWidthNorm,
    List<Offset>? points,
  }) {
    return AnnotationStroke(
      tool: tool ?? this.tool,
      color: color ?? this.color,
      strokeWidthNorm: strokeWidthNorm ?? this.strokeWidthNorm,
      points: points ?? this.points,
    );
  }
}

/// Result returned when the user confirms annotated screenshot submission.
class ScreenAnnotateResult {
  const ScreenAnnotateResult({
    required this.pngBytes,
    required this.promptNote,
  });

  final Uint8List pngBytes;
  final String promptNote;
}

/// Fetches a fresh PNG screenshot from the Host (`GET /api/screen/capture`).
///
/// Returns `null` if the host is unreachable, returns a non-200 status, or
/// returns an empty payload.
Future<Uint8List?> fetchHostScreenCapture({
  required String hostHttpBase,
  required String hostToken,
  String tlsCertSha256 = '',
  String mode = 'window',
  String? targetWindowId,
  int monitorIndex = 0,
}) async {
  final base = hostHttpBase.trim();
  if (base.isEmpty) return null;
  final parsed = Uri.tryParse(base);
  if (parsed == null || !parsed.hasScheme || parsed.host.isEmpty) return null;

  final client = createPinnedHttpClient(
    pinnedCertSha256: tlsCertSha256,
    connectionTimeout: const Duration(seconds: 6),
  );
  try {
    final query = <String, String>{
      'mode': mode,
      'monitor_index': '$monitorIndex',
      if (targetWindowId != null && targetWindowId.trim().isNotEmpty)
        'target_window_id': targetWindowId.trim(),
    };
    final basePath = parsed.path.endsWith('/')
        ? parsed.path.substring(0, parsed.path.length - 1)
        : parsed.path;
    final uri = parsed.replace(
      path: '$basePath/api/screen/capture',
      queryParameters: query,
    );
    final req = await client.getUrl(uri);
    applyAuthHeaders(req, hostToken);
    final resp = await req.close().timeout(const Duration(seconds: 12));
    if (resp.statusCode != 200) {
      await resp.drain<void>();
      return null;
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in resp) {
      builder.add(chunk);
    }
    final bytes = builder.takeBytes();
    return bytes.isEmpty ? null : bytes;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// Renders [strokes] onto [sourceBytes] at full image resolution and encodes as PNG.
Future<Uint8List> renderAnnotatedPng(
  Uint8List sourceBytes,
  List<AnnotationStroke> strokes,
) async {
  final codec = await ui.instantiateImageCodec(sourceBytes);
  ui.Image? sourceImage;
  ui.Picture? picture;
  ui.Image? outImage;
  try {
    final frame = await codec.getNextFrame();
    sourceImage = frame.image;
    final width = sourceImage.width;
    final height = sourceImage.height;
    final size = Size(width.toDouble(), height.toDouble());

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder, Offset.zero & size);
    canvas.drawImage(sourceImage, Offset.zero, Paint());
    _paintAnnotationStrokes(canvas, size, strokes);

    picture = recorder.endRecording();
    outImage = await picture.toImage(width, height);
    final byteData = await outImage.toByteData(format: ui.ImageByteFormat.png);
    if (byteData == null) {
      throw StateError('Failed to encode annotated image to PNG.');
    }
    return byteData.buffer.asUint8List();
  } finally {
    outImage?.dispose();
    picture?.dispose();
    sourceImage?.dispose();
    codec.dispose();
  }
}

void _paintAnnotationStrokes(
  Canvas canvas,
  Size size,
  List<AnnotationStroke> strokes,
) {
  if (size.isEmpty) return;
  final baseDim = math.min(size.width, size.height);
  Offset toCanvas(Offset norm) =>
      Offset(norm.dx * size.width, norm.dy * size.height);

  for (final stroke in strokes) {
    if (stroke.points.isEmpty) continue;
    final strokePx = (stroke.strokeWidthNorm * baseDim).clamp(1.5, 64.0);
    final paint = Paint()
      ..color = stroke.color
      ..strokeWidth = strokePx
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    switch (stroke.tool) {
      case AnnotateTool.pen:
        if (stroke.points.length == 1) {
          canvas.drawCircle(
            toCanvas(stroke.points.first),
            strokePx * 0.5,
            Paint()
              ..color = stroke.color
              ..style = PaintingStyle.fill
              ..isAntiAlias = true,
          );
        } else {
          final path = Path();
          final p0 = toCanvas(stroke.points.first);
          path.moveTo(p0.dx, p0.dy);
          for (var i = 1; i < stroke.points.length - 1; i++) {
            final cur = toCanvas(stroke.points[i]);
            final next = toCanvas(stroke.points[i + 1]);
            final mid = Offset((cur.dx + next.dx) / 2, (cur.dy + next.dy) / 2);
            path.quadraticBezierTo(cur.dx, cur.dy, mid.dx, mid.dy);
          }
          final last = toCanvas(stroke.points.last);
          path.lineTo(last.dx, last.dy);
          canvas.drawPath(path, paint);
        }
        break;
      case AnnotateTool.rect:
        final start = toCanvas(stroke.points.first);
        final end = toCanvas(stroke.points.last);
        final rect = Rect.fromPoints(start, end);
        final radius = Radius.circular((strokePx * 0.6).clamp(2.0, 10.0));
        canvas.drawRRect(RRect.fromRectAndRadius(rect, radius), paint);
        break;
      case AnnotateTool.oval:
        final start = toCanvas(stroke.points.first);
        final end = toCanvas(stroke.points.last);
        canvas.drawOval(Rect.fromPoints(start, end), paint);
        break;
      case AnnotateTool.arrow:
        final start = toCanvas(stroke.points.first);
        final end = toCanvas(stroke.points.last);
        canvas.drawLine(start, end, paint);
        final delta = end - start;
        final dist = delta.distance;
        if (dist > 1.0) {
          final angle = math.atan2(delta.dy, delta.dx);
          final headLen = math.min(
            dist * 0.45,
            math.max(12.0, strokePx * 3.8),
          );
          const spread = 0.46;
          final p1 = Offset(
            end.dx - headLen * math.cos(angle - spread),
            end.dy - headLen * math.sin(angle - spread),
          );
          final p2 = Offset(
            end.dx - headLen * math.cos(angle + spread),
            end.dy - headLen * math.sin(angle + spread),
          );
          final head = Path()
            ..moveTo(p1.dx, p1.dy)
            ..lineTo(end.dx, end.dy)
            ..lineTo(p2.dx, p2.dy);
          canvas.drawPath(head, paint);
        }
        break;
    }
  }
}

class _AnnotationPainter extends CustomPainter {
  const _AnnotationPainter({
    required this.strokes,
    required this.activeStroke,
  });

  final List<AnnotationStroke> strokes;
  final AnnotationStroke? activeStroke;

  @override
  void paint(Canvas canvas, Size size) {
    _paintAnnotationStrokes(canvas, size, strokes);
    if (activeStroke != null) {
      _paintAnnotationStrokes(canvas, size, [activeStroke!]);
    }
  }

  @override
  bool shouldRepaint(covariant _AnnotationPainter oldDelegate) {
    return oldDelegate.strokes != strokes ||
        oldDelegate.activeStroke != activeStroke;
  }
}

/// Interactive screenshot annotation page returning [ScreenAnnotateResult].
class ScreenAnnotatePage extends StatefulWidget {
  const ScreenAnnotatePage({
    super.key,
    required this.imageBytes,
    required this.palette,
  });

  final Uint8List imageBytes;
  final VibePalette palette;

  @override
  State<ScreenAnnotatePage> createState() => _ScreenAnnotatePageState();
}

class _ScreenAnnotatePageState extends State<ScreenAnnotatePage> {
  static const List<Color> _paletteColors = [
    Color(0xFFFF3B30),
    Color(0xFFFF9F0A),
    Color(0xFF34C759),
    Color(0xFF32ADE6),
  ];

  static const List<({String label, double norm})> _widths = [
    (label: '细', norm: 0.004),
    (label: '中', norm: 0.008),
    (label: '粗', norm: 0.015),
  ];

  static const List<({AnnotateTool tool, String label, IconData icon})> _tools =
      [
    (tool: AnnotateTool.pen, label: '画笔', icon: Icons.edit_rounded),
    (tool: AnnotateTool.rect, label: '框选', icon: Icons.crop_square_rounded),
    (tool: AnnotateTool.oval, label: '圈选', icon: Icons.circle_outlined),
    (tool: AnnotateTool.arrow, label: '箭头', icon: Icons.north_east_rounded),
  ];

  final TextEditingController _noteCtrl = TextEditingController();
  final List<AnnotationStroke> _strokes = <AnnotationStroke>[];
  AnnotationStroke? _activeStroke;

  AnnotateTool _tool = AnnotateTool.rect;
  Color _color = _paletteColors.first;
  double _widthNorm = _widths[1].norm;
  double? _aspectRatio;
  bool _exporting = false;

  @override
  void initState() {
    super.initState();
    unawaited(_resolveAspectRatio());
  }

  @override
  void didUpdateWidget(covariant ScreenAnnotatePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageBytes != widget.imageBytes) {
      _strokes.clear();
      _activeStroke = null;
      _aspectRatio = null;
      unawaited(_resolveAspectRatio());
    }
  }

  Future<void> _resolveAspectRatio() async {
    ui.Codec? codec;
    ui.Image? img;
    try {
      codec = await ui.instantiateImageCodec(widget.imageBytes);
      final frame = await codec.getNextFrame();
      img = frame.image;
      final ratio = img.height > 0 ? img.width / img.height : 16 / 9;
      if (mounted) {
        setState(() => _aspectRatio = ratio > 0 ? ratio : 16 / 9);
      }
    } catch (_) {
      if (mounted) setState(() => _aspectRatio = 16 / 9);
    } finally {
      img?.dispose();
      codec?.dispose();
    }
  }

  @override
  void dispose() {
    _noteCtrl.dispose();
    super.dispose();
  }

  Offset _normalize(Offset localPos, Size size) {
    if (size.width <= 0 || size.height <= 0) return Offset.zero;
    return Offset(
      (localPos.dx / size.width).clamp(0.0, 1.0),
      (localPos.dy / size.height).clamp(0.0, 1.0),
    );
  }

  void _onPanStart(DragStartDetails details, Size size) {
    if (_exporting) return;
    final pt = _normalize(details.localPosition, size);
    setState(() {
      _activeStroke = AnnotationStroke(
        tool: _tool,
        color: _color,
        strokeWidthNorm: _widthNorm,
        points: [pt],
      );
    });
  }

  void _onPanUpdate(DragUpdateDetails details, Size size) {
    final active = _activeStroke;
    if (active == null || _exporting) return;
    final pt = _normalize(details.localPosition, size);
    setState(() {
      if (active.tool == AnnotateTool.pen) {
        final prev = active.points.last;
        if ((pt - prev).distance >= 0.002) {
          _activeStroke = active.copyWith(points: [...active.points, pt]);
        }
      } else {
        _activeStroke = active.copyWith(points: [active.points.first, pt]);
      }
    });
  }

  void _onPanEnd() {
    final active = _activeStroke;
    if (active == null) return;
    setState(() {
      _strokes.add(active);
      _activeStroke = null;
    });
  }

  void _undo() {
    if (_strokes.isEmpty || _exporting) return;
    setState(() => _strokes.removeLast());
  }

  void _clearAll() {
    if (_strokes.isEmpty || _exporting) return;
    setState(() {
      _strokes.clear();
      _activeStroke = null;
    });
  }

  Future<void> _submit() async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final pngBytes = _strokes.isEmpty
          ? widget.imageBytes
          : await renderAnnotatedPng(widget.imageBytes, _strokes);
      if (!mounted) return;
      Navigator.of(context).pop(
        ScreenAnnotateResult(
          pngBytes: pngBytes,
          promptNote: _noteCtrl.text.trim(),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _exporting = false);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text('导出标注截图失败: $e'),
          backgroundColor: widget.palette.danger,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final hasStrokes = _strokes.isNotEmpty;

    return Scaffold(
      backgroundColor: p.bg,
      appBar: AppBar(
        backgroundColor: p.panel,
        foregroundColor: p.text,
        elevation: 0,
        leading: IconButton(
          tooltip: '返回',
          icon: const Icon(Icons.close_rounded),
          onPressed: _exporting ? null : () => Navigator.of(context).maybePop(),
        ),
        titleSpacing: 0,
        title: Text(
          '截图标注',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: p.text,
          ),
        ),
        actions: [
          IconButton(
            tooltip: '撤销',
            onPressed: hasStrokes && !_exporting ? _undo : null,
            icon: Icon(
              Icons.undo_rounded,
              color: hasStrokes && !_exporting ? p.text : p.muted,
            ),
          ),
          TextButton(
            onPressed: hasStrokes && !_exporting ? _clearAll : null,
            child: Text(
              '清空',
              style: TextStyle(
                color: hasStrokes && !_exporting ? p.danger : p.muted,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 10, left: 4),
            child: FilledButton.icon(
              onPressed: _exporting ? null : _submit,
              style: FilledButton.styleFrom(
                backgroundColor: p.accent,
                foregroundColor: Colors.white,
                visualDensity: VisualDensity.compact,
              ),
              icon: _exporting
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.auto_awesome_rounded, size: 16),
              label: const Text('发给 AI', style: TextStyle(fontSize: 13)),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Container(
                margin: const EdgeInsets.all(10),
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: p.panelAlt,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: p.border),
                ),
                child: _aspectRatio == null
                    ? const Center(child: CircularProgressIndicator())
                    : Center(
                        child: AspectRatio(
                          aspectRatio: _aspectRatio!,
                          child: LayoutBuilder(
                            builder: (context, constraints) {
                              final canvasSize = Size(
                                constraints.maxWidth,
                                constraints.maxHeight,
                              );
                              return ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onPanStart: (d) => _onPanStart(d, canvasSize),
                                  onPanUpdate: (d) =>
                                      _onPanUpdate(d, canvasSize),
                                  onPanEnd: (_) => _onPanEnd(),
                                  onPanCancel: _onPanEnd,
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      Image.memory(
                                        widget.imageBytes,
                                        fit: BoxFit.fill,
                                        gaplessPlayback: true,
                                      ),
                                      CustomPaint(
                                        painter: _AnnotationPainter(
                                          strokes: List<AnnotationStroke>.of(
                                            _strokes,
                                          ),
                                          activeStroke: _activeStroke,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ),
              ),
            ),
            Container(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
              decoration: BoxDecoration(
                color: p.panel,
                border: Border(top: BorderSide(color: p.border)),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final item in _tools) ...[
                          _ToolChip(
                            palette: p,
                            icon: item.icon,
                            label: item.label,
                            selected: _tool == item.tool,
                            onTap: () => setState(() => _tool = item.tool),
                          ),
                          const SizedBox(width: 6),
                        ],
                        Container(
                          width: 1,
                          height: 22,
                          color: p.border,
                          margin: const EdgeInsets.symmetric(horizontal: 6),
                        ),
                        for (final c in _paletteColors) ...[
                          GestureDetector(
                            onTap: () => setState(() => _color = c),
                            child: Container(
                              width: 24,
                              height: 24,
                              decoration: BoxDecoration(
                                color: c,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: _color == c ? p.text : p.border,
                                  width: _color == c ? 2.5 : 1,
                                ),
                              ),
                              child: _color == c
                                  ? const Icon(
                                      Icons.check_rounded,
                                      size: 14,
                                      color: Colors.white,
                                    )
                                  : null,
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        Container(
                          width: 1,
                          height: 22,
                          color: p.border,
                          margin: const EdgeInsets.symmetric(horizontal: 6),
                        ),
                        for (final w in _widths) ...[
                          _WidthChip(
                            palette: p,
                            label: w.label,
                            selected: (_widthNorm - w.norm).abs() < 0.0005,
                            onTap: () => setState(() => _widthNorm = w.norm),
                          ),
                          const SizedBox(width: 5),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _noteCtrl,
                    enabled: !_exporting,
                    maxLines: 2,
                    minLines: 1,
                    style: TextStyle(fontSize: 13, color: p.text),
                    decoration: InputDecoration(
                      hintText: '补充说明给 AI（可选，如：把红框处字体调大）',
                      hintStyle: TextStyle(fontSize: 12.5, color: p.muted),
                      filled: true,
                      fillColor: p.panelAlt,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide(color: p.border),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide(color: p.border),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide(color: p.accent, width: 1.5),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ToolChip extends StatelessWidget {
  const _ToolChip({
    required this.palette,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final VibePalette palette;
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    return InkWell(
      borderRadius: BorderRadius.circular(9),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? p.accent.withValues(alpha: 0.16) : p.panelAlt,
          borderRadius: BorderRadius.circular(9),
          border: Border.all(color: selected ? p.accent : p.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: selected ? p.accent : p.muted),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: selected ? p.accent : p.text,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _WidthChip extends StatelessWidget {
  const _WidthChip({
    required this.palette,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final VibePalette palette;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? p.accent.withValues(alpha: 0.16) : p.panelAlt,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: selected ? p.accent : p.border),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? p.accent : p.text,
          ),
        ),
      ),
    );
  }
}
