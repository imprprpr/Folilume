import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:charset/charset.dart';
import 'package:flutter/foundation.dart';

import '../../features/reader/text_position.dart';
import '../models/book.dart';
import '../storage/safe_index.dart';
import 'book_content.dart';
import 'document_parsers.dart';
import 'epub_parser.dart';
import 'mobi_azw_parser.dart';
import 'txt_fb2_parser.dart';

/// Declares how a book format supports metadata extraction, random-access
/// chapter loading, and full-text reading.
enum FormatReadCapability {
  /// Supports indexing TOC/offsets and loading individual chapters on demand.
  randomChapterRead,

  /// Requires full-document parse once, then serves chapters through a bounded cache.
  fullParseWithCache,

  /// Handled by a dedicated comic/PDF/online reader rather than reflowable text.
  dedicatedReader,
}

@immutable
class ChapterDescriptor {
  const ChapterDescriptor({
    required this.index,
    required this.title,
    this.resourceKey,
    this.byteStart,
    this.byteEnd,
  });

  final int index;
  final String title;
  final String? resourceKey;
  final int? byteStart;
  final int? byteEnd;
}

typedef LazySearchHit = ({TextHit hit, String chapterTitle, String snippet});

class SearchCancelToken {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}

/// Unified per-chapter lazy reader abstraction for reflowable e-books.
/// Separates TOC/chapter index from chapter content and illustration loading.
abstract class LazyReflowableBook {
  LazyReflowableBook({
    required this.title,
    required this.author,
    required this.format,
    required this.capability,
    required List<ChapterDescriptor> toc,
    this.maxCachedChapters = 6,
  }) : toc = List<ChapterDescriptor>.unmodifiable(toc);

  final String title;
  final String author;
  final BookFormat format;
  final FormatReadCapability capability;
  final List<ChapterDescriptor> toc;
  final int maxCachedChapters;

  final LinkedHashMap<int, BookChapter> _lruCache =
      LinkedHashMap<int, BookChapter>();
  final Map<int, Future<BookChapter>> _inFlight = <int, Future<BookChapter>>{};
  int _chapterLoadCount = 0;
  bool _closed = false;

  int get chapterCount => toc.length;
  int get cachedChapterCount => _lruCache.length;
  int get chapterLoadCount => _chapterLoadCount;
  bool get isClosed => _closed;

  static FormatReadCapability capabilityOf(BookFormat format) {
    switch (format) {
      case BookFormat.epub:
      case BookFormat.txt:
        return FormatReadCapability.randomChapterRead;
      case BookFormat.mobi:
      case BookFormat.docx:
      case BookFormat.html:
      case BookFormat.markdown:
      case BookFormat.rtf:
      case BookFormat.fb2:
        return FormatReadCapability.fullParseWithCache;
      case BookFormat.pdf:
      case BookFormat.cbz:
      case BookFormat.cbt:
      case BookFormat.cbr:
      case BookFormat.cb7:
      case BookFormat.animatedMedia:
      case BookFormat.onlineManga:
        return FormatReadCapability.dedicatedReader;
    }
  }

  /// Opens a reflowable book file with the most memory-efficient strategy for
  /// its format.
  static Future<LazyReflowableBook> openFile({
    required String path,
    required BookFormat format,
    required String fallbackTitle,
    int maxCachedChapters = 6,
  }) async {
    switch (format) {
      case BookFormat.epub:
        final handle = await EpubParser.openLazyFile(
          path,
          fallbackTitle: fallbackTitle,
        );
        return _LazyEpubBook(
          handle: handle,
          maxCachedChapters: maxCachedChapters,
        );
      case BookFormat.txt:
        return compute(_openIndexedTxt, (
          path: path,
          title: fallbackTitle,
          limit: maxCachedChapters,
        ));
      case BookFormat.mobi:
      case BookFormat.docx:
      case BookFormat.html:
      case BookFormat.markdown:
      case BookFormat.rtf:
      case BookFormat.fb2:
        final parsed = await compute(_parseEagerReflowableTask, (
          path: path,
          format: format,
          fallbackTitle: fallbackTitle,
        ));
        return _EagerLazyBook(
          parsed: parsed,
          format: format,
          maxCachedChapters: maxCachedChapters,
        );
      case BookFormat.pdf:
      case BookFormat.cbz:
      case BookFormat.cbt:
      case BookFormat.cbr:
      case BookFormat.cb7:
      case BookFormat.animatedMedia:
      case BookFormat.onlineManga:
        throw UnsupportedError('非流式阅读格式：${format.id}');
    }
  }

