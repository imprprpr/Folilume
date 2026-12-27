import 'package:flutter/foundation.dart';

/// 在线漫画书源搜索结果（由 Android 侧 Rhino/Jsoup 引擎解析）。
@immutable
class MangaSearchResult {
  const MangaSearchResult({
    required this.title,
    required this.author,
    required this.bookUrl,
    this.coverUrl,
    this.intro = '',
    this.latestChapter = '',
    this.kind = '',
  });

  final String title;
  final String author;
  final String? coverUrl;
  final String bookUrl;
  final String intro;
  final String latestChapter;
  final String kind;

  factory MangaSearchResult.fromMap(Map<dynamic, dynamic> map) {
    return MangaSearchResult(
      title: map['title']?.toString() ?? '',
      author: map['author']?.toString() ?? '未知作者',
      coverUrl: _nullableString(map['coverUrl']),
      bookUrl: map['bookUrl']?.toString() ?? '',
      intro: map['intro']?.toString() ?? '',
      latestChapter: map['latestChapter']?.toString() ?? '',
      kind: map['kind']?.toString() ?? '',
    );
  }

  Map<String, dynamic> toMap() => {
    'title': title,
    'author': author,
    'coverUrl': coverUrl,
    'bookUrl': bookUrl,
    'intro': intro,
    'latestChapter': latestChapter,
    'kind': kind,
  };
}

/// 漫画详情页信息。
@immutable
class MangaBookInfo {
  const MangaBookInfo({
    required this.title,
    required this.author,
    required this.bookUrl,
    required this.tocUrl,
    this.coverUrl,
    this.intro = '',
    this.kind = '',
  });

  final String title;
  final String author;
  final String? coverUrl;
  final String intro;
  final String kind;
  final String tocUrl;
  final String bookUrl;

  factory MangaBookInfo.fromMap(Map<dynamic, dynamic> map) {
    return MangaBookInfo(
      title: map['title']?.toString() ?? '',
      author: map['author']?.toString() ?? '未知作者',
      coverUrl: _nullableString(map['coverUrl']),
      intro: map['intro']?.toString() ?? '',
      kind: map['kind']?.toString() ?? '',
      tocUrl: map['tocUrl']?.toString() ?? '',
      bookUrl: map['bookUrl']?.toString() ?? '',
    );
  }

  Map<String, dynamic> toMap() => {
    'title': title,
    'author': author,
    'coverUrl': coverUrl,
    'intro': intro,
    'kind': kind,
    'tocUrl': tocUrl,
    'bookUrl': bookUrl,
    'url': bookUrl,
  };
}

/// 章节条目。
@immutable
class MangaChapter {
  const MangaChapter({this.id, required this.title, required this.url});

  /// Optional stable chapter identifier provided by the source (M2).
  final String? id;
  final String title;
  final String url;

  factory MangaChapter.fromMap(Map<dynamic, dynamic> map) {
    final rawId = map['id'] ?? map['chapterId'] ?? map['sourceChapterId'];
    final idStr = rawId?.toString().trim() ?? '';
    return MangaChapter(
      id: idStr.isEmpty ? null : idStr,
      title: map['title']?.toString() ?? '',
      url: map['url']?.toString() ?? '',
    );
  }

  Map<String, dynamic> toMap() => {
    if (id != null && id!.isNotEmpty) 'id': id,
    'title': title,
    'url': url,
  };
}

/// 单张漫画图片 + 下载它所需的请求头（Referer / UA / Cookie）。
@immutable
class MangaImage {
  const MangaImage({required this.url, this.headers = const {}});

  final String url;
  final Map<String, String> headers;

  factory MangaImage.fromMap(Map<dynamic, dynamic> map) {
    final rawHeaders = map['headers'];
    final headers = <String, String>{};
    if (rawHeaders is Map) {
      rawHeaders.forEach((key, value) {
        headers[key.toString()] = value?.toString() ?? '';
      });
    }
    return MangaImage(url: map['url']?.toString() ?? '', headers: headers);
  }

  Map<String, dynamic> toMap() => {'url': url, 'headers': headers};
}

/// 一章解析出的图片列表。
@immutable
class MangaPageBundle {
  const MangaPageBundle({required this.chapterTitle, required this.images});

  final String chapterTitle;
  final List<MangaImage> images;

  factory MangaPageBundle.fromMap(Map<dynamic, dynamic> map) {
    final rawImages = map['images'];
    final images = <MangaImage>[];
    if (rawImages is List) {
      for (final item in rawImages) {
        if (item is Map) {
          final image = MangaImage.fromMap(item);
          if (image.url.isNotEmpty) images.add(image);
        }
      }
    }
    return MangaPageBundle(
      chapterTitle: map['chapterTitle']?.toString() ?? '',
      images: images,
    );
  }
}

String? _nullableString(dynamic value) {
  final text = value?.toString().trim() ?? '';
  return text.isEmpty ? null : text;
}
