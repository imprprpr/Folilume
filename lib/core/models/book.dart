import 'package:material_ui/material_ui.dart';

import 'reading_location.dart';
export 'reading_location.dart';

enum BookFormat {
  epub('EPUB', 'epub', isComic: false, isReflowable: true),
  mobi('MOBI/AZW', 'mobi', isComic: false, isReflowable: true),
  docx('DOCX', 'docx', isComic: false, isReflowable: true),
  html('HTML', 'html', isComic: false, isReflowable: true),
  markdown('MD', 'md', isComic: false, isReflowable: true),
  rtf('RTF', 'rtf', isComic: false, isReflowable: true),
  txt('TXT', 'txt', isComic: false, isReflowable: true),
  fb2('FB2', 'fb2', isComic: false, isReflowable: true),
  pdf('PDF', 'pdf', isComic: false, isReflowable: false),
  cbz('CBZ', 'cbz', isComic: true, isReflowable: false),
  cbt('CBT', 'cbt', isComic: true, isReflowable: false),
  cbr('CBR', 'cbr', isComic: true, isReflowable: false),
  cb7('CB7', 'cb7', isComic: true, isReflowable: false),
  animatedMedia('动图/图集', 'media', isComic: true, isReflowable: false),
  onlineManga('在线漫画', 'manga', isComic: true, isReflowable: false);

  const BookFormat(
    this.badge,
    this.id, {
    required this.isComic,
    required this.isReflowable,
  });

  final String badge;
  final String id;
  final bool isComic;
  final bool isReflowable;

  static const supportedExtensions = [
    // Novels & documents
    'epub',
    'mobi',
    'azw',
    'azw3',
    'kf8',
    'prc',
    'txt',
    'log',
    'fb2',
    'fb2z',
    'docx',
    'html',
    'htm',
    'xhtml',
    'md',
    'markdown',
    'rtf',
    'pdf',
    // Comic archives
    'cbz',
    'zip',
    'cbt',
    'tar',
    'tgz',
    'gz',
    'tbz2',
    'bz2',
    'txz',
    'xz',
    'zst',
    'cbr',
    'rar',
    'cb7',
    '7z',
    // Animated & standalone comic/art images
    'gif',
    'webp',
    'apng',
    'png',
    'jpg',
    'jpeg',
    'jfif',
    'bmp',
    'avif',
    'heic',
    'heif',
  ];

  /// Resolves [BookFormat] from a full filename (handles compound extensions
  /// like `.fb2.zip`, `.tar.gz`, `.tar.bz2`, `.tar.xz`, `.tar.zst`).
  static BookFormat? fromFilename(String filename) {
    final lower = filename.toLowerCase().trim();
    if (lower.endsWith('.fb2.zip')) return BookFormat.fb2;
    if (lower.endsWith('.tar.gz') ||
        lower.endsWith('.tar.bz2') ||
        lower.endsWith('.tar.xz') ||
        lower.endsWith('.tar.zst')) {
      return BookFormat.cbt;
    }
    final dot = lower.lastIndexOf('.');
    if (dot < 0 || dot == lower.length - 1) return null;
    return fromExtension(lower.substring(dot + 1));
  }

  static BookFormat? fromExtension(String ext) {
    switch (ext.toLowerCase().replaceAll('.', '')) {
      case 'epub':
        return BookFormat.epub;
      case 'mobi':
      case 'azw':
      case 'azw3':
      case 'kf8':
      case 'prc':
        return BookFormat.mobi;
      case 'docx':
        return BookFormat.docx;
      case 'html':
      case 'htm':
      case 'xhtml':
        return BookFormat.html;
      case 'md':
      case 'markdown':
        return BookFormat.markdown;
      case 'rtf':
        return BookFormat.rtf;
      case 'txt':
      case 'log':
        return BookFormat.txt;
      case 'fb2':
      case 'fb2z':
        return BookFormat.fb2;
      case 'pdf':
        return BookFormat.pdf;
      case 'cbz':
      case 'zip':
        return BookFormat.cbz;
      case 'cbt':
      case 'tar':
      case 'tgz':
      case 'gz':
      case 'tbz2':
      case 'bz2':
      case 'txz':
      case 'xz':
      case 'zst':
        return BookFormat.cbt;
      case 'cbr':
      case 'rar':
        return BookFormat.cbr;
      case 'cb7':
      case '7z':
        return BookFormat.cb7;
      case 'gif':
      case 'webp':
      case 'apng':
      case 'png':
      case 'jpg':
      case 'jpeg':
      case 'jfif':
      case 'bmp':
      case 'avif':
      case 'heic':
      case 'heif':
        return BookFormat.animatedMedia;
      default:
        return null;
    }
  }

