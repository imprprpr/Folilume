import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/book_source.dart';
import '../models/manga.dart';
import 'book_source_service.dart';
import 'image_request_headers.dart';
import 'request_scheduler.dart';
import 'source_cookie_store.dart';

/// Five-stage end-to-end source health pipeline stages (M4-A).
enum PipelineStage {
  search('搜索'),
  detail('详情'),
  toc('目录'),
  pages('取页'),
  image('图片');

  const PipelineStage(this.label);
  final String label;
}

/// Execution outcome of a single [PipelineStage] (M4-A).
enum PipelineStageStatus {
  passed('通过'),
  failed('失败'),
  notExecuted('未执行'),
  notApplicable('不适用');

  const PipelineStageStatus(this.label);
  final String label;
}

@immutable
class PipelineStageResult {
  const PipelineStageResult({
    required this.stage,
    required this.status,
    this.durationMs = 0,
    this.resultCount = 0,
    this.failureCategory,
    required this.summary,
    this.nextAction = '',
  });

  final PipelineStage stage;
  final PipelineStageStatus status;
  final int durationMs;
  final int resultCount;
  final DiagnosticOutcome? failureCategory;
  final String summary;
  final String nextAction;
}

/// Full staged source health check report combining M4-A pipeline stages with
/// N7 diagnostic error dimensions and unified M4-B sanitization.
@immutable
class SourcePipelineHealthReport {
  const SourcePipelineHealthReport({
    required this.sourceId,
    required this.sourceName,
    required this.sourceTypeLabel,
    required this.sanitizedBaseUrl,
    required this.platformSummary,
    required this.uaLayerLabel,
    required this.overallHealthy,
    required this.stages,
    required this.baseDiagnostic,
    required this.summary,
    required this.timestamp,
  });

  final String sourceId;
  final String sourceName;
  final String sourceTypeLabel;
  final String sanitizedBaseUrl;
  final String platformSummary;
  final String uaLayerLabel;
  final bool overallHealthy;
  final List<PipelineStageResult> stages;
  final SourceDiagnosticReport baseDiagnostic;
  final String summary;
  final DateTime timestamp;

  PipelineStageResult stageOf(PipelineStage stage) =>
      stages.firstWhere((s) => s.stage == stage);

  int get totalDurationMs =>
      stages.fold<int>(0, (acc, s) => acc + s.durationMs);

  /// Copyable / exportable sanitized report using the exact same sanitizer
  /// pipeline as the UI summary and stage outputs (M4-B).
  String toSanitizedLog() {
    final buf = StringBuffer()
      ..writeln('=== Lumina Read 书源全链路分阶段诊断报告（已脱敏）===')
      ..writeln('书源名称：$sourceName ($sourceTypeLabel)')
      ..writeln('脱敏地址：$sanitizedBaseUrl')
      ..writeln('平台能力：$platformSummary')
      ..writeln('UA 生效层级：$uaLayerLabel')
      ..writeln('综合健康：${overallHealthy ? '健康' : '异常'}')
      ..writeln('底层诊断：${baseDiagnostic.outcome.label}')
      ..writeln('摘要：$summary')
      ..writeln('--- 五阶段健康检查 ---');
    for (final st in stages) {
      final cat = st.failureCategory != null
          ? ' · 类别:${st.failureCategory!.label}'
          : '';
      buf.writeln(
        '[${st.status.label}] ${st.stage.label} (${st.durationMs}ms · 结果:${st.resultCount}$cat)：${st.summary}',
      );
      if (st.nextAction.isNotEmpty) {
        buf.writeln('  建议：${st.nextAction}');
      }
    }
    return buf.toString().trimRight();
  }
}

/// Distinct diagnostic phases required by N7.
enum DiagnosticStage {
  platform('平台能力'),
  connection('连接建立'),
  response('响应状态'),
  auth('登录与鉴权'),
  ruleParse('规则解析'),
  emptyResult('结果校验'),
  imageLoad('图片加载');

  const DiagnosticStage(this.label);
  final String label;
}

/// High-level diagnostic verdict covering every N7 acceptance scenario.
enum DiagnosticOutcome {
  success('连通正常'),
  emptyResult('空内容'),
  authFailed('登录失效'),
  timeout('请求超时'),
  connectionFailed('连接失败'),
  responseError('响应异常'),
  ruleNoMatch('规则无匹配'),
  imageFailed('图片加载失败'),
  platformUnsupported('平台不支持');

  const DiagnosticOutcome(this.label);
  final String label;

  bool get isHealthy => this == DiagnosticOutcome.success;
}

@immutable
class DiagnosticStepResult {
  const DiagnosticStepResult({
    required this.stage,
    required this.passed,
    this.skipped = false,
    required this.durationMs,
    required this.summary,
  });

  final DiagnosticStage stage;
  final bool passed;
  final bool skipped;
  final int durationMs;
  final String summary;
}

@immutable
class SourceDiagnosticReport {
  const SourceDiagnosticReport({
    required this.sourceId,
    required this.sourceName,
    required this.sourceTypeLabel,
    required this.sanitizedBaseUrl,
    required this.platformSummary,
    required this.uaLayerLabel,
    required this.outcome,
    required this.failedStage,
    required this.totalDurationMs,
    required this.itemCount,
    this.httpStatusCode,
    required this.steps,
    required this.summary,
    required this.nextActions,
    required this.timestamp,
  });

  final String sourceId;
  final String sourceName;
  final String sourceTypeLabel;
  final String sanitizedBaseUrl;
  final String platformSummary;
  final String uaLayerLabel;
  final DiagnosticOutcome outcome;
  final DiagnosticStage? failedStage;
  final int totalDurationMs;
  final int itemCount;
  final int? httpStatusCode;
  final List<DiagnosticStepResult> steps;
  final String summary;
  final List<String> nextActions;
  final DateTime timestamp;

  /// Produces a copyable, strictly sanitized plain-text report guaranteed free
  /// of Cookie, password, Authorization, search queries, and secret URL params.
  String toSanitizedLog() {
    final buf = StringBuffer()
      ..writeln('=== Lumina Read 书源连通性诊断报告（已脱敏）===')
      ..writeln('书源名称：$sourceName ($sourceTypeLabel)')
      ..writeln('脱敏地址：$sanitizedBaseUrl')
      ..writeln('平台能力：$platformSummary')
      ..writeln('UA 生效层级：$uaLayerLabel')
      ..writeln('诊断结果：${outcome.label}')
      ..writeln(
        '失败阶段：${failedStage != null ? failedStage!.label : '无'}',
      )
      ..writeln('总耗时：${totalDurationMs}ms')
      ..writeln('解析条数：$itemCount');
    if (httpStatusCode != null) {
      buf.writeln('HTTP 状态码：$httpStatusCode');
    }
    buf
      ..writeln('摘要：$summary')
      ..writeln('--- 分阶段明细 ---');
    for (final step in steps) {
      final status = step.skipped
          ? 'SKIP'
          : (step.passed ? 'PASS' : 'FAIL');
      buf.writeln(
        '[$status] ${step.stage.label} (${step.durationMs}ms)：${step.summary}',
      );
    }
    if (nextActions.isNotEmpty) {
      buf.writeln('--- 建议下一步 ---');
      for (var i = 0; i < nextActions.length; i++) {
        buf.writeln('${i + 1}. ${nextActions[i]}');
      }
    }
    return buf.toString().trimRight();
  }
}

/// Strips credentials, Cookies, Authorization headers, search queries, and URL
/// query parameters from diagnostic text and URLs (N7 privacy invariant).
class DiagnosticSanitizer {
  DiagnosticSanitizer._();

