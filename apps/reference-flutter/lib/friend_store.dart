import 'dart:async';
import 'dart:math';

import 'package:newim_flutter/newim_session.dart';

enum FriendList { friends, incoming, outgoing }

enum FriendWriteState { unconfirmed, refreshPending }

typedef FriendView = ({
  FriendList list,
  List<Object> items,
  bool more,
  bool busy,
  bool closed,
  bool available,
  String? revision,
  String? error,
  FriendWriteState? writeState,
});

final class FriendStore {
  FriendStore(this._session) {
    if (_session.isReady) _readyAuthorization = _session.authorizationRevision;
    _subscription = _session.events.listen(
      (event) {
        if (event.type == 'ready') {
          _readyAuthorization = _session.authorizationRevision;
          unawaited(refresh());
        } else if (event.type == 'unavailable' ||
            event.type == 'authorization_pending') {
          _clear();
        }
      },
      onError: (Object _) => close(),
      onDone: close,
    );
  }

  final NewIMSession _session;
  final _updates = StreamController<FriendView>.broadcast();
  late final StreamSubscription<NewIMEvent> _subscription;
  FriendList _list = FriendList.friends;
  List<Object> _items = const [];
  NewIMFriendCursor? _after;
  String? _revision;
  String? _error;
  bool _busy = false;
  bool _closed = false;
  bool _refreshPending = false;
  int _generation = 0;
  int? _readyAuthorization;
  FriendWriteState? _writeState;
  final _applications = <(String, String), String>{};

  Stream<FriendView> get updates => _updates.stream;
  int get generation => _generation;

  // A new authorization can become ready before the store receives its events.
  bool get _available =>
      !_closed &&
      _session.isReady &&
      _readyAuthorization == _session.authorizationRevision;

  FriendView get view => (
    list: _list,
    items: _items,
    more: _after != null,
    busy: _busy,
    closed: _closed,
    available: _available,
    revision: _revision,
    error: _error,
    writeState: _writeState,
  );

  Future<void> select(FriendList list) => _run((generation) async {
    final page = await _read(list);
    if (_current(generation)) _replace(list, page);
  });

  Future<void> refresh() {
    if (_busy) {
      if (_available) _refreshPending = true;
      return Future.value();
    }
    return _run((generation) async {
      await _reload(generation);
      await _sync(generation);
    });
  }

  Future<void> loadMore() => _run((generation) async {
    final after = _after;
    if (after == null) return;
    final page = await _read(_list, after: after);
    if (!_current(generation)) return;
    if (page.revision != _revision) {
      final first = await _read(_list);
      if (_current(generation)) _replace(_list, first);
      return;
    }
    _items = List.unmodifiable([..._items, ...page.items]);
    _after = page.next;
  });

  Future<void> apply(String peer, String message) => _run((generation) async {
    final key = (peer, message);
    final id = _applications.putIfAbsent(key, _applicationId);
    await _write(generation, {
      'operation': 'apply',
      'requestId': id,
      'peerId': peer,
      'message': message,
    }, onSettled: () => _applications.remove(key));
  });

  Future<void> respond(NewIMFriendApplication application, bool approve) {
    // The same request ID can appear again after reauthorization.
    if (_list != FriendList.incoming ||
        application.state != 'pending' ||
        !_items.any((item) => identical(item, application))) {
      return Future.value();
    }
    return _change({
      'operation': 'respond',
      'requestId': application.id,
      'applicantId': application.applicantId,
      'decision': approve ? 'accept' : 'reject',
    });
  }

  Future<void> remark(String peer, String remark) =>
      _change({'operation': 'remark', 'peerId': peer, 'remark': remark});

  Future<void> remove(String peer) =>
      _change({'operation': 'remove', 'peerId': peer});

  Future<void> _change(Map<String, Object?> request) =>
      _run((generation) => _write(generation, request));

  Future<void> _write(
    int generation,
    Map<String, Object?> request, {
    void Function()? onSettled,
  }) async {
    _writeState = null;
    try {
      await _session.friendRequest(request);
    } on NewIMException catch (error) {
      if (_closed) return;
      if (error.code != 'FRIEND_WRITE_UNCONFIRMED') {
        onSettled?.call();
        rethrow;
      }
      _writeState = FriendWriteState.unconfirmed;
      _publish();
      await _sync(generation);
      return;
    }
    if (_closed) return;
    onSettled?.call();
    _writeState = FriendWriteState.refreshPending;
    _publish();
    await _sync(generation);
  }

  Future<void> _sync(int generation) async {
    if (!_current(generation)) return;
    NewIMFriendSync progress;
    do {
      progress = await _session.syncFriends();
      if (!_current(generation)) return;
    } while (progress.hasMore);
    await _reload(generation);
    if (_current(generation) &&
        _writeState == FriendWriteState.refreshPending) {
      _writeState = null;
    }
  }

  Future<void> _reload(int generation) async {
    if (!_current(generation)) return;
    final page = await _read(_list);
    if (_current(generation) &&
        (page.revision != _revision || _items.isEmpty)) {
      _replace(_list, page);
      _publish();
    }
  }

  Future<NewIMFriendPage<Object>> _read(
    FriendList list, {
    NewIMFriendCursor? after,
  }) => switch (list) {
    FriendList.friends => _session.listCachedFriends(after: after),
    FriendList.incoming => _session.listCachedFriendApplications(
      NewIMFriendApplicationDirection.incoming,
      after: after,
    ),
    FriendList.outgoing => _session.listCachedFriendApplications(
      NewIMFriendApplicationDirection.outgoing,
      after: after,
    ),
  };

  void _replace(FriendList list, NewIMFriendPage<Object> page) {
    _list = list;
    _items = page.items;
    _after = page.next;
    _revision = page.revision;
  }

  Future<void> _run(Future<void> Function(int) action) async {
    if (_busy || !_available) return;
    final generation = _generation;
    _busy = true;
    _error = null;
    _publish();
    try {
      await action(generation);
    } on NewIMException catch (error) {
      if (_current(generation)) _error = error.code;
    } finally {
      _busy = false;
      _publish();
      if (_refreshPending && !_closed) {
        _refreshPending = false;
        unawaited(refresh());
      }
    }
  }

  bool _current(int generation) => _available && generation == _generation;

  void _clear() {
    ++_generation;
    _readyAuthorization = null;
    _items = const [];
    _after = null;
    _revision = null;
    _error = null;
    _publish();
  }

  void _publish() {
    if (!_closed) _updates.add(view);
  }

  void close() {
    if (_closed) return;
    _applications.clear();
    _writeState = null;
    _closed = true;
    _clear();
    _updates.add(view);
    unawaited(_subscription.cancel());
    unawaited(_updates.close());
  }

  static String _applicationId() {
    final random = Random.secure();
    final suffix = List.generate(
      4,
      (_) => random.nextInt(1 << 24).toRadixString(16).padLeft(6, '0'),
    ).join();
    return 'flutter_$suffix';
  }
}
