import 'widgets/comic_viewport.dart';

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/manga/manga_follow.dart';
import '../../core/models/book.dart';
import '../../core/models/book_source.dart';
import '../../core/models/manga.dart';
import '../../core/motion/folilume_motion.dart';
import '../../core/offline/offline_download.dart';
import '../../core/platform/brightness_service.dart';
import '../../core/platform/media_save_service.dart';
import '../../core/sources/image_request_headers.dart';
import '../../core/sources/request_scheduler.dart';
import '../../core/sources/scoped_network_image.dart';
import '../../core/sources/source_identity.dart';
import '../../core/theme/paper_theme.dart';
import '../../core/storage/media_cache_budget.dart';
import '../discover/discover_providers.dart';
import '../library/library_providers.dart';
import '../manga/manga_follow_provider.dart';
import '../manga/offline_download_provider.dart';
import 'reader_session.dart';
import 'widgets/reader_control_panel.dart';

/// 在线阅读器：把网页书源解析出的章节图片直接渲染到阅读页。
/// 支持单页、双页、条漫、日漫右→左、纸质护眼滤镜与章节切换。
class OnlineMangaReaderScreen extends ConsumerStatefulWidget {
  const OnlineMangaReaderScreen({
    super.key,
    this.session,
    required this.book,
    this.initialChapterId,
    this.initialChapterKey,
  });

  final ReaderSession? session;
  final BookItem book;
  final String? initialChapterId;
  final String? initialChapterKey;

  @override
  ConsumerState<OnlineMangaReaderScreen> createState() =>
      _OnlineMangaReaderScreenState();
}