  BookChapter? getCachedChapter(int index) {
    final hit = _lruCache.remove(index);
    if (hit != null) {
      _lruCache[index] = hit;
    }
    return hit;
  }

  /// Loads chapter [index] on demand, coalescing concurrent loads and bounding
  /// resident chapter count to [maxCachedChapters].
  Future<BookChapter> loadChapter(int index) async {
    if (_closed) {
      throw StateError('书籍阅读句柄已关闭');
    }
    if (index < 0 || index >= toc.length) {
      throw RangeError.index(index, toc, 'index');
    }
    final cached = getCachedChapter(index);
    if (cached != null) return cached;

    final existing = _inFlight[index];
    if (existing != null) return existing;

    final completer = Completer<BookChapter>();
    _inFlight[index] = completer.future;
    try {
      final chapter = await _readChapterFromSource(index);
      _chapterLoadCount++;
      if (!_closed) {
        _putCache(index, chapter);
      }
      completer.complete(chapter);
      return chapter;
    } catch (e, st) {
      completer.completeError(e, st);
      rethrow;
    } finally {
      _inFlight.remove(index);
    }
  }

  void _putCache(int index, BookChapter chapter) {
    _lruCache.remove(index);
    _lruCache[index] = chapter;
    while (_lruCache.length > maxCachedChapters) {
      _lruCache.remove(_lruCache.keys.first);
    }
  }

  /// Prefetches immediate neighbor chapters (±[radius]) with stale cancellation.
  Future<void> prefetchNeighbors(
    int centerIndex, {
    int radius = 1,
    bool Function()? isStale,
  }) async {
    if (_closed || toc.length <= 1) return;
    final targets = <int>[];
    for (var d = 1; d <= radius; d++) {
      if (centerIndex + d < toc.length) targets.add(centerIndex + d);
      if (centerIndex - d >= 0) targets.add(centerIndex - d);
    }
    for (final idx in targets) {
      if (_closed || (isStale != null && isStale())) return;
      if (_lruCache.containsKey(idx)) continue;
      try {
        await loadChapter(idx);
      } catch (_) {
        // Prefetch errors must not interrupt active reading.
      }
    }
  }

  /// Streams full-text search hits across ALL chapters (including uncached ones),
  /// yielding batches incrementally and honoring [token] cancellation.
  Stream<List<LazySearchHit>> searchAcrossChapters(
    String query, {
    SearchCancelToken? token,
    int batchSize = 10,
    int maxResults = 120,
  }) async* {
    final trimmed = query.trim();
    if (trimmed.isEmpty || _closed) return;
    final pattern = RegExp(
      RegExp.escape(trimmed),
      caseSensitive: false,
      unicode: true,
    );
    final posIndex = TextPositionIndex();
    var totalFound = 0;
    final batch = <LazySearchHit>[];

    for (var chIdx = 0; chIdx < toc.length; chIdx++) {
      if (_closed || (token != null && token.isCancelled)) return;
      final BookChapter chapter;
      final cached = _lruCache[chIdx];
      if (cached != null) {
        chapter = cached;
      } else {
        // Read directly without polluting hot reading LRU cache.
        chapter = await _readChapterFromSource(chIdx);
        _chapterLoadCount++;
      }
      if (_closed || (token != null && token.isCancelled)) return;

      for (var bIdx = 0; bIdx < chapter.blocks.length; bIdx++) {
        final text = chapter.blocks[bIdx].text;
        if (text.isEmpty) continue;
        for (final match in pattern.allMatches(text)) {
          final start = posIndex.boundary(text, match.start);
          final end = posIndex.boundary(text, match.end, roundUp: true);
          final snippetStart = posIndex.boundary(text, start - 16);
          final snippetEnd = posIndex.boundary(text, end + 34, roundUp: true);
          final snippet = '…${text.substring(snippetStart, snippetEnd)}…';
          batch.add((
            hit: (chapter: chIdx, block: bIdx, start: start, end: end),
            chapterTitle: chapter.title,
            snippet: snippet,
          ));
          totalFound++;
          if (batch.length >= batchSize) {
            yield List<LazySearchHit>.unmodifiable(batch);
            batch.clear();
          }
          if (totalFound >= maxResults) {
            if (batch.isNotEmpty) {
              yield List<LazySearchHit>.unmodifiable(batch);
            }
            return;
          }
        }
      }
      if (cached == null) {
        // Yield a microtask between uncached disk chapter reads so cancel
        // remains responsive without stalling FakeAsync widget tests.
        await Future<void>.microtask(() {});
      }
    }

    if (batch.isNotEmpty && !_closed && !(token?.isCancelled ?? false)) {
      yield List<LazySearchHit>.unmodifiable(batch);
    }
  }

