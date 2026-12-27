import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/book_source.dart';
import '../storage/library_store.dart';
import 'source_identity.dart';

/// Cooperative cancellation token for multi-batch large source pack imports (M4-D/E).
class BulkImportCancelToken {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
  }
}

/// Preview snapshot built locally before committing a large source pack.
@immutable
class BulkSourceImportPreview {
  const BulkSourceImportPreview({
    required this.plan,
    required this.existingSnapshot,
    required this.aliasMap,
  });

  final SourceImportPlan plan;
  final List<BookSource> existingSnapshot;
  final SourceIdentityMap aliasMap;

  Set<String> get parentGroups => {
    for (final item in plan.items)
      if (item.classification != SourceImportClassification.invalid)
        item.incoming.effectiveParentGroup,
  };

  /// Filters preview items by parent group, source type, enabled flag,
  /// classification, or keyword without mutating the underlying plan.
  List<SourceImportPlanItem> filter({
    String? parentGroup,
    BookSourceType? type,
    bool? enabled,
    SourceImportClassification? classification,
    String query = '',
  }) {
    final trimmedGroup = parentGroup?.trim();
    final q = query.trim().toLowerCase();
    return plan.items
        .where((item) {
          if (trimmedGroup != null &&
              trimmedGroup.isNotEmpty &&
              item.incoming.effectiveParentGroup != trimmedGroup) {
            return false;
          }
          if (type != null && item.incoming.type != type) {
            return false;
          }
          if (enabled != null && item.incoming.enabled != enabled) {
            return false;
          }
          if (classification != null && item.classification != classification) {
            return false;
          }
          if (q.isNotEmpty) {
            final name = item.incoming.name.toLowerCase();
            final domain = item.incoming.displayDomain.toLowerCase();
            final group = item.incoming.effectiveParentGroup.toLowerCase();
            if (!name.contains(q) &&
                !domain.contains(q) &&
                !group.contains(q)) {
              return false;
            }
          }
          return true;
        })
        .toList(growable: false);
  }
}

/// Per-item accountable report produced by [BulkSourceImportExecutor].
///
/// Strictly separates [importedCount] from [verifiedAvailableCount] and
/// [unverifiedCount] so offline imports are never mislabeled as network-verified.
@immutable
class BulkSourceImportReport {
  const BulkSourceImportReport({
    required this.totalSelected,
    required this.addedCount,
    required this.updatedCount,
    required this.savedAsNewCount,
    required this.duplicateSkippedCount,
    required this.skippedCount,
    required this.invalidCount,
    required this.failedCount,
    required this.cancelledCount,
    this.verifiedAvailableCount = 0,
    this.failedItemIndices = const [],
    this.errors = const [],
    this.sessionInvalidatedSourceIds = const <String>{},
    this.elapsedMs = 0,
  });

  final int totalSelected;
  final int addedCount;
  final int updatedCount;
  final int savedAsNewCount;
  final int duplicateSkippedCount;
  final int skippedCount;
  final int invalidCount;
  final int failedCount;
  final int cancelledCount;

  bool get wasCancelled => cancelledCount > 0;
  final int verifiedAvailableCount;
  final List<int> failedItemIndices;
  final List<String> errors;
  final Set<String> sessionInvalidatedSourceIds;
  final int elapsedMs;

  int get importedCount => addedCount + updatedCount + savedAsNewCount;
  int get unverifiedCount =>
      (importedCount - verifiedAvailableCount).clamp(0, importedCount);

  bool get hasFailures => failedItemIndices.isNotEmpty;
}

/// Fault injection points inside a transactional bulk import batch (H12).
enum BulkBatchFaultPoint {
  beforeWrite,
  afterAliasWrite,
  afterSourcesWrite,
  afterGroupsWrite,
}

/// Large source pack preview, cross-batch deduplicating commit, cooperative
/// cancellation, and failed-batch-only retry engine (M4-D / M4-E).
class BulkSourceImportExecutor {
  BulkSourceImportExecutor({
    required this.store,
    this.onSessionInvalidated,
  });

  final LibraryStore store;
  final FutureOr<void> Function(String sourceId)? onSessionInvalidated;

  Future<BulkSourceImportPreview> preparePreview(
    List<BookSource> incoming,
  ) async {
    final existing = await store.loadBookSources();
    final identityStore = SourceIdentityStore(store);
    final aliasMap = store.usesSeparatedProgress
        ? await identityStore.load()
        : const SourceIdentityMap();
    final plan = SourceImportPlanner.plan(
      existing: existing,
      incoming: incoming,
      aliasMap: aliasMap,
    );
    return BulkSourceImportPreview(
      plan: plan,
      existingSnapshot: existing,
      aliasMap: aliasMap,
    );
  }

