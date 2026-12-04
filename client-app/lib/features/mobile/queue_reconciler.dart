import '../../protocol/messages.dart';

/// Optimistically queued prompt added immediately after sending while the Agent is working.
class OptimisticQueuedItem {
  const OptimisticQueuedItem({
    required this.text,
    required this.addedAt,
    required this.baseServerQueueLen,
  });

  final String text;
  final DateTime addedAt;
  final int baseServerQueueLen;
}

String normalizeQueueText(String raw) {
  var s = raw.replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase();
  if (s.length >= 2 &&
      ((s.startsWith('"') && s.endsWith('"')) ||
          (s.startsWith("'") && s.endsWith("'")))) {
    s = s.substring(1, s.length - 1).trim();
  }
  while (s.endsWith('...') || s.endsWith('…')) {
    if (s.endsWith('...')) {
      s = s.substring(0, s.length - 3).trimRight();
    } else if (s.endsWith('…')) {
      s = s.substring(0, s.length - 1).trimRight();
    }
  }
  return s;
}

bool _queueEntryMatches(String rawLocal, String rawRemote) {
  final a = normalizeQueueText(rawLocal);
  final b = normalizeQueueText(rawRemote);
  if (a.isEmpty || b.isEmpty) return false;
  if (a == b) return true;

  final remoteTruncated =
      rawRemote.trimRight().endsWith('...') || rawRemote.trimRight().endsWith('…');
  final minLen = remoteTruncated ? 4 : 6;
  if (b.length >= minLen && (a.startsWith(b) || a.contains(b))) {
    return true;
  }
  if (a.length >= 6 && (b.startsWith(a) || b.contains(a))) {
    return true;
  }
  return false;
}

bool isOptimisticQueueMatched(String localText, Iterable<String> serverQueue) {
  for (final remote in serverQueue) {
    if (_queueEntryMatches(localText, remote)) return true;
  }
  return false;
}

bool isConsumedIntoDialogBlocks(
  String localText,
  List<DialogBlockItem> blocks,
) {
  int checked = 0;
  for (int i = blocks.length - 1; i >= 0 && checked < 4; i--) {
    final b = blocks[i];
    if (b.role == 'user') {
      checked++;
      if (_queueEntryMatches(localText, b.text)) {
        return true;
      }
    }
  }
  return false;
}

/// Reconcile Host-reported `queuedMessages` with optimistic client queue entries so
/// IDE truncation/whitespace folding never renders a single queued prompt twice.
List<String> buildEffectiveQueue({
  required List<String> serverQueue,
  required List<OptimisticQueuedItem> localItems,
  required String? agentStatus,
  required DateTime now,
  int ttlMs = 3500,
}) {
  final out = <String>[];
  final seenNorm = <String>{};
  for (final s in serverQueue) {
    final trimmed = s.trim();
    if (trimmed.isEmpty) continue;
    final norm = normalizeQueueText(trimmed);
    if (seenNorm.add(norm)) {
      out.add(trimmed);
    }
  }
  if (agentStatus != 'working') {
    return out;
  }
  for (final item in localItems) {
    final elapsedMs = now.difference(item.addedAt).inMilliseconds;
    if (elapsedMs > ttlMs) continue;
    if (isOptimisticQueueMatched(item.text, out)) continue;
    if (elapsedMs >= 250 && out.length > item.baseServerQueueLen) continue;
    final norm = normalizeQueueText(item.text);
    if (seenNorm.add(norm)) {
      out.add(item.text);
    }
  }
  return out;
}
