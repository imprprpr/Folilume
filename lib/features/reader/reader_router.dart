import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/book.dart';
import '../library/library_providers.dart';
import 'reader_session.dart';
import 'comic_reader_screen.dart';
import 'online_manga_reader_screen.dart';
import 'pdf_reader_screen.dart';
import 'reflowable_reader_screen.dart';

/// Dispatches a library book to its dedicated format rendering engine.
/// Reads book existence via [select] so frequent page-progress saves never
/// rebuild the active reader screen.
class ReaderRouter extends ConsumerStatefulWidget {
  const ReaderRouter({
    super.key,
    required this.bookId,
    this.target,
    this.initialChapterId,
    this.initialChapterKey,
  });
  final BookmarkEntry? target;
  final String? initialChapterId;
  final String? initialChapterKey;

  final String bookId;

  @override
  ConsumerState<ReaderRouter> createState() => _ReaderRouterState();
}

class _ReaderRouterState extends ConsumerState<ReaderRouter> {
  ReaderSession? _session;
  late final LibraryNotifier _library;
  late final AppLifecycleListener _lifecycle;

  @override
  void dispose() {
    _lifecycle.dispose();
    _session?.close();
    super.dispose();
  }

  void _open() {
    _session?.close();
    final book = _resolveBook();
    _session = book == null
        ? null
        : ReaderSession(book, target: widget.target, library: _library);
  }

  BookItem? _resolveBook() {
    final books = ref.read(libraryProvider).books;
    return books.cast<BookItem?>().firstWhere(
      (b) => b?.id == widget.bookId,
      orElse: () => null,
    );
  }

  @override
  void initState() {
    super.initState();
    _library = ref.read(libraryProvider.notifier);
    _lifecycle = AppLifecycleListener(
      onInactive: () => _session?.flush(),
      onPause: () => _session?.flush(),
    );
    _open();
  }

  @override
  void didUpdateWidget(covariant ReaderRouter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.bookId != widget.bookId ||
        oldWidget.target != widget.target) {
      _open();
    }
  }

  @override
  Widget build(BuildContext context) {
    final exists = ref.watch(
      libraryProvider.select((s) => s.books.any((b) => b.id == widget.bookId)),
    );
    if (exists && _session == null) {
      _open();
    }
    final book = exists ? _session?.book : null;

    if (book == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Lumina Read')),
        body: const Center(child: Text('未找到该书籍文件')),
      );
    }

    switch (book.format) {
      case BookFormat.epub:
      case BookFormat.mobi:
      case BookFormat.docx:
      case BookFormat.html:
      case BookFormat.markdown:
      case BookFormat.rtf:
      case BookFormat.txt:
      case BookFormat.fb2:
        return ReflowableReaderScreen(
          key: ObjectKey(_session),
          session: _session,
          book: book,
          target: widget.target,
        );
      case BookFormat.pdf:
        return PdfReaderScreen(
          key: ObjectKey(_session),
          session: _session,
          book: book,
        );
      case BookFormat.cbz:
      case BookFormat.cbt:
      case BookFormat.cbr:
      case BookFormat.cb7:
      case BookFormat.animatedMedia:
        return ComicReaderScreen(
          key: ObjectKey(_session),
          session: _session,
          book: book,
        );
      case BookFormat.onlineManga:
        return OnlineMangaReaderScreen(
          key: ObjectKey(_session),
          session: _session,
          book: book,
          initialChapterId: widget.initialChapterId,
          initialChapterKey: widget.initialChapterKey,
        );
    }
  }
}