  static final RegExp _urlRegex = RegExp(
    r'https?://[^\s\)\]\}\"\x27<>]+',
    caseSensitive: false,
  );
  static final RegExp _headerSecretRegex = RegExp(
    r'(Authorization|Cookie|Set-Cookie|X-Api-Key|X-Auth-Token)\s*:\s*[^\r\n]+',
    caseSensitive: false,
  );
  static final RegExp _bearerBasicRegex = RegExp(
    r'\b(Basic|Bearer)\s+[A-Za-z0-9\-._~+/]+=*',
    caseSensitive: false,
  );
  static final RegExp _quotedKvSecretRegex = RegExp(
    r'''(["']?[A-Za-z0-9_-]*(?:password|passwd|pwd|token|access_token|refresh_token|api[_-]?key|apikey|secret|cookie|session|sid|auth|sig|sign|ticket|credential)[A-Za-z0-9_-]*["']?\s*[:=]\s*)(["'])([^"'\r\n]+)\2''',
    caseSensitive: false,
  );
  static final RegExp _kvSecretRegex = RegExp(
    r'\b([A-Za-z0-9_]*(?:password|passwd|pwd|token|access_token|refresh_token|api_key|apikey|secret|cookie|session|sid|auth|sig|sign|ticket|user|username)[A-Za-z0-9_]*)\s*[:=]\s*[^&\s,;\"\x27\)\]]+',
    caseSensitive: false,
  );
  static const Set<String> _benignPathSegments = {
    'api',
    'v1',
    'v2',
    'v3',
    'opds',
    'root',
    'search',
    'books',
    'book',
    'manga',
    'comic',
    'comics',
    'home',
    'index',
    'feed',
    'catalog',
    'dl',
    'img',
    'images',
    'chapters',
    'chapter',
    'pages',
    'detail',
    'check',
  };

  /// Discard paths too, since some services put session tokens in them.
  static String sanitizeUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return '(空地址)';
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return '(无效地址)';
    }
    final portSuffix =
        uri.hasPort &&
            !((uri.scheme == 'http' && uri.port == 80) ||
                (uri.scheme == 'https' && uri.port == 443))
        ? ':${uri.port}'
        : '';
    final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    return '${uri.scheme}://$host$portSuffix';
  }

  /// Redacts all secrets, credentials, cookies, search queries, and URL query
  /// parameters from arbitrary diagnostic/error text.
  static String sanitizeText(
    String rawText, {
    BookSource? source,
    String? probeQuery,
  }) {
    var out = rawText;

    // 1. Redact every URL's userinfo + query string first.
    out = out.replaceAllMapped(_urlRegex, (m) => sanitizeUrl(m.group(0) ?? ''));

    // 2. Redact known per-source secret literals if present verbatim.
    if (source != null) {
      final secrets = <String>[
        source.authUsername,
        source.authPassword,
        source.cookieHeader,
        if (source.authUsername.trim().isNotEmpty &&
            source.authPassword.isNotEmpty)
          base64Encode(
            utf8.encode('${source.authUsername.trim()}:${source.authPassword}'),
          ),
      ];
      for (final secret in secrets) {
        final s = secret.trim();
        if (s.length >= 2) {
          out = out.replaceAll(s, '[已脱敏]');
        }
      }
      // Redact non-generic path segments & query values from source URLs so
      // path tokens / signed URL parameters cannot leak outside URL contexts.
      for (final rawSourceUrl in [source.baseUrl, source.searchUrlTemplate]) {
        final u = Uri.tryParse(rawSourceUrl.trim());
        if (u == null) continue;
        for (final seg in u.pathSegments) {
          final cleanSeg = seg.trim();
          if (cleanSeg.length >= 4 &&
              !cleanSeg.contains('{') &&
              !_benignPathSegments.contains(cleanSeg.toLowerCase())) {
            out = out.replaceAll(cleanSeg, '[已脱敏]');
          }
        }
        u.queryParameters.forEach((_, val) {
          final cleanVal = val.trim();
          if (cleanVal.length >= 3 && !cleanVal.contains('{')) {
            out = out.replaceAll(cleanVal, '[已脱敏]');
          }
        });
      }
      // Also redact individual cookie k=v segments from manual Cookie header.
      if (source.cookieHeader.trim().isNotEmpty) {
        for (final part in source.cookieHeader.split(';')) {
          final pair = part.trim();
          if (pair.isNotEmpty) {
            out = out.replaceAll(pair, '[已脱敏]');
            final eq = pair.indexOf('=');
            if (eq > 0) {
              final val = pair.substring(eq + 1).trim();
              if (val.length >= 3) {
                out = out.replaceAll(val, '[已脱敏]');
              }
            }
          }
        }
      }
    }

    // 3. Redact search query word (raw and URL-encoded forms).
    final q = probeQuery?.trim() ?? '';
    if (q.isNotEmpty) {
      out = out.replaceAll(q, '[查询词已脱敏]');
      final encoded = Uri.encodeQueryComponent(q);
      if (encoded != q && encoded.isNotEmpty) {
        out = out.replaceAll(encoded, '[查询词已脱敏]');
      }
    }

    // 4. Redact header/token patterns generically (H02: includes quoted JSON tokens & multi-cookie headers).
    out = out.replaceAllMapped(
      _headerSecretRegex,
      (m) => '${m.group(1)}: [已脱敏]',
    );
    out = out.replaceAllMapped(
      _bearerBasicRegex,
      (m) => '${m.group(1)} [已脱敏]',
    );
    out = out.replaceAllMapped(
      _quotedKvSecretRegex,
      (m) => '${m.group(1)}${m.group(2)}[已脱敏]${m.group(2)}',
    );
    out = out.replaceAllMapped(
      _kvSecretRegex,
      (m) => '${m.group(1)}=[已脱敏]',
    );

    return out.replaceAll(RegExp(r'\s+'), ' ').trim();
  }
}

/// Executes structured N7 connectivity diagnostics across all source types
/// (OPDS, Gutendex, Custom JSON, and Android JS/Jsoup manga sources).
class SourceDiagnosticsService {
  SourceDiagnosticsService({
    required BookSourceService bookSourceService,
    SourceCookieStore? cookieStore,
    this.globalUserAgentProvider,
    this.isAndroidProvider,
    this.platformLabelProvider,
  }) : _service = bookSourceService,
       cookieStore = cookieStore ?? bookSourceService.cookieStore;

  final BookSourceService _service;
  final SourceCookieStore cookieStore;
  final String Function()? globalUserAgentProvider;
  final bool Function()? isAndroidProvider;
  final String Function()? platformLabelProvider;

  bool get _isAndroid => isAndroidProvider?.call() ?? Platform.isAndroid;

  String get _platformName {
    final override = platformLabelProvider?.call();
    if (override != null && override.isNotEmpty) return override;
    if (_isAndroid) return 'Android';
    if (Platform.isWindows) return 'Windows';
    if (Platform.isMacOS) return 'macOS';
    return Platform.operatingSystem;
  }

  String _platformCapabilitySummary(BookSource source) {
    if (source.type == BookSourceType.legadoJs) {
      return _isAndroid
          ? '$_platformName · 支持内置 Rhino JS / Jsoup 网页漫画引擎'
          : '$_platformName · 暂不支持 Android 原生 JS/Jsoup 网页漫画引擎';
    }
    return '$_platformName · 支持 ${source.type.label} 标准网络与解析引擎';
  }

