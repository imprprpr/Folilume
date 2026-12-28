import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../manga/manga_follow.dart' show MangaTocFetchResult, TocCompleteness;
import '../models/book_source.dart';
import '../models/manga.dart';
import 'legado_rule_normalizer.dart';
import 'request_scheduler.dart';
import 'user_agent_resolver.dart';

/// Dart 侧桥接：把网页漫画书源交给 Android 原生 Rhino/Jsoup 引擎执行。
///
/// MethodChannel: `lumina_read/source_engine`
/// 原生实现见 android/app/src/main/kotlin/.../engine/MangaWebEngine.kt
class MangaSourceEngine {
  const MangaSourceEngine({
    this.globalUserAgentProvider,
    this.ensureNetworkAllowed,
  });

  final String Function()? globalUserAgentProvider;
  final Future<bool> Function()? ensureNetworkAllowed;

  static const MethodChannel _channel = MethodChannel(
    'lumina_read/source_engine',
  );

  Future<List<MangaSearchResult>> search(
    BookSource source,
    String query, {
    RequestToken? token,
    RequestPriority priority = RequestPriority.background,
  }) async {
    final raw = await _invokeList(
      'search',
      {'sourceJson': jsonEncode(_sourcePayload(source)), 'query': query},
      token: token,
      priority: priority,
      defaultTimeoutMs: 16000,
    );
    return raw
        .whereType<Map>()
        .map(MangaSearchResult.fromMap)
        .where((e) => e.title.isNotEmpty && e.bookUrl.isNotEmpty)
        .toList();
  }

