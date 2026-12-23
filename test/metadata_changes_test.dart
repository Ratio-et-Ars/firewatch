// ignore_for_file: subtype_of_sealed_class, must_be_immutable
import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firewatch/firewatch.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// Firestore's own listener sends a snapshot when only its metadata changes
/// (the server confirming what the cache showed, a pending write's ack)
/// only when asked with `includeMetadataChanges: true`. fake_cloud_firestore
/// never sends one, so this ref hands the repository a scripted stream:
/// [emit] sends a snapshot of [server] as it stands, with the metadata and
/// document changes given.
class _ScriptedRef implements CollectionReference<Map<String, dynamic>> {
  _ScriptedRef(this.server, {this.cachePrime = true});

  final CollectionReference<Map<String, dynamic>> server;

  /// Whether the cache read finds what the server holds (else it is empty).
  final bool cachePrime;
  final _stream = StreamController<QuerySnapshot<Map<String, dynamic>>>();
  bool? askedForMetadata;

  Future<void> emit({
    required bool fromCache,
    bool pendingWrites = false,
    List<(DocumentChangeType, String)> changes = const [],
  }) async {
    final real = await server.get();
    final byId = {for (final d in real.docs) d.id: d};
    _stream.add(
      _Snap(
        real.docs,
        [for (final (type, id) in changes) _Change(type, byId[id]!)],
        _Meta(fromCache: fromCache, pendingWrites: pendingWrites),
      ),
    );
    await Future<void>.delayed(_tick);
  }

  @override
  Future<QuerySnapshot<Map<String, dynamic>>> get([GetOptions? options]) async {
    final real = await server.get();
    final docs = cachePrime ? real.docs : <QueryDocumentSnapshot<Map<String, dynamic>>>[];
    return _Snap(docs, [for (final d in docs) _Change(DocumentChangeType.added, d)], const _Meta(fromCache: true));
  }

  @override
  Query<Map<String, dynamic>> limit(int limit) => this;