class _OnlineMangaReaderScreenState
    extends ConsumerState<OnlineMangaReaderScreen> {
  BookSource? _source;
  MangaBookInfo? _bookInfo;
  List<MangaChapter> _chapters = const [];
  List<MangaImage> _images = const [];
  int _chapterIndex = 0;
  int _pageIndex = 0;
  bool _loadingChapters = true;
  bool _loadingPages = false;
  String? _error;
  bool _showChrome = false;
  bool _savingImage = false;
  bool _downloadingChapter = false;
  bool _usingOfflineChapters = false;
  Map<String, OfflineChapterManifest> _offlineByChapterKey = const {};
  Map<String, OfflineAuthDecision> _offlineAuthDeniedByKey = const {};
  OfflineChapterManifest? _activeOfflineManifest;
  VoidCallback? _releaseOfflinePages;

  void _setActiveOfflineManifest(OfflineChapterManifest? manifest) {
    _releaseOfflinePages?.call();
    _releaseOfflinePages = null;
    _activeOfflineManifest = manifest;
    final vault = _offlineVaultPath;
    if (manifest == null || vault == null) return;
    final offline = p.join(vault, 'offline');
    final paths = manifest.pages
        .map((page) => p.normalize(p.join(vault, page.relativePath)))
        .where((path) => p.isWithin(offline, path));
    _releaseOfflinePages = MediaCacheBudget.hold(paths);
  }

  int _offlineRepairRevision = 0;
  String? _offlineVaultPath;
  MangaFollowRecord? _followRecord;
  ReaderChapterResolution? _pendingResolution;
  String? _chapterToast;
  Timer? _toastTimer;
  bool _boundaryJumpPending = false;
  final Set<int> _visitedPagesInChapter = <int>{};
  bool _suppressAutoReadOnJump = false;
  bool _chapterMarkedReadInSession = false;
  late PageController _pageController;
  ComicLayoutMode? _layout;
  double _imageOffset = 0;
  void _syncLayout(ComicLayoutMode layout) {
    if (_layout == layout) return;
    _layout = layout;
    final previous = _pageController;
    _pageController = PageController(
      initialPage: ComicViewport.slot(_pageIndex, layout),
      keepPage: false,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      previous.dispose();
    });
  }

  RequestToken? _chaptersToken;
  RequestToken? _pagesToken;
  int _chapterLoadGeneration = 0;

  late final ReaderSession _session =
      widget.session ??
      ReaderSession(widget.book, library: ref.read(libraryProvider.notifier));

  @override
  void initState() {
    super.initState();
    _pageIndex = _session.page;
    _imageOffset = _session.location?.fraction ?? 0;
    _pageController = PageController(initialPage: _pageIndex);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      BrightnessService.instance.applyReaderBrightness(
        ref.read(settingsProvider).brightness,
      );
    });
    _loadChapters();
  }

  @override
  void dispose() {
    _releaseOfflinePages?.call();
    _chaptersToken?.cancel(reason: 'leave_reader');
    _chaptersToken = null;
    _pagesToken?.cancel(reason: 'leave_reader');
    _pagesToken = null;
    _toastTimer?.cancel();
    _pageController.dispose();
    BrightnessService.instance.resetReaderBrightness();
    super.dispose();
  }

  Future<void> _saveCurrentOnlineImage() async {
    if (_savingImage || _images.isEmpty) return;
    final idx = _pageIndex.clamp(0, _images.length - 1);
    final img = _images[idx];
    if (!img.url.startsWith('offline://') &&
        ref.read(offlineDownloadProvider).blocksNetwork) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('当前处于离线模式，已禁止下载远程图片'),
        ),
      );
      return;
    }
    final chapterName =
        (_chapters.isNotEmpty && _chapterIndex < _chapters.length)
        ? _chapters[_chapterIndex].title
        : 'ch${_chapterIndex + 1}';
    setState(() => _savingImage = true);
    try {
      final req = _resolvePageImage(img);
      final res = await MediaSaveService.instance.downloadAndSaveOnlineImage(
        request: req,
        suggestedName:
            '${widget.book.title}_${chapterName}_p${(idx + 1).toString().padLeft(3, '0')}',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(res.message),
        ),
      );
    } finally {
      if (mounted) setState(() => _savingImage = false);
    }
  }

  void _showChapterToast(String message) {
    _toastTimer?.cancel();
    setState(() => _chapterToast = message);
    _toastTimer = Timer(const Duration(milliseconds: 1650), () {
      if (mounted) setState(() => _chapterToast = null);
    });
  }

  Future<void> _downloadCurrentChapterOffline() async {
    if (_downloadingChapter ||
        _chapters.isEmpty ||
        _chapterIndex < 0 ||
        _chapterIndex >= _chapters.length) {
      return;
    }
    if (!await ref
        .read(offlineDownloadProvider.notifier)
        .ensureNetworkAllowed()) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('当前处于离线模式，已禁止发起离线下载'),
        ),
      );
      return;
    }
    final chapter = _chapters[_chapterIndex];
    setState(() => _downloadingChapter = true);
    try {
      final res = await ref
          .read(offlineDownloadProvider.notifier)
          .downloadChapter(
            book: widget.book,
            chapter: chapter,
            orderIndex: _chapterIndex,
            totalBookChapters: _chapters.length,
            chapterKey: ReaderSession.key(
              chapter.url.isEmpty ? chapter.title : chapter.url,
            ),
          );
      if (!mounted) return;
      final resolver = ref.read(offlineReaderResolverProvider);
      final updatedOffline = await resolver.loadOfflineChapters(
        widget.book.id,
        includePartial: true,
      );
      if (!mounted) return;
      final nextByKey = <String, OfflineChapterManifest>{};
      for (final m in updatedOffline) {
        for (final k in m.allLookupKeys) {
          nextByKey[k] = m;
        }
      }
      _offlineByChapterKey = nextByKey;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(
            res.status == OfflineTaskStatus.completed
                ? '已离线保存《${chapter.title}》（${res.verifiedPages.length} 页）'
                : '离线下载状态：${res.status.label}${res.lastError != null ? ' · ${res.lastError}' : ''}',
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _downloadingChapter = false);
    }
  }

  Future<void> _loadChapters() async {
    final store = ref.read(libraryStoreProvider);
    final resolver = ref.read(offlineReaderResolverProvider);
    // H09: Always await independent offline preference hydration FIRST (fail-closed)
    // BEFORE deciding whether to touch remote sources -> 0 outbound calls on cold start!
    await ref.read(offlineDownloadProvider.notifier).prefReady;
    if (!mounted) return;
    final offlineOnly = ref.read(offlineDownloadProvider).blocksNetwork;
    List<OfflineChapterManifest> offlineChapters = const [];
    final deniedByKey = <String, OfflineAuthDecision>{};
    if (store.usesSeparatedProgress) {
      try {
        final followSnap = await ref.read(mangaFollowStoreProvider).load();
        if (!mounted) return;
        _followRecord = followSnap.records[widget.book.id];
      } catch (_) {
        _followRecord = ref.read(mangaFollowProvider).records[widget.book.id];
      }
      try {
        final allOffline = await resolver.loadOfflineChapters(
          widget.book.id,
          includePartial: true,
        );
        if (!mounted) return;
        final authAuthorized = <OfflineChapterManifest>[];
        final byKey = <String, OfflineChapterManifest>{};
        for (final m in allOffline) {
          final decision = resolver.checkReadAccess(m);
          if (decision.isAllowed) {
            authAuthorized.add(m);
            for (final k in m.allLookupKeys) {
              byKey[k] = m;
            }
          } else {
            for (final k in m.allLookupKeys) {
              deniedByKey[k] = decision;
            }
          }
        }
        offlineChapters = authAuthorized;
        _offlineByChapterKey = byKey;
        _offlineAuthDeniedByKey = deniedByKey;
        if (offlineChapters.isNotEmpty) {
          _offlineVaultPath = (await store.vaultDirectory()).path;
        }
      } catch (_) {
        offlineChapters = const [];
        _offlineByChapterKey = const {};
        _offlineAuthDeniedByKey = const {};
      }
    }

    Future<bool> openOfflineFallback() async {
      if (offlineChapters.isEmpty) {
        if (deniedByKey.isNotEmpty) {
          setState(() {
            _loadingChapters = false;
            _error = deniedByKey.values.first.reason;
          });
          return true;
        }
        return false;
      }
      final chapters = offlineChapters
          .map(
            (m) => MangaChapter(
              id: m.chapterId,
              title: m.chapterTitle,
              url: m.chapterUrl,
            ),
          )
          .toList(growable: false);
      final saved = _session.location;
      final savedKey = saved?.chapterKey.trim() ?? '';
      final expId = widget.initialChapterId?.trim() ?? '';
      final expKey = widget.initialChapterKey?.trim() ?? '';

      // H11: Strictly resolve offline target; NEVER silently jump to C09 or
      // overwrite saved location when an explicit chapter/bookmark is missing!
      final offlineRes = resolver.resolveOfflineChapterTarget(
        offlineChapters,
        explicitChapterId: expId,
        explicitChapterKey: expKey,
        savedChapterKey: savedKey,
        fallbackIndex: _session.chapter,
        followRecord: _followRecord,
        legacyChapterKeys: widget.book.legacyChapterKeys,
      );

      if (offlineRes.kind == OfflineChapterResolutionKind.missingLocally ||
          offlineRes.chapterIndex == null) {
        setState(() {
          _chapters = chapters;
          _usingOfflineChapters = true;
          _loadingChapters = false;
          _pendingResolution = const ReaderChapterResolution(
            kind: ReaderChapterResolutionKind.missingOffline,
            preservesSavedPosition: false,
          );
          _error = null;
        });
        return true;
      }

      final target = offlineRes.chapterIndex!;
      final preservesSavedPos = offlineRes.preservesSavedPosition;
      final targetPage = preservesSavedPos ? _session.page : 0;
      setState(() {
        _chapters = chapters;
        _chapterIndex = target;
        _usingOfflineChapters = true;
        _loadingChapters = false;
        _pendingResolution = null;
        _error = null;
      });
      await _loadChapter(
        target,
        targetPage: targetPage,
        fraction: preservesSavedPos
            ? (saved?.fraction ?? _session.fraction ?? 0)
            : 0,
      );
      return true;
    }

    // Strict offline mode: NEVER issue any network call!
    if (offlineOnly) {
      if (await openOfflineFallback()) return;
      if (!mounted) return;
      setState(() {
        _loadingChapters = false;
        _error = '当前处于离线模式，且本书暂无已下载章节';
      });
      return;
    }

    final sourceId = widget.book.sourceId;
    final bookUrl = widget.book.remoteBookUrl;
    if (sourceId == null || bookUrl == null || bookUrl.isEmpty) {
      if (await openOfflineFallback()) return;
      if (!mounted) return;
      setState(() {
        _loadingChapters = false;
        _error = '该书目缺少在线漫画书源信息';
      });
      return;
    }

    final loaded = await ref.read(bookSourcesProvider.notifier).ready;
    if (!mounted) return;
    if (!loaded) {
      if (await openOfflineFallback()) return;
      setState(() {
        _loadingChapters = false;
        _error = '书源读取失败，请检查本地存储后重试';
      });
      return;
    }
    final sources = ref.read(bookSourcesProvider);
    var resolvedSourceId = sourceId;
    if (store.usesSeparatedProgress) {
      try {
        final aliasMap = await SourceIdentityStore(store).load();
        final mapped = aliasMap.resolve(sourceId);
        if (mapped.isNotEmpty) resolvedSourceId = mapped;
      } catch (_) {}
    }
    final source = sources.cast<BookSource?>().firstWhere(
      (s) =>
          s != null &&
          (s.id == resolvedSourceId ||
              s.id == sourceId ||
              s.legacyIds.contains(sourceId)),
      orElse: () => null,
    );
    if (source == null) {
      if (await openOfflineFallback()) return;
      if (!mounted) return;
      setState(() {
        _loadingChapters = false;
        _error = '原书源已被删除，请在“发现”中重新添加书源或重绑书源';
      });
      return;
    }
    _source = source;
    final startSessionRev =
        ref.read(sourceSessionRevisionsProvider)[source.id] ?? 0;
    _chaptersToken?.cancel(reason: 'reload_chapters');
    final token = RequestToken(
      timeout: const Duration(seconds: 30),
      groupId: 'source_${source.id}',
    );
    _chaptersToken = token;

    try {
      final engine = ref.read(mangaSourceEngineProvider);
      MangaBookInfo info;
      try {
        info = await engine.bookInfo(
          source,
          bookUrl,
          token: token.createChild(
            suffix: 'info',
            maxTimeout: const Duration(seconds: 15),
          ),
          priority: RequestPriority.interactive,
        );
      } on RequestCancelledException {
        rethrow;
      } catch (_) {
        info = MangaBookInfo(
          title: widget.book.title,
          author: widget.book.author,
          bookUrl: bookUrl,
          tocUrl: bookUrl,
        );
      }
      final chapters = await engine.chapters(
        source,
        bookUrl,
        book: info.toMap(),
        token: token.createChild(
          suffix: 'toc',
          maxTimeout: const Duration(seconds: 25),
        ),
        priority: RequestPriority.interactive,
      );
      if (!mounted ||
          token.isCancelled ||
          (ref.read(sourceSessionRevisionsProvider)[source.id] ?? 0) !=
              startSessionRev) {
        return;
      }
      if (chapters.isEmpty) {
        setState(() {
          _loadingChapters = false;
          _error = '未解析到章节，请检查书源的 ruleToc.chapterList';
        });
        return;
      }
      final saved = _session.location;
      final resolution = ChapterIdentityResolver.resolve(
        liveChapters: chapters,
        followRecord: _followRecord,
        savedChapterKey: saved?.chapterKey,
        fallbackIndex: _session.chapter,
        bookLegacyChapterKeys: widget.book.legacyChapterKeys,
        explicitChapterId: widget.initialChapterId,
        explicitChapterKey: widget.initialChapterKey,
        isBookmarkTarget: _session.target != null,
      );

      // H11: On removed or ambiguous chapter, NEVER silently jump to an adjacent
      // chapter (e.g. C10) and NEVER overwrite saved ReadingLocation!
      if (resolution.kind == ReaderChapterResolutionKind.removedBySource ||
          resolution.kind == ReaderChapterResolutionKind.ambiguous) {
        setState(() {
          _bookInfo = info;
          _chapters = chapters;
          _loadingChapters = false;
          _pendingResolution = resolution;
          _error = null;
        });
        return;
      }

      if (resolution.legacyKeyUpdates.isNotEmpty) {
        ref
            .read(libraryProvider.notifier)
            .mergeLegacyChapterKeys(widget.book.id, resolution.legacyKeyUpdates)
            .ignore();
      }

      final target = (resolution.chapterIndex ?? _session.chapter)
          .clamp(0, chapters.length - 1)
          .toInt();
      final targetPage = resolution.preservesSavedPosition ? _session.page : 0;
      final targetFraction = resolution.preservesSavedPosition
          ? (saved?.fraction ?? _session.fraction ?? 0)
          : 0.0;
      setState(() {
        _bookInfo = info;
        _chapters = chapters;
        _chapterIndex = target;
        _loadingChapters = false;
        _pendingResolution = null;
      });
      await _loadChapter(
        target,
        targetPage: targetPage,
        fraction: targetFraction,
      );
    } on RequestCancelledException {
      return;
    } catch (e) {
      if (!mounted || token.isCancelled) return;
      if (await openOfflineFallback()) return;
      setState(() {
        _loadingChapters = false;
        _error = '加载漫画目录失败：$e';
      });
    } finally {
      if (identical(_chaptersToken, token)) {
        _chaptersToken = null;
      }
    }
  }

  Future<void> _loadChapter(
    int index, {
    int targetPage = 0,
    double fraction = 0,
    bool startAtLastPage = false,
  }) async {
    if (_chapters.isEmpty) return;
    final safeIndex = index.clamp(0, _chapters.length - 1).toInt();
    final chapter = _chapters[safeIndex];
    final chapterKey = ReaderSession.key(
      chapter.url.isEmpty ? chapter.title : chapter.url,
    );
    final canonKey = chapter.url.isNotEmpty
        ? ReaderSession.key(SourceIdentity.normalizeChapterUrl(chapter.url))
        : '';
    final offlineManifest =
        _offlineByChapterKey[chapterKey] ??
        (canonKey.isNotEmpty ? _offlineByChapterKey[canonKey] : null) ??
        (chapter.id != null ? _offlineByChapterKey[chapter.id!] : null);
    final deniedOffline =
        _offlineAuthDeniedByKey[chapterKey] ??
        (canonKey.isNotEmpty ? _offlineAuthDeniedByKey[canonKey] : null) ??
        (chapter.id != null ? _offlineAuthDeniedByKey[chapter.id!] : null);
    if (offlineManifest != null && _offlineVaultPath != null) {
      final access = ref
          .read(offlineReaderResolverProvider)
          .checkReadAccess(offlineManifest);
      if (!access.isAllowed) {
        setState(() {
          _loadingPages = false;
          _setActiveOfflineManifest(null);
          _images = const [];
          _error = access.reason;
        });
        return;
      }
      final byPage = {
        for (final page in offlineManifest.pages) page.pageIndex: page,
      };
      final offlineImages = List.generate(offlineManifest.totalPages, (index) {
        final path = byPage[index]?.relativePath;
        return MangaImage(
          url: path == null
              ? 'offline://missing'
              : 'offline://${p.join(_offlineVaultPath!, path)}',
        );
      }, growable: false);
      if (offlineImages.isNotEmpty) {
        final desiredPage = startAtLastPage
            ? (offlineImages.length - 1)
            : targetPage;
        final safePage = desiredPage.clamp(0, offlineImages.length - 1).toInt();
        _layout = null;
        _imageOffset = fraction;
        _visitedPagesInChapter
          ..clear()
          ..add(safePage);
        _suppressAutoReadOnJump = false;
        _chapterMarkedReadInSession = false;
        setState(() {
          _chapterIndex = safeIndex;
          _setActiveOfflineManifest(offlineManifest);
          _images = offlineImages;
          _pageIndex = safePage;
          _loadingPages = false;
          _pendingResolution = null;
          _error = null;
        });
        _saveProgress(safePage);
        // M02: Opening a chapter marks `reading` (never downgrades `read`).
        if (_followRecord != null && _followRecord!.following) {
          ref
              .read(mangaFollowProvider.notifier)
              .markChapterOpenedByChapter(widget.book.id, chapter)
              .ignore();
        }
        return;
      }
    }
    _setActiveOfflineManifest(null);
    if (ref.read(offlineDownloadProvider).blocksNetwork) {
      setState(() {
        _loadingPages = false;
        _error = deniedOffline?.reason ?? '当前处于离线模式，本章尚未离线下载';
      });
      return;
    }
    final source = _source;
    if (source == null) {
      setState(() {
        _loadingPages = false;
        _error = deniedOffline?.reason ?? '本章暂无离线副本，且当前无法连接原书源';
      });
      return;
    }
    final gen = ++_chapterLoadGeneration;
    final startSessionRev =
        ref.read(sourceSessionRevisionsProvider)[source.id] ?? 0;
    _pagesToken?.cancel(reason: 'chapter_switched');
    final token = RequestToken(
      timeout: const Duration(seconds: 30),
      groupId: 'source_${source.id}',
    );
    _pagesToken = token;

    setState(() {
      _loadingPages = true;
      _error = null;
      _pendingResolution = null;
      _images = const [];
      _chapterIndex = safeIndex;
      _pageIndex = 0;
      _boundaryJumpPending = false;
    });

    try {
      final engine = ref.read(mangaSourceEngineProvider);
      final bundle = await engine.pages(
        source,
        chapter.url,
        book:
            _bookInfo?.toMap() ??
            <String, dynamic>{
              'title': widget.book.title,
              'author': widget.book.author,
              'bookUrl': widget.book.remoteBookUrl ?? '',
            },
        chapter: chapter.toMap(),
        token: token,
        priority: RequestPriority.interactive,
      );
      if (!mounted ||
          gen != _chapterLoadGeneration ||
          token.isCancelled ||
          (ref.read(sourceSessionRevisionsProvider)[source.id] ?? 0) !=
              startSessionRev) {
        return;
      }
      if (bundle.images.isEmpty) {
        setState(() {
          _loadingPages = false;
          _images = const [];
          _error = '本章未解析到图片，请检查 ruleContent.imageList / content';
        });
        return;
      }

      final desiredPage = startAtLastPage
          ? (bundle.images.length - 1)
          : targetPage;
      final safePage = desiredPage.clamp(0, bundle.images.length - 1).toInt();
      _layout = null;
      _imageOffset = fraction;
      _visitedPagesInChapter
        ..clear()
        ..add(safePage);
      _suppressAutoReadOnJump = false;
      _chapterMarkedReadInSession = false;
      setState(() {
        _images = bundle.images;
        _pageIndex = safePage;
        _loadingPages = false;
        _error = null;
      });
      _saveProgress(safePage);
      // M02: Opening a chapter marks `reading` (never downgrades `read`).
      if (_followRecord != null && _followRecord!.following) {
        ref
            .read(mangaFollowProvider.notifier)
            .markChapterOpenedByChapter(widget.book.id, chapter)
            .ignore();
      }
      _prefetchAround(safePage);
    } on RequestCancelledException {
      return;
    } catch (e) {
      if (!mounted || gen != _chapterLoadGeneration || token.isCancelled) {
        return;
      }
      setState(() {
        _loadingPages = false;
        _images = const [];
        _error = '加载章节失败：$e';
      });
    } finally {
      if (identical(_pagesToken, token)) {
        _pagesToken = null;
      }
    }
  }

  ResolvedImageRequest _resolvePageImage(
    MangaImage img, {
    int retryAttempt = 0,
  }) {
    final sourceId = _source?.id ?? widget.book.sourceId;
    final liveSource = sourceId == null
        ? _source
        : ref
              .read(bookSourcesProvider)
              .cast<BookSource?>()
              .firstWhere((s) => s?.id == sourceId, orElse: () => _source);
    final chapterUrl =
        _chapters.isNotEmpty &&
            _chapterIndex >= 0 &&
            _chapterIndex < _chapters.length
        ? _chapters[_chapterIndex].url
        : null;
    final sessionRev = sourceId == null
        ? 0
        : (ref.read(sourceSessionRevisionsProvider)[sourceId] ?? 0);
    return ImageRequestHeaders.resolve(
      imageUrl: img.url,
      source: liveSource,
      fallbackSourceId: sourceId,
      globalDefaultUserAgent: ref.read(settingsProvider).defaultUserAgent,
      cookieStore: ref.read(sourceCookieStoreProvider),
      perImageHeaders: img.headers,
      legacySnapshotHeaders: widget.book.remoteHeaders,
      referer: chapterUrl,
      sessionRevision: sessionRev,
      retryAttempt: retryAttempt,
    );
  }

  /// Silently precaches the next 3 manga pages using the exact unified N5
  /// image headers and scoped cache key so swiping hits cache immediately.
  void _prefetchAround(int index) {
    if (!mounted || _images.isEmpty) return;
    if (ref.read(offlineDownloadProvider).blocksNetwork) return;
    for (int offset = 1; offset <= 3; offset++) {
      final nextIdx = index + offset;
      if (nextIdx >= _images.length) break;
      if (_images[nextIdx].url.startsWith('offline://')) continue;
      final resolved = _resolvePageImage(_images[nextIdx]);
      precacheImage(
        ScopedNetworkImage.fromResolved(resolved),
        context,
      ).ignore();
    }
  }

  void _saveProgress(int pageIndex) {
    if (_chapters.isEmpty || _images.isEmpty) return;
    final chapter =
        _chapters[_chapterIndex.clamp(0, _chapters.length - 1).toInt()];
    final inChapter = (pageIndex + 1) / _images.length;
    // H09: When reading a subset of offline chapters (e.g. only chapters 3 & 9
    // out of 12), preserve the full-book chapter index & total chapter count so
    // subset index 0/1 NEVER overwrites the full-book reading position!
    final int fullChapterIndex;
    final int fullChapterCount;
    final String effectiveChapterKey;
    if (_usingOfflineChapters && _activeOfflineManifest != null) {
      final m = _activeOfflineManifest!;
      final tracked = _followRecord?.chapters ?? const <TrackedChapter>[];
      final urlKey = SourceIdentity.normalizeChapterUrl(m.chapterUrl);
      final matches = tracked
          .where((ch) {
            if (ch.internalId == m.chapterId ||
                ch.sourceChapterId == m.chapterId) {
              return true;
            }
            return urlKey.isNotEmpty &&
                [ch.url, ...ch.urlAliases].any(
                  (url) => SourceIdentity.normalizeChapterUrl(url) == urlKey,
                );
          })
          .toList(growable: false);
      fullChapterIndex = matches.length == 1
          ? matches.single.orderIndex
          : m.orderIndex;
      final candidates = <int>[
        m.totalBookChapters ?? 0,
        tracked.length,
        fullChapterIndex + 1,
        _chapters.length,
      ];
      fullChapterCount = candidates.reduce((a, b) => a > b ? a : b);
      effectiveChapterKey = m.chapterKey;
    } else {
      fullChapterIndex = _chapterIndex;
      fullChapterCount = _chapters.length;
      effectiveChapterKey = ReaderSession.key(
        chapter.url.isEmpty ? chapter.title : chapter.url,
      );
    }
    final progress = ((fullChapterIndex + inChapter) / fullChapterCount).clamp(
      0.0,
      1.0,
    );
    _session.checkpoint(
      location: ReadingLocation(
        kind: LocationKind.comic,
        revision: widget.book.fileHash,
        page: pageIndex,
        fraction: _imageOffset,
        chapterKey: effectiveChapterKey,
      ),
      progress: progress.toDouble(),
      currentChapterIndex: fullChapterIndex,
      currentPage: pageIndex + 1,
      chapterTitle: chapter.title,
    );
  }

  /// Records an organic page turn by the user (M02). Fast-forward slider jumps,
  /// prefetching, chapter skipping, `startAtLastPage`, and offline downloads
  /// NEVER mark a chapter as `read`.
  void _recordOrganicPageProgress(int pageIndex, {required bool isDouble}) {
    if (_images.isEmpty || _chapters.isEmpty) return;
    if (_suppressAutoReadOnJump) {
      _suppressAutoReadOnJump = false;
      return;
    }
    _visitedPagesInChapter.add(pageIndex);
    if (_chapterMarkedReadInSession) return;
    final lastThreshold = isDouble
        ? (_images.length - 2).clamp(0, _images.length - 1)
        : (_images.length - 1);
    final reachedEnd = pageIndex >= lastThreshold;
    final organicallyRead =
        _images.length <= 2 || _visitedPagesInChapter.length >= 2;
    if (reachedEnd && organicallyRead) {
      _chapterMarkedReadInSession = true;
      if (_followRecord != null && _followRecord!.following) {
        final ch = _chapters[_chapterIndex.clamp(0, _chapters.length - 1)];
        ref
            .read(mangaFollowProvider.notifier)
            .markChapterReadByChapter(widget.book.id, ch)
            .ignore();
      }
    }
  }

  void _jumpToPage(
    int index, {
    required bool isDouble,
    bool isFastJump = true,
  }) {
    if (_images.isEmpty) return;
    final clamped = index.clamp(0, _images.length - 1).toInt();
    _imageOffset = 0;
    if (isFastJump) {
      _suppressAutoReadOnJump = true;
    }
    setState(() => _pageIndex = clamped);
    _saveProgress(clamped);
    if (_pageController.hasClients) {
      final targetSlot = isDouble ? clamped ~/ 2 : clamped;
      _pageController.jumpToPage(targetSlot);
    } else if (!isFastJump) {
      _recordOrganicPageProgress(clamped, isDouble: isDouble);
    }
  }

  /// Advances forward (`direction > 0`) or backward (`direction < 0`) in
  /// single/double page mode; seamlessly crosses chapter boundaries when
  /// tapping past the last or first page!
  void _stepPage(int direction, {required bool isDouble}) {
    if (_loadingChapters || _loadingPages || _images.isEmpty) return;
    if (_showChrome) setState(() => _showChrome = false);

    final currentSlot = isDouble ? (_pageIndex ~/ 2) : _pageIndex;
    final maxSlot = isDouble
        ? ((_images.length - 1) ~/ 2)
        : (_images.length - 1);

    if (direction > 0) {
      if (currentSlot < maxSlot) {
        HapticFeedback.selectionClick();
        if (_pageController.hasClients) {
          _pageController.animateToPage(
            currentSlot + 1,
            duration: const Duration(milliseconds: 240),
            curve: FolilumeMotion.emphasizedDecelerate,
          );
        } else {
          _jumpToPage(
            _pageIndex + (isDouble ? 2 : 1),
            isDouble: isDouble,
            isFastJump: false,
          );
        }
      } else if (_chapterIndex < _chapters.length - 1) {
        // User actively turned past the final page of this chapter -> mark read (M02).
        if (!_chapterMarkedReadInSession &&
            _chapters.isNotEmpty &&
            _followRecord != null &&
            _followRecord!.following) {
          _chapterMarkedReadInSession = true;
          ref
              .read(mangaFollowProvider.notifier)
              .markChapterReadByChapter(
                widget.book.id,
                _chapters[_chapterIndex],
              )
              .ignore();
        }
        HapticFeedback.mediumImpact();
        final nextChap = _chapters[_chapterIndex + 1];
        _showChapterToast('已切换下一章 · ${nextChap.title}');
        _loadChapter(_chapterIndex + 1);
      } else {
        if (!_chapterMarkedReadInSession &&
            _chapters.isNotEmpty &&
            _followRecord != null &&
            _followRecord!.following) {
          _chapterMarkedReadInSession = true;
          ref
              .read(mangaFollowProvider.notifier)
              .markChapterReadByChapter(
                widget.book.id,
                _chapters[_chapterIndex],
              )
              .ignore();
        }
        _showChapterToast('已经是最后一章');
      }
    } else if (direction < 0) {
      if (currentSlot > 0) {
        HapticFeedback.selectionClick();
        if (_pageController.hasClients) {
          _pageController.animateToPage(
            currentSlot - 1,
            duration: const Duration(milliseconds: 240),
            curve: FolilumeMotion.emphasizedDecelerate,
          );
        } else {
          _jumpToPage(_pageIndex - (isDouble ? 2 : 1), isDouble: isDouble);
        }
      } else if (_chapterIndex > 0) {
        HapticFeedback.mediumImpact();
        final prevChap = _chapters[_chapterIndex - 1];
        _showChapterToast('已返回上一章 · ${prevChap.title}');
        _loadChapter(_chapterIndex - 1, startAtLastPage: true);
      } else {
        _showChapterToast('已经是第一章');
      }
    }
  }

  void _handleCanvasTapUp(
    TapUpDetails details, {
    required double width,
    required ComicLayoutMode layout,
    required bool rtl,
    required bool isDouble,
  }) {
    // Webtoon strip or loading/error state: tap anywhere toggles chrome
    if (layout == ComicLayoutMode.webtoonStrip ||
        _images.isEmpty ||
        _loadingPages ||
        _loadingChapters) {
      setState(() => _showChrome = !_showChrome);
      return;
    }

    final x = details.localPosition.dx;
    if (x < width * 0.28) {
      // Left edge: RTL (Japanese manga) advances forward; LTR goes backward
      _stepPage(rtl ? 1 : -1, isDouble: isDouble);
    } else if (x > width * 0.72) {
      // Right edge: LTR advances forward; RTL goes backward
      _stepPage(rtl ? -1 : 1, isDouble: isDouble);
    } else {
      setState(() => _showChrome = !_showChrome);
    }
  }

  bool _handleBoundaryOverscroll(ScrollNotification notification) {
    if (_loadingPages || _loadingChapters || _boundaryJumpPending) return false;
    if (notification is ScrollUpdateNotification &&
        notification.dragDetails != null) {
      final m = notification.metrics;
      if (m.pixels > m.maxScrollExtent + 72 &&
          _chapterIndex < _chapters.length - 1) {
        _boundaryJumpPending = true;
        HapticFeedback.mediumImpact();
        final nextChap = _chapters[_chapterIndex + 1];
        _showChapterToast('已切换下一章 · ${nextChap.title}');
        _loadChapter(_chapterIndex + 1);
      } else if (m.pixels < m.minScrollExtent - 72 && _chapterIndex > 0) {
        _boundaryJumpPending = true;
        HapticFeedback.mediumImpact();
        final prevChap = _chapters[_chapterIndex - 1];
        _showChapterToast('已返回上一章 · ${prevChap.title}');
        _loadChapter(_chapterIndex - 1, startAtLastPage: true);
      }
    }
    return false;
  }

  Future<void> _goToChapter(int delta) async {
    final next = _chapterIndex + delta;
    if (next < 0 || next >= _chapters.length) return;
    await _loadChapter(next);
  }

  void _retry() {
    if (_chapters.isEmpty) {
      setState(() {
        _loadingChapters = true;
        _error = null;
      });
      _loadChapters();
    } else {
      _loadChapter(
        _chapterIndex,
        targetPage: _pageIndex,
        fraction: _imageOffset,
      );
    }
  }

  void _openChapterList() {
    setState(() => _showChrome = false);
    bool reversed = false;
    bool multiDownloadMode = false;
    final selectedForDownload = <int>{};
    final offlineOnly = ref.read(offlineDownloadProvider).blocksNetwork;
    final canBatchDownload = !_usingOfflineChapters && !offlineOnly;

    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final sheetScheme = Theme.of(ctx).colorScheme;
          return SizedBox(
            height: MediaQuery.sizeOf(ctx).height * 0.72,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 14, 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              multiDownloadMode
                                  ? '选择离线章节（已选 ${selectedForDownload.length}）'
                                  : '章节目录（${_chapters.length}）',
                              style: Theme.of(ctx).textTheme.titleLarge
                                  ?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            if (_chapters.isNotEmpty)
                              Text(
                                '当前第 ${_chapterIndex + 1} / ${_chapters.length} 话',
                                style: Theme.of(ctx).textTheme.bodySmall
                                    ?.copyWith(
                                      color: sheetScheme.onSurfaceVariant,
                                    ),
                              ),
                          ],
                        ),
                      ),
                      if (canBatchDownload) ...[
                        FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: () => setSheetState(() {
                            multiDownloadMode = !multiDownloadMode;
                            if (!multiDownloadMode) {
                              selectedForDownload.clear();
                            }
                          }),
                          icon: Icon(
                            multiDownloadMode
                                ? Icons.close_rounded
                                : Icons.checklist_rounded,
                            size: 16,
                          ),
                          label: Text(multiDownloadMode ? '取消多选' : '批量下载'),
                        ),
                        const SizedBox(width: 6),
                      ],
                      FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: () =>
                            setSheetState(() => reversed = !reversed),
                        icon: Icon(
                          reversed
                              ? Icons.arrow_upward_rounded
                              : Icons.arrow_downward_rounded,
                          size: 16,
                        ),
                        label: Text(reversed ? '倒序' : '正序'),
                      ),
                    ],
                  ),
                ),
                if (multiDownloadMode)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Row(
                      children: [
                        TextButton(
                          onPressed: () => setSheetState(() {
                            if (selectedForDownload.length ==
                                _chapters.length) {
                              selectedForDownload.clear();
                            } else {
                              selectedForDownload
                                ..clear()
                                ..addAll(
                                  List.generate(_chapters.length, (i) => i),
                                );
                            }
                          }),
                          child: Text(
                            selectedForDownload.length == _chapters.length
                                ? '清空全选'
                                : '全选 (${_chapters.length})',
                          ),
                        ),
                        const Spacer(),
                        FilledButton.icon(
                          onPressed: selectedForDownload.isEmpty
                              ? null
                              : () async {
                                  final ordered = selectedForDownload.toList()
                                    ..sort();
                                  final targets = [
                                    for (final idx in ordered)
                                      (
                                        chapter: _chapters[idx],
                                        orderIndex: idx,
                                      ),
                                  ];
                                  Navigator.pop(ctx);
                                  final results = await ref
                                      .read(offlineDownloadProvider.notifier)
                                      .downloadChapters(
                                        book: widget.book,
                                        chapters: targets,
                                        totalBookChapters: _chapters.length,
                                      );
                                  if (!mounted) return;
                                  final ok = results
                                      .where(
                                        (t) =>
                                            t.status ==
                                            OfflineTaskStatus.completed,
                                      )
                                      .length;
                                  _showChapterToast(
                                    '批量离线完成：成功 $ok / ${targets.length} 章',
                                  );
                                },
                          icon: const Icon(
                            Icons.download_for_offline_rounded,
                            size: 17,
                          ),
                          label: Text('下载选中 (${selectedForDownload.length})'),
                        ),
                      ],
                    ),
                  ),
                const Divider(height: 1),
                Expanded(
                  child: ListView.builder(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    itemCount: _chapters.length,
                    itemBuilder: (context, viewIdx) {
                      final index = reversed
                          ? (_chapters.length - 1 - viewIdx)
                          : viewIdx;
                      final ch = _chapters[index];
                      final selected = index == _chapterIndex;
                      final chKey = ReaderSession.key(
                        ch.url.isEmpty ? ch.title : ch.url,
                      );
                      final isOfflineCached =
                          _offlineByChapterKey.containsKey(chKey) ||
                          (ch.id != null &&
                              _offlineByChapterKey.containsKey(ch.id));
                      if (multiDownloadMode) {
                        return CheckboxListTile(
                          dense: true,
                          value: selectedForDownload.contains(index),
                          onChanged: (v) => setSheetState(() {
                            if (v == true) {
                              selectedForDownload.add(index);
                            } else {
                              selectedForDownload.remove(index);
                            }
                          }),
                          title: Text(
                            ch.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: isOfflineCached
                              ? const Text('已离线缓存')
                              : null,
                        );
                      }
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: ListTile(
                          dense: true,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                          tileColor: selected
                              ? sheetScheme.primaryContainer.withValues(
                                  alpha: 0.65,
                                )
                              : null,
                          leading: selected
                              ? Icon(
                                  Icons.play_arrow_rounded,
                                  color: sheetScheme.primary,
                                )
                              : Text(
                                  '${index + 1}',
                                  style: Theme.of(ctx).textTheme.labelSmall
                                      ?.copyWith(
                                        color: sheetScheme.onSurfaceVariant,
                                      ),
                                ),
                          title: Text(
                            ch.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: selected
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: selected
                                  ? sheetScheme.onPrimaryContainer
                                  : sheetScheme.onSurface,
                            ),
                          ),
                          trailing: isOfflineCached
                              ? Icon(
                                  Icons.offline_pin_rounded,
                                  size: 16,
                                  color: sheetScheme.primary,
                                )
                              : null,
                          onTap: () {
                            Navigator.pop(ctx);
                            _loadChapter(index);
                          },
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  void _openSettingsSheet() {
    setState(() => _showChrome = false);
    showReaderSettingsSheet(
      context,
      showTypographyControls: false,
      extraSection: Consumer(
        builder: (context, ref, _) {
          final settings = ref.watch(settingsProvider);
          final notifier = ref.read(settingsProvider.notifier);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '在线漫画排版与翻页',
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              FolilumeSegmentedControl<ComicLayoutMode>(
                height: 40,
                options: const [
                  FolilumeSegmentOption(
                    value: ComicLayoutMode.single,
                    icon: Icons.crop_portrait_rounded,
                    label: '单页',
                  ),
                  FolilumeSegmentOption(
                    value: ComicLayoutMode.doublePage,
                    icon: Icons.menu_book_rounded,
                    label: '双页',
                  ),
                  FolilumeSegmentOption(
                    value: ComicLayoutMode.webtoonStrip,
                    icon: Icons.view_day_outlined,
                    label: '条漫',
                  ),
                ],
                selected: settings.comicLayout,
                onChanged: notifier.setComicLayout,
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilterChip(
                    avatar: const Icon(Icons.swap_horiz_rounded, size: 16),
                    label: Text(settings.comicRtl ? '日漫 (右→左)' : '常规 (左→右)'),
                    selected: settings.comicRtl,
                    onSelected: notifier.setComicRtl,
                  ),
                  FilterChip(
                    avatar: const Icon(Icons.auto_fix_high_rounded, size: 16),
                    label: const Text('套用下方纸质护眼滤镜'),
                    selected: settings.comicApplyPaperTint,
                    onSelected: notifier.setComicApplyPaperTint,
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final watchedSourceId =
        _activeOfflineManifest?.sourceId ?? _source?.id ?? widget.book.sourceId;
    ref.listen<int?>(
      sourceSessionRevisionsProvider.select(
        (revisions) => revisions[watchedSourceId],
      ),
      (prev, next) {
        if (prev != null && next != null && prev != next) {
          _chaptersToken?.cancel(reason: 'session_invalidated');
          _pagesToken?.cancel(reason: 'session_invalidated');
        }
      },
    );
    ref.watch(
      sourceSessionRevisionsProvider.select(
        (revisions) => revisions[watchedSourceId],
      ),
    );
    final (
      paperPresetId,
      comicLayout,
      comicRtl,
      comicApplyPaperTint,
    ) = ref.watch(
      settingsProvider.select(
        (s) =>
            (s.paperPresetId, s.comicLayout, s.comicRtl, s.comicApplyPaperTint),
      ),
    );
    final paper = PaperPreset.fromId(paperPresetId);
    final width = MediaQuery.sizeOf(context).width;
    final darkChromeTheme = ThemeData.dark(useMaterial3: true).copyWith(
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFF4285F4),
        brightness: Brightness.dark,
      ),
    );
    final darkScheme = darkChromeTheme.colorScheme;
    final effectiveLayout =
        comicLayout == ComicLayoutMode.doublePage && width < 720
        ? ComicLayoutMode.single
        : comicLayout;
    _syncLayout(effectiveLayout);
    final isDouble = effectiveLayout == ComicLayoutMode.doublePage;
    final images = _images;

    Widget wrapPaperFilter(Widget child) {
      if (!comicApplyPaperTint || paper.mediaColorMatrix == null) {
        return child;
      }
      return ColorFiltered(
        colorFilter: ColorFilter.matrix(paper.mediaColorMatrix!),
        child: child,
      );
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowRight): () {
          _stepPage(comicRtl ? -1 : 1, isDouble: isDouble);
        },
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
          _stepPage(comicRtl ? 1 : -1, isDouble: isDouble);
        },
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            setState(() => _showChrome = !_showChrome),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: const Color(0xFF121316),
          body: ScopedReadingLightingOverlay(
            child: Stack(
              children: [
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTapUp: (details) => _handleCanvasTapUp(
                      details,
                      width: width,
                      layout: effectiveLayout,
                      rtl: comicRtl,
                      isDouble: isDouble,
                    ),
                    child: _buildContent(
                      images: images,
                      layout: effectiveLayout,
                      rtl: comicRtl,
                      isDouble: isDouble,
                      wrapPaperFilter: wrapPaperFilter,
                    ),
                  ),
                ),

                // Subtle floating toast when crossing chapters via edge tap / swipe
                Positioned(
                  top: MediaQuery.paddingOf(context).top + 56,
                  left: 24,
                  right: 24,
                  child: IgnorePointer(
                    child: Center(
                      child: AnimatedOpacity(
                        opacity: _chapterToast != null ? 1.0 : 0.0,
                        duration: FolilumeMotion.shortDuration,
                        curve: FolilumeMotion.emphasizedDecelerate,
                        child: AnimatedScale(
                          scale: _chapterToast != null ? 1.0 : 0.92,
                          duration: FolilumeMotion.shortDuration,
                          curve: FolilumeMotion.emphasizedDecelerate,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 9,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFF1A1D24)
                                  .withValues(alpha: 0.90),
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.14),
                              ),
                            ),
                            child: Text(
                              _chapterToast ?? '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),

                // Top Slim Dark Frosted Bar (unmounts BackdropFilter when hidden)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: Theme(
                    data: darkChromeTheme,
                    child: FluidOverlayBar(
                      visible: _showChrome,
                      fromTop: true,
                      backgroundColor: const Color(0xFF181B22)
                          .withValues(alpha: 0.90),
                      borderColor: Colors.white.withValues(alpha: 0.08),
                      child: SafeArea(
                        bottom: false,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          child: Row(
                            children: [
                              IconButton(
                                onPressed: () => Navigator.pop(context),
                                icon: const Icon(
                                  Icons.arrow_back_rounded,
                                  color: Colors.white,
                                ),
                              ),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      widget.book.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: darkChromeTheme
                                          .textTheme
                                          .titleSmall
                                          ?.copyWith(
                                            fontWeight: FontWeight.w700,
                                            color: Colors.white,
                                          ),
                                    ),
                                    Text(
                                      _subtitle(effectiveLayout, images),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: darkChromeTheme.textTheme.bodySmall
                                          ?.copyWith(
                                            color: darkScheme.onSurfaceVariant,
                                          ),
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(
                                tooltip: '离线下载本章',
                                onPressed:
                                    (_chapters.isEmpty ||
                                        _downloadingChapter ||
                                        _usingOfflineChapters)
                                    ? null
                                    : _downloadCurrentChapterOffline,
                                icon: _downloadingChapter
                                    ? const SizedBox(
                                        width: 18,
                                        height: 18,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : const Icon(
                                        Icons.download_for_offline_outlined,
                                      ),
                              ),
                              IconButton(
                                tooltip: '保存当前页图片',
                                onPressed: (images.isEmpty || _savingImage)
                                    ? null
                                    : _saveCurrentOnlineImage,
                                icon: _savingImage
                                    ? const SizedBox(
                                        width: 18,
                                        height: 18,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : const Icon(Icons.download_rounded),
                              ),
                              IconButton(
                                tooltip: '章节目录',
                                onPressed: _chapters.isEmpty
                                    ? null
                                    : _openChapterList,
                                icon: const Icon(
                                  Icons.format_list_bulleted_rounded,
                                ),
                              ),
                              IconButton(
                                tooltip: '阅读设置',
                                onPressed: _openSettingsSheet,
                                icon: const Icon(Icons.tune_rounded),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),

                // Bottom Dark Frosted Chapter / Page Scrubber
                Positioned(
                  bottom: 0,
                  left: 0,
                  right: 0,
                  child: Theme(
                    data: darkChromeTheme,
                    child: FluidOverlayBar(
                      visible: _showChrome,
                      fromTop: false,
                      borderRadius: const BorderRadius.vertical(
                        top: Radius.circular(24),
                      ),
                      backgroundColor: const Color(0xFF181B22)
                          .withValues(alpha: 0.92),
                      borderColor: Colors.white.withValues(alpha: 0.08),
                      child: SafeArea(
                        top: false,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (images.isNotEmpty && _chapters.length > 1)
                                Row(
                                  children: [
                                    TextButton.icon(
                                      style: TextButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 6,
                                        ),
                                      ),
                                      onPressed: _chapterIndex > 0
                                          ? () => _goToChapter(-1)
                                          : null,
                                      icon: const Icon(
                                        Icons.skip_previous_rounded,
                                        size: 18,
                                      ),
                                      label: const Text(
                                        '上一章',
                                        maxLines: 1,
                                        softWrap: false,
                                      ),
                                    ),
                                    Expanded(
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                        ),
                                        child: Text(
                                          _chapters[_chapterIndex].title,
                                          textAlign: TextAlign.center,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: darkChromeTheme
                                              .textTheme
                                              .labelMedium
                                              ?.copyWith(
                                                color: Colors.white.withValues(
                                                  alpha: 0.85,
                                                ),
                                              ),
                                        ),
                                      ),
                                    ),
                                    TextButton.icon(
                                      style: TextButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 6,
                                        ),
                                      ),
                                      onPressed:
                                          _chapterIndex < _chapters.length - 1
                                          ? () => _goToChapter(1)
                                          : null,
                                      icon: const Icon(
                                        Icons.skip_next_rounded,
                                        size: 18,
                                      ),
                                      label: const Text(
                                        '下一章',
                                        maxLines: 1,
                                        softWrap: false,
                                      ),
                                    ),
                                  ],
                                ),
                              if (images.length > 1 &&
                                  effectiveLayout !=
                                      ComicLayoutMode.webtoonStrip)
                                Row(
                                  children: [
                                    Text(
                                      '${_pageIndex + 1}',
                                      style:
                                          darkChromeTheme.textTheme.labelMedium,
                                    ),
                                    Expanded(
                                      child: Slider(
                                        value: _pageIndex
                                            .clamp(0, images.length - 1)
                                            .toDouble(),
                                        min: 0,
                                        max: (images.length - 1).toDouble(),
                                        onChanged: (v) => _jumpToPage(
                                          v.round(),
                                          isDouble: isDouble,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      '${images.length}',
                                      style:
                                          darkChromeTheme.textTheme.labelMedium,
                                    ),
                                  ],
                                ),
                              if (images.length == 1 &&
                                  effectiveLayout !=
                                      ComicLayoutMode.webtoonStrip)
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 6,
                                  ),
                                  child: Text(
                                    '第 1 / 1 页',
                                    style: darkChromeTheme.textTheme.labelMedium
                                        ?.copyWith(
                                          color: darkScheme.onSurfaceVariant,
                                        ),
                                  ),
                                ),
                              if (images.isNotEmpty &&
                                  effectiveLayout ==
                                      ComicLayoutMode.webtoonStrip)
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 6,
                                  ),
                                  child: Text(
                                    '条漫模式 · 共 ${images.length} 张图片 · 点击画面呼出/隐藏工具栏',
                                    style: darkChromeTheme.textTheme.labelMedium
                                        ?.copyWith(
                                          color: darkScheme.onSurfaceVariant,
                                        ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _subtitle(ComicLayoutMode layout, List<MangaImage> images) {
    if (_loadingChapters) return '加载漫画目录中…';
    if (_loadingPages) return '加载章节图片中…';
    if (_chapters.isEmpty) return '暂无章节';
    final chapter =
        _chapters[_chapterIndex.clamp(0, _chapters.length - 1).toInt()];
    if (images.isEmpty) return chapter.title;
    return '${chapter.title} · 第 ${_pageIndex + 1} / ${images.length} 页 · ${layout.label}';
  }

  Widget _buildContent({
    required List<MangaImage> images,
    required ComicLayoutMode layout,
    required bool rtl,
    required bool isDouble,
    required Widget Function(Widget) wrapPaperFilter,
  }) {
    if (_loadingChapters || _loadingPages) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_pendingResolution != null) {
      return _buildPendingResolutionPanel(_pendingResolution!);
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.cloud_off_rounded,
                color: Colors.white54,
                size: 42,
              ),
              const SizedBox(height: 12),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70, height: 1.5),
              ),
              const SizedBox(height: 16),
              FilledButton.tonalIcon(
                onPressed: _retry,
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    if (images.isEmpty) {
      return const Center(
        child: Text('暂无漫画页面', style: TextStyle(color: Colors.white70)),
      );
    }

    return wrapPaperFilter(
      _buildViewport(
        images: images,
        layout: layout,
        rtl: rtl,
        isDouble: isDouble,
      ),
    );
  }

  Widget _buildPendingResolutionPanel(ReaderChapterResolution resolution) {
    final saved = _session.location;
    final savedKey = saved?.chapterKey ?? '';
    final isAmbiguous =
        resolution.kind == ReaderChapterResolutionKind.ambiguous &&
        resolution.ambiguousMatch != null;
    final isMissingOffline =
        resolution.kind == ReaderChapterResolutionKind.missingOffline;
    final removedTitle = resolution.removedTrackedChapter?.title ?? '';
    final offlineFallback = savedKey.isNotEmpty
        ? _offlineByChapterKey[savedKey]
        : null;

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                isAmbiguous
                    ? Icons.help_outline_rounded
                    : (isMissingOffline
                          ? Icons.offline_pin_outlined
                          : Icons.bookmark_remove_outlined),
                color: Colors.amberAccent,
                size: 42,
              ),
              const SizedBox(height: 12),
              Text(
                isAmbiguous
                    ? '章节存在同名多候选'
                    : (isMissingOffline ? '目标章节尚未离线下载' : '原阅读章节已被书源移除'),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                isAmbiguous
                    ? '原章节《${resolution.ambiguousMatch!.existingTitle}》在目录中有多个同名候选。系统已保留原进度与书签，未自动跳转，请选择对应章节或取消返回。'
                    : (isMissingOffline
                          ? '该书签或上次阅读章节未在本地离线缓存中。系统已保留原阅读位置与书签，不会自动跳到其他已下载章节覆盖进度；您可以手动选择下方已下载章节，或取消返回。'
                          : '${removedTitle.isNotEmpty ? '原章节《$removedTitle》' : '原阅读章节'}已从书源目录移除。系统已保留原有进度与书签，不会自动跳到相邻章节覆盖进度。'),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white70,
                  height: 1.5,
                  fontSize: 13.5,
                ),
              ),
              const SizedBox(height: 16),
              if (isMissingOffline && _chapters.isNotEmpty) ...[
                for (var i = 0; i < _chapters.length; i++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: SizedBox(
                      width: double.infinity,
                      child: FilledButton.tonal(
                        onPressed: () => _loadChapter(i),
                        child: Text(
                          '打开已下载：${_chapters[i].title}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ),
              ],
              if (isAmbiguous) ...[
                for (final cand in resolution.ambiguousMatch!.candidates)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: SizedBox(
                      width: double.infinity,
                      child: FilledButton.tonal(
                        onPressed: () async {
                          final ambig = resolution.ambiguousMatch!;
                          if (_followRecord != null) {
                            await ref
                                .read(mangaFollowServiceProvider)
                                .resolveAmbiguity(
                                  bookId: widget.book.id,
                                  existingChapterId: ambig.existingChapterId,
                                  chosenCandidate: cand,
                                );
                            await ref
                                .read(mangaFollowProvider.notifier)
                                .reload();
                          }
                          final candKey = ChapterIdentityResolver.chapterKeyFor(
                            cand,
                          );
                          if (savedKey.isNotEmpty && savedKey != candKey) {
                            await ref
                                .read(libraryProvider.notifier)
                                .mergeLegacyChapterKeys(widget.book.id, {
                                  savedKey: candKey,
                                });
                          }
                          final idx = _chapters.indexWhere(
                            (c) =>
                                c.url == cand.url &&
                                c.title.trim() == cand.title.trim(),
                          );
                          if (!mounted) return;
                          if (idx >= 0) {
                            await _loadChapter(
                              idx,
                              targetPage: _session.page,
                              fraction:
                                  saved?.fraction ?? _session.fraction ?? 0,
                            );
                          }
                        },
                        child: Text(
                          '${cand.title} · ${cand.url}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ),
              ],
              if (!isAmbiguous &&
                  offlineFallback != null &&
                  _offlineVaultPath != null) ...[
                FilledButton.icon(
                  onPressed: () async {
                    final offlineImages = offlineFallback.pages
                        .map(
                          (pg) => MangaImage(
                            url:
                                'offline://${p.join(_offlineVaultPath!, pg.relativePath)}',
                          ),
                        )
                        .toList(growable: false);
                    if (offlineImages.isEmpty) return;
                    final safePage = _session.page
                        .clamp(0, offlineImages.length - 1)
                        .toInt();
                    setState(() {
                      _chapters = [
                        MangaChapter(
                          id: offlineFallback.chapterId,
                          title: offlineFallback.chapterTitle,
                          url: offlineFallback.chapterUrl,
                        ),
                      ];
                      _chapterIndex = 0;
                      _usingOfflineChapters = true;
                      _images = offlineImages;
                      _pageIndex = safePage;
                      _imageOffset = saved?.fraction ?? _session.fraction ?? 0;
                      _pendingResolution = null;
                      _error = null;
                    });
                  },
                  icon: const Icon(Icons.offline_pin_rounded),
                  label: const Text('打开本地离线版本'),
                ),
                const SizedBox(height: 10),
              ],
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  if (_chapters.isNotEmpty)
                    FilledButton.tonalIcon(
                      onPressed: _openChapterList,
                      icon: const Icon(Icons.format_list_bulleted_rounded),
                      label: const Text('选择其他章节'),
                    ),
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: BorderSide(
                        color: Colors.white.withValues(alpha: 0.3),
                      ),
                    ),
                    onPressed: () => Navigator.maybePop(context),
                    icon: const Icon(Icons.close_rounded),
                    label: const Text('取消并返回'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _repairActiveOfflineChapter() async {
    final manifest = _activeOfflineManifest;
    if (manifest == null) return;
    final offlineOnly = ref.read(offlineDownloadProvider).blocksNetwork;
    if (offlineOnly) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('当前处于离线模式，已禁止发起修复请求'),
        ),
      );
      return;
    }
    try {
      final report = await ref
          .read(offlineDownloadProvider.notifier)
          .repairChapter(
            bookId: manifest.bookId,
            chapterId: manifest.chapterId,
            authScopeKey: manifest.authScopeKey,
          );
      if (!mounted) return;
      final resolver = ref.read(offlineReaderResolverProvider);
      final refreshed = await resolver.loadOfflineChapters(
        widget.book.id,
        includePartial: true,
      );
      if (!mounted) return;
      final updatedMap = <String, OfflineChapterManifest>{};
      OfflineChapterManifest? nextActive;
      for (final m in refreshed) {
        for (final k in m.allLookupKeys) {
          updatedMap[k] = m;
        }
        if (m.chapterId == manifest.chapterId) nextActive = m;
      }
      setState(() {
        _offlineByChapterKey = updatedMap;
        if (nextActive != null) _setActiveOfflineManifest(nextActive);
        _offlineRepairRevision++;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(
            report.repairedPages.isNotEmpty
                ? '已修复 ${report.repairedPages.length} 页损坏图片'
                : '修复未完成：${report.failedPages.values.join('；')}',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(behavior: SnackBarBehavior.floating, content: Text('修复失败：$e')),
      );
    }
  }

  Widget _buildViewport({
    required List<MangaImage> images,
    required ComicLayoutMode layout,
    required bool rtl,
    required bool isDouble,
  }) {
    final offlineOnly = ref.watch(
      offlineDownloadProvider.select((s) => s.blocksNetwork),
    );
    return ComicViewport(
      physicalPage: _pageIndex,
      fraction: _imageOffset,
      onStripPosition: (index, fraction) {
        if (!mounted) return;
        _imageOffset = fraction;
        if (index != _pageIndex) setState(() => _pageIndex = index);
        _saveProgress(index);
        _recordOrganicPageProgress(index, isDouble: false);
      },
      layout: layout,
      rtl: rtl,
      controller: _pageController,
      pageCount: images.length,
      onScroll: _handleBoundaryOverscroll,
      onPageChanged: (index) {
        _imageOffset = 0;
        setState(() => _pageIndex = index);
        _saveProgress(index);
        _recordOrganicPageProgress(index, isDouble: isDouble);
        _prefetchAround(isDouble ? index + 1 : index);
      },
      imageBuilder: (index, fit) {
        final img = images[index];
        if (img.url.startsWith('offline://')) {
          final manifest = _activeOfflineManifest;
          if (manifest != null) {
            final resolver = ref.read(offlineReaderResolverProvider);
            final access = resolver.checkReadAccess(manifest);
            if (!access.isAllowed) {
              return Center(child: Text(access.reason));
            }
            return _OfflineVerifiedPageImage(
              key: ValueKey(
                'off_${manifest.manifestKey}_${index}_$_offlineRepairRevision',
              ),
              manifest: manifest,
              pageIndex: index,
              fit: fit,
              resolver: ref.read(offlineReaderResolverProvider),
              offlineModeOnly: offlineOnly,
              onRepair: _repairActiveOfflineChapter,
            );
          }
          final filePath = img.url.substring('offline://'.length);
          return Image.file(
            File(filePath),
            fit: fit,
            errorBuilder: (ctx, err, stack) => Center(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.broken_image_outlined,
                      color: Colors.white54,
                      size: 36,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '第 ${index + 1} 页离线图片缺失或损坏，可跳过或联网后修复',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 13,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }
        return _RemotePageImage(
          image: img,
          fit: fit,
          resolveRequest: (attempt) =>
              _resolvePageImage(img, retryAttempt: attempt),
        );
      },
      footer: (context) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(20, 24, 20, 40),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (_chapterIndex > 0)
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        side: BorderSide(
                          color: Colors.white.withValues(alpha: 0.28),
                        ),
                      ),
                      onPressed: () => _goToChapter(-1),
                      icon: const Icon(Icons.skip_previous_rounded, size: 18),
                      label: const Text('上一章'),
                    ),
                  if (_chapterIndex > 0 && _chapterIndex < _chapters.length - 1)
                    const SizedBox(width: 12),
                  if (_chapterIndex < _chapters.length - 1)
                    FilledButton.icon(
                      onPressed: () => _goToChapter(1),
                      icon: const Icon(Icons.skip_next_rounded, size: 18),
                      label: const Text('下一章'),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _OfflineVerifiedPageImage extends StatefulWidget {
  const _OfflineVerifiedPageImage({
    super.key,
    required this.manifest,
    required this.pageIndex,
    required this.fit,
    required this.resolver,
    required this.offlineModeOnly,
    required this.onRepair,
  });

  final OfflineChapterManifest manifest;
  final int pageIndex;
  final BoxFit fit;
  final OfflineReaderResolver resolver;
  final bool offlineModeOnly;
  final Future<void> Function() onRepair;

  @override
  State<_OfflineVerifiedPageImage> createState() =>
      _OfflineVerifiedPageImageState();
}

class _OfflineVerifiedPageImageState extends State<_OfflineVerifiedPageImage> {
  late Future<OfflinePageReadResult> _future;
  bool _repairing = false;

  @override
  void initState() {
    super.initState();
    _future = widget.resolver.readOfflinePage(
      widget.manifest,
      widget.pageIndex,
    );
  }

  @override
  void didUpdateWidget(covariant _OfflineVerifiedPageImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.manifest != widget.manifest ||
        oldWidget.pageIndex != widget.pageIndex) {
      _future = widget.resolver.readOfflinePage(
        widget.manifest,
        widget.pageIndex,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<OfflinePageReadResult>(
      future: _future,
      builder: (ctx, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Center(
            child: SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          );
        }
        final res = snap.data;
        if (res != null && res.isReadable && res.bytes != null) {
          return Image.memory(
            res.bytes!,
            fit: widget.fit,
            gaplessPlayback: true,
          );
        }
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.broken_image_outlined,
                  color: Colors.white54,
                  size: 36,
                ),
                const SizedBox(height: 8),
                Text(
                  '第 ${widget.pageIndex + 1} 页${res?.message ?? '离线图片缺失或损坏'}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
                const SizedBox(height: 10),
                if (widget.offlineModeOnly)
                  const Text(
                    '当前处于离线模式，已禁止发起修复请求（可跳过此页或切回在线后修复）',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white54, fontSize: 12),
                  )
                else if (res?.status != OfflinePageReadStatus.accessDenied)
                  FilledButton.tonalIcon(
                    onPressed: _repairing
                        ? null
                        : () async {
                            setState(() => _repairing = true);
                            try {
                              await widget.onRepair();
                            } finally {
                              if (mounted) setState(() => _repairing = false);
                            }
                          },
                    icon: const Icon(Icons.build_circle_outlined, size: 17),
                    label: Text(_repairing ? '修复中…' : '修复此页'),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _RemotePageImage extends StatefulWidget {
  const _RemotePageImage({
    required this.image,
    required this.fit,
    required this.resolveRequest,
  });

  final MangaImage image;
  final BoxFit fit;
  final ResolvedImageRequest Function(int retryAttempt) resolveRequest;

  @override
  State<_RemotePageImage> createState() => _RemotePageImageState();
}

class _RemotePageImageState extends State<_RemotePageImage> {
  int _attempt = 0;

  @override
  Widget build(BuildContext context) {
    final resolved = widget.resolveRequest(_attempt);
    return Image(
      image: ScopedNetworkImage.fromResolved(resolved),
      key: ValueKey('${resolved.url}#${resolved.cacheScope}'),
      fit: widget.fit,
      gaplessPlayback: true,
      filterQuality: FilterQuality.medium,
      frameBuilder: (context, child, frame, wasSync) {
        if (wasSync) return child;
        return AnimatedOpacity(
          opacity: frame == null ? 0.0 : 1.0,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          child: child,
        );
      },
      loadingBuilder: (context, child, loadingProgress) {
        if (loadingProgress == null) return child;
        final total = loadingProgress.expectedTotalBytes;
        final value = total != null && total > 0
            ? loadingProgress.cumulativeBytesLoaded / total
            : null;
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 84),
          child: Center(
            child: SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(strokeWidth: 2.4, value: value),
            ),
          ),
        );
      },
      errorBuilder: (context, error, stackTrace) {
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 64),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.broken_image_outlined,
                  color: Colors.white54,
                  size: 30,
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: () => setState(() => _attempt += 1),
                  child: const Text('图片加载失败，点击重试'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