  Future<List<MangaSearchResult>> explore(
    BookSource source, {
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    final raw = await _invokeList(
      'explore',
      {'sourceJson': jsonEncode(_sourcePayload(source))},
      token: token,
      priority: priority,
      defaultTimeoutMs: 20000,
    );
    return raw
        .whereType<Map>()
        .map(MangaSearchResult.fromMap)
        .where((e) => e.title.isNotEmpty && e.bookUrl.isNotEmpty)
        .toList();
  }

  Future<MangaBookInfo> bookInfo(
    BookSource source,
    String bookUrl, {
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    final raw = await _invokeMap(
      'bookInfo',
      {'sourceJson': jsonEncode(_sourcePayload(source)), 'bookUrl': bookUrl},
      token: token,
      priority: priority,
      defaultTimeoutMs: 25000,
    );
    return MangaBookInfo.fromMap(raw);
  }

  Future<List<MangaChapter>> chapters(
    BookSource source,
    String bookUrl, {
    required Map<String, dynamic> book,
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    final raw = await _invokeList(
      'chapters',
      {
        'sourceJson': jsonEncode(_sourcePayload(source)),
        'bookUrl': bookUrl,
        'bookJson': jsonEncode(book),
      },
      token: token,
      priority: priority,
      defaultTimeoutMs: 25000,
    );
    return raw
        .whereType<Map>()
        .map(MangaChapter.fromMap)
        .where((e) => e.title.isNotEmpty && e.url.isNotEmpty)
        .toList();
  }

  /// Carries native pagination evidence to the follow service.
  Future<MangaTocFetchResult> chaptersDetailed(
    BookSource source,
    String bookUrl, {
    required Map<String, dynamic> book,
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    if (!_ruleDeclaresTocPagination(source.ruleJson)) {
      final chaptersList = await chapters(
        source,
        bookUrl,
        book: book,
        token: token,
        priority: priority,
      );
      return MangaTocFetchResult(chapters: chaptersList);
    }
    final raw = await _invokeMap(
      'chaptersDetailed',
      {
        'sourceJson': jsonEncode(_sourcePayload(source)),
        'bookUrl': bookUrl,
        'bookJson': jsonEncode(book),
      },
      token: token,
      priority: priority,
    );
    final chaptersList = (raw['chapters'] as List)
        .whereType<Map>()
        .map(MangaChapter.fromMap)
        .where((e) => e.title.isNotEmpty && e.url.isNotEmpty)
        .toList();
    final complete =
        raw['completeness'] == 'confirmed_complete' &&
        chaptersList.length == (raw['chapters'] as List).length &&
        chaptersList.isNotEmpty;
    return MangaTocFetchResult(
      chapters: chaptersList,
      completeness: complete
          ? TocCompleteness.confirmedComplete
          : TocCompleteness.partial,
      hasMorePages: !complete,
      errorMessage: raw['errorMessage'] as String?,
    );
  }

  static bool _ruleDeclaresTocPagination(String rawRuleJson) {
    final trimmed = rawRuleJson.trim();
    if (trimmed.isEmpty) return false;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        final normalized = LegadoRuleNormalizer.normalize(
          Map<String, dynamic>.from(decoded),
        );
        final toc = normalized['ruleToc'];
        if (toc is Map) {
          final nextToc = (toc['nextTocUrl'] ?? toc['nextUrl'] ?? '')
              .toString()
              .trim();
          return nextToc.isNotEmpty;
        }
      }
    } catch (_) {}
    return false;
  }

  Future<MangaPageBundle> pages(
    BookSource source,
    String chapterUrl, {
    required Map<String, dynamic> book,
    required Map<String, dynamic> chapter,
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    final raw = await _invokeMap(
      'pages',
      {
        'sourceJson': jsonEncode(_sourcePayload(source)),
        'chapterUrl': chapterUrl,
        'bookJson': jsonEncode(book),
        'chapterJson': jsonEncode(chapter),
      },
      token: token,
      priority: priority,
      defaultTimeoutMs: 30000,
    );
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

  /// Clears runtime server/script cookies for [sourceId] inside Android's
  /// native `MangaWebEngine` cookie manager. No-op on non-Android platforms.
  Future<void> clearSession(String sourceId) async {
    if (!Platform.isAndroid || sourceId.trim().isEmpty) return;
    try {
      await _channel.invokeMethod<void>('clearSession', {
        'sourceId': sourceId.trim(),
      });
    } catch (_) {
      // Non-fatal if engine has not been initialized yet.
    }
  }

  /// Requests immediate cancellation of a queued or in-flight native task (N4).
  Future<void> cancelTask(String taskId) async {
    if (!Platform.isAndroid || taskId.trim().isEmpty) return;
    try {
      await _channel.invokeMethod<void>('cancelTask', {
        'taskId': taskId.trim(),
      });
    } catch (_) {
      // Best-effort cancellation.
    }
  }

  /// Requests immediate cancellation of all native tasks sharing [groupId].
  Future<void> cancelGroup(String groupId) async {
    if (!Platform.isAndroid || groupId.trim().isEmpty) return;
    try {
      await _channel.invokeMethod<void>('cancelTask', {
        'groupId': groupId.trim(),
      });
    } catch (_) {
      // Best-effort cancellation.
    }
  }

  @visibleForTesting
  Map<String, dynamic> buildSourcePayloadForTest(
    BookSource source, {
    String? globalUserAgentOverride,
  }) =>
      _sourcePayload(source, globalUserAgentOverride: globalUserAgentOverride);

  Map<String, dynamic> _sourcePayload(
    BookSource source, {
    String? globalUserAgentOverride,
  }) {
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

    final globalDefault = UserAgentResolver.normalize(
      globalUserAgentOverride ?? globalUserAgentProvider?.call(),
    );
    final resolvedUa = UserAgentResolver.resolve(
      source: source,
      globalDefault: globalDefault,
      decodedRules: rules,
    );
    // Only fill missing/blank httpUserAgent; never overwrite an explicit rule value.
    final userAgent = rules['httpUserAgent']?.toString().trim() ?? '';
    if (userAgent.isEmpty) {
      rules['httpUserAgent'] = resolvedUa.value;
    }
    return {
      'id': source.id,
      'name': source.name,
      'baseUrl': source.baseUrl,
      'userAgent': source.userAgent.trim(),
      'cookieHeader': source.cookieHeader.trim(),
      'globalDefaultUserAgent': globalDefault,
      'appDefaultUserAgent': BookSource.defaultUserAgent,
      'resolvedUserAgentLayer': resolvedUa.layer.name,
      'headers': source.buildRequestHeaders(globalDefault: globalDefault),
      'rateLimit': source.rateLimitDownload,
      'rules': rules,
    };
  }

  Future<List<dynamic>> _invokeList(
    String method,
    Map<String, dynamic> args, {
    RequestToken? token,
    RequestPriority priority = RequestPriority.background,
    int defaultTimeoutMs = 20000,
  }) async {
    final result = await _invokeRaw(
      method,
      args,
      token: token,
      priority: priority,
      defaultTimeoutMs: defaultTimeoutMs,
    );
    if (result is List) return result;
    throw const FormatException('漫画引擎返回了非列表数据');
  }

  Future<Map<dynamic, dynamic>> _invokeMap(
    String method,
    Map<String, dynamic> args, {
    RequestToken? token,
    RequestPriority priority = RequestPriority.interactive,
    int defaultTimeoutMs = 25000,
  }) async {
    final result = await _invokeRaw(
      method,
      args,
      token: token,
      priority: priority,
      defaultTimeoutMs: defaultTimeoutMs,
    );
    if (result is Map) return result;
    throw const FormatException('漫画引擎返回了非对象数据');
  }

  Future<dynamic> _invokeRaw(
    String method,
    Map<String, dynamic> args, {
    RequestToken? token,
    required RequestPriority priority,
    required int defaultTimeoutMs,
  }) async {
    if (ensureNetworkAllowed != null && !(await ensureNetworkAllowed!())) {
      throw OfflineModeBlockedException('当前处于离线模式，已阻止原生书源网络请求');
    }
    _ensureAvailable();
    token?.throwIfCancelled();
    token?.throwIfTimedOut();

    final effectiveToken =
        token ??
        RequestToken(timeout: Duration(milliseconds: defaultTimeoutMs));
    final enrichedArgs = <String, dynamic>{
      ...args,
      'taskId': effectiveToken.taskId,
      if (effectiveToken.groupId != null) 'groupId': effectiveToken.groupId,
      'priority': priority.name,
      'timeoutMs': effectiveToken.remainingTimeoutMs(
        fallbackMs: defaultTimeoutMs,
        minMs: 1,
      ),
    };

    void onCancel() {
      cancelTask(effectiveToken.taskId);
    }

    effectiveToken.addOnCancel(onCancel);
    try {
      final result = await _channel.invokeMethod<dynamic>(method, enrichedArgs);
      effectiveToken.throwIfCancelled();
      return result;
    } on PlatformException catch (e) {
      if (e.code == 'CANCELLED' || effectiveToken.isCancelled) {
        throw RequestCancelledException(
          taskId: effectiveToken.taskId,
          reason: e.message ?? effectiveToken.cancelReason,
        );
      }
      if (e.code == 'TIMEOUT') throw TimeoutException(e.message);
      throw Exception(e.message ?? e.code);
    } finally {
      effectiveToken.removeOnCancel(onCancel);
    }
  }

  void _ensureAvailable() {
    if (!Platform.isAndroid) {
      throw UnsupportedError('内置 Rhino/Jsoup 漫画书源引擎仅在 Android 上可用');
    }
  }
}
