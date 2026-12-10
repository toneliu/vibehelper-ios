import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'theme.dart';

/// Displays an iOS source chooser sheet allowing users to pick images/videos
/// from Photos Library (`PHPickerViewController`) or general files from the
/// iOS Files app (`UIDocumentPickerViewController`).
Future<FileType?> showIosFileSourcePicker(
  BuildContext context, {
  bool allowMediaOption = true,
  VibePalette? palette,
}) {
  final p = palette ?? VibeTheme.paletteOf(context);
  return showModalBottomSheet<FileType>(
    context: context,
    backgroundColor: p.panel,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  color: p.border,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Text(
              '选择上传来源',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: p.text,
              ),
            ),
            const SizedBox(height: 8),
            ListTile(
              key: const ValueKey('vh_ios_pick_photos_image'),
              leading: Icon(Icons.photo_library_outlined, color: p.accent),
              title: Text('从相册选图片', style: TextStyle(color: p.text)),
              subtitle: Text(
                '打开 iPhone 系统相册，自动转换为兼容格式',
                style: TextStyle(fontSize: 12, color: p.muted),
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              onTap: () => Navigator.of(ctx).pop(FileType.image),
            ),
            if (allowMediaOption)
              ListTile(
                key: const ValueKey('vh_ios_pick_photos_media'),
                leading: Icon(Icons.perm_media_outlined, color: p.accent),
                title: Text('从相册选照片 / 视频', style: TextStyle(color: p.text)),
                subtitle: Text(
                  '同时支持照片与视频原文件',
                  style: TextStyle(fontSize: 12, color: p.muted),
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                onTap: () => Navigator.of(ctx).pop(FileType.media),
              ),
            ListTile(
              key: const ValueKey('vh_ios_pick_files'),
              leading: Icon(Icons.folder_open_rounded, color: p.accent),
              title: Text('从「文件」App 选择', style: TextStyle(color: p.text)),
              subtitle: Text(
                '浏览 iCloud 云盘、下载文件夹与文档',
                style: TextStyle(fontSize: 12, color: p.muted),
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              onTap: () => Navigator.of(ctx).pop(FileType.any),
            ),
          ],
        ),
      ),
    ),
  );
}

/// Cross-platform upload picker that presents iOS Photos + Files options on iOS
/// while preserving one-tap `FileType.any` behavior on Android and Desktop.
Future<FilePickerResult?> pickUploadFiles(
  BuildContext context, {
  bool allowMultiple = false,
  bool withReadStream = false,
  bool allowMediaOption = true,
  VibePalette? palette,
}) async {
  var pickedType = FileType.any;
  if (!kIsWeb && Platform.isIOS) {
    final chosen = await showIosFileSourcePicker(
      context,
      allowMediaOption: allowMediaOption,
      palette: palette,
    );
    if (chosen == null) return null;
    pickedType = chosen;
  }

  return FilePicker.platform.pickFiles(
    type: pickedType,
    allowMultiple: allowMultiple,
    withReadStream: withReadStream,
    compressionQuality: pickedType == FileType.image ? 90 : 0,
  );
}
