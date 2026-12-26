import 'dart:typed_data';

import 'media_format_utils.dart';

enum ContentBlockType {
  heading1,
  heading2,
  heading3,
  paragraph,
  quote,
  image,
  divider,
}

class ContentBlock {
  const ContentBlock({
    required this.type,
    this.text = '',
    this.imageBytes,
    this.imageWidth,
    this.imageHeight,
    this.caption,
    this.indent = false,
    this.centered = false,
    this.isFullPageIllustration = false,
  });

  /// Creates an illustration block with automatic header-only aspect probing
  /// and sanitized caption text.
  factory ContentBlock.illustration({
    required Uint8List bytes,
    String? caption,
    bool isFullPage = false,
  }) {
    final probed = MediaFormatUtils.probeImageSize(bytes);
    return ContentBlock(
      type: ContentBlockType.image,
      imageBytes: bytes,
      imageWidth: probed?.width,
      imageHeight: probed?.height,
      caption: MediaFormatUtils.sanitizeCaption(caption),
      isFullPageIllustration: isFullPage,
    );
  }

  final ContentBlockType type;
  final String text;
  final Uint8List? imageBytes;
  final int? imageWidth;
  final int? imageHeight;
  final String? caption;
  final bool indent;
  final bool centered;
  final bool isFullPageIllustration;

  /// True for wide double-page light-novel spreads (aspect ratio >= 1.25).
  bool get isWideSpread {
    final w = imageWidth;
    final h = imageHeight;
    if (w == null || h == null || h <= 0) return false;
    return w / h >= 1.25;
  }

  /// True for small decorative ornaments / icons that should stay compact.
  bool get isSmallOrnament {
    final w = imageWidth;
    final h = imageHeight;
    if (w == null || h == null) return false;
    return w <= 180 && h <= 180;
  }

  /// True for tall portrait full-page inserts / color plates (彩插 / 整页插图).
  bool get isBookPlate {
    if (isFullPageIllustration) return true;
    final w = imageWidth;
    final h = imageHeight;
    if (w == null || h == null || w <= 0) return false;
    return h >= 360 && (h / w) >= 1.05;
  }

  /// Aspect ratio (`width / height`) when dimensions are known.
  double? get aspectRatio {
    final w = imageWidth;
    final h = imageHeight;
    if (w == null || h == null || w <= 0 || h <= 0) return null;
    return w / h;
  }
}

/// Shared light-novel text normalization helpers used across parsers.
class NovelTextNormalizer {
  const NovelTextNormalizer._();

  static final RegExp _sceneBreakPattern = RegExp(
    r'^[*\-_=~—–·•◇◆□■○●☆★✦✧※\s]{3,}$',
  );

  /// Strips leading/trailing full-width & ASCII whitespace so the reader adds
  /// a single clean 2-em indent (`　　`) without double-indenting (`　　　　`).
  static String cleanParagraph(String raw) {
    return raw
        .replaceAll('\u00A0', ' ')
        .replaceAll(RegExp(r'[ \t\r\n]+'), ' ')
        .replaceFirst(RegExp(r'^[　\s]+'), '')
        .replaceFirst(RegExp(r'[　\s]+$'), '');
  }

  /// Detects decorative scene-break dividers commonly used in light novels
  /// (e.g., `* * *`, `◇ ◇ ◇`, `◆◇◆`, `———`, `***`).
  static bool isSceneBreak(String text) {
    final trimmed = cleanParagraph(text);
    if (trimmed.isEmpty || trimmed.length > 24) return false;
    final compact = trimmed.replaceAll(RegExp(r'\s+'), '');
    if (compact.length < 3) return false;
    return _sceneBreakPattern.hasMatch(trimmed);
  }
}

class BookChapter {
  const BookChapter({
    required this.index,
    required this.title,
    required this.blocks,
  });

  final int index;
  final String title;
  final List<ContentBlock> blocks;

  bool get isIllustrationOnly =>
      blocks.isNotEmpty &&
      blocks.every((b) => b.type == ContentBlockType.image);

  String get plainTextPreview {
    for (final block in blocks) {
      if (block.text.trim().isNotEmpty &&
          block.type == ContentBlockType.paragraph) {
        final t = block.text.trim();
        return t.length > 64 ? '${t.substring(0, 64)}…' : t;
      }
    }
    if (isIllustrationOnly) return '插图页';
    return title;
  }
}

class ParsedMetadata {
  const ParsedMetadata({
    required this.title,
    required this.author,
    this.coverBytes,
    this.coverExtension = 'jpg',
  });

  final String title;
  final String author;
  final Uint8List? coverBytes;
  final String coverExtension;
}

class ParsedReflowableBook {
  const ParsedReflowableBook({
    required this.title,
    required this.author,
    required this.chapters,
    this.coverBytes,
  });

  final String title;
  final String author;
  final List<BookChapter> chapters;
  final Uint8List? coverBytes;
}
