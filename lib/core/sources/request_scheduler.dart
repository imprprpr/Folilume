import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// Thrown when an in-flight or queued source task is cancelled intentionally
/// (e.g. switching sources, starting a newer search, or leaving a page).
/// UI layers treat this silently rather than displaying a network error.
class RequestCancelledException implements Exception {
  const RequestCancelledException({required this.taskId, this.reason = '已取消'});

  final String taskId;
  final String reason;

  @override
  String toString() => 'RequestCancelledException($taskId: $reason)';
}

/// Thrown when an outbound network or native engine call is blocked by
/// explicit offline mode or while offline preference hydration is pending/failed (H09).
class OfflineModeBlockedException extends StateError {
  OfflineModeBlockedException([
    super.message = '当前处于离线模式，已禁止发起外网请求',
  ]);
}

/// Priority lane for scheduling network and engine tasks (N6).
enum RequestPriority {
  /// User-facing interactive loads (reading chapters/pages, single-source open).
  interactive,

  /// Multi-source background work (concurrent global search).
  background,
}

/// Carries task identity, cooperative cancellation, and remaining deadline
/// budget across Dart HTTP calls and Android native engine requests (N4).
class RequestToken {
  RequestToken({
    String? taskId,
    Duration? timeout,
    DateTime? deadline,
    this.groupId,
  }) : taskId = taskId ?? _nextId(),
       deadline =
           deadline ?? (timeout != null ? DateTime.now().add(timeout) : null);

  static int _seq = 0;
  static String _nextId() =>
      'req_${DateTime.now().microsecondsSinceEpoch}_${++_seq}';

  final String taskId;
  final String? groupId;
  final DateTime? deadline;

  bool _cancelled = false;
  String _cancelReason = '已取消';
  final List<void Function()> _listeners = <void Function()>[];
  final Completer<void> _abortCompleter = Completer<void>();

  bool get isCancelled => _cancelled;
  String get cancelReason => _cancelReason;

  /// Completes when [cancel] is invoked; can be passed directly as
  /// `abortTrigger` to `package:http` [AbortableRequest].
  Future<void> get onCancelled => _abortCompleter.future;

  /// Remaining time before [deadline], or `null` if unbounded.
  /// Returns [Duration.zero] when already expired.
  Duration? get remainingTimeout {
    final d = deadline;
    if (d == null) return null;
    final diff = d.difference(DateTime.now());
    return diff.isNegative ? Duration.zero : diff;
  }

  /// Remaining milliseconds bounded to `[minMs, maxMs]`, or [fallbackMs] if
  /// no deadline was attached.
  int remainingTimeoutMs({
    int fallbackMs = 20000,
    int minMs = 250,
    int maxMs = 60000,
  }) {
    final rem = remainingTimeout;
    if (rem == null) return fallbackMs.clamp(minMs, maxMs);
    return rem.inMilliseconds.clamp(minMs, maxMs);
  }

  void throwIfCancelled() {
    if (_cancelled) {
      throw RequestCancelledException(taskId: taskId, reason: _cancelReason);
    }
  }

  void throwIfTimedOut() {
    final rem = remainingTimeout;
    if (rem != null && rem <= Duration.zero) {
      throw TimeoutException('请求已超过剩余预算时间');
    }
  }