  /// Evicts cached chapters except [keepIndex] under memory pressure.
  void evictExcept(int? keepIndex) {
    _lruCache.removeWhere((key, _) => key != keepIndex);
  }

  Future<BookChapter> _readChapterFromSource(int index);

  @mustCallSuper
  Future<void> close() async {
    _closed = true;
    _lruCache.clear();
    _inFlight.clear();
  }
}

class _LazyEpubBook extends LazyReflowableBook {
  _LazyEpubBook({required EpubLazyHandle handle, super.maxCachedChapters})
    : _handle = handle,
      super(
        title: handle.title,
        author: handle.author,
        format: BookFormat.epub,
        capability: FormatReadCapability.randomChapterRead,
        toc: List<ChapterDescriptor>.generate(
          handle.chapterCount,
          (i) => ChapterDescriptor(
            index: i,
            title: handle.chapterTitles[i],
            resourceKey: handle.chapterResourcePath(i),
          ),
        ),
      );

  final EpubLazyHandle _handle;

  @override
  Future<BookChapter> _readChapterFromSource(int index) async {
    return _handle.loadChapter(index);
  }

  @override
  Future<void> close() async {
    await super.close();
    await _handle.close();
  }
}

enum _TxtEncoding { utf8, utf8Bom, gbk, utf16 }

class _LazyTxtBook extends LazyReflowableBook {
  _LazyTxtBook._(
    this._filePath,
    this._baseDirectory,
    this._encoding, {
    required super.title,
    required super.toc,
    super.maxCachedChapters,
  }) : super(
         author: '本地文本',
         format: BookFormat.txt,
         capability: FormatReadCapability.randomChapterRead,
       );

  final String _filePath;
  final String _baseDirectory;
  final _TxtEncoding _encoding;
  late final SerialQueue _ioQueue = SerialQueue();
  RandomAccessFile? _raf;