  static BookFormat fromId(String? id) {
    return BookFormat.values.firstWhere(
      (f) => f.id == id,
      orElse: () => BookFormat.epub,
    );
  }
}

enum PageTurnMode {
  scroll('scroll', '直屏滚动'),
  slide('slide', '平滑翻页'),
  curl('curl', '仿真翻页');

  const PageTurnMode(this.id, this.label);
  final String id;
  final String label;

  static PageTurnMode fromId(String? id) {
    return PageTurnMode.values.firstWhere(
      (m) => m.id == id,
      orElse: () => PageTurnMode.curl,
    );
  }
}

enum ComicLayoutMode {
  single('single', '单页'),
  doublePage('double', '双页'),
  webtoonStrip('strip', '条漫');

  const ComicLayoutMode(this.id, this.label);
  final String id;
  final String label;

  static ComicLayoutMode fromId(String? id) {
    return ComicLayoutMode.values.firstWhere(
      (m) => m.id == id,
      orElse: () => ComicLayoutMode.doublePage,
    );
  }
}

/// Common sort modes shared by Bookshelf and Comic tabs (independently persisted).
enum BookSortMode {
  recentRead('recent_read', '最近观看', '最近观看'),
  addedNewest('added_newest', '添加时间（新→旧）', '最新添加'),
  addedOldest('added_oldest', '添加时间（旧→新）', '最早添加'),
  titleAsc('title_asc', '书名（A→Z）', '书名排序'),
  progressDesc('progress_desc', '阅读进度（高→低）', '阅读进度'),
  authorAsc('author_asc', '作者（A→Z）', '按作者');

  const BookSortMode(this.id, this.label, this.shortLabel);
  final String id;
  final String label;
  final String shortLabel;

  static BookSortMode fromId(String? id) {
    return BookSortMode.values.firstWhere(
      (m) => m.id == id,
      orElse: () => BookSortMode.addedNewest,
    );
  }

  /// Returns a freshly sorted copy of [books] without mutating the input list.
  List<BookItem> sortBooks(List<BookItem> books) {
    final sorted = List<BookItem>.from(books);
    sorted.sort(compare);
    return sorted;
  }

  int compare(BookItem a, BookItem b) {
    int compareAddedDesc(BookItem a, BookItem b) {
      final cmp = b.addedAt.compareTo(a.addedAt);
      return cmp != 0 ? cmp : a.id.compareTo(b.id);
    }

    switch (this) {
      case BookSortMode.recentRead:
        final aOpen = a.lastOpenedAt;
        final bOpen = b.lastOpenedAt;
        if (aOpen != null && bOpen != null) {
          final cmp = bOpen.compareTo(aOpen);
          if (cmp != 0) return cmp;
        } else if (aOpen != null) {
          return -1;
        } else if (bOpen != null) {
          return 1;
        }
        return compareAddedDesc(a, b);
      case BookSortMode.addedNewest:
        return compareAddedDesc(a, b);
      case BookSortMode.addedOldest:
        final cmp = a.addedAt.compareTo(b.addedAt);
        return cmp != 0 ? cmp : a.id.compareTo(b.id);
      case BookSortMode.titleAsc:
        final cmp = a.title.toLowerCase().compareTo(b.title.toLowerCase());
        return cmp != 0 ? cmp : compareAddedDesc(a, b);
      case BookSortMode.progressDesc:
        final cmp = b.progress.compareTo(a.progress);
        if (cmp != 0) return cmp;
        final aOpen = a.lastOpenedAt;
        final bOpen = b.lastOpenedAt;
        if (aOpen != null && bOpen != null) {
          final openCmp = bOpen.compareTo(aOpen);
          if (openCmp != 0) return openCmp;
        } else if (aOpen != null) {
          return -1;
        } else if (bOpen != null) {
          return 1;
        }
        return compareAddedDesc(a, b);
      case BookSortMode.authorAsc:
        final cmp = a.author.toLowerCase().compareTo(b.author.toLowerCase());
        if (cmp != 0) return cmp;
        final titleCmp = a.title.toLowerCase().compareTo(b.title.toLowerCase());
        return titleCmp != 0 ? titleCmp : compareAddedDesc(a, b);
    }
  }
}