  void addOnCancel(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeOnCancel(void Function() listener) {
    _listeners.remove(listener);
  }

  /// Idempotently cancels this token and all child tokens derived from it.
  void cancel({String reason = '已取消'}) {
    if (_cancelled) return;
    _cancelled = true;
    _cancelReason = reason;
    if (!_abortCompleter.isCompleted) {
      _abortCompleter.complete();
    }
    final snapshot = List<void Function()>.from(_listeners);
    _listeners.clear();
    for (final fn in snapshot) {
      try {
        fn();
      } catch (_) {
        // Keep cancelling all remaining hooks even if one throws.
      }
    }
  }

  /// Derives a child token linked to this token's cancellation whose deadline
  /// never exceeds either this token's deadline or `now + maxTimeout`.
  RequestToken createChild({String? suffix, Duration? maxTimeout}) {
    DateTime? childDeadline = deadline;
    if (maxTimeout != null) {
      final candidate = DateTime.now().add(maxTimeout);
      if (childDeadline == null || candidate.isBefore(childDeadline)) {
        childDeadline = candidate;
      }
    }
    final childId = suffix != null && suffix.isNotEmpty
        ? '${taskId}_$suffix'
        : _nextId();
    final child = RequestToken(
      taskId: childId,
      deadline: childDeadline,
      groupId: groupId ?? taskId,
    );
    if (_cancelled) {
      child.cancel(reason: _cancelReason);
    } else {
      void forward() => child.cancel(reason: _cancelReason);
      addOnCancel(forward);
      child.addOnCancel(() => removeOnCancel(forward));
    }
    return child;
  }

  /// Sleeps up to [duration] while aborting immediately if cancelled.
  Future<void> sleep(Duration duration) async {
    throwIfCancelled();
    if (duration <= Duration.zero) return;
    final completer = Completer<void>();
    late final Timer timer;
    void onAbort() {
      if (!completer.isCompleted) {
        timer.cancel();
        completer.completeError(
          RequestCancelledException(taskId: taskId, reason: _cancelReason),
        );
      }
    }

    timer = Timer(duration, () {
      removeOnCancel(onAbort);
      if (!completer.isCompleted) completer.complete();
    });
    addOnCancel(onAbort);
    try {
      await completer.future;
    } finally {
      removeOnCancel(onAbort);
    }
  }
}

/// Snapshot of scheduler concurrency and queue metrics (N6).
@immutable
class SchedulerStats {
  const SchedulerStats({
    required this.activeGlobal,
    required this.peakGlobal,
    required this.queuedCount,
    required this.activeBySource,
    required this.peakBySource,
    required this.totalCompleted,
    required this.totalCancelled,
    required this.totalRetries,
    required this.lastQueueWaitMs,
  });

  final int activeGlobal;
  final int peakGlobal;
  final int queuedCount;
  final Map<String, int> activeBySource;
  final Map<String, int> peakBySource;
  final int totalCompleted;
  final int totalCancelled;
  final int totalRetries;
  final int lastQueueWaitMs;
}

class _QueuedEntry<T> {
  _QueuedEntry({
    required this.sourceId,
    required this.priority,
    required this.rateLimited,
    required this.token,
    required this.enqueuedAt,
    required this.grantCompleter,
  });

  final String sourceId;
  final RequestPriority priority;
  final bool rateLimited;
  final RequestToken? token;
  final DateTime enqueuedAt;
  final Completer<void> grantCompleter;
  void Function()? cancelHook;
}

/// Global + per-source fair concurrency & rate-limit scheduler (N6).
///
/// Guarantees:
/// - Global concurrency cap (default 5) and per-source cap (default 2, or 1
///   when `rateLimitDownload` is enabled).
/// - Strict priority lane: [RequestPriority.interactive] tasks jump ahead of
///   queued [RequestPriority.background] tasks and reserve 1 interactive slot
///   so background global search never blocks interactive reading.
/// - Per-source fairness: a slow source filling its per-source cap never
///   blocks queued tasks targeting other sources.
/// - Queued cancellation: cancelling a queued [RequestToken] removes it from
///   the queue immediately with zero dangling occupancy.
class SourceRequestScheduler {
  SourceRequestScheduler({
    this.globalMaxConcurrency = 5,
    this.backgroundMaxConcurrency = 4,
    this.perSourceMaxConcurrency = 2,
    this.rateLimitedPerSourceMaxConcurrency = 1,
    this.rateLimitSpacing = const Duration(milliseconds: 500),
    this.maxRetries = 2,
    this.baseBackoff = const Duration(milliseconds: 300),
    this.maxBackoff = const Duration(milliseconds: 2000),
  });

  final int globalMaxConcurrency;
  final int backgroundMaxConcurrency;
  final int perSourceMaxConcurrency;
  final int rateLimitedPerSourceMaxConcurrency;
  final Duration rateLimitSpacing;
  final int maxRetries;
  final Duration baseBackoff;
  final Duration maxBackoff;

  int _activeGlobal = 0;
  int _activeBackground = 0;
  int _peakGlobal = 0;
  int _totalCompleted = 0;
  int _totalCancelled = 0;
  int _totalRetries = 0;
  int _lastQueueWaitMs = 0;

