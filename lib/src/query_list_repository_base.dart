import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import 'json_model.dart';

/// Shared auth-reactive lifecycle primitives used by every Firewatch
/// repository (doc, collection, collection-group).
///
/// Centralizing these is deliberate: the epoch guard, the subscription
/// cancel semantics, and the auth-gating checks are exactly the pieces that
/// previously drifted between hand-maintained copies and caused bugs
/// (use-after-dispose, sign-out error loops). Keeping one implementation makes
/// that class of drift impossible.
///
/// This is an internal building block and is not exported from the package's
/// public API.
@internal
mixin AuthReactiveLifecycle {
  /// The auth UID source, or `null` for public/unauthenticated repos.
  AuthUidListenable? get authUidListenable;

  /// The current user UID (or `null` when signed out / public).
  String? get currentUserUid => authUidListenable?.value;

  /// Whether this repo requires authentication. True when an auth source was
  /// provided; false for public/unauthenticated repos.
  bool get isAuthGated => authUidListenable != null;

  /// Epoch counter used to discard stale async operations. Every swap/resize
  /// captures the current epoch and bails if it changes (a newer swap, or
  /// dispose, ran in the meantime).
  int epoch = 0;

  /// The active snapshot subscription, if any.
  StreamSubscription<Object?>? sub;

  /// Cancel the active subscription, awaiting the cancel. Used on sign-out so
  /// the native Firestore listener is fully torn down before the auth token is
  /// invalidated (otherwise the dying listener can fire `PERMISSION_DENIED`
  /// against the revoked token).
  Future<void> cancelSub() async {
    final old = sub;
    sub = null;
    if (old != null) {
      await old.cancel();
    }
  }

  /// Cancel the active subscription without blocking the hot path. Safe for
  /// auth/query/dependency changes where ordering with the native layer does
  /// not matter (the epoch guard discards any late events).
  void cancelSubAsync() {
    final old = sub;
    sub = null;
    if (old != null) {
      unawaited(old.cancel());
    }
  }
}