  @override
  Stream<QuerySnapshot<Map<String, dynamic>>> snapshots({
    bool includeMetadataChanges = false,
    ListenSource? source,
  }) {
    askedForMetadata = includeMetadataChanges;
    return _stream.stream;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

class _Snap implements QuerySnapshot<Map<String, dynamic>> {
  _Snap(this.docs, this.docChanges, this.metadata);
  @override
  final List<QueryDocumentSnapshot<Map<String, dynamic>>> docs;
  @override
  final List<DocumentChange<Map<String, dynamic>>> docChanges;
  @override
  final SnapshotMetadata metadata;
  @override
  int get size => docs.length;
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

class _Change implements DocumentChange<Map<String, dynamic>> {
  _Change(this.type, this.doc);
  @override
  final DocumentChangeType type;
  @override
  final QueryDocumentSnapshot<Map<String, dynamic>> doc;
  @override
  int get oldIndex => -1;
  @override
  int get newIndex => -1;
}

class _Meta implements SnapshotMetadata {
  const _Meta({required this.fromCache, this.pendingWrites = false});
  final bool fromCache;
  final bool pendingWrites;
  @override
  bool get isFromCache => fromCache;
  @override
  bool get hasPendingWrites => pendingWrites;
}

class Item implements JsonModel {
  @override
  final String id;
  final int n;
  final Map<String, dynamic> extra;
  Item({required this.id, required this.n, this.extra = const {}});

  factory Item.fromJson(Map<String, dynamic> m) =>
      Item(id: m['id'] as String, n: (m['n'] as num?)?.toInt() ?? 0, extra: (m['extra'] as Map?)?.cast<String, dynamic>() ?? const {});

  @override
  Map<String, dynamic> toJson() => {'n': n, 'extra': extra};
}

const _tick = Duration(milliseconds: 20);

void main() {
  late FakeFirebaseFirestore fs;
  late CollectionReference<Map<String, dynamic>> col;

  setUp(() async {
    fs = FakeFirebaseFirestore();
    col = fs.collection('users/u1/items');
    for (var i = 0; i < 2; i++) {
      // A nested map, as real documents have, which a shallow compare would
      // always see as changed.
      await col.doc('d$i').set({'n': i, 'extra': {'tag': 't$i'}});
    }
  });

  FirestoreCollectionRepository<Item> repoOn(_ScriptedRef ref, {bool initializeFromEmptyCache = false}) =>
      FirestoreCollectionRepository<Item>(
        firestore: fs,
        fromJson: Item.fromJson,
        colRefBuilder: (f, uid) => ref,
        authUid: ValueNotifier<String?>('u1'),
        initializeFromEmptyCache: initializeFromEmptyCache,
      );

  /// Counts the list's notifications from here on.
  int Function() countRebuilds(ValueListenable<Object?> repo) {
    var n = 0;
    repo.addListener(() => n++);
    return () => n;
  }

  test('the listener asks for metadata changes', () async {
    final ref = _ScriptedRef(col);
    final repo = repoOn(ref);
    await Future<void>.delayed(_tick);
    expect(ref.askedForMetadata, isTrue);
    repo.dispose();
  });

  test('the server confirming the cache, with no document changed, turns isFromCache false and rebuilds nothing', () async {
    final ref = _ScriptedRef(col);
    final repo = repoOn(ref);
    await Future<void>.delayed(_tick);
    expect(repo.value.map((e) => e.id), ['d0', 'd1']);
    expect(repo.isFromCache.value, isTrue);
    final rebuilds = countRebuilds(repo);
    final item = repo.notifierFor('d0');
    var itemNotified = 0;
    item.addListener(() => itemNotified++);

    // The listener's first event, from the cache, holds what the cache read did.
    await ref.emit(fromCache: true, changes: [(DocumentChangeType.added, 'd0'), (DocumentChangeType.added, 'd1')]);
    expect((rebuilds(), repo.isFromCache.value), (0, true));

    // The server answers: the same documents, no changes.
    await ref.emit(fromCache: false);
    expect(repo.isFromCache.value, isFalse);
    expect(repo.isLoading.value, isFalse);
    expect(rebuilds(), 0);
    expect(itemNotified, 0);
    repo.dispose();
  });

  test('a write acknowledged (the same data, metadata only) rebuilds nothing; changed data rebuilds once', () async {
    final ref = _ScriptedRef(col);
    final repo = repoOn(ref);
    await Future<void>.delayed(_tick);
    await ref.emit(fromCache: false);
    final rebuilds = countRebuilds(repo);

    await ref.emit(fromCache: false, pendingWrites: true, changes: [(DocumentChangeType.modified, 'd1')]);
    expect(rebuilds(), 0);

    await col.doc('d1').update({'n': 7});
    await ref.emit(fromCache: false, pendingWrites: true, changes: [(DocumentChangeType.modified, 'd1')]);
    expect(rebuilds(), 1);
    expect(repo.value.last.n, 7);

    // The ack of that write: the same data again.
    await ref.emit(fromCache: false, changes: [(DocumentChangeType.modified, 'd1')]);
    expect(rebuilds(), 1);
    repo.dispose();
  });

  test('a document removed rebuilds the list without it', () async {
    final ref = _ScriptedRef(col);
    final repo = repoOn(ref);
    await Future<void>.delayed(_tick);
    final gone = (await col.doc('d0').get());
    await col.doc('d0').delete();
    final rebuilds = countRebuilds(repo);
    final real = await col.get();
    ref._stream.add(_Snap(real.docs, [_ChangeOf(DocumentChangeType.removed, gone)], const _Meta(fromCache: false)));
    await Future<void>.delayed(_tick);
    expect(repo.value.map((e) => e.id), ['d1']);
    expect(rebuilds(), 1);
    repo.dispose();
  });

  test('an empty collection read from the cache offline hears the server confirm it empty', () async {
    final empty = fs.collection('users/u1/none');
    final ref = _ScriptedRef(empty, cachePrime: false);
    final repo = repoOn(ref, initializeFromEmptyCache: true);
    await Future<void>.delayed(_tick);
    // Offline, Firestore does send the empty cache event.
    await ref.emit(fromCache: true);
    expect(repo.isFromCache.value, isTrue);

    await ref.emit(fromCache: false);
    expect(repo.isFromCache.value, isFalse);
    expect(repo.showEmpty, isTrue);
    repo.dispose();
  });

  test('the collection-group repository hears the server confirm the cache too', () async {
    final ref = _ScriptedRef(col);
    final repo = FirestoreCollectionGroupRepository<Item>(
      firestore: fs,
      fromJson: Item.fromJson,
      queryRefBuilder: (f, uid) => ref,
      authUid: ValueNotifier<String?>('u1'),
    );
    await Future<void>.delayed(_tick);
    expect(ref.askedForMetadata, isTrue);
    final rebuilds = countRebuilds(repo);
    await ref.emit(fromCache: false);
    expect(repo.isFromCache.value, isFalse);
    expect(rebuilds(), 0);
    repo.dispose();
  });
}

/// A change for a document no longer in the collection (a removal).
class _ChangeOf implements DocumentChange<Map<String, dynamic>> {
  _ChangeOf(this.type, this.snap);
  @override
  final DocumentChangeType type;
  final DocumentSnapshot<Map<String, dynamic>> snap;
  @override
  QueryDocumentSnapshot<Map<String, dynamic>> get doc => _AsQueryDoc(snap);
  @override
  int get oldIndex => -1;
  @override
  int get newIndex => -1;
}

class _AsQueryDoc implements QueryDocumentSnapshot<Map<String, dynamic>> {
  _AsQueryDoc(this.snap);
  final DocumentSnapshot<Map<String, dynamic>> snap;
  @override
  String get id => snap.id;
  @override
  DocumentReference<Map<String, dynamic>> get reference => snap.reference;
  @override
  Map<String, dynamic> data() => snap.data() ?? {};
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}