  final Map<String, int> _activeBySource = <String, int>{};
  final Map<String, int> _peakBySource = <String, int>{};
  final Map<String, DateTime> _nextAllowedAt = <String, DateTime>{};
  final Queue<_QueuedEntry<dynamic>> _interactiveQueue =
      Queue<_QueuedEntry<dynamic>>();
  final Queue<_QueuedEntry<dynamic>> _backgroundQueue =
      Queue<_QueuedEntry<dynamic>>();

  SchedulerStats get stats => SchedulerStats(
    activeGlobal: _activeGlobal,
    peakGlobal: _peakGlobal,
    queuedCount: _interactiveQueue.length + _backgroundQueue.length,
    activeBySource: Map<String, int>.unmodifiable(_activeBySource),
    peakBySource: Map<String, int>.unmodifiable(_peakBySource),
    totalCompleted: _totalCompleted,
    totalCancelled: _totalCancelled,
    totalRetries: _totalRetries,
    lastQueueWaitMs: _lastQueueWaitMs,
  );

  void recordRetry() => _totalRetries++;

  /// Computes a bounded retry backoff respecting optional [retryAfter] and
  /// the token's remaining timeout budget. Returns `null` if no retry should
  /// be attempted (retries exhausted or insufficient budget).
  Duration? computeRetryDelay({
    required int attemptIndex,
    RequestToken? token,
    Duration? retryAfter,
  }) {
    if (attemptIndex >= maxRetries) return null;
    if (token != null && token.isCancelled) return null;

    var delay =
        retryAfter ??
        Duration(
          milliseconds:
              baseBackoff.inMilliseconds * (1 << attemptIndex.clamp(0, 4)),
        );
    if (delay > maxBackoff) delay = maxBackoff;
    if (delay < const Duration(milliseconds: 50)) {
      delay = const Duration(milliseconds: 50);
    }

    final rem = token?.remainingTimeout;
    if (rem != null) {
      // Reserve at least 350ms for the retried network round-trip itself.
      final budget = rem - const Duration(milliseconds: 350);
      if (budget <= Duration.zero) return null;
      if (delay > budget) delay = budget;
    }
    return delay;
  }

  /// Acquires a concurrency slot respecting global, background-reserve, and
  /// per-source limits + optional rate-limit spacing, then runs [action].
  Future<T> run<T>({
    required String sourceId,
    required Future<T> Function() action,
    RequestPriority priority = RequestPriority.background,
    bool rateLimited = false,
    RequestToken? token,
  }) async {
    token?.throwIfCancelled();
    token?.throwIfTimedOut();

    final normalizedSource = sourceId.trim().isEmpty ? '_default' : sourceId;
    await _acquire(
      sourceId: normalizedSource,
      priority: priority,
      rateLimited: rateLimited,
      token: token,
    );

    try {
      token?.throwIfCancelled();
      token?.throwIfTimedOut();

      if (rateLimited) {
        final now = DateTime.now();
        final earliest = _nextAllowedAt[normalizedSource];
        if (earliest != null && earliest.isAfter(now)) {
          final wait = earliest.difference(now);
          if (token != null) {
            final budget = token.remainingTimeout;
            if (budget != null && budget <= wait) {
              await token.sleep(budget);
              throw TimeoutException('请求限速等待超时');
            }
            await token.sleep(wait);
          } else {
            await Future<void>.delayed(wait);
          }
        }
        _nextAllowedAt[normalizedSource] = DateTime.now().add(rateLimitSpacing);
      }

      token?.throwIfCancelled();
      token?.throwIfTimedOut();
      final result = await action();
      _totalCompleted++;
      return result;
    } on RequestCancelledException {
      _totalCancelled++;
      rethrow;
    } finally {
      _release(normalizedSource, priority);
    }
  }

  int _perSourceLimit(bool rateLimited) => rateLimited
      ? rateLimitedPerSourceMaxConcurrency
      : perSourceMaxConcurrency;

  bool _canStart(String sourceId, RequestPriority priority, bool rateLimited) {
    if (_activeGlobal >= globalMaxConcurrency) return false;
    if (priority == RequestPriority.background) {
      final bgCap = math.min(backgroundMaxConcurrency, globalMaxConcurrency);
      if (_activeBackground >= bgCap) return false;
    }
    final srcActive = _activeBySource[sourceId] ?? 0;
    return srcActive < _perSourceLimit(rateLimited);
  }

