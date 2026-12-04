import 'package:flutter/services.dart';

class RemoteImeAction {
  const RemoteImeAction({
    this.text,
    this.autoEnter = false,
    this.controlKey,
    this.resetToSentinel = true,
  });

  final String? text;
  final bool autoEnter;
  final String? controlKey;
  final bool resetToSentinel;
}

/// Sentinel-based diff helper for boxless remote-screen direct keyboard input.
///
/// Keeps a single zero-width space sentinel in a hidden `TextEditingController`
/// so Backspace deletes the sentinel (emitting `backspace`), Return appends `\n`
/// (emitting `enter`), and Chinese/English IME composition passes through cleanly
/// once the IME commits text without interrupting composing underlines.
class RemoteDirectImeHelper {
  static const String sentinel = '\u200B';

  static TextEditingValue sentinelValue() => const TextEditingValue(
        text: sentinel,
        selection: TextSelection.collapsed(offset: 1),
      );

  static RemoteImeAction? processValue(TextEditingValue value) {
    // Wait until Pinyin / swipe / predictive IME composition finishes committing.
    if (value.composing.isValid && !value.composing.isCollapsed) {
      return null;
    }
    final raw = value.text;
    if (raw == sentinel) return null;
    if (raw.isEmpty) {
      return const RemoteImeAction(
        controlKey: 'backspace',
        resetToSentinel: true,
      );
    }

    final cleaned =
        raw.replaceAll(sentinel, '').replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (cleaned.isEmpty) {
      return const RemoteImeAction(resetToSentinel: true);
    }
    if (cleaned == '\n') {
      return const RemoteImeAction(
        controlKey: 'enter',
        resetToSentinel: true,
      );
    }
    if (cleaned.endsWith('\n') && cleaned.indexOf('\n') == cleaned.length - 1) {
      final body = cleaned.substring(0, cleaned.length - 1);
      if (body.isNotEmpty) {
        return RemoteImeAction(
          text: body,
          autoEnter: true,
          resetToSentinel: true,
        );
      }
      return const RemoteImeAction(
        controlKey: 'enter',
        resetToSentinel: true,
      );
    }
    return RemoteImeAction(
      text: cleaned,
      autoEnter: false,
      resetToSentinel: true,
    );
  }
}
