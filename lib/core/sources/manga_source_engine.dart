import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import '../models/book_source.dart';
import '../models/manga.dart';
import 'legado_rule_normalizer.dart';

/// Dart 侧桥接：把网页漫画书源交给 Android 原生 Rhino/Jsoup 引擎执行。
///
/// MethodChannel: `lumina_read/source_engine`
/// 原生实现见 android/app/src/main/kotlin/.../engine/MangaWebEngine.kt
class MangaSourceEngine {
  const MangaSourceEngine();

  static const MethodChannel _channel =
      MethodChannel('lumina_read/source_engine');

  Future<List<MangaSearchResult>> search(
    BookSource source,
    String query,
  ) async {
    final raw = await _invokeList('search', {
      'sourceJson': jsonEncode(_sourcePayload(source)),
      'query': query,
    });
    return raw
        .whereType<Map>()
        .map(MangaSearchResult.fromMap)
        .where((e) => e.title.isNotEmpty && e.bookUrl.isNotEmpty)
        .toList();
  }

  Future<List<MangaSearchResult>> explore(BookSource source) async {
    final raw = await _invokeList('explore', {
      'sourceJson': jsonEncode(_sourcePayload(source)),
    });
    return raw
        .whereType<Map>()
        .map(MangaSearchResult.fromMap)
        .where((e) => e.title.isNotEmpty && e.bookUrl.isNotEmpty)
        .toList();
  }

  Future<MangaBookInfo> bookInfo(BookSource source, String bookUrl) async {
    final raw = await _invokeMap('bookInfo', {
      'sourceJson': jsonEncode(_sourcePayload(source)),
      'bookUrl': bookUrl,
    });
    return MangaBookInfo.fromMap(raw);
  }

  Future<List<MangaChapter>> chapters(
    BookSource source,
    String bookUrl, {
    required Map<String, dynamic> book,
  }) async {
    final raw = await _invokeList('chapters', {
      'sourceJson': jsonEncode(_sourcePayload(source)),
      'bookUrl': bookUrl,
      'bookJson': jsonEncode(book),
    });
    return raw
        .whereType<Map>()
        .map(MangaChapter.fromMap)
        .where((e) => e.title.isNotEmpty && e.url.isNotEmpty)
        .toList();
  }

  Future<MangaPageBundle> pages(
    BookSource source,
    String chapterUrl, {
    required Map<String, dynamic> book,
    required Map<String, dynamic> chapter,
  }) async {
    final raw = await _invokeMap('pages', {
      'sourceJson': jsonEncode(_sourcePayload(source)),
      'chapterUrl': chapterUrl,
      'bookJson': jsonEncode(book),
      'chapterJson': jsonEncode(chapter),
    });
    return MangaPageBundle.fromMap(raw);
  }

  Future<bool> ping() async {
    if (!Platform.isAndroid) return false;
    try {
      final result = await _channel.invokeMethod<String>('ping');
      return result == 'pong';
    } catch (_) {
      return false;
    }
  }

  Map<String, dynamic> _sourcePayload(BookSource source) {
    Map<String, dynamic> rules = <String, dynamic>{};
    final rawRules = source.ruleJson.trim();
    if (rawRules.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawRules);
        if (decoded is Map) {
          rules = Map<String, dynamic>.from(decoded);
        }
      } catch (_) {
        // Invalid rule JSON is reported by the native engine with a clear error.
      }
    }
    rules = LegadoRuleNormalizer.normalize(rules);
    rules.putIfAbsent('bookSourceUrl', () => source.baseUrl);
    rules.putIfAbsent('bookSourceName', () => source.name);
    final userAgent = rules['httpUserAgent']?.toString().trim() ?? '';
    if (userAgent.isEmpty) {
      rules['httpUserAgent'] = source.effectiveUserAgent;
    }
    return {
      'id': source.id,
      'name': source.name,
      'baseUrl': source.baseUrl,
      'headers': source.requestHeaders,
      'rateLimit': source.rateLimitDownload,
      'rules': rules,
    };
  }

  Future<List<dynamic>> _invokeList(
    String method,
    Map<String, dynamic> args,
  ) async {
    _ensureAvailable();
    try {
      final result = await _channel.invokeMethod<dynamic>(method, args);
      if (result is List) return result;
      throw const FormatException('漫画引擎返回了非列表数据');
    } on PlatformException catch (e) {
      throw Exception(e.message ?? e.code);
    }
  }

  Future<Map<dynamic, dynamic>> _invokeMap(
    String method,
    Map<String, dynamic> args,
  ) async {
    _ensureAvailable();
    try {
      final result = await _channel.invokeMethod<dynamic>(method, args);
      if (result is Map) return result;
      throw const FormatException('漫画引擎返回了非对象数据');
    } on PlatformException catch (e) {
      throw Exception(e.message ?? e.code);
    }
  }

  void _ensureAvailable() {
    if (!Platform.isAndroid) {
      throw UnsupportedError('内置 Rhino/Jsoup 漫画书源引擎仅在 Android 上可用');
    }
  }
}
