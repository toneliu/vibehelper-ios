import 'package:flutter/material.dart';

import '../../core/theme.dart';

/// Shared section container matching VibeHelper's card settings styling.
Widget vibeSettingsSection({
  required VibePalette p,
  required String title,
  required List<Widget> children,
}) {
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 6),
        child: Text(
          title,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w700,
            color: p.muted,
          ),
        ),
      ),
      Container(
        decoration: BoxDecoration(
          color: p.panel,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: p.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(children: children),
      ),
    ],
  );
}

/// Shared empty-state card.
Widget vibeEmptyHintCard(VibePalette p, String text) {
  return Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: p.panel,
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: p.border),
    ),
    child: Text(
      text,
      style: TextStyle(fontSize: 12.5, color: p.muted, height: 1.45),
    ),
  );
}

/// Compact pill badge used across Host & Mine views.
Widget vibeMiniTag(VibePalette p, String text, Color color) {
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.12),
      borderRadius: BorderRadius.circular(6),
    ),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 10.5,
        fontWeight: FontWeight.w600,
        color: color,
      ),
    ),
  );
}