  static Future<LazyReflowableBook> open({
    required String filePath,
    required String fallbackTitle,
    int maxCachedChapters = 6,
  }) async {
    final file = File(filePath);
    final fileLen = await file.length();
    if (fileLen == 0) {
      return _EagerLazyBook(
        parsed: TxtParser.parse(Uint8List(0), fallbackTitle: fallbackTitle),
        format: BookFormat.txt,
        maxCachedChapters: maxCachedChapters,
      );
    }

    // Probe encoding from first 64 KB without reading the entire file.
    final probeLen = fileLen < 65536 ? fileLen : 65536;
    final raf = await file.open();
    final Uint8List probe;
    try {
      probe = await raf.read(probeLen);
    } finally {
      await raf.close();
    }

    final encoding = _detectEncoding(probe);
    if (encoding == _TxtEncoding.utf16) {
      // UTF-16 is not ASCII-newline byte-aligned; use eager parser fallback.
      final bytes = await file.readAsBytes();
      return _EagerLazyBook(
        parsed: TxtParser.parse(
          bytes,
          fallbackTitle: fallbackTitle,
          baseDirectory: file.parent.path,
        ),
        format: BookFormat.txt,
        maxCachedChapters: maxCachedChapters,
      );
    }

    // Stream file in chunks to build exact byte-offset chapter ranges.
    final startOffset = encoding == _TxtEncoding.utf8Bom ? 3 : 0;
    final chapters = <ChapterDescriptor>[];
    var currentStart = startOffset;
    var currentTitle = '引子 / 正文';
    var currentHasContent = false;

    // Also track non-empty line start offsets in case there is only 1 chapter
    // with > 180 blocks and we need the 120-block chunking parity with TxtParser.
    final singleChapterLineStarts = <int>[];

    final lineBuf = BytesBuilder(copy: false);
    var lineStartOffset = startOffset;
    var cursor = startOffset;

    void processLine(Uint8List rawBytes, int thisLineStart) {
      final decoded = _decodeLine(rawBytes, encoding);
      final cleaned = NovelTextNormalizer.cleanParagraph(decoded);
      if (cleaned.isEmpty) return;

      if (chapters.isEmpty) singleChapterLineStarts.add(thisLineStart);
      if (TxtParser.isChapterHeading(cleaned)) {
        if (currentHasContent) {
          chapters.add(
            ChapterDescriptor(
              index: chapters.length,
              title: currentTitle,
              byteStart: currentStart,
              byteEnd: thisLineStart,
            ),
          );
        }
        currentStart = thisLineStart;
        currentTitle = cleaned;
        currentHasContent = true;
      } else {
        if (!currentHasContent) {
          currentStart = thisLineStart;
          currentHasContent = true;
        }
      }
    }

    await for (final chunk in file.openRead(startOffset)) {
      var i = 0;
      while (i < chunk.length) {
        var nl = i;
        while (nl < chunk.length && chunk[nl] != 10 && chunk[nl] != 13) {
          nl++;
        }
        if (nl == chunk.length) nl = -1;
        if (nl < 0) {
          lineBuf.add(chunk.sublist(i));
          cursor += chunk.length - i;
          break;
        }
        if (nl > i) {
          lineBuf.add(chunk.sublist(i, nl));
        }
        cursor += (nl - i) + 1;
        final rawLine = lineBuf.takeBytes();
        processLine(rawLine, lineStartOffset);
        lineStartOffset = cursor;
        i = nl + 1;
      }
    }
    if (lineBuf.isNotEmpty) {
      processLine(lineBuf.takeBytes(), lineStartOffset);
    }
    if (currentHasContent) {
      chapters.add(
        ChapterDescriptor(
          index: chapters.length,
          title: currentTitle,
          byteStart: currentStart,
          byteEnd: fileLen,
        ),
      );
    }

    // Match TxtParser's 120-block chunking for every single chapter, including a leading title.
    if (chapters.length == 1 && singleChapterLineStarts.length > 180) {
      const chunkSize = 120;
      final chunked = <ChapterDescriptor>[];
      for (var i = 0; i < singleChapterLineStarts.length; i += chunkSize) {
        final start = singleChapterLineStarts[i];
        final end = (i + chunkSize < singleChapterLineStarts.length)
            ? singleChapterLineStarts[i + chunkSize]
            : fileLen;
        chunked.add(
          ChapterDescriptor(
            index: chunked.length,
            title: '第 ${chunked.length + 1} 节',
            byteStart: start,
            byteEnd: end,
          ),
        );
      }
      return _LazyTxtBook._(
        filePath,
        file.parent.path,
        encoding,
        title: fallbackTitle,
        toc: chunked,
        maxCachedChapters: maxCachedChapters,
      );
    }

    if (chapters.isEmpty) {
      return _EagerLazyBook(
        parsed: TxtParser.parse(Uint8List(0), fallbackTitle: fallbackTitle),
        format: BookFormat.txt,
        maxCachedChapters: maxCachedChapters,
      );
    }

    return _LazyTxtBook._(
      filePath,
      file.parent.path,
      encoding,
      title: fallbackTitle,
      toc: chapters,
      maxCachedChapters: maxCachedChapters,
    );
  }

  static _TxtEncoding _detectEncoding(Uint8List probe) {
    if (probe.length >= 3 &&
        probe[0] == 0xEF &&
        probe[1] == 0xBB &&
        probe[2] == 0xBF) {
      return _TxtEncoding.utf8Bom;
    }
    if (probe.length >= 2 &&
        ((probe[0] == 0xFF && probe[1] == 0xFE) ||
            (probe[0] == 0xFE && probe[1] == 0xFF))) {
      return _TxtEncoding.utf16;
    }
    // Trim trailing partial UTF-8 multibyte sequence at probe boundary.
    var checkLen = probe.length;
    while (checkLen > 0 &&
        checkLen > probe.length - 4 &&
        (probe[checkLen - 1] & 0xC0) == 0x80) {
      checkLen--;
    }
    if (checkLen > 0 && (probe[checkLen - 1] & 0x80) != 0) {
      checkLen--;
    }
    try {
      utf8.decode(probe.sublist(0, checkLen), allowMalformed: false);
      return _TxtEncoding.utf8;
    } catch (_) {
      return _TxtEncoding.gbk;
    }
  }