/// Shared base for the collection and collection-group repositories.
///
/// Both are auth-reactive, cache-first, live-window-paginated list repos over a
/// Firestore [Query]. They differ in only two behavioural details, exposed as
/// hooks:
/// - [queryBase] — how the base query is resolved for a UID (a
///   `CollectionReference` for the collection repo, a `collectionGroup` query
///   for the group repo).
/// - [keyOf] — the cache/notifier key for a document (the doc ID for the
///   collection repo; the full document path for the group repo, since a
///   collection group can contain same-ID docs under different parents).
///
/// Everything else — the epoch-guarded swap, cache priming, live window
/// resizing, one-shot fetch, incremental snapshot handling, per-item
/// notifiers, sign-out handling, retries, and disposal — lives here so it
/// cannot drift between the two repos.
///
/// This is an internal building block and is not exported from the package's
/// public API.
abstract class QueryListRepositoryBase<T extends JsonModel>
    extends ValueNotifier<List<T>> with AuthReactiveLifecycle {
  QueryListRepositoryBase({
    required T Function(Map<String, dynamic>) fromJson,
    FirebaseFirestore? firestore,
    AuthUidListenable? authUid,
    QueryMutator? queryBuilder,
    List<Listenable> dependencies = const [],
    bool subscribe = true,
    int pageSize = 25,
    bool paginate = true,
    FirewatchErrorHandler? onError,
    int maxRetries = 0,
    Duration retryDelay = const Duration(milliseconds: 500),
    bool initializeFromEmptyCache = false,
  })  : fs = firestore ?? FirebaseFirestore.instance,
        _fromJson = fromJson,
        _authUid = authUid,
        _subscribe = subscribe,
        _deps = List.unmodifiable(dependencies),
        _queryNotifier = ValueNotifier<QueryMutator?>(queryBuilder),
        _limit = ValueNotifier<int>(pageSize),
        _pageSize = pageSize,
        _paginate = paginate,
        _onError = onError,
        _maxRetries = maxRetries,
        _retryDelay = retryDelay,
        _initializeFromEmptyCache = initializeFromEmptyCache,
        super(const []) {
    _authUid?.addListener(_triggerRebuild);
    for (final d in _deps) {
      d.addListener(_triggerRebuild);
    }
    _queryNotifier.addListener(_triggerRebuild);
    _limit.addListener(_resizeWindow);
  }

  // ── shared fields ─────────────────────────────────────────────────────────
  @protected
  final FirebaseFirestore fs;
  final AuthUidListenable? _authUid;
  final T Function(Map<String, dynamic>) _fromJson;
  final bool _subscribe;
  final FirewatchErrorHandler? _onError;
  final List<Listenable> _deps;
  final int _maxRetries;
  final Duration _retryDelay;
  final bool _initializeFromEmptyCache;
  int _retryCount = 0;

  final ValueNotifier<QueryMutator?> _queryNotifier;

  // pagination state
  final int _pageSize;
  final bool _paginate;
  final ValueNotifier<int> _limit;

  /// Whether there are more documents beyond the current page.
  final ValueNotifier<bool> hasMore = ValueNotifier<bool>(true);
  bool _resizing = false;
  bool _pendingResize = false; // a loadMore arrived mid-resize; re-run after

  /// Per-item notifiers kept in sync with the current list, keyed by [keyOf].
  final Map<String, ValueNotifier<T?>> _itemNotifiers = {};

  /// Model cache for incremental snapshot processing, keyed by [keyOf].
  final Map<String, T> _modelCache = {};

  /// The data each cached model was built from, keyed by [keyOf]: a
  /// snapshot whose document data is unchanged (a metadata-only change,
  /// such as the server confirming the cache or a pending write's ack)
  /// rebuilds nothing.
  final Map<String, Map<String, dynamic>> _dataCache = {};

  static const _sameData = DeepCollectionEquality();

  void _clearCaches() {
    _modelCache.clear();
    _dataCache.clear();
  }

  /// Whether the repository is currently fetching data from Firestore.
  final ValueNotifier<bool> isLoading = ValueNotifier<bool>(true);

  /// Whether the repository has completed its first query.
  ///
  /// With `initializeFromEmptyCache: true`, a successful but empty cache read
  /// also sets this, while [isLoading] stays `true` until the server answers.
  final ValueNotifier<bool> hasInitialized = ValueNotifier<bool>(false);

  /// The last terminal fetch error, or `null` when the most recent fetch
  /// succeeded (or none has completed yet).
  ///
  /// Set when a fetch fails after exhausting the retry budget — both the
  /// one-shot path (`subscribe: false`) and the snapshot-listener path. Cleared
  /// by any successful snapshot, and on a hard query/auth/dependency swap.
  ///
  /// This is what lets a consumer distinguish "initialized but the fetch
  /// FAILED" (value is `[]`, [lastError] non-null) from "initialized and
  /// genuinely empty" (value is `[]`, [lastError] null). Widgets that gate an
  /// empty-state CTA on [hasInitialized] should also check [hasError] — see
  /// [showEmpty], which does this for you.
  final ValueNotifier<Object?> lastError = ValueNotifier<Object?>(null);

  /// `true` when the most recent fetch ended in a terminal error.
  bool get hasError => lastError.value != null;

  /// Whether the most recent snapshot was served from the local cache rather
  /// than confirmed by the server (`snapshot.metadata.isFromCache`).
  ///
  /// With Firestore persistence enabled (notably on web), an offline or flaky
  /// `get()` can RESOLVE from cache instead of throwing — including a
  /// cached-empty result. This lets consumers distinguish "server-confirmed
  /// empty" from "cached/unknown empty" when that distinction matters.
  final ValueNotifier<bool> isFromCache = ValueNotifier<bool>(false);

  /// `true` when the first query has not yet completed.
  bool get isInitializing => !hasInitialized.value && isLoading.value;

  /// `true` when a subsequent fetch is in progress after initial load.
  bool get isRefreshing => hasInitialized.value && isLoading.value;

  /// `true` when initialization is complete, loading is done, the list is
  /// empty, and the emptiness is genuine (the fetch did not fail — see
  /// [lastError]). A failed fetch leaves `value` empty too; without the error
  /// check an "add your first item" CTA would show over a load failure.
  bool get showEmpty =>
      hasInitialized.value && !isLoading.value && value.isEmpty && !hasError;

  @override
  @internal
  AuthUidListenable? get authUidListenable => _authUid;

  // ── hooks for subclasses ──────────────────────────────────────────────────

  /// The error handler passed at construction, if any. Exposed so subclasses
  /// can route write-path errors (e.g. post-grace ack failures under a graced
  /// `WriteAckPolicy`) to the same handler the stream/fetch paths use.
  @protected
  FirewatchErrorHandler? get errorHandler => _onError;

  /// Resolves the base query (before [queryBuilder] and the live-window limit)
  /// for the given [uid].
  @protected
  Query<Map<String, dynamic>> queryBase(String? uid);

  /// The cache / per-item-notifier key for a document. The collection repo
  /// uses the doc ID; the group repo uses the full document path.
  @protected
  String keyOf(DocumentSnapshot<Map<String, dynamic>> doc);

  /// Runs the initial query. Subclasses call this at the end of their
  /// constructor (after their own fields are initialized).
  @protected
  void start() {
    _swap(currentUserUid, clearExisting: true);
  }

  /// Throws if the repo is auth-gated and there is no signed-in user.
  @protected
  void guardAuth() {
    if (isAuthGated && currentUserUid == null) {
      throw StateError('No signed-in user; repository is detached.');
    }
  }

  // ── public API ────────────────────────────────────────────────────────────

  /// Swap the active query; pass `null` to clear and use the base query.
  void setQuery(QueryMutator? qb) {
    _queryNotifier.value = qb; // listener triggers _swap
  }

  /// Re-fetch using current auth, deps, and query, keeping the already-loaded
  /// list visible while the fetch is in flight.
  ///
  /// This is a *soft* refresh: it does NOT clear [value] and does NOT reset
  /// [hasInitialized] back to `false`. While the fetch runs, [isLoading] is
  /// `true` and — because the repo is already initialized — [isRefreshing] is
  /// `true` (and [isInitializing] stays `false`). Pull-to-refresh UIs can keep
  /// rendering the existing items (and a spinner) instead of flashing a blank
  /// list or an empty-state on every pull.
  ///
  /// On a repo that has never loaded (cold), this behaves like a cold load:
  /// there's nothing to preserve, so the first results simply populate [value].
  Future<void> refresh() =>
      _swap(currentUserUid, clearExisting: false, preserveInitialized: true);

  /// Per-item notifier (kept in sync from the results), keyed by [keyOf].
  ///
  /// The returned notifier is a stable instance: it is seeded with the current
  /// cached model (if any) and keeps updating across page-window changes —
  /// when the item leaves the live window its value goes `null`, and when it
  /// re-enters the value is restored. The same instance is reused on every
  /// call for a given key, so a detail view can hold the reference safely.
  ValueNotifier<T?> notifierFor(String key) =>
      _itemNotifiers.putIfAbsent(key, () => ValueNotifier<T?>(_modelCache[key]));

  /// Load the next page. In realtime mode this increases the live window.
  ///
  /// Safe to call while a previous resize is still settling: the growth is
  /// coalesced and applied once the in-flight resize completes, so a rapid
  /// second tap (or a `loadMore` during an auth/dependency settle) is never
  /// silently dropped.
  Future<void> loadMore() async {
    if (!hasMore.value) return;
    _limit.value = _limit.value + _pageSize;
  }

  /// Reset to the first page (useful when filters change).
  Future<void> resetPages() async {
    hasMore.value = true;
    _limit.value = _pageSize;
  }

  // ── internals ─────────────────────────────────────────────────────────────

  void _triggerRebuild() {
    _retryCount = 0; // fresh start on auth/dep/query change
    _limit.value = _pageSize; // reset pagination on query/dep/auth change
    _swap(currentUserUid, clearExisting: true);
  }

  Query<Map<String, dynamic>> _queryWith(String? uid) {
    final base = queryBase(uid);
    final qb = _queryNotifier.value;
    final q = qb == null ? base : qb(base);
    return _paginate ? q.limit(_limit.value) : q; // apply live window limit
  }

  Future<void> _resizeWindow() async {
    // A resize is already running; remember that the window grew again so we
    // re-run once it finishes (instead of dropping the request).
    if (_resizing) {
      _pendingResize = true;
      return;
    }
    final uid = currentUserUid;
    if (isAuthGated && uid == null) return;

    _resizing = true;
    final ep = ++epoch;

    isLoading.value = true;

    cancelSubAsync();
    _clearCaches();

    try {
      final q = _queryWith(uid);

      if (_subscribe) {
        sub = q.snapshots(includeMetadataChanges: true).listen(
          (snap) {
            if (ep != epoch) return;
            _handleSnap(snap);
          },
          onError: (Object error, StackTrace stackTrace) =>
              _onStreamError(error, stackTrace, ep, uid, retry: false),
        );
      } else {
        await _fetchOneShotEpoch(ep);
      }
    } finally {
      _resizing = false;
      if (_pendingResize) {
        _pendingResize = false;
        unawaited(_resizeWindow()); // apply the coalesced growth
      }
    }
  }

  Future<void> _swap(
    String? uid, {
    bool clearExisting = true,
    bool preserveInitialized = false,
  }) async {
    final ep = ++epoch;
    _pendingResize = false; // a full reload supersedes any pending page growth

    isLoading.value = true;
    // A soft refresh of already-loaded data keeps [hasInitialized] true so
    // consumers can distinguish a cold load (isInitializing) from a refresh
    // (isRefreshing) and keep showing existing content under the spinner.
    if (!preserveInitialized) hasInitialized.value = false;

    if (isAuthGated && uid == null) {
      // Await cancel on sign-out so the native Firestore listener is fully
      // torn down before the auth token is invalidated.
      await cancelSub();
      _clearCaches();
      // After the await, the repo may have been disposed by a registry.
      if (ep != epoch) return;
      if (clearExisting) value = const [];
      lastError.value = null; // detached repo is genuinely empty, not failed
      hasInitialized.value = true;
      hasMore.value = false;
      isLoading.value = false;
      return;
    }

    // On the hot path (auth/query change), fire-and-forget is fine.
    cancelSubAsync();
    _clearCaches();

    if (clearExisting) {
      value = const [];
      // A hard swap is a new query context (auth/dep/query change); a stale
      // error from the previous context shouldn't leak into it. Soft refreshes
      // keep the error until a snapshot actually succeeds.
      lastError.value = null;
    }

    hasMore.value = true;

    final q = _queryWith(uid);

    // Prime from CACHE for instant UI, if available.
    try {
      final cacheSnap = await q.get(const GetOptions(source: Source.cache));
      if (ep != epoch) return; // stale
      if (cacheSnap.docs.isNotEmpty) {
        _handleSnap(cacheSnap);
      } else if (_initializeFromEmptyCache) {
        _markInitializedFromEmptyCache();
      }
    } catch (_) {
      if (ep != epoch) return;
      // Cache might be empty on first run; ignore.
    }

    if (_subscribe) {
      sub = q.snapshots(includeMetadataChanges: true).listen(
        (snap) {
          if (ep != epoch) return;
          _handleSnap(snap);
        },
        onError: (Object error, StackTrace stackTrace) =>
            _onStreamError(error, stackTrace, ep, uid, retry: true),
      );
    } else {
      await _fetchOneShotEpoch(ep);
    }
  }

  /// Unified stream error handling for both [_swap] and [_resizeWindow].
  ///
  /// Always suppresses errors from a detached (signed-out) repo, then — when
  /// [retry] is enabled and a retry budget remains — re-attaches with backoff.
  void _onStreamError(
    Object error,
    StackTrace stackTrace,
    int ep,
    String? uid, {
    required bool retry,
  }) {
    if (ep != epoch) return;
    // Don't surface errors if the repo has been detached (auth-gated with null
    // UID — e.g. user signed out). The old listener can fire PERMISSION_DENIED
    // before its cancel reaches the native layer; the epoch may still match
    // because _triggerRebuild increments it and _swap returns early for null
    // UID, leaving the old listener alive briefly.
    if (isAuthGated && currentUserUid == null) {
      cancelSubAsync();
      isLoading.value = false;
      return;
    }

    _onError?.call(error, stackTrace);

    if (retry && _retryCount < _maxRetries) {
      _retryCount++;
      Future.delayed(_retryDelay * _retryCount, () {
        if (ep == epoch) {
          _swap(uid, clearExisting: false);
        }
      });
    } else {
      // Terminal failure: surface the error so consumers can tell "failed"
      // apart from "genuinely empty" (see [lastError] / [showEmpty]).
      lastError.value = error;
      hasInitialized.value = true;
      isLoading.value = false;
    }
  }

  Future<void> _fetchOneShotEpoch(int ep) async {
    try {
      final uid = currentUserUid;
      if (isAuthGated && uid == null) {
        if (ep != epoch) return;
        isLoading.value = false;
        hasInitialized.value = true;
        return;
      }

      final snap = await _queryWith(uid).get();
      if (ep != epoch) return;
      _handleSnap(snap);
    } catch (error, stackTrace) {
      if (ep != epoch) return;
      // Mirror _onStreamError: never surface errors from a detached repo (the
      // fetch can lose the race against a sign-out).
      if (isAuthGated && currentUserUid == null) {
        isLoading.value = false;
        return;
      }

      _onError?.call(error, stackTrace);

      // Honor the same retry budget/backoff as the snapshot-listener path.
      if (_retryCount < _maxRetries) {
        _retryCount++;
        await Future<void>.delayed(_retryDelay * _retryCount);
        // Abandon if a newer swap/resize/dispose superseded us mid-backoff.
        if (ep != epoch) return;
        return _fetchOneShotEpoch(ep);
      }

      // Budget exhausted: mark initialized (the first query DID complete —
      // unsuccessfully) and surface the error so `value == []` here is
      // distinguishable from a genuine empty result.
      lastError.value = error;
      isLoading.value = false;
      hasInitialized.value = true;
    }
  }

  /// Opt-in ([_initializeFromEmptyCache]): a *successful* but empty cache read
  /// counts as the first load, so an empty-state UI keyed on [hasInitialized]
  /// need not wait on the network. Firestore's `snapshots()` withholds an
  /// empty from-cache first event for a never-synced query while it believes
  /// it is online, so without this the repo stays uninitialized until the
  /// server answers.
  ///
  /// [isLoading] stays `true` and [isFromCache] is set, so [showEmpty] stays
  /// `false` until the server confirms: the server may still hold documents
  /// the cache has never seen (e.g. a fresh install).
  void _markInitializedFromEmptyCache() {
    if (hasInitialized.value) return; // soft refresh: keep what is shown
    isFromCache.value = true;
    hasInitialized.value = true;
  }

  void _handleSnap(QuerySnapshot<Map<String, dynamic>> snap) {
    _retryCount = 0; // successful snapshot → reset retry counter
    lastError.value = null; // fresh data supersedes any prior failure
    isFromCache.value = snap.metadata.isFromCache;

    // Incremental: only re-parse documents whose data changed, keyed by
    // keyOf. The listeners include metadata changes, so that [isFromCache]
    // hears the server confirm the cache even when no document changed; a
    // change whose data is the same as before is metadata only, and
    // rebuilds nothing.
    var changed = false;
    for (final change in snap.docChanges) {
      final doc = change.doc;
      final key = keyOf(doc);
      if (change.type == DocumentChangeType.removed) {
        _modelCache.remove(key);
        _dataCache.remove(key);
        changed = true;
      } else if (doc.data() != null) {
        final data = _dataOf(doc);
        if (_modelCache.containsKey(key) && _sameData.equals(_dataCache[key], data)) continue;
        _dataCache[key] = data;
        _modelCache[key] = _fromJson(data);
        changed = true;
      }
    }

    // Build list in snapshot order using cached models.
    final list = <T>[];
    final activeKeys = <String>{};
    for (final doc in snap.docs) {
      final key = keyOf(doc);
      activeKeys.add(key);
      final model = _modelCache[key];
      if (model != null) {
        list.add(model);
      } else {
        // Fallback: parse directly if not in cache.
        final data = _dataOf(doc);
        final m = _fromJson(data);
        _dataCache[key] = data;
        _modelCache[key] = m;
        list.add(m);
        changed = true;
      }
    }

    // The same documents, in the same order, with the same data: leave the
    // list and the per-item notifiers alone.
    if (changed || list.length != value.length || !hasInitialized.value) {
      for (final key in activeKeys) {
        // Only update notifiers a caller actually requested via notifierFor.
        // (We don't auto-create one per document — that would grow
        // unboundedly and the map is what we hand back to detail views.)
        _itemNotifiers[key]?.value = _modelCache[key];
      }

      // Null out (but keep) notifiers for documents no longer in the
      // snapshot. Keeping the instance means a detail view holding the
      // reference resumes updating if the document re-enters the window. The
      // map is bounded by the number of distinct keys callers requested, so
      // this does not grow with the data set.
      _itemNotifiers.forEach((key, notifier) {
        if (!activeKeys.contains(key)) {
          notifier.value = null;
        }
      });

      value = list;
    }
    isLoading.value = false;
    hasInitialized.value = true;
    // Without pagination the live window doesn't apply, so there is never
    // "more" to load — the snapshot already holds the full result set.
    hasMore.value = _paginate && snap.docs.length >= _limit.value;
  }

  Map<String, dynamic> _dataOf(DocumentSnapshot<Map<String, dynamic>> doc) =>
      Map<String, dynamic>.from(doc.data()!)
        ..['id'] = doc.id
        ..['parentId'] = parentIdOf(doc.reference);

  // ── lifecycle ─────────────────────────────────────────────────────────────

  /// Tears down the shared lifecycle. Subclasses override [dispose] to dispose
  /// their own Commands and then call `super.dispose()`.
  @override
  @mustCallSuper
  void dispose() {
    ++epoch; // prevent in-flight async ops from touching disposed notifiers
    _limit.removeListener(_resizeWindow);
    cancelSubAsync();
    _authUid?.removeListener(_triggerRebuild);
    _queryNotifier.removeListener(_triggerRebuild);
    for (final d in _deps) {
      d.removeListener(_triggerRebuild);
    }
    _queryNotifier.dispose();
    isLoading.dispose();
    hasInitialized.dispose();
    lastError.dispose();
    isFromCache.dispose();
    for (final n in _itemNotifiers.values) {
      n.dispose();
    }
    _limit.dispose();
    hasMore.dispose();
    super.dispose();
  }
}
