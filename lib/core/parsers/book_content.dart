import 'dart:typed_data';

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
    this.caption,
    this.indent = false,
  });

  final ContentBlockType type;
  final String text;
  final Uint8List? imageBytes;
  final String? caption;
  final bool indent;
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

  String get plainTextPreview {
    for (final block in blocks) {
      if (block.text.trim().isNotEmpty &&
          block.type == ContentBlockType.paragraph) {
        final t = block.text.trim();
        return t.length > 64 ? '${t.substring(0, 64)}…' : t;
      }
    }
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
