import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/book.dart';
import '../library/library_providers.dart';
import 'comic_reader_screen.dart';
import 'online_manga_reader_screen.dart';
import 'pdf_reader_screen.dart';
import 'reflowable_reader_screen.dart';

/// Dispatches a library book to its dedicated format rendering engine.
/// Reads book existence via [select] so frequent page-progress saves never
/// rebuild the active reader screen.
class ReaderRouter extends ConsumerStatefulWidget {
  const ReaderRouter({super.key, required this.bookId, this.target});
  final BookmarkEntry? target;

  final String bookId;

  @override
  ConsumerState<ReaderRouter> createState() => _ReaderRouterState();
}

class _ReaderRouterState extends ConsumerState<ReaderRouter> {
  BookItem? _initialBook;
  late final LibraryNotifier _library;
  late final AppLifecycleListener _lifecycle;

  @override
  void dispose() {
    _lifecycle.dispose();
    _library.flushProgress();
    super.dispose();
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
      onInactive: _library.flushProgress,
      onPause: _library.flushProgress,
    );
    _initialBook = _resolveBook();
  }

  @override
  void didUpdateWidget(covariant ReaderRouter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.bookId != widget.bookId) {
      _initialBook = _resolveBook();
    }
  }

  @override
  Widget build(BuildContext context) {
    final exists = ref.watch(
      libraryProvider.select((s) => s.books.any((b) => b.id == widget.bookId)),
    );
    if (exists && _initialBook == null) {
      _initialBook = _resolveBook();
    }
    final book = exists ? _initialBook : null;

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
        return ReflowableReaderScreen(book: book, target: widget.target);
      case BookFormat.pdf:
        return PdfReaderScreen(book: book);
      case BookFormat.cbz:
      case BookFormat.cbt:
      case BookFormat.cbr:
      case BookFormat.cb7:
      case BookFormat.animatedMedia:
        return ComicReaderScreen(book: book);
      case BookFormat.onlineManga:
        return OnlineMangaReaderScreen(book: book);
    }
  }
}