  /// Commits selected preview items in chunks of [batchSize] while maintaining
  /// a single cross-batch identity/dedupe view so duplicates across batches
  /// never produce duplicate entries and already-committed batches stay intact
  /// on cancellation or failure.
  Future<BulkSourceImportReport> commitBatched({
    required BulkSourceImportPreview preview,
    Iterable<int>? selectedIndices,
    Map<int, SourceImportAction> decisionOverrides = const {},
    Map<int, String> conflictTargetIds = const {},
    Map<int, SourceMergeFieldPolicy> fieldPolicies = const {},
    String? targetParentGroup,
    int batchSize = 50,
    BulkImportCancelToken? cancelToken,
    void Function(int batchIndex, int committedSoFar)? onBatchCommitted,
    @visibleForTesting int? injectFailureAtBatch,
    @visibleForTesting BulkBatchFaultPoint injectFaultPoint =
        BulkBatchFaultPoint.beforeWrite,
  }) async {
    final sw = Stopwatch()..start();
    final effectiveBatchSize = batchSize.clamp(1, 500);
    final indices =
        (selectedIndices ?? Iterable<int>.generate(preview.plan.items.length))
            .where((i) => i >= 0 && i < preview.plan.items.length)
            .toList(growable: false);

    final identityStore = SourceIdentityStore(store);
    var currentSources = await store.loadBookSources();
    var currentAliasMap = store.usesSeparatedProgress
        ? await identityStore.load()
        : const SourceIdentityMap();
    final existingGroups = await store.loadParentGroups();
    final knownGroups = <String>{...existingGroups};

    var addedCount = 0;
    var updatedCount = 0;
    var savedAsNewCount = 0;
    var duplicateSkippedCount = 0;
    var skippedCount = 0;
    var invalidCount = 0;
    var failedCount = 0;
    var cancelledCount = 0;
    final failedIndices = <int>[];
    final errors = <String>[];
    final invalidatedSessions = <String>{};

    var batchIdx = 0;
    for (
      var offset = 0;
      offset < indices.length;
      offset += effectiveBatchSize
    ) {
      if (cancelToken?.isCancelled == true) {
        cancelledCount += indices.length - offset;
        break;
      }

      final end = (offset + effectiveBatchSize).clamp(0, indices.length);
      final chunkIndices = indices.sublist(offset, end);
      final chunkIncoming = <BookSource>[
        for (final idx in chunkIndices) preview.plan.items[idx].incoming,
      ];

      final localOverrides = <int, SourceImportAction>{};
      final localConflictTargets = <int, String>{};
      final localFieldPolicies = <int, SourceMergeFieldPolicy>{};
      for (var k = 0; k < chunkIndices.length; k++) {
        final origIdx = chunkIndices[k];
        if (decisionOverrides.containsKey(origIdx)) {
          localOverrides[k] = decisionOverrides[origIdx]!;
        }
        if (conflictTargetIds.containsKey(origIdx)) {
          localConflictTargets[k] = conflictTargetIds[origIdx]!;
        }
        if (fieldPolicies.containsKey(origIdx)) {
          localFieldPolicies[k] = fieldPolicies[origIdx]!;
        }
      }

      // Re-plan against currentSources + currentAliasMap so cross-batch
      // duplicates are caught identically to intra-batch duplicates.
      final batchPlan = SourceImportPlanner.plan(
        existing: currentSources,
        incoming: chunkIncoming,
        aliasMap: currentAliasMap,
      );
      final applied = SourceImportPlanner.applyDecisions(
        existing: currentSources,
        plan: batchPlan,
        overrides: localOverrides,
        conflictTargetIds: localConflictTargets,
        fieldPolicies: localFieldPolicies,
        targetParentGroup: targetParentGroup,
        aliasMap: currentAliasMap,
      );

      final batchChanged =
          applied.addedCount + applied.updatedCount + applied.savedAsNewCount;

      try {
        final shouldFault =
            injectFailureAtBatch != null && batchIdx == injectFailureAtBatch;
        if (shouldFault &&
            injectFaultPoint == BulkBatchFaultPoint.beforeWrite) {
          throw StateError('Simulated write failure at batch #$batchIdx');
        }
        if (batchChanged > 0) {
          // H12: Wrap alias, source list, and parent groups in a single
          // RestoreJournal transaction so any mid-batch failure rolls back
          // atomically with zero dangling aliases or half-committed batches.
          await store.exclusive(() async {
            final vault = await store.vaultDirectory();
            final journal = await RestoreJournal.begin(vault);
            try {
              if (store.usesSeparatedProgress &&
                  !applied.aliasMap.sameAliasesAs(currentAliasMap)) {
                await identityStore.save(applied.aliasMap);
              }
              if (shouldFault &&
                  injectFaultPoint == BulkBatchFaultPoint.afterAliasWrite) {
                throw StateError('Simulated fault after alias write');
              }
              await store.saveBookSources(applied.sources);
              if (shouldFault &&
                  injectFaultPoint == BulkBatchFaultPoint.afterSourcesWrite) {
                throw StateError('Simulated fault after sources write');
              }
              final nextGroups = <String>{
                ...knownGroups,
                for (final s in applied.sources) s.effectiveParentGroup,
              };
              if (nextGroups.length != knownGroups.length) {
                await store.saveParentGroups(
                  nextGroups.toList(growable: false),
                );
              }
              if (shouldFault &&
                  injectFaultPoint == BulkBatchFaultPoint.afterGroupsWrite) {
                throw StateError('Simulated fault after groups write');
              }
              await journal.commit();
              knownGroups
                ..clear()
                ..addAll(nextGroups);
            } catch (_) {
              try {
                await journal.rollback();
              } catch (_) {
                store.blockUntilRecovery();
              }
              rethrow;
            }
          });
          currentSources = applied.sources;
          currentAliasMap = applied.aliasMap;
          for (final sid in applied.sessionInvalidatedSourceIds) {
            invalidatedSessions.add(sid);
            await onSessionInvalidated?.call(sid);
          }
        }

        addedCount += applied.addedCount;
        updatedCount += applied.updatedCount;
        savedAsNewCount += applied.savedAsNewCount;
        invalidCount += applied.invalidCount;
        // Separate identical-duplicate skips from explicit user skips.
        final identicalInBatch = batchPlan.items
            .where(
              (it) => it.classification == SourceImportClassification.identical,
            )
            .length;
        final dupSkipped = identicalInBatch.clamp(0, applied.skippedCount);
        duplicateSkippedCount += dupSkipped;
        skippedCount += (applied.skippedCount - dupSkipped);

        onBatchCommitted?.call(
          batchIdx,
          addedCount + updatedCount + savedAsNewCount,
        );
      } catch (e) {
        failedCount += chunkIndices.length;
        failedIndices.addAll(chunkIndices);
        errors.add('批次 #${batchIdx + 1} 写入失败：$e');
      }

      batchIdx++;
      // Yield to event loop so cooperative cancellation & UI frames stay smooth.
      await Future<void>.delayed(Duration.zero);
    }

    sw.stop();
    return BulkSourceImportReport(
      totalSelected: indices.length,
      addedCount: addedCount,
      updatedCount: updatedCount,
      savedAsNewCount: savedAsNewCount,
      duplicateSkippedCount: duplicateSkippedCount,
      skippedCount: skippedCount,
      invalidCount: invalidCount,
      failedCount: failedCount,
      cancelledCount: cancelledCount,
      verifiedAvailableCount: 0,
      failedItemIndices: List<int>.unmodifiable(failedIndices),
      errors: List<String>.unmodifiable(errors),
      sessionInvalidatedSourceIds: Set<String>.unmodifiable(
        invalidatedSessions,
      ),
      elapsedMs: sw.elapsedMilliseconds,
    );
  }