@immutable
class BookmarkEntry {
  const BookmarkEntry({
    required this.id,
    required this.chapterIndex,
    required this.pageIndex,
    this.scrollFraction,
    this.location,
    required this.label,
    required this.excerpt,
    required this.createdAt,
  });

  final String id;
  final int chapterIndex;
  final int pageIndex;
  final double? scrollFraction;
  final ReadingLocation? location;
  final String label;
  final String excerpt;
  final DateTime createdAt;

  Map<String, dynamic> toJson() => {
    'id': id,
    'chapterIndex': chapterIndex,
    'pageIndex': pageIndex,
    if (location != null) 'location': location!.toJson(),
    if (scrollFraction != null) 'scrollFraction': scrollFraction,
    'label': label,
    'excerpt': excerpt,
    'createdAt': createdAt.toIso8601String(),
  };

  factory BookmarkEntry.fromJson(Map<String, dynamic> json) => BookmarkEntry(
    id: json['id'] as String? ?? '',
    chapterIndex: (json['chapterIndex'] as num?)?.toInt() ?? 0,
    location: ReadingLocation.parse(json['location']),
    scrollFraction: (json['scrollFraction'] as num?)?.toDouble(),
    pageIndex: (json['pageIndex'] as num?)?.toInt() ?? 0,
    label: json['label'] as String? ?? '书签',
    excerpt: json['excerpt'] as String? ?? '',
    createdAt:
        DateTime.tryParse(json['createdAt'] as String? ?? '') ?? DateTime.now(),
  );
}

@immutable
class BookItem {
  const BookItem({
    required this.id,
    required this.fileHash,
    required this.title,
    required this.author,
    required this.format,
    required this.filePath,
    required this.fileSize,
    required this.accentColorValue,
    required this.addedAt,
    this.coverPath,
    this.lastOpenedAt,
    this.progress = 0.0,
    this.currentChapterIndex = 0,
    this.currentPage = 1,
    this.scrollFraction,
    this.location,
    this.chapterTitle = '',
    this.bookmarks = const [],
    this.isFavorite = false,
    this.collections = const [],
    this.remoteBookUrl,
    this.sourceId,
    this.sourceName = '',
    this.remoteCoverUrl,
    this.remoteHeaders = const {},
    this.remoteWorkId,
    this.urlAliases = const [],
    this.compatRevisions = const [],
    this.legacyChapterKeys = const {},
  });

  final String id;
  final String fileHash;
  final String title;
  final String author;
  final BookFormat format;
  final String filePath;
  final String? coverPath;
  final int fileSize;
  final int accentColorValue;
  final DateTime addedAt;
  final DateTime? lastOpenedAt;
  final double progress;
  final int currentChapterIndex;
  final int currentPage;
  final double? scrollFraction;
  final ReadingLocation? location;
  final String chapterTitle;
  final List<BookmarkEntry> bookmarks;
  final bool isFavorite;
  final List<String> collections;

