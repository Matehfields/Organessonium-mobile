import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;

import '../models/organessonium_file.dart';
import '../utils/camera_raw.dart';

enum PreviewKind { image, video, audio, pdf, text, unsupported }

typedef TextPreviewContent = ({String text, bool truncated});

class PreviewService {
  static const maxTextPreviewBytes = 256 * 1024;

  static Future<TextPreviewContent> readTextPreview(String path) async {
    final file = await File(path).open();
    late final Uint8List bytes;
    try {
      bytes = await file.read(maxTextPreviewBytes + 1);
    } finally {
      await file.close();
    }
    return compute(_decodeTextPrefix, bytes, debugLabel: 'decode-text-preview');
  }

  static TextPreviewContent _decodeTextPrefix(Uint8List bytes) {
    final truncated = bytes.length > maxTextPreviewBytes;
    var end = truncated ? maxTextPreviewBytes : bytes.length;
    // The lookahead byte shows whether the limit cuts a UTF-8 character.
    while (end > 0 && end < bytes.length && (bytes[end] & 0xc0) == 0x80) {
      end--;
    }
    return (
      text: utf8.decode(
        Uint8List.sublistView(bytes, 0, end),
        allowMalformed: true,
      ),
      truncated: truncated,
    );
  }

  static const _imageExtensions = {
    'jpg',
    'jpeg',
    'png',
    'gif',
    'bmp',
    'webp',
    'wbmp',
  };

  static const _imageMimeTypes = {
    'image/jpeg',
    'image/jpg',
    'image/pjpeg',
    'image/png',
    'image/x-png',
    'image/gif',
    'image/bmp',
    'image/x-ms-bmp',
    'image/webp',
    'image/vnd.wap.wbmp',
  };

  static const _textExtensions = {
    'txt',
    'md',
    'markdown',
    'json',
    'xml',
    'yaml',
    'yml',
    'log',
    'csv',
    'js',
    'ts',
    'java',
    'py',
    'html',
    'css',
    'sh',
    'bat',
    'ini',
    'cfg',
    'c',
    'cpp',
    'cs',
    'go',
    'rs',
    'rb',
    'dart',
  };

  static const _videoExtensions = {
    'mp4',
    'm4v',
    'mov',
    'webm',
    'mkv',
    'avi',
    '3gp',
  };

  static const _audioExtensions = {
    'mp3',
    'm4a',
    'aac',
    'flac',
    'wav',
    'ogg',
    'oga',
    'opus',
    'amr',
    'mka',
  };

  PreviewKind kindFor(OrganessoniumFile file) {
    final mime = file.mimeType.toLowerCase();
    if (_imageMimeTypes.contains(mime) ||
        _imageExtensions.contains(file.extension) ||
        cameraRawMimeTypes.containsKey(file.extension)) {
      return PreviewKind.image;
    }
    if (mime.startsWith('audio/') ||
        (!mime.startsWith('video/') &&
            _audioExtensions.contains(file.extension))) {
      return PreviewKind.audio;
    }
    if (mime.startsWith('video/') ||
        _videoExtensions.contains(file.extension)) {
      return PreviewKind.video;
    }
    if (mime == 'application/pdf' || file.extension == 'pdf') {
      return PreviewKind.pdf;
    }
    if (mime.startsWith('text/') ||
        _textMimeTypes.contains(mime) ||
        _textExtensions.contains(file.extension)) {
      return PreviewKind.text;
    }
    return PreviewKind.unsupported;
  }

  bool canGenerateThumbnail(OrganessoniumFile file) {
    final kind = kindFor(file);
    return kind == PreviewKind.image || kind == PreviewKind.video;
  }
}

const _textMimeTypes = {
  'application/json',
  'application/ld+json',
  'application/xml',
  'application/x-yaml',
  'application/yaml',
  'application/javascript',
  'application/typescript',
  'application/x-sh',
  'application/x-shellscript',
};