  void _markActive(String sourceId, RequestPriority priority) {
    _activeGlobal++;
    if (priority == RequestPriority.background) _activeBackground++;
    if (_activeGlobal > _peakGlobal) _peakGlobal = _activeGlobal;
    final nextSrc = (_activeBySource[sourceId] ?? 0) + 1;
    _activeBySource[sourceId] = nextSrc;
    final prevPeak = _peakBySource[sourceId] ?? 0;
    if (nextSrc > prevPeak) _peakBySource[sourceId] = nextSrc;
  }

  Future<void> _acquire({
    required String sourceId,
    required RequestPriority priority,
    required bool rateLimited,
    required RequestToken? token,
  }) async {
    token?.throwIfCancelled();
    if (_canStart(sourceId, priority, rateLimited)) {
      _markActive(sourceId, priority);
      _lastQueueWaitMs = 0;
      return;
    }

    final completer = Completer<void>();
    final entry = _QueuedEntry<void>(
      sourceId: sourceId,
      priority: priority,
      rateLimited: rateLimited,
      token: token,
      enqueuedAt: DateTime.now(),
      grantCompleter: completer,
    );

    final targetQueue = priority == RequestPriority.interactive
        ? _interactiveQueue
        : _backgroundQueue;
    targetQueue.addLast(entry);

    if (token != null) {
      void onCancel() {
        final removed = targetQueue.remove(entry);
        if (removed && !completer.isCompleted) {
          _totalCancelled++;
          completer.completeError(
            RequestCancelledException(
              taskId: token.taskId,
              reason: token.cancelReason,
            ),
          );
          _drainQueues();
        }
      }

      entry.cancelHook = onCancel;
      token.addOnCancel(onCancel);
    }

    final remaining = token?.remainingTimeout;
    final timer = remaining == null
        ? null
        : Timer(remaining, () {
            if (targetQueue.remove(entry) && !completer.isCompleted) {
              completer.completeError(TimeoutException('请求排队超时'));
              _drainQueues();
            }
          });
    try {
      await completer.future;
      _lastQueueWaitMs = DateTime.now()
          .difference(entry.enqueuedAt)
          .inMilliseconds;
    } finally {
      timer?.cancel();
      if (token != null && entry.cancelHook != null) {
        token.removeOnCancel(entry.cancelHook!);
      }
    }
  }

  void _release(String sourceId, RequestPriority priority) {
    _activeGlobal = math.max(0, _activeGlobal - 1);
    if (priority == RequestPriority.background) {
      _activeBackground = math.max(0, _activeBackground - 1);
    }
    final nextSrc = (_activeBySource[sourceId] ?? 1) - 1;
    if (nextSrc <= 0) {
      _activeBySource.remove(sourceId);
    } else {
      _activeBySource[sourceId] = nextSrc;
    }
    _drainQueues();
  }

  void _drainQueues() {
    // 1. Always wake eligible interactive tasks first.
    _drainSingleQueue(_interactiveQueue);
    // 2. Then wake eligible background tasks in fair order (skipping entries
    //    whose source is currently saturated so a slow source never blocks others).
    _drainSingleQueue(_backgroundQueue);
  }

  void _drainSingleQueue(Queue<_QueuedEntry<dynamic>> queue) {
    if (queue.isEmpty) return;
    final deferred = <_QueuedEntry<dynamic>>[];
    while (queue.isNotEmpty) {
      final entry = queue.removeFirst();
      final token = entry.token;
      if (token != null && token.isCancelled) {
        if (!entry.grantCompleter.isCompleted) {
          _totalCancelled++;
          entry.grantCompleter.completeError(
            RequestCancelledException(
              taskId: token.taskId,
              reason: token.cancelReason,
            ),
          );
        }
        continue;
      }
      if (token?.remainingTimeout == Duration.zero) {
        entry.grantCompleter.completeError(TimeoutException('请求排队超时'));
        continue;
      }
      if (_canStart(entry.sourceId, entry.priority, entry.rateLimited)) {
        if (token != null && entry.cancelHook != null) {
          token.removeOnCancel(entry.cancelHook!);
        }
        _markActive(entry.sourceId, entry.priority);
        if (!entry.grantCompleter.isCompleted) {
          entry.grantCompleter.complete();
        }
      } else {
        deferred.add(entry);
      }
    }
    for (final entry in deferred) {
      queue.addLast(entry);
    }
  }
}