  /// Retries ONLY the failed item indices recorded in [previousReport],
  /// never re-importing already committed batches.
  Future<BulkSourceImportReport> retryFailed({
    required BulkSourceImportPreview preview,
    required BulkSourceImportReport previousReport,
    Map<int, SourceImportAction> decisionOverrides = const {},
    Map<int, String> conflictTargetIds = const {},
    Map<int, SourceMergeFieldPolicy> fieldPolicies = const {},
    String? targetParentGroup,
    int batchSize = 50,
    BulkImportCancelToken? cancelToken,
    void Function(int batchIndex, int committedSoFar)? onBatchCommitted,
  }) {
    if (previousReport.failedItemIndices.isEmpty) {
      return Future.value(
        const BulkSourceImportReport(
          totalSelected: 0,
          addedCount: 0,
          updatedCount: 0,
          savedAsNewCount: 0,
          duplicateSkippedCount: 0,
          skippedCount: 0,
          invalidCount: 0,
          failedCount: 0,
          cancelledCount: 0,
        ),
      );
    }
    return commitBatched(
      preview: preview,
      selectedIndices: previousReport.failedItemIndices,
      decisionOverrides: decisionOverrides,
      conflictTargetIds: conflictTargetIds,
      fieldPolicies: fieldPolicies,
      targetParentGroup: targetParentGroup,
      batchSize: batchSize,
      cancelToken: cancelToken,
      onBatchCommitted: onBatchCommitted,
    );
  }
}