  /// 在线漫画书源持久化信息（本地文件格式为 null）。
  final String? remoteBookUrl;
  final String? sourceId;
  final String sourceName;
  final String? remoteCoverUrl;
  final Map<String, String> remoteHeaders;

  /// Stable remote work identifier decoupled from volatile mirror domains (M1).
  final String? remoteWorkId;

  /// Confirmed historical remote URLs mapped to this bookId after domain/source rebind (M1).
  final List<String> urlAliases;

  /// Historical ReadingLocation revision hashes still accepted by ReaderSession (M1).
  final List<String> compatRevisions;

  /// Optional mapping from legacy chapter keys to stable internal chapter IDs (M1/M2).
  final Map<String, String> legacyChapterKeys;

  bool get isOnlineManga => format == BookFormat.onlineManga;

  Color get accentColor => Color(accentColorValue);

  BookItem copyWith({
    String? title,
    String? author,
    String? coverPath,
    DateTime? lastOpenedAt,
    double? progress,
    int? currentChapterIndex,
    int? currentPage,
    double? scrollFraction,
    bool clearScrollFraction = false,
    ReadingLocation? location,
    bool clearLocation = false,
    String? chapterTitle,
    List<BookmarkEntry>? bookmarks,
    bool? isFavorite,
    List<String>? collections,
    String? remoteBookUrl,
    String? sourceId,
    String? sourceName,
    String? remoteCoverUrl,
    Map<String, String>? remoteHeaders,
    String? remoteWorkId,
    List<String>? urlAliases,
    List<String>? compatRevisions,
    Map<String, String>? legacyChapterKeys,
  }) {
    return BookItem(
      id: id,
      fileHash: fileHash,
      title: title ?? this.title,
      author: author ?? this.author,
      format: format,
      filePath: filePath,
      coverPath: coverPath ?? this.coverPath,
      fileSize: fileSize,
      accentColorValue: accentColorValue,
      addedAt: addedAt,
      lastOpenedAt: lastOpenedAt ?? this.lastOpenedAt,
      progress: progress ?? this.progress,
      currentChapterIndex: currentChapterIndex ?? this.currentChapterIndex,
      currentPage: currentPage ?? this.currentPage,
      location: clearLocation ? null : location ?? this.location,
      scrollFraction: clearScrollFraction
          ? null
          : scrollFraction ?? this.scrollFraction,
      chapterTitle: chapterTitle ?? this.chapterTitle,
      bookmarks: bookmarks ?? this.bookmarks,
      isFavorite: isFavorite ?? this.isFavorite,
      collections: collections ?? this.collections,
      remoteBookUrl: remoteBookUrl ?? this.remoteBookUrl,
      sourceId: sourceId ?? this.sourceId,
      sourceName: sourceName ?? this.sourceName,
      remoteCoverUrl: remoteCoverUrl ?? this.remoteCoverUrl,
      remoteHeaders: remoteHeaders ?? this.remoteHeaders,
      remoteWorkId: remoteWorkId ?? this.remoteWorkId,
      urlAliases: urlAliases ?? this.urlAliases,
      compatRevisions: compatRevisions ?? this.compatRevisions,
      legacyChapterKeys: legacyChapterKeys ?? this.legacyChapterKeys,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'fileHash': fileHash,
    'title': title,
    'author': author,
    'format': format.id,
    'filePath': filePath,
    'coverPath': coverPath,
    'fileSize': fileSize,
    'accentColorValue': accentColorValue,
    'addedAt': addedAt.toIso8601String(),
    'lastOpenedAt': lastOpenedAt?.toIso8601String(),
    'progress': progress,
    'currentChapterIndex': currentChapterIndex,
    'currentPage': currentPage,
    if (location != null) 'location': location!.toJson(),
    if (scrollFraction != null) 'scrollFraction': scrollFraction,
    'chapterTitle': chapterTitle,
    'bookmarks': bookmarks.map((b) => b.toJson()).toList(),
    'isFavorite': isFavorite,
    'collections': collections,
    'remoteBookUrl': remoteBookUrl,
    'sourceId': sourceId,
    'sourceName': sourceName,
    'remoteCoverUrl': remoteCoverUrl,
    'remoteHeaders': remoteHeaders,
    if (remoteWorkId != null && remoteWorkId!.isNotEmpty)
      'remoteWorkId': remoteWorkId,
    if (urlAliases.isNotEmpty) 'urlAliases': urlAliases,
    if (compatRevisions.isNotEmpty) 'compatRevisions': compatRevisions,
    if (legacyChapterKeys.isNotEmpty) 'legacyChapterKeys': legacyChapterKeys,
  };

  factory BookItem.fromJson(Map<String, dynamic> json) => BookItem(
    id: json['id'] as String? ?? '',
    fileHash: json['fileHash'] as String? ?? '',
    title: json['title'] as String? ?? '未命名书籍',
    author: json['author'] as String? ?? '未知作者',
    format: BookFormat.fromId(json['format'] as String?),
    filePath: json['filePath'] as String? ?? '',
    coverPath: json['coverPath'] as String?,
    fileSize: (json['fileSize'] as num?)?.toInt() ?? 0,
    accentColorValue: (json['accentColorValue'] as num?)?.toInt() ?? 0xFF1A73E8,
    addedAt:
        DateTime.tryParse(json['addedAt'] as String? ?? '') ?? DateTime.now(),
    lastOpenedAt: json['lastOpenedAt'] != null
        ? DateTime.tryParse(json['lastOpenedAt'] as String)
        : null,
    progress: (json['progress'] as num?)?.toDouble() ?? 0.0,
    currentChapterIndex: (json['currentChapterIndex'] as num?)?.toInt() ?? 0,
    location: ReadingLocation.parse(json['location']),
    scrollFraction: (json['scrollFraction'] as num?)?.toDouble(),
    currentPage: (json['currentPage'] as num?)?.toInt() ?? 1,
    chapterTitle: json['chapterTitle'] as String? ?? '',
    bookmarks: (json['bookmarks'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(BookmarkEntry.fromJson)
        .toList(),
    isFavorite: json['isFavorite'] as bool? ?? false,
    collections: (json['collections'] as List<dynamic>? ?? const [])
        .whereType<String>()
        .toList(),
    remoteBookUrl: json['remoteBookUrl'] as String?,
    sourceId: json['sourceId'] as String?,
    sourceName: json['sourceName'] as String? ?? '',
    remoteCoverUrl: json['remoteCoverUrl'] as String?,
    remoteHeaders: (json['remoteHeaders'] is Map)
        ? (json['remoteHeaders'] as Map).map(
            (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
          )
        : const {},
    remoteWorkId: (json['remoteWorkId'] as String?)?.trim().isNotEmpty == true
        ? (json['remoteWorkId'] as String).trim()
        : null,
    urlAliases: (json['urlAliases'] as List<dynamic>? ?? const [])
        .whereType<String>()
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false),
    compatRevisions: (json['compatRevisions'] as List<dynamic>? ?? const [])
        .whereType<String>()
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false),
    legacyChapterKeys: (json['legacyChapterKeys'] is Map)
        ? (json['legacyChapterKeys'] as Map).map(
            (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
          )
        : const {},
  );
}

@immutable
class ReaderSettings {
  const ReaderSettings({
    this.darkMode = false,
    this.accentSeedId = 'blue',
    this.customBackgroundPath,
    this.customAccentColorValue,
    this.wallpaperPalette = const [],
    this.backgroundOpacity = 0.48,
    this.backgroundBlur = 2.5,
    this.autoThemeFromWallpaper = true,
    this.paperPresetId = 'kraft',
    this.brightness = 0.95,
    this.warmLight = false,
    this.fontSize = 18.0,
    this.lineHeight = 1.85,
    this.useSerifFont = true,
    this.twoColumnDesktop = false,
    this.pageTurnMode = PageTurnMode.curl,
    this.comicLayout = ComicLayoutMode.doublePage,
    this.comicRtl = true,
    this.comicApplyPaperTint = false,
    this.defaultUserAgent = '',
    this.shelfSortMode = BookSortMode.addedNewest,
    this.comicSortMode = BookSortMode.addedNewest,
    this.autoCheckUpdates = true,
    this.ignoredUpdateTag = '',
  });

  final bool darkMode;
  final String accentSeedId;
  final String? customBackgroundPath;
  final int? customAccentColorValue;
  final List<int> wallpaperPalette;
  final double backgroundOpacity;
  final double backgroundBlur;
  final bool autoThemeFromWallpaper;
  final String paperPresetId;
  final double brightness;
  final bool warmLight;
  final double fontSize;
  final double lineHeight;
  final bool useSerifFont;
  final bool twoColumnDesktop;
  final PageTurnMode pageTurnMode;
  final ComicLayoutMode comicLayout;
  final bool comicRtl;
  final bool comicApplyPaperTint;
  final String defaultUserAgent;
  final BookSortMode shelfSortMode;
  final BookSortMode comicSortMode;
  final bool autoCheckUpdates;
  final String ignoredUpdateTag;

  bool get hasCustomWallpaper =>
      customBackgroundPath != null && customBackgroundPath!.trim().isNotEmpty;

  bool get hasCustomDefaultUserAgent => defaultUserAgent.trim().isNotEmpty;

  ReaderSettings copyWith({
    bool? darkMode,
    String? accentSeedId,
    String? customBackgroundPath,
    bool clearCustomBackground = false,
    int? customAccentColorValue,
    bool clearCustomAccentColor = false,
    List<int>? wallpaperPalette,
    double? backgroundOpacity,
    double? backgroundBlur,
    bool? autoThemeFromWallpaper,
    String? paperPresetId,
    double? brightness,
    bool? warmLight,
    double? fontSize,
    double? lineHeight,
    bool? useSerifFont,
    bool? twoColumnDesktop,
    PageTurnMode? pageTurnMode,
    ComicLayoutMode? comicLayout,
    bool? comicRtl,
    bool? comicApplyPaperTint,
    String? defaultUserAgent,
    BookSortMode? shelfSortMode,
    BookSortMode? comicSortMode,
    bool? autoCheckUpdates,
    String? ignoredUpdateTag,
  }) {
    return ReaderSettings(
      darkMode: darkMode ?? this.darkMode,
      accentSeedId: accentSeedId ?? this.accentSeedId,
      customBackgroundPath: clearCustomBackground
          ? null
          : (customBackgroundPath ?? this.customBackgroundPath),
      customAccentColorValue: clearCustomAccentColor
          ? null
          : (customAccentColorValue ?? this.customAccentColorValue),
      wallpaperPalette: wallpaperPalette ?? this.wallpaperPalette,
      backgroundOpacity: backgroundOpacity ?? this.backgroundOpacity,
      backgroundBlur: backgroundBlur ?? this.backgroundBlur,
      autoThemeFromWallpaper:
          autoThemeFromWallpaper ?? this.autoThemeFromWallpaper,
      paperPresetId: paperPresetId ?? this.paperPresetId,
      brightness: brightness ?? this.brightness,
      warmLight: warmLight ?? this.warmLight,
      fontSize: fontSize ?? this.fontSize,
      lineHeight: lineHeight ?? this.lineHeight,
      useSerifFont: useSerifFont ?? this.useSerifFont,
      twoColumnDesktop: twoColumnDesktop ?? this.twoColumnDesktop,
      pageTurnMode: pageTurnMode ?? this.pageTurnMode,
      comicLayout: comicLayout ?? this.comicLayout,
      comicRtl: comicRtl ?? this.comicRtl,
      comicApplyPaperTint: comicApplyPaperTint ?? this.comicApplyPaperTint,
      defaultUserAgent: defaultUserAgent ?? this.defaultUserAgent,
      shelfSortMode: shelfSortMode ?? this.shelfSortMode,
      comicSortMode: comicSortMode ?? this.comicSortMode,
      autoCheckUpdates: autoCheckUpdates ?? this.autoCheckUpdates,
      ignoredUpdateTag: ignoredUpdateTag ?? this.ignoredUpdateTag,
    );
  }

  Map<String, dynamic> toJson() => {
    'darkMode': darkMode,
    'accentSeedId': accentSeedId,
    'customBackgroundPath': customBackgroundPath,
    'customAccentColorValue': customAccentColorValue,
    'wallpaperPalette': wallpaperPalette,
    'backgroundOpacity': backgroundOpacity,
    'backgroundBlur': backgroundBlur,
    'autoThemeFromWallpaper': autoThemeFromWallpaper,
    'paperPresetId': paperPresetId,
    'brightness': brightness,
    'warmLight': warmLight,
    'fontSize': fontSize,
    'lineHeight': lineHeight,
    'useSerifFont': useSerifFont,
    'twoColumnDesktop': twoColumnDesktop,
    'pageTurnMode': pageTurnMode.id,
    'comicLayout': comicLayout.id,
    'comicRtl': comicRtl,
    'comicApplyPaperTint': comicApplyPaperTint,
    'defaultUserAgent': defaultUserAgent,
    'shelfSortMode': shelfSortMode.id,
    'comicSortMode': comicSortMode.id,
    'autoCheckUpdates': autoCheckUpdates,
    'ignoredUpdateTag': ignoredUpdateTag,
  };

  factory ReaderSettings.fromJson(Map<String, dynamic> json) => ReaderSettings(
    darkMode: json['darkMode'] as bool? ?? false,
    accentSeedId: json['accentSeedId'] as String? ?? 'blue',
    customBackgroundPath: json['customBackgroundPath'] as String?,
    customAccentColorValue: (json['customAccentColorValue'] as num?)?.toInt(),
    wallpaperPalette: (json['wallpaperPalette'] as List<dynamic>? ?? const [])
        .whereType<num>()
        .map((e) => e.toInt())
        .toList(),
    backgroundOpacity: ((json['backgroundOpacity'] as num?)?.toDouble() ?? 0.48)
        .clamp(0.15, 0.85),
    backgroundBlur: ((json['backgroundBlur'] as num?)?.toDouble() ?? 2.5).clamp(
      0.0,
      18.0,
    ),
    autoThemeFromWallpaper: json['autoThemeFromWallpaper'] as bool? ?? true,
    paperPresetId: json['paperPresetId'] as String? ?? 'kraft',
    brightness: (json['brightness'] as num?)?.toDouble() ?? 0.95,
    warmLight: json['warmLight'] as bool? ?? false,
    fontSize: (json['fontSize'] as num?)?.toDouble() ?? 18.0,
    lineHeight: (json['lineHeight'] as num?)?.toDouble() ?? 1.85,
    useSerifFont: json['useSerifFont'] as bool? ?? true,
    twoColumnDesktop: json['twoColumnDesktop'] as bool? ?? false,
    pageTurnMode: PageTurnMode.fromId(json['pageTurnMode'] as String?),
    comicLayout: ComicLayoutMode.fromId(json['comicLayout'] as String?),
    comicRtl: json['comicRtl'] as bool? ?? true,
    comicApplyPaperTint: json['comicApplyPaperTint'] as bool? ?? false,
    defaultUserAgent: (json['defaultUserAgent'] as String?)?.trim() ?? '',
    shelfSortMode: BookSortMode.fromId(json['shelfSortMode'] as String?),
    comicSortMode: BookSortMode.fromId(json['comicSortMode'] as String?),
    autoCheckUpdates: json['autoCheckUpdates'] as bool? ?? true,
    ignoredUpdateTag: (json['ignoredUpdateTag'] as String?)?.trim() ?? '',
  );
}