  Future<SourceDiagnosticReport> diagnose(
    BookSource source, {
    String probeQuery = '',
    RequestToken? token,
  }) async {
    final totalSw = Stopwatch()..start();
    final effectiveToken = token ?? RequestToken(timeout: const Duration(seconds: 20));
    final steps = <DiagnosticStepResult>[];
    final globalUa = globalUserAgentProvider?.call() ?? '';
    final resolvedUa = source.resolveUserAgent(globalDefault: globalUa);
    final sanitizedBase = DiagnosticSanitizer.sanitizeUrl(source.baseUrl);
    final platformSummary = _platformCapabilitySummary(source);

    SourceDiagnosticReport buildReport({
      required DiagnosticOutcome outcome,
      required DiagnosticStage? failedStage,
      required String summary,
      required List<String> nextActions,
      int itemCount = 0,
      int? httpStatusCode,
    }) {
      totalSw.stop();
      return SourceDiagnosticReport(
        sourceId: source.id,
        sourceName: DiagnosticSanitizer.sanitizeText(
          source.name, source: source, probeQuery: probeQuery,
        ),
        sourceTypeLabel: source.type.label,
        sanitizedBaseUrl: sanitizedBase,
        platformSummary: platformSummary,
        uaLayerLabel: resolvedUa.layer.label,
        outcome: outcome,
        failedStage: failedStage,
        totalDurationMs: totalSw.elapsedMilliseconds,
        itemCount: itemCount,
        httpStatusCode: httpStatusCode,
        steps: List<DiagnosticStepResult>.unmodifiable(steps.map((step) =>
          DiagnosticStepResult(
            stage: step.stage,
            passed: step.passed,
            skipped: step.skipped,
            durationMs: step.durationMs,
            summary: DiagnosticSanitizer.sanitizeText(
              step.summary, source: source, probeQuery: probeQuery,
            ),
          ),
        )),
        summary: DiagnosticSanitizer.sanitizeText(
          summary,
          source: source,
          probeQuery: probeQuery,
        ),
        nextActions: nextActions
            .map(
              (a) => DiagnosticSanitizer.sanitizeText(
                a,
                source: source,
                probeQuery: probeQuery,
              ),
            )
            .toList(growable: false),
        timestamp: DateTime.now(),
      );
    }

    // -----------------------------------------------------------------------
    // Stage 1: Platform capability & URL sanity
    // -----------------------------------------------------------------------
    final platformSw = Stopwatch()..start();
    if (source.type == BookSourceType.legadoJs && !_isAndroid) {
      platformSw.stop();
      steps.add(
        DiagnosticStepResult(
          stage: DiagnosticStage.platform,
          passed: false,
          durationMs: platformSw.elapsedMilliseconds,
          summary: '$_platformName 桌面端不支持执行 Android 原生 JS/Jsoup 规则',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.platformUnsupported,
        failedStage: DiagnosticStage.platform,
        summary: '当前平台（$_platformName）不支持 JS/Jsoup 网页漫画书源引擎',
        nextActions: const [
          '请在 Android 设备上测试并使用 JS/Jsoup 网页漫画书源',
          '在桌面端可改用 OPDS、Gutendex 或自定义 JSON 类型书源',
        ],
      );
    }
    platformSw.stop();
    steps.add(
      DiagnosticStepResult(
        stage: DiagnosticStage.platform,
        passed: true,
        durationMs: platformSw.elapsedMilliseconds,
        summary: platformSummary,
      ),
    );

    final trimmedQuery = probeQuery.trim();
    final targetRaw = trimmedQuery.isEmpty
        ? source.baseUrl.trim()
        : source.searchUrlTemplate.replaceAll(
            '{query}',
            Uri.encodeQueryComponent(trimmedQuery),
          );
    final targetUri = Uri.tryParse(targetRaw);
    if (targetUri == null ||
        !targetUri.hasScheme ||
        (targetUri.scheme != 'http' && targetUri.scheme != 'https') ||
        targetUri.host.isEmpty) {
      steps.add(
        const DiagnosticStepResult(
          stage: DiagnosticStage.connection,
          passed: false,
          durationMs: 0,
          summary: '书源地址格式无效，缺少 http/https 协议或域名',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.connectionFailed,
        failedStage: DiagnosticStage.connection,
        summary: '书源地址格式无效，无法发起网络连接',
        nextActions: const [
          '打开「书源域名与地址」检查是否包含完整 http:// 或 https:// 域名',
          '确认地址中没有多余空格或无效字符后重新测试',
        ],
      );
    }

    // -----------------------------------------------------------------------
    // Branch A: Android JS/Jsoup native manga source
    // -----------------------------------------------------------------------
    if (source.type == BookSourceType.legadoJs) {
      return _diagnoseLegadoJs(
        source: source,
        trimmedQuery: trimmedQuery,
        token: effectiveToken,
        steps: steps,
        globalUa: globalUa,
        buildReport: buildReport,
      );
    }

    // -----------------------------------------------------------------------
    // Branch B: Dart HTTP sources (OPDS / Gutendex / Custom JSON)
    // -----------------------------------------------------------------------
    final connSw = Stopwatch()..start();
    late final DiagnosticHttpSnapshot snapshot;
    try {
      snapshot = await _service.fetchRawForDiagnostics(
        targetUri,
        source: source,
        token: effectiveToken.createChild(
          suffix: 'diag_http',
          maxTimeout: const Duration(seconds: 15),
        ),
        allowRetry: false,
      );
    } on RequestCancelledException {
      rethrow;
    } on TimeoutException {
      connSw.stop();
      steps.add(
        DiagnosticStepResult(
          stage: DiagnosticStage.connection,
          passed: false,
          durationMs: connSw.elapsedMilliseconds,
          summary: '连接或等待响应超时（${connSw.elapsedMilliseconds}ms）',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.timeout,
        failedStage: DiagnosticStage.connection,
        summary: '请求超时，目标站点在限定时间内未返回完整响应',
        nextActions: const [
          '检查当前网络连接或代理/VPN 状态是否正常',
          '点击「在浏览器中打开」确认目标站点域名是否仍可访问',
          '若站点响应偏慢，可开启「限速下载」并稍后重试',
        ],
      );
    } on SocketException catch (e) {
      connSw.stop();
      final detail = DiagnosticSanitizer.sanitizeText(
        e.message,
        source: source,
        probeQuery: probeQuery,
      );
      steps.add(
        DiagnosticStepResult(
          stage: DiagnosticStage.connection,
          passed: false,
          durationMs: connSw.elapsedMilliseconds,
          summary: '无法连接目标服务器：$detail',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.connectionFailed,
        failedStage: DiagnosticStage.connection,
        summary: '网络连接失败（DNS 解析失败或目标端口拒绝连接）',
        nextActions: const [
          '检查书源域名是否已更换、失效或存在拼写错误',
          '检查本地网络、DNS 或代理设置后重新测试',
        ],
      );
    } on HandshakeException {
      connSw.stop();
      steps.add(
        DiagnosticStepResult(
          stage: DiagnosticStage.connection,
          passed: false,
          durationMs: connSw.elapsedMilliseconds,
          summary: 'HTTPS/TLS 证书握手失败',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.connectionFailed,
        failedStage: DiagnosticStage.connection,
        summary: 'HTTPS 证书握手失败，无法建立安全连接',
        nextActions: const [
          '点击「在浏览器中打开」确认站点证书是否过期或被劫持',
          '确认设备系统时间准确，必要时更换可用镜像域名',
        ],
      );
    } catch (e) {
      connSw.stop();
      final msg = DiagnosticSanitizer.sanitizeText(
        e.toString(),
        source: source,
        probeQuery: probeQuery,
      );
      final isTimeout = msg.toLowerCase().contains('timeout') || msg.contains('超时');
      steps.add(
        DiagnosticStepResult(
          stage: DiagnosticStage.connection,
          passed: false,
          durationMs: connSw.elapsedMilliseconds,
          summary: isTimeout ? '网络请求超时' : '网络请求异常：$msg',
        ),
      );
      return buildReport(
        outcome: isTimeout
            ? DiagnosticOutcome.timeout
            : DiagnosticOutcome.connectionFailed,
        failedStage: DiagnosticStage.connection,
        summary: isTimeout ? '网络请求超时' : '网络连接异常：$msg',
        nextActions: const [
          '检查网络连接与书源地址配置',
          '点击「在浏览器中打开」核实站点可达性',
        ],
      );
    }
    connSw.stop();
    steps.add(
      DiagnosticStepResult(
        stage: DiagnosticStage.connection,
        passed: true,
        durationMs: connSw.elapsedMilliseconds,
        summary: '已连接并收到响应（${snapshot.bodyBytes.length} 字节）',
      ),
    );

    // Stage 3 & 4: Response status & Authentication/Login classification
    final status = snapshot.statusCode;
    if (status == 401 || status == 403) {
      steps.add(
        DiagnosticStepResult(
          stage: DiagnosticStage.response,
          passed: true,
          durationMs: 0,
          summary: '收到服务器状态码 HTTP $status',
        ),
      );
      steps.add(
        DiagnosticStepResult(
          stage: DiagnosticStage.auth,
          passed: false,
          durationMs: 0,
          summary: status == 401
              ? '服务端要求身份认证（HTTP 401 Unauthorized）'
              : '服务端拒绝访问或会话已失效（HTTP 403 Forbidden）',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.authFailed,
        failedStage: DiagnosticStage.auth,
        httpStatusCode: status,
        summary: status == 401
            ? '登录鉴权失败（HTTP 401），未提供或凭据已失效'
            : '访问被拒绝（HTTP 403），可能登录态过期或触发防爬校验',
        nextActions: const [
          '检查「访问认证 (Basic Auth)」或「设置 Cookies」是否有效',
          '尝试点击「清除本源会话」后重新登录，或切换「UserAgent 标识」',
        ],
      );
    }

    if (status < 200 || status >= 300) {
      steps.add(
        DiagnosticStepResult(
          stage: DiagnosticStage.response,
          passed: false,
          durationMs: 0,
          summary: '服务器返回非成功状态码 HTTP $status',
        ),
      );
      final actions = status == 429
          ? const [
              '目标站点触发了频率限制（HTTP 429），建议开启「限速下载」',
              '等待 1～2 分钟后再试，避免高频并发刷新',
            ]
          : status >= 500
          ? [
              '目标书源服务器当前出现内部故障（HTTP $status），可稍后重试',
              '点击「在浏览器中打开」确认站点是否维护中或已迁移域名',
            ]
          : [
              '检查「书源域名与地址」中的接口路径是否正确（HTTP $status）',
              '点击「在浏览器中打开」核对有效入口地址',
            ];
      return buildReport(
        outcome: DiagnosticOutcome.responseError,
        failedStage: DiagnosticStage.response,
        httpStatusCode: status,
        summary: '服务端响应异常（HTTP $status）',
        nextActions: actions,
      );
    }

    steps.add(
      DiagnosticStepResult(
        stage: DiagnosticStage.response,
        passed: true,
        durationMs: 0,
        summary: 'HTTP $status OK',
      ),
    );

    final bodyText = utf8.decode(snapshot.bodyBytes, allowMalformed: true);

    // Heuristic login-wall / captcha detection when an API/OPDS source gets an HTML login page
    final ctLower = snapshot.contentType.toLowerCase();
    final trimmedBody = bodyText.trimLeft();
    final looksLikeHtml =
        ctLower.contains('text/html') ||
        trimmedBody.startsWith('<!DOCTYPE html') ||
        trimmedBody.startsWith('<html');
    final lowerSample = trimmedBody
        .substring(0, trimmedBody.length.clamp(0, 2048))
        .toLowerCase();
    if (looksLikeHtml && _looksLikeLoginWall(lowerSample)) {
      steps.add(
        const DiagnosticStepResult(
          stage: DiagnosticStage.auth,
          passed: false,
          durationMs: 0,
          summary: '返回了登录页或人机验证页，当前会话未授权',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.authFailed,
        failedStage: DiagnosticStage.auth,
        httpStatusCode: status,
        summary: '检测到登录拦截或人机校验页面，当前 Cookie/认证已失效',
        nextActions: const [
          '请更新「设置 Cookies」或「访问认证 (Basic Auth)」',
          '先点击「清除本源会话」清理过期运行态后再试',
        ],
      );
    }

    steps.add(
      const DiagnosticStepResult(
        stage: DiagnosticStage.auth,
        passed: true,
        durationMs: 0,
        summary: '鉴权与会话状态正常',
      ),
    );

    // Stage 5: Rule parsing
    final parseSw = Stopwatch()..start();
    late final List<RemoteBookEntry> entries;
    try {
      switch (source.type) {
        case BookSourceType.gutendex:
          entries = BookSourceService.parseGutendexJson(bodyText, source);
        case BookSourceType.opds:
          entries = BookSourceService.parseOpdsXml(
            bodyText,
            source,
            baseUri: snapshot.finalUri,
          );
        case BookSourceType.customJson:
          entries = BookSourceService.parseCustomJson(
            bodyText,
            source,
            baseUri: snapshot.finalUri,
          );
        case BookSourceType.legadoJs:
          entries = const [];
      }
    } catch (e) {
      parseSw.stop();
      final detail = DiagnosticSanitizer.sanitizeText(
        e.toString(),
        source: source,
        probeQuery: probeQuery,
      );
      steps.add(
        DiagnosticStepResult(
          stage: DiagnosticStage.ruleParse,
          passed: false,
          durationMs: parseSw.elapsedMilliseconds,
          summary: '返回内容与 ${source.type.label} 规则不匹配：$detail',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.ruleNoMatch,
        failedStage: DiagnosticStage.ruleParse,
        httpStatusCode: status,
        summary: '规则解析失败：响应格式与当前书源规则不匹配',
        nextActions: const [
          '核对书源类型（OPDS / Gutendex / 自定义 JSON）与接口实际返回格式是否一致',
          '检查自定义 JSON 列表路径、字段映射或改用正确接口地址',
        ],
      );
    }
    parseSw.stop();
    steps.add(
      DiagnosticStepResult(
        stage: DiagnosticStage.ruleParse,
        passed: true,
        durationMs: parseSw.elapsedMilliseconds,
        summary: '规则解析通过，提取到 ${entries.length} 条记录',
      ),
    );

    // Stage 6: Empty result check
    if (entries.isEmpty) {
      steps.add(
        const DiagnosticStepResult(
          stage: DiagnosticStage.emptyResult,
          passed: false,
          durationMs: 0,
          summary: '响应可解析但返回 0 条书目',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.emptyResult,
        failedStage: DiagnosticStage.emptyResult,
        httpStatusCode: status,
        itemCount: 0,
        summary: '连接和响应均正常，但当前入口未返回可用书籍（空内容）',
        nextActions: const [
          '若该书源不支持无关键词首页浏览，请回到「发现」页输入书名搜索验证',
          '若确应有内容，请检查列表路径或节点选择器是否因站点改版失效',
        ],
      );
    }

    steps.add(
      DiagnosticStepResult(
        stage: DiagnosticStage.emptyResult,
        passed: true,
        durationMs: 0,
        summary: '校验通过（共 ${entries.length} 条有效书目）',
      ),
    );

    // Stage 7: Cover image load probe using unified N5 image headers
    return _probeFirstCoverAndFinish(
      source: source,
      entries: entries,
      globalUa: globalUa,
      token: effectiveToken,
      httpStatusCode: status,
      steps: steps,
      buildReport: buildReport,
    );
  }

  Future<SourceDiagnosticReport> _diagnoseLegadoJs({
    required BookSource source,
    required String trimmedQuery,
    required RequestToken token,
    required List<DiagnosticStepResult> steps,
    required String globalUa,
    required SourceDiagnosticReport Function({
      required DiagnosticOutcome outcome,
      required DiagnosticStage? failedStage,
      required String summary,
      required List<String> nextActions,
      int itemCount,
      int? httpStatusCode,
    })
    buildReport,
  }) async {
    final sw = Stopwatch()..start();
    late final List<RemoteBookEntry> entries;
    try {
      entries = await _service.searchOrBrowse(
        source,
        query: trimmedQuery,
        token: token.createChild(
          suffix: 'diag_js',
          maxTimeout: const Duration(seconds: 18),
        ),
        priority: RequestPriority.interactive,
      );
    } on RequestCancelledException {
      rethrow;
    } catch (e) {
      sw.stop();
      final rawMsg = e.toString();
      final lower = rawMsg.toLowerCase();
      final statusMatch = RegExp(r'HTTP\s+(\d{3})').firstMatch(rawMsg);
      final statusCode = statusMatch != null
          ? int.tryParse(statusMatch.group(1)!)
          : null;

      if (statusCode == 401 ||
          statusCode == 403 ||
          lower.contains('unauthorized') ||
          lower.contains('forbidden') ||
          rawMsg.contains('登录')) {
        steps.add(
          DiagnosticStepResult(
            stage: DiagnosticStage.connection,
            passed: true,
            durationMs: sw.elapsedMilliseconds,
            summary: '原生引擎已收到站点响应',
          ),
        );
        steps.add(
          DiagnosticStepResult(
            stage: DiagnosticStage.auth,
            passed: false,
            durationMs: 0,
            summary: statusCode != null
                ? '访问被拒绝或登录失效（HTTP $statusCode）'
                : '站点返回未授权或需登录校验',
          ),
        );
        return buildReport(
          outcome: DiagnosticOutcome.authFailed,
          failedStage: DiagnosticStage.auth,
          httpStatusCode: statusCode,
          summary: '登录鉴权失败或站点拦截了当前会话',
          nextActions: const [
            '尝试更新「设置 Cookies」或切换「UserAgent 标识」',
            '点击「清除本源会话」后再重新测试',
          ],
        );
      }

      if (lower.contains('timeout') ||
          rawMsg.contains('超时') ||
          rawMsg.contains('剩余预算时间')) {
        steps.add(
          DiagnosticStepResult(
            stage: DiagnosticStage.connection,
            passed: false,
            durationMs: sw.elapsedMilliseconds,
            summary: '原生引擎请求或脚本执行超时（${sw.elapsedMilliseconds}ms）',
          ),
        );
        return buildReport(
          outcome: DiagnosticOutcome.timeout,
          failedStage: DiagnosticStage.connection,
          summary: '请求超时，站点或规则脚本在时限内未完成响应',
          nextActions: const [
            '检查网络或代理状态，点击「在浏览器中打开」确认站点可达',
            '开启「限速下载」后重试，或检查规则内脚本是否存在阻塞',
          ],
        );
      }

      if (statusCode != null && (statusCode < 200 || statusCode >= 300)) {
        steps.add(
          DiagnosticStepResult(
            stage: DiagnosticStage.connection,
            passed: true,
            durationMs: sw.elapsedMilliseconds,
            summary: '已连接目标站点',
          ),
        );
        steps.add(
          DiagnosticStepResult(
            stage: DiagnosticStage.response,
            passed: false,
            durationMs: 0,
            summary: '服务器返回异常状态码 HTTP $statusCode',
          ),
        );
        return buildReport(
          outcome: DiagnosticOutcome.responseError,
          failedStage: DiagnosticStage.response,
          httpStatusCode: statusCode,
          summary: '站点响应异常（HTTP $statusCode）',
          nextActions: statusCode == 429
              ? const ['站点限流（HTTP 429），请开启「限速下载」并稍后重试']
              : const ['检查书源域名是否有效，或点击「在浏览器中打开」确认站点状态'],
        );
      }

      if (rawMsg.contains('缺少 rule') ||
          rawMsg.contains('解析失败') ||
          rawMsg.contains('不是有效 JSON') ||
          lower.contains('rhino') ||
          rawMsg.contains('脚本') ||
          rawMsg.contains('规则')) {
        steps.add(
          DiagnosticStepResult(
            stage: DiagnosticStage.connection,
            passed: true,
            durationMs: sw.elapsedMilliseconds,
            summary: '网络阶段已执行',
          ),
        );
        steps.add(
          DiagnosticStepResult(
            stage: DiagnosticStage.ruleParse,
            passed: false,
            durationMs: 0,
            summary: DiagnosticSanitizer.sanitizeText(
              rawMsg.replaceFirst('Exception: ', ''),
              source: source,
              probeQuery: trimmedQuery,
            ),
          ),
        );
        return buildReport(
          outcome: DiagnosticOutcome.ruleNoMatch,
          failedStage: DiagnosticStage.ruleParse,
          summary: 'JS/Jsoup 规则执行或选择器解析失败',
          nextActions: const [
            '打开「JS/Jsoup 爬虫规则」检查 ruleSearch / ruleExplore 选择器与脚本',
            '若站点已改版，请更新对应图源规则包',
          ],
        );
      }

      steps.add(
        DiagnosticStepResult(
          stage: DiagnosticStage.connection,
          passed: false,
          durationMs: sw.elapsedMilliseconds,
          summary: DiagnosticSanitizer.sanitizeText(
            rawMsg.replaceFirst('Exception: ', ''),
            source: source,
            probeQuery: trimmedQuery,
          ),
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.connectionFailed,
        failedStage: DiagnosticStage.connection,
        summary: '无法连接到书源站点，请检查域名和网络环境',
        nextActions: const [
          '点击「在浏览器中打开」验证域名是否可访问',
          '检查代理/DNS 设置后重试',
        ],
      );
    }

    sw.stop();
    steps.addAll([
      DiagnosticStepResult(
        stage: DiagnosticStage.connection,
        passed: true,
        durationMs: sw.elapsedMilliseconds,
        summary: '原生引擎连接与抓取成功',
      ),
      const DiagnosticStepResult(
        stage: DiagnosticStage.response,
        passed: true,
        durationMs: 0,
        summary: 'HTTP 200 OK',
      ),
      const DiagnosticStepResult(
        stage: DiagnosticStage.auth,
        passed: true,
        durationMs: 0,
        summary: '鉴权与会话正常',
      ),
      DiagnosticStepResult(
        stage: DiagnosticStage.ruleParse,
        passed: true,
        durationMs: 0,
        summary: '规则解析通过，提取到 ${entries.length} 条漫画/书籍',
      ),
    ]);

    if (entries.isEmpty) {
      steps.add(
        const DiagnosticStepResult(
          stage: DiagnosticStage.emptyResult,
          passed: false,
          durationMs: 0,
          summary: '规则执行完成但未匹配到任何条目（0 条）',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.emptyResult,
        failedStage: DiagnosticStage.emptyResult,
        httpStatusCode: 200,
        itemCount: 0,
        summary: '请求成功但未匹配到内容，可能无首页推荐或页面结构已变动',
        nextActions: const [
          '尝试在「发现」页输入关键词搜索（部分图源仅支持搜索不支持首页推荐）',
          '若搜索也为空，请检查「JS/Jsoup 爬虫规则」中的列表选择器',
        ],
      );
    }

    steps.add(
      DiagnosticStepResult(
        stage: DiagnosticStage.emptyResult,
        passed: true,
        durationMs: 0,
        summary: '校验通过（共 ${entries.length} 条有效条目）',
      ),
    );

    return _probeFirstCoverAndFinish(
      source: source,
      entries: entries,
      globalUa: globalUa,
      token: token,
      httpStatusCode: 200,
      steps: steps,
      buildReport: buildReport,
    );
  }

  Future<SourceDiagnosticReport> _probeFirstCoverAndFinish({
    required BookSource source,
    required List<RemoteBookEntry> entries,
    required String globalUa,
    required RequestToken token,
    required int httpStatusCode,
    required List<DiagnosticStepResult> steps,
    required SourceDiagnosticReport Function({
      required DiagnosticOutcome outcome,
      required DiagnosticStage? failedStage,
      required String summary,
      required List<String> nextActions,
      int itemCount,
      int? httpStatusCode,
    })
    buildReport,
  }) async {
    String? coverUrl;
    for (final entry in entries) {
      final candidate = entry.coverUrl?.trim();
      if (candidate != null &&
          (candidate.startsWith('http://') ||
              candidate.startsWith('https://'))) {
        coverUrl = candidate;
        break;
      }
    }

    if (coverUrl == null) {
      steps.add(
        const DiagnosticStepResult(
          stage: DiagnosticStage.imageLoad,
          passed: true,
          skipped: true,
          durationMs: 0,
          summary: '返回结果不含远端封面图，已跳过图片探测',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.success,
        failedStage: null,
        httpStatusCode: httpStatusCode,
        itemCount: entries.length,
        summary: '连通正常，共解析到 ${entries.length} 条有效书目',
        nextActions: const ['可直接返回「发现」页进行浏览或并发搜索'],
      );
    }

    final imgSw = Stopwatch()..start();
    final resolvedCover = ImageRequestHeaders.resolve(
      imageUrl: coverUrl,
      source: source,
      globalDefaultUserAgent: globalUa,
      cookieStore: cookieStore,
      referer: source.baseUrl,
    );

    try {
      final probe = await _service.probeImageForDiagnostics(
        resolvedCover,
        token: token.createChild(
          suffix: 'diag_img',
          maxTimeout: const Duration(seconds: 8),
        ),
      );
      imgSw.stop();
      if (probe.isOk) {
        steps.add(
          DiagnosticStepResult(
            stage: DiagnosticStage.imageLoad,
            passed: true,
            durationMs: imgSw.elapsedMilliseconds,
            summary:
                '封面图加载正常（HTTP ${probe.statusCode} · ${probe.byteLength} 字节）',
          ),
        );
        return buildReport(
          outcome: DiagnosticOutcome.success,
          failedStage: null,
          httpStatusCode: httpStatusCode,
          itemCount: entries.length,
          summary: '连通正常，解析到 ${entries.length} 条书目且封面图加载通过',
          nextActions: const ['书源全链路健康，可直接用于搜索、浏览与阅读'],
        );
      }

      steps.add(
        DiagnosticStepResult(
          stage: DiagnosticStage.imageLoad,
          passed: false,
          durationMs: imgSw.elapsedMilliseconds,
          summary: probe.statusCode >= 200 && probe.statusCode < 300
              ? '图片地址返回非图片内容（Content-Type: ${probe.contentType.isEmpty ? '未知' : probe.contentType}）'
              : '封面图加载失败（HTTP ${probe.statusCode}）',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.imageFailed,
        failedStage: DiagnosticStage.imageLoad,
        httpStatusCode: probe.statusCode,
        itemCount: entries.length,
        summary:
            '书目解析成功（${entries.length} 条），但封面图加载失败（HTTP ${probe.statusCode}）',
        nextActions: probe.statusCode == 401 || probe.statusCode == 403
            ? [
                '图床返回拒绝访问（HTTP ${probe.statusCode}），可能需匹配 Referer、登录态或更换 UA',
                '尝试调整「UserAgent 标识」或先清除会话后重新登录',
              ]
            : const [
                '图床节点暂时不可用或返回非图片数据，可稍后重试',
                '确认代理规则是否放行该图源对应的图片 CDN 域名',
              ],
      );
    } on RequestCancelledException {
      rethrow;
    } on TimeoutException {
      imgSw.stop();
      steps.add(
        DiagnosticStepResult(
          stage: DiagnosticStage.imageLoad,
          passed: false,
          durationMs: imgSw.elapsedMilliseconds,
          summary: '封面图加载超时（${imgSw.elapsedMilliseconds}ms）',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.imageFailed,
        failedStage: DiagnosticStage.imageLoad,
        httpStatusCode: httpStatusCode,
        itemCount: entries.length,
        summary: '书目解析成功（${entries.length} 条），但封面图床连接超时',
        nextActions: const [
          '图床响应过慢或被网络阻断，请检查代理或图床可用性',
        ],
      );
    } on http.ClientException catch (e) {
      imgSw.stop();
      steps.add(
        DiagnosticStepResult(
          stage: DiagnosticStage.imageLoad,
          passed: false,
          durationMs: imgSw.elapsedMilliseconds,
          summary:
              '封面图网络异常：${DiagnosticSanitizer.sanitizeText(e.message, source: source)}',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.imageFailed,
        failedStage: DiagnosticStage.imageLoad,
        httpStatusCode: httpStatusCode,
        itemCount: entries.length,
        summary: '书目解析成功（${entries.length} 条），但封面图请求失败',
        nextActions: const ['检查图床域名可达性及网络代理配置'],
      );
    } catch (e) {
      imgSw.stop();
      steps.add(
        DiagnosticStepResult(
          stage: DiagnosticStage.imageLoad,
          passed: false,
          durationMs: imgSw.elapsedMilliseconds,
          summary:
              '封面图加载异常：${DiagnosticSanitizer.sanitizeText(e.toString(), source: source)}',
        ),
      );
      return buildReport(
        outcome: DiagnosticOutcome.imageFailed,
        failedStage: DiagnosticStage.imageLoad,
        httpStatusCode: httpStatusCode,
        itemCount: entries.length,
        summary: '书目解析成功（${entries.length} 条），但封面图加载异常',
        nextActions: const ['检查图床域名与请求头配置后重试'],
      );
    }
  }

  /// Runs the M4-A five-stage health pipeline (`search -> detail -> toc ->
  /// pages -> image`) while preserving N7 failure categories and unified M4-B
  /// redaction. Never mutates or disables [source].
  Future<SourcePipelineHealthReport> diagnosePipeline(
    BookSource source, {
    String probeQuery = '',
    RequestToken? token,
  }) async {
    final effectiveToken =
        token ?? RequestToken(timeout: const Duration(seconds: 30));
    final globalUa = globalUserAgentProvider?.call() ?? '';
    final resolvedUa = source.resolveUserAgent(globalDefault: globalUa);
    final sanitizedBase = DiagnosticSanitizer.sanitizeUrl(source.baseUrl);
    final platformSummary = _platformCapabilitySummary(source);

    String clean(String text) => DiagnosticSanitizer.sanitizeText(
      text,
      source: source,
      probeQuery: probeQuery,
    );

    PipelineStageResult sanitizeStage(PipelineStageResult r) =>
        PipelineStageResult(
          stage: r.stage,
          status: r.status,
          durationMs: r.durationMs,
          resultCount: r.resultCount,
          failureCategory: r.failureCategory,
          summary: clean(r.summary),
          nextAction: clean(r.nextAction),
        );

    final baseReport = await diagnose(
      source,
      probeQuery: probeQuery,
      token: effectiveToken,
    );

    final searchFailed =
        baseReport.failedStage != null &&
        baseReport.failedStage != DiagnosticStage.imageLoad;
    final searchDurationMs = baseReport.steps
        .where((s) => s.stage != DiagnosticStage.imageLoad)
        .fold<int>(0, (acc, s) => acc + s.durationMs);
    final imageStep = baseReport.steps
        .cast<DiagnosticStepResult?>()
        .firstWhere(
          (s) => s?.stage == DiagnosticStage.imageLoad,
          orElse: () => null,
        );

    final searchStage = sanitizeStage(
      PipelineStageResult(
        stage: PipelineStage.search,
        status: searchFailed
            ? PipelineStageStatus.failed
            : PipelineStageStatus.passed,
        durationMs: searchDurationMs,
        resultCount: baseReport.itemCount,
        failureCategory: searchFailed ? baseReport.outcome : null,
        summary: searchFailed
            ? baseReport.summary
            : '搜索/抓取通过，提取到 ${baseReport.itemCount} 条有效条目',
        nextAction: searchFailed && baseReport.nextActions.isNotEmpty
            ? baseReport.nextActions.first
            : '',
      ),
    );

    // Non-JS standard sources (OPDS / Gutendex / CustomJSON) do not have
    // separate manga detail/toc/pages stages -> explicitly mark notApplicable.
    if (source.type != BookSourceType.legadoJs) {
      final stages = <PipelineStageResult>[
        searchStage,
        sanitizeStage(
          PipelineStageResult(
            stage: PipelineStage.detail,
            status: PipelineStageStatus.notApplicable,
            summary: '${source.type.label}书源无独立详情页抓取阶段',
          ),
        ),
        sanitizeStage(
          PipelineStageResult(
            stage: PipelineStage.toc,
            status: PipelineStageStatus.notApplicable,
            summary: '${source.type.label}书源无独立章节目录阶段',
          ),
        ),
        sanitizeStage(
          PipelineStageResult(
            stage: PipelineStage.pages,
            status: PipelineStageStatus.notApplicable,
            summary: '${source.type.label}书源无独立漫画取页阶段',
          ),
        ),
        if (searchFailed)
          sanitizeStage(
            const PipelineStageResult(
              stage: PipelineStage.image,
              status: PipelineStageStatus.notExecuted,
              summary: '前置搜索阶段失败，未执行图片探测',
            ),
          )
        else if (imageStep == null || imageStep.skipped)
          sanitizeStage(
            const PipelineStageResult(
              stage: PipelineStage.image,
              status: PipelineStageStatus.notApplicable,
              summary: '当前结果不含可探测封面图',
            ),
          )
        else
          sanitizeStage(
            PipelineStageResult(
              stage: PipelineStage.image,
              status: imageStep.passed
                  ? PipelineStageStatus.passed
                  : PipelineStageStatus.failed,
              durationMs: imageStep.durationMs,
              resultCount: imageStep.passed ? 1 : 0,
              failureCategory: imageStep.passed
                  ? null
                  : DiagnosticOutcome.imageFailed,
              summary: imageStep.summary,
              nextAction: !imageStep.passed && baseReport.nextActions.isNotEmpty
                  ? baseReport.nextActions.first
                  : '',
            ),
          ),
      ];

      final healthy =
          !searchFailed &&
          stages.every((s) => s.status != PipelineStageStatus.failed);
      return SourcePipelineHealthReport(
        sourceId: source.id,
        sourceName: clean(source.name),
        sourceTypeLabel: source.type.label,
        sanitizedBaseUrl: sanitizedBase,
        platformSummary: platformSummary,
        uaLayerLabel: resolvedUa.layer.label,
        overallHealthy: healthy,
        stages: List<PipelineStageResult>.unmodifiable(stages),
        baseDiagnostic: baseReport,
        summary: clean(baseReport.summary),
        timestamp: DateTime.now(),
      );
    }

    // Legado JS/Jsoup manga sources: execute detail -> toc -> pages -> image
    // when search passed; otherwise mark downstream stages notExecuted.
    if (searchFailed) {
      final stages = <PipelineStageResult>[
        searchStage,
        for (final st in const [
          PipelineStage.detail,
          PipelineStage.toc,
          PipelineStage.pages,
          PipelineStage.image,
        ])
          sanitizeStage(
            PipelineStageResult(
              stage: st,
              status: PipelineStageStatus.notExecuted,
              summary: '前置搜索阶段失败，未执行${st.label}检测',
            ),
          ),
      ];
      return SourcePipelineHealthReport(
        sourceId: source.id,
        sourceName: clean(source.name),
        sourceTypeLabel: source.type.label,
        sanitizedBaseUrl: sanitizedBase,
        platformSummary: platformSummary,
        uaLayerLabel: resolvedUa.layer.label,
        overallHealthy: false,
        stages: List<PipelineStageResult>.unmodifiable(stages),
        baseDiagnostic: baseReport,
        summary: clean(baseReport.summary),
        timestamp: DateTime.now(),
      );
    }

    // Re-fetch first candidate entry for detail -> toc -> pages probing.
    final engine = _service.mangaEngine;
    final trimmedQuery = probeQuery.trim();
    List<RemoteBookEntry> searchHits = const [];
    try {
      searchHits = await _service.searchOrBrowse(
        source,
        query: trimmedQuery,
        token: effectiveToken.createChild(suffix: 'pipe_s'),
        priority: RequestPriority.interactive,
      );
    } catch (_) {
      searchHits = const [];
    }
    if (searchHits.isEmpty || searchHits.first.downloadUrl.trim().isEmpty) {
      final stages = <PipelineStageResult>[
        searchStage,
        for (final st in const [
          PipelineStage.detail,
          PipelineStage.toc,
          PipelineStage.pages,
          PipelineStage.image,
        ])
          sanitizeStage(
            PipelineStageResult(
              stage: st,
              status: PipelineStageStatus.notExecuted,
              summary: '未获取到带详情地址的候选作品，跳过${st.label}检测',
            ),
          ),
      ];
      return SourcePipelineHealthReport(
        sourceId: source.id,
        sourceName: clean(source.name),
        sourceTypeLabel: source.type.label,
        sanitizedBaseUrl: sanitizedBase,
        platformSummary: platformSummary,
        uaLayerLabel: resolvedUa.layer.label,
        overallHealthy: false,
        stages: List<PipelineStageResult>.unmodifiable(stages),
        baseDiagnostic: baseReport,
        summary: clean('搜索未返回可用作品详情地址'),
        timestamp: DateTime.now(),
      );
    }

    final sampleBook = searchHits.first;
    final stages = <PipelineStageResult>[searchStage];
    MangaBookInfo? detailInfo;
    final detailSw = Stopwatch()..start();
    try {
      detailInfo = await engine.bookInfo(
        source,
        sampleBook.downloadUrl,
        token: effectiveToken.createChild(suffix: 'pipe_detail'),
      );
      detailSw.stop();
      stages.add(
        sanitizeStage(
          PipelineStageResult(
            stage: PipelineStage.detail,
            status: PipelineStageStatus.passed,
            durationMs: detailSw.elapsedMilliseconds,
            resultCount: 1,
            summary: '作品详情抓取成功',
          ),
        ),
      );
    } catch (e) {
      detailSw.stop();
      stages.add(
        sanitizeStage(
          PipelineStageResult(
            stage: PipelineStage.detail,
            status: PipelineStageStatus.failed,
            durationMs: detailSw.elapsedMilliseconds,
            failureCategory: _classifyPipelineError(e),
            summary: '详情阶段失败：${e.toString()}',
            nextAction: '检查 ruleBookInfo 选择器或登录会话后重试',
          ),
        ),
      );
      for (final st in const [
        PipelineStage.toc,
        PipelineStage.pages,
        PipelineStage.image,
      ]) {
        stages.add(
          sanitizeStage(
            PipelineStageResult(
              stage: st,
              status: PipelineStageStatus.notExecuted,
              summary: '详情阶段失败，未执行${st.label}检测',
            ),
          ),
        );
      }
      return SourcePipelineHealthReport(
        sourceId: source.id,
        sourceName: clean(source.name),
        sourceTypeLabel: source.type.label,
        sanitizedBaseUrl: sanitizedBase,
        platformSummary: platformSummary,
        uaLayerLabel: resolvedUa.layer.label,
        overallHealthy: false,
        stages: List<PipelineStageResult>.unmodifiable(stages),
        baseDiagnostic: baseReport,
        summary: clean('详情页抓取失败，后续阶段未执行'),
        timestamp: DateTime.now(),
      );
    }

    // Stage 3: TOC
    final bookPayload = detailInfo.toMap();
    List<MangaChapter> chapters = const [];
    final tocSw = Stopwatch()..start();
    try {
      chapters = await engine.chapters(
        source,
        sampleBook.downloadUrl,
        book: bookPayload,
        token: effectiveToken.createChild(suffix: 'pipe_toc'),
      );
      tocSw.stop();
      if (chapters.isEmpty) {
        stages.add(
          sanitizeStage(
            PipelineStageResult(
              stage: PipelineStage.toc,
              status: PipelineStageStatus.failed,
              durationMs: tocSw.elapsedMilliseconds,
              resultCount: 0,
              failureCategory: DiagnosticOutcome.emptyResult,
              summary: '章节目录返回 0 条章节',
              nextAction: '检查 ruleToc 选择器或站点目录结构是否变动',
            ),
          ),
        );
        for (final st in const [PipelineStage.pages, PipelineStage.image]) {
          stages.add(
            sanitizeStage(
              PipelineStageResult(
                stage: st,
                status: PipelineStageStatus.notExecuted,
                summary: '目录阶段为空，未执行${st.label}检测',
              ),
            ),
          );
        }
        return SourcePipelineHealthReport(
          sourceId: source.id,
          sourceName: clean(source.name),
          sourceTypeLabel: source.type.label,
          sanitizedBaseUrl: sanitizedBase,
          platformSummary: platformSummary,
          uaLayerLabel: resolvedUa.layer.label,
          overallHealthy: false,
          stages: List<PipelineStageResult>.unmodifiable(stages),
          baseDiagnostic: baseReport,
          summary: clean('目录解析为空，后续阶段未执行'),
          timestamp: DateTime.now(),
        );
      }
      stages.add(
        sanitizeStage(
          PipelineStageResult(
            stage: PipelineStage.toc,
            status: PipelineStageStatus.passed,
            durationMs: tocSw.elapsedMilliseconds,
            resultCount: chapters.length,
            summary: '目录解析通过，共 ${chapters.length} 话',
          ),
        ),
      );
    } catch (e) {
      tocSw.stop();
      stages.add(
        sanitizeStage(
          PipelineStageResult(
            stage: PipelineStage.toc,
            status: PipelineStageStatus.failed,
            durationMs: tocSw.elapsedMilliseconds,
            failureCategory: _classifyPipelineError(e),
            summary: '目录阶段失败：${e.toString()}',
            nextAction: '检查 ruleToc 规则或会话权限后重试',
          ),
        ),
      );
      for (final st in const [PipelineStage.pages, PipelineStage.image]) {
        stages.add(
          sanitizeStage(
            PipelineStageResult(
              stage: st,
              status: PipelineStageStatus.notExecuted,
              summary: '目录阶段失败，未执行${st.label}检测',
            ),
          ),
        );
      }
      return SourcePipelineHealthReport(
        sourceId: source.id,
        sourceName: clean(source.name),
        sourceTypeLabel: source.type.label,
        sanitizedBaseUrl: sanitizedBase,
        platformSummary: platformSummary,
        uaLayerLabel: resolvedUa.layer.label,
        overallHealthy: false,
        stages: List<PipelineStageResult>.unmodifiable(stages),
        baseDiagnostic: baseReport,
        summary: clean('目录阶段失败，后续阶段未执行'),
        timestamp: DateTime.now(),
      );
    }

    // Stage 4: Pages
    final firstChapter = chapters.first;
    MangaPageBundle? pageBundle;
    final pagesSw = Stopwatch()..start();
    try {
      pageBundle = await engine.pages(
        source,
        firstChapter.url,
        book: bookPayload,
        chapter: firstChapter.toMap(),
        token: effectiveToken.createChild(suffix: 'pipe_pages'),
      );
      pagesSw.stop();
      if (pageBundle.images.isEmpty) {
        stages.add(
          sanitizeStage(
            PipelineStageResult(
              stage: PipelineStage.pages,
              status: PipelineStageStatus.failed,
              durationMs: pagesSw.elapsedMilliseconds,
              resultCount: 0,
              failureCategory: DiagnosticOutcome.emptyResult,
              summary: '正文取页返回 0 张图片',
              nextAction: '检查 ruleContent 选择器或账号阅读权限',
            ),
          ),
        );
        stages.add(
          sanitizeStage(
            const PipelineStageResult(
              stage: PipelineStage.image,
              status: PipelineStageStatus.notExecuted,
              summary: '取页返回 0 张图片，未执行图片探测',
            ),
          ),
        );
        return SourcePipelineHealthReport(
          sourceId: source.id,
          sourceName: clean(source.name),
          sourceTypeLabel: source.type.label,
          sanitizedBaseUrl: sanitizedBase,
          platformSummary: platformSummary,
          uaLayerLabel: resolvedUa.layer.label,
          overallHealthy: false,
          stages: List<PipelineStageResult>.unmodifiable(stages),
          baseDiagnostic: baseReport,
          summary: clean('正文取页为空，未执行图片加载探测'),
          timestamp: DateTime.now(),
        );
      }
      stages.add(
        sanitizeStage(
          PipelineStageResult(
            stage: PipelineStage.pages,
            status: PipelineStageStatus.passed,
            durationMs: pagesSw.elapsedMilliseconds,
            resultCount: pageBundle.images.length,
            summary: '正文取页通过，共 ${pageBundle.images.length} 页',
          ),
        ),
      );
    } catch (e) {
      pagesSw.stop();
      stages.add(
        sanitizeStage(
          PipelineStageResult(
            stage: PipelineStage.pages,
            status: PipelineStageStatus.failed,
            durationMs: pagesSw.elapsedMilliseconds,
            failureCategory: _classifyPipelineError(e),
            summary: '取页阶段失败：${e.toString()}',
            nextAction: '检查 ruleContent 脚本或登录会话后重试',
          ),
        ),
      );
      stages.add(
        sanitizeStage(
          const PipelineStageResult(
            stage: PipelineStage.image,
            status: PipelineStageStatus.notExecuted,
            summary: '取页阶段失败，未执行图片探测',
          ),
        ),
      );
      return SourcePipelineHealthReport(
        sourceId: source.id,
        sourceName: clean(source.name),
        sourceTypeLabel: source.type.label,
        sanitizedBaseUrl: sanitizedBase,
        platformSummary: platformSummary,
        uaLayerLabel: resolvedUa.layer.label,
        overallHealthy: false,
        stages: List<PipelineStageResult>.unmodifiable(stages),
        baseDiagnostic: baseReport,
        summary: clean('取页阶段失败，图片阶段未执行'),
        timestamp: DateTime.now(),
      );
    }

    // Stage 5: Image probe on first manga page
    final firstImg = pageBundle.images.first;
    final imgSw = Stopwatch()..start();
    try {
      final resolved = ImageRequestHeaders.resolve(
        imageUrl: firstImg.url,
        source: source,
        globalDefaultUserAgent: globalUa,
        cookieStore: cookieStore,
        referer: firstChapter.url,
        perImageHeaders: firstImg.headers,
      );
      final probe = await _service.probeImageForDiagnostics(
        resolved,
        token: effectiveToken.createChild(
          suffix: 'pipe_img',
          maxTimeout: const Duration(seconds: 8),
        ),
      );
      imgSw.stop();
      stages.add(
        sanitizeStage(
          PipelineStageResult(
            stage: PipelineStage.image,
            status: probe.isOk
                ? PipelineStageStatus.passed
                : PipelineStageStatus.failed,
            durationMs: imgSw.elapsedMilliseconds,
            resultCount: probe.isOk ? 1 : 0,
            failureCategory: probe.isOk ? null : DiagnosticOutcome.imageFailed,
            summary: probe.isOk
                ? '正文首图加载正常（HTTP ${probe.statusCode} · ${probe.byteLength} 字节）'
                : '正文首图加载失败（HTTP ${probe.statusCode}）',
            nextAction: probe.isOk ? '' : '检查图床防盗链 Referer、登录态或代理配置',
          ),
        ),
      );
    } catch (e) {
      imgSw.stop();
      stages.add(
        sanitizeStage(
          PipelineStageResult(
            stage: PipelineStage.image,
            status: PipelineStageStatus.failed,
            durationMs: imgSw.elapsedMilliseconds,
            failureCategory: DiagnosticOutcome.imageFailed,
            summary: '正文首图加载异常：${e.toString()}',
            nextAction: '检查图床域名与代理连通性',
          ),
        ),
      );
    }

    final healthy = stages.every((s) => s.status != PipelineStageStatus.failed);
    return SourcePipelineHealthReport(
      sourceId: source.id,
      sourceName: clean(source.name),
      sourceTypeLabel: source.type.label,
      sanitizedBaseUrl: sanitizedBase,
      platformSummary: platformSummary,
      uaLayerLabel: resolvedUa.layer.label,
      overallHealthy: healthy,
      stages: List<PipelineStageResult>.unmodifiable(stages),
      baseDiagnostic: baseReport,
      summary: clean(healthy ? '五阶段全链路检测全部通过' : '部分阶段检测失败，请查看分阶段明细'),
      timestamp: DateTime.now(),
    );
  }

  static DiagnosticOutcome _classifyPipelineError(Object error) {
    final msg = error.toString();
    final lower = msg.toLowerCase();
    if (lower.contains('401') ||
        lower.contains('403') ||
        lower.contains('unauthorized') ||
        lower.contains('forbidden') ||
        msg.contains('登录')) {
      return DiagnosticOutcome.authFailed;
    }
    if (lower.contains('timeout') || msg.contains('超时')) {
      return DiagnosticOutcome.timeout;
    }
    if (msg.contains('规则') ||
        msg.contains('脚本') ||
        lower.contains('rhino') ||
        msg.contains('解析')) {
      return DiagnosticOutcome.ruleNoMatch;
    }
    return DiagnosticOutcome.connectionFailed;
  }

  static bool _looksLikeLoginWall(String lowerSample) {
    final hasPasswordInput =
        lowerSample.contains('type="password"') ||
        lowerSample.contains("type='password'");
    final hasChallenge =
        lowerSample.contains('cf-browser-verification') ||
        lowerSample.contains('just a moment') ||
        lowerSample.contains('attention required') ||
        lowerSample.contains('captcha');
    final hasLoginTitle =
        lowerSample.contains('<title>login') ||
        lowerSample.contains('<title>sign in') ||
        lowerSample.contains('请先登录') ||
        lowerSample.contains('用户登录');
    return hasPasswordInput || hasChallenge || hasLoginTitle;
  }
}