  static String _decodeLine(Uint8List raw, _TxtEncoding encoding) {
    var end = raw.length;
    if (end > 0 && raw[end - 1] == 0x0D) end--;
    final slice = end == raw.length ? raw : raw.sublist(0, end);
    switch (encoding) {
      case _TxtEncoding.utf8:
      case _TxtEncoding.utf8Bom:
        return utf8.decode(slice, allowMalformed: true);
      case _TxtEncoding.gbk:
        try {
          return gbk.decode(slice);
        } catch (_) {
          return utf8.decode(slice, allowMalformed: true);
        }
      case _TxtEncoding.utf16:
        return utf16.decode(slice);
    }
  }

  @override
  Future<BookChapter> _readChapterFromSource(int index) {
    return _ioQueue.run(() async {
      if (isClosed) {
        throw StateError('书籍阅读句柄已关闭');
      }
      final desc = toc[index];
      final start = desc.byteStart ?? 0;
      final end = desc.byteEnd ?? start;
      final length = (end - start).clamp(0, 1 << 30);
      _raf ??= await File(_filePath).open();
      await _raf!.setPosition(start);
      final bytes = await _raf!.read(length);
      final decoded = _encoding == _TxtEncoding.gbk
          ? gbk.decode(bytes)
          : utf8.decode(bytes, allowMalformed: true);
      final lines = decoded
          .replaceAll('\r\n', '\n')
          .replaceAll('\r', '\n')
          .split('\n');
      final blocks = TxtParser.parseChapterLines(
        lines,
        baseDirectory: _baseDirectory,
        allowHeadingAtStart: true,
      );
      return BookChapter(index: index, title: desc.title, blocks: blocks);
    });
  }

  @override
  Future<void> close() async {
    await super.close();
    await _ioQueue.run(() async {
      final raf = _raf;
      _raf = null;
      if (raf != null) {
        await raf.close();
      }
    });
  }
}

class _EagerLazyBook extends LazyReflowableBook {
  _EagerLazyBook({
    required ParsedReflowableBook parsed,
    required super.format,
    super.maxCachedChapters,
  }) : _chapters = parsed.chapters,
       super(
         title: parsed.title,
         author: parsed.author,
         capability: FormatReadCapability.fullParseWithCache,
         toc: List<ChapterDescriptor>.generate(
           parsed.chapters.length,
           (i) => ChapterDescriptor(index: i, title: parsed.chapters[i].title),
         ),
       );

  final List<BookChapter> _chapters;

  @override
  BookChapter? getCachedChapter(int index) {
    if (index < 0 || index >= _chapters.length) return null;
    return _chapters[index];
  }

  @override
  Future<BookChapter> _readChapterFromSource(int index) async =>
      _chapters[index];
}

Future<ParsedReflowableBook> _parseEagerReflowableTask(
  ({String path, BookFormat format, String fallbackTitle}) args,
) async {
  final file = File(args.path);
  final bytes = await file.readAsBytes();
  final baseDir = file.parent.path;
  switch (args.format) {
    case BookFormat.mobi:
      return MobiAzwParser.parse(bytes, fallbackTitle: args.fallbackTitle);
    case BookFormat.docx:
      return DocxParser.parse(bytes, fallbackTitle: args.fallbackTitle);
    case BookFormat.html:
      return HtmlNovelParser.parse(
        bytes,
        fallbackTitle: args.fallbackTitle,
        baseDirectory: baseDir,
      );
    case BookFormat.markdown:
      return MarkdownParser.parse(
        bytes,
        fallbackTitle: args.fallbackTitle,
        baseDirectory: baseDir,
      );
    case BookFormat.rtf:
      return RtfParser.parse(bytes, fallbackTitle: args.fallbackTitle);
    case BookFormat.fb2:
      return Fb2Parser.parse(
        unwrapFb2Bytes(bytes),
        fallbackTitle: args.fallbackTitle,
      );
    case BookFormat.epub:
      return EpubParser.parse(bytes, fallbackTitle: args.fallbackTitle);
    case BookFormat.txt:
      return TxtParser.parse(
        bytes,
        fallbackTitle: args.fallbackTitle,
        baseDirectory: baseDir,
      );
    case BookFormat.pdf:
    case BookFormat.cbz:
    case BookFormat.cbt:
    case BookFormat.cbr:
    case BookFormat.cb7:
    case BookFormat.animatedMedia:
    case BookFormat.onlineManga:
      throw UnsupportedError('非流式格式');
  }
}

Future<LazyReflowableBook> _openIndexedTxt(
  ({String path, String title, int limit}) args,
) => _LazyTxtBook.open(
  filePath: args.path,
  fallbackTitle: args.title,
  maxCachedChapters: args.limit,
);
