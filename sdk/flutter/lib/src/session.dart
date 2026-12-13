import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'contract.dart';

abstract interface class SessionTransport {
  Stream<Object?> get events;
  Future<Object?> invoke(String method, WireMap arguments);
}

/// Opens one native account session per Flutter engine.
final class NewIMClient {
  NewIMClient(this._transport) {
    _subscription = _transport.events.listen(
      _receive,
      onError: _streamError,
      onDone: () => _streamError(const NewIMException('channel_closed')),
    );
  }

  final SessionTransport _transport;
  final Completer<void> _streamAttached = Completer<void>();
  final String _idPrefix = List.generate(
    4,
    (_) => Random.secure().nextInt(1 << 24).toRadixString(16).padLeft(6, '0'),
  ).join();
  late final StreamSubscription<Object?> _subscription;
  Future<void> _transition = Future.value();
  Future<void>? _closing;
  NewIMSession? _current;
  NewIMException? _channelFailure;
  int _nextSession = 0;

  Future<NewIMSession> open(Uri gateway, String account) {
    if (_closing != null) {
      return Future.error(const NewIMException('closed'));
    }
    return _serial(() async {
      await _streamAttached.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () => throw const NewIMException('channel_unavailable'),
      );
      if (_channelFailure case final failure?) throw failure;
      if (_closing != null) throw const NewIMException('closed');

      if (gateway.scheme != 'https' ||
          gateway.host.isEmpty ||
          gateway.userInfo.isNotEmpty ||
          (gateway.path.isNotEmpty && gateway.path != '/') ||
          gateway.hasQuery ||
          gateway.hasFragment ||
          account.isEmpty) {
        throw const NewIMException('invalid_input');
      }
      await _closeCurrent();

      final session = NewIMSession._(
        this,
        '$_idPrefix-${++_nextSession}',
        account,
      );
      _current = session;
      try {
        await _invoke(session._id, 'open', {
          'origin': gateway.toString(),
          'account': account,
        });
        _requireCurrent(session);
        return session;
      } catch (_) {
        session._retire();
        // Keep the id until the host confirms close, including malformed open replies.
        rethrow;
      }
    });
  }

  Future<void> close() {
    return _closing ??= _serial(() async {
      try {
        await _closeCurrent();
      } finally {
        await _subscription.cancel();
      }
    });
  }

  Future<T> _serial<T>(Future<T> Function() action) {
    final result = _transition.then((_) => action());
    _transition = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> _closeCurrent() async {
    final session = _current;
    if (session == null) return;
    session._retire();
    await _invoke(session._id, 'close');
    _current = null;
  }

  Future<void> _closeSession(NewIMSession session) {
    session._retire();
    return _serial(() async {
      if (identical(_current, session)) await _closeCurrent();
    });
  }

  void _requireCurrent(NewIMSession session) {
    if (session._closed || !identical(_current, session) || _closing != null) {
      throw const NewIMException('closed');
    }
    if (_channelFailure case final failure?) throw failure;
  }

  Future<WireMap> _invoke(
    String id,
    String method, [
    WireMap arguments = const {},
  ]) async {
    final reply = wireMap(
      await _transport.invoke(method, {
        ...arguments,
        'version': protocolVersion,
        'session': id,
      }),
    );
    if (reply['version'] != protocolVersion || reply['session'] != id) {
      throw const NewIMException('invalid_response');
    }
    return reply;
  }

  void _receive(Object? event) {
    try {
      final envelope = wireMap(event);
      if (envelope['version'] != protocolVersion) {
        throw const NewIMException('unsupported_version');
      }
      if (envelope['type'] == 'stream_ready') {
        if (!_streamAttached.isCompleted) _streamAttached.complete();
        return;
      }
      final session = _current;
      if (session != null &&
          !session._closed &&
          _closing == null &&
          envelope['session'] == session._id) {
        session._onEvent(NewIMEvent.fromBody(decodeBody(envelope['body'])));
      }
    } on NewIMException catch (error) {
      _streamError(error);
    }
  }

  void _streamError(Object error) {
    _channelFailure = error is NewIMException
        ? error
        : const NewIMException('channel_unavailable');
    if (!_streamAttached.isCompleted) _streamAttached.complete();
    final session = _current;
    if (session != null && !session._closed) {
      session._output.addError(_channelFailure!);
      session._retire();
    }
  }
}

final class NewIMSession {
  NewIMSession._(this._client, this._id, this.account);

  final NewIMClient _client;
  final String _id;
  final String account;
  final StreamController<NewIMEvent> _output = StreamController.broadcast();
  ({
    String id,
    String conversationId,
    Completer<NewIMConversationSettings> result,
  })?
  _settings;
  int _settingsSequence = 0;
  ({
    String id,
    String type,
    String? operation,
    String? collection,
    bool write,
    Completer<NewIMEvent> result,
  })?
  _friend;
  int _friendSequence = 0;
  bool _closed = false;
  bool _ready = false;
  int _authorizationRevision = 0;

  /// 仅在本会话内比较，授权失效时先于事件通知更新。
  /// Changes before listeners receive an invalidation. Compare within this session only.
  int get authorizationRevision => _authorizationRevision;

  Stream<NewIMEvent> get events => _output.stream;
  bool get isReady => _ready && !_closed;

  Future<void> waitUntilReady() async {
    _client._requireCurrent(this);
    if (isReady) return;
    try {
      await events.firstWhere((event) => event.type == 'ready');
    } on StateError {
      throw const NewIMException('closed');
    }
    _client._requireCurrent(this);
  }

  Future<void> close() => _client._closeSession(this);
  Future<void> resume() => _command('resume');
  Future<void> refreshDirectory() => _command('refreshDirectory');
  Future<void> enablePushRegistration() => _command('enablePushRegistration');
  Future<void> disablePushRegistration() => _command('disablePushRegistration');

  /// Waits for confirmed push cleanup when requested by the host.
  Future<void> logout({bool waitForPushCleanup = false}) async {
    _cancelSettings();
    _cancelFriend();
    if (_ready) {
      _onEvent(NewIMEvent.fromBody(const {'type': 'authorization_pending'}));
    }
    await _command('logout', {
      if (waitForPushCleanup) 'waitForPushCleanup': true,
    });
  }

  Future<void> selectConversation(String? id) =>
      _command('selectConversation', {'conversationId': id});

  /// Pass 'sync' only when the platform extracted it from a received notification.
  Future<void> syncFromNotification(String marker) =>
      _command('syncFromNotification', {'marker': marker});

  /// Completes after local enqueue. Durable delivery is confirmed by send_ack.
  Future<void> send(String frame) => _command('send', {'frame': frame});

  Future<void> sendText({
    required String conversationId,
    required String clientId,
    required String text,
  }) => send(
    jsonEncode({
      'protocolVersion': 1,
      'kind': 'send',
      'body': {
        'clientMsgId': clientId,
        'conversationId': conversationId,
        'version': 1,
        'type': 'text',
        'payload': {'text': text},
      },
    }),
  );

  Future<void> resumeSend(String clientId) =>
      _command('resumeSend', {'clientId': clientId});

  Future<void> dismissSend(String clientId) =>
      _command('dismissSend', {'clientId': clientId});

  /// Returns the current server version for reads and conflict reconciliation.
  Future<NewIMConversationSettings> getConversationSettings(
    String conversationId,
  ) => _requestSettings('getConversationSettings', conversationId);

  /// Updates explicitly supplied settings at the caller's known version.
  Future<NewIMConversationSettings> updateConversationSettings(
    String conversationId, {
    required String expectedVersion,
    bool? pinned,
    bool? muted,
    String? draft,
  }) => _requestSettings('updateConversationSettings', conversationId, {
    'expectedVersion': expectedVersion,
    if (pinned != null) 'pinned': pinned,
    if (muted != null) 'muted': muted,
    if (draft != null) 'draft': draft,
  });

  Future<NewIMConversationSettings> _requestSettings(
    String method,
    String conversationId, [
    WireMap args = const {},
  ]) async {
    _client._requireCurrent(this);
    if (_settings != null) throw const NewIMException('busy');
    final request = (
      id: (++_settingsSequence).toString(),
      conversationId: conversationId,
      result: Completer<NewIMConversationSettings>(),
    );
    _settings = request;
    try {
      final values =
          await Future.wait<Object?>([
            request.result.future,
            _request(method, {
              ...args,
              'requestId': request.id,
              'conversationId': conversationId,
            }),
          ], eagerError: true).timeout(
            const Duration(seconds: 25),
            onTimeout: () => throw NewIMException(
              method == 'getConversationSettings'
                  ? 'SYNC_SETTINGS_UNAVAILABLE'
                  : 'SYNC_SETTINGS_UNCONFIRMED',
            ),
          );
      _client._requireCurrent(this);
      if (_settings != request) throw const NewIMException('closed');
      return values.first as NewIMConversationSettings;
    } finally {
      if (_settings == request) _settings = null;
    }
  }

  void _settingsEvent(NewIMEvent event) {
    final request = _settings;
    if (request == null ||
        request.result.isCompleted ||
        request.id != event.data['requestId'] ||
        request.conversationId != event.data['conversationId']) {
      return;
    }
    try {
      if (event.type == 'conversation_settings_failed') {
        throw NewIMException(requiredField<String>(event.data, 'code'));
      }
      request.result.complete(
        NewIMConversationSettings.fromBody(wireMap(event.data['settings'])),
      );
    } on NewIMException catch (error) {
      request.result.completeError(error);
    }
  }

  void _cancelSettings() {
    final request = _settings;
    _settings = null;
    if (request != null && !request.result.isCompleted) {
      request.result.completeError(const NewIMException('closed'));
    }
  }

  /// Submits one shared ABI friend operation and waits for its confirmed result.
  Future<WireMap> friendRequest(WireMap request) async {
    final operation = request['operation'];
    if (operation is! String) throw const NewIMException('invalid_input');
    final String requestJson;
    try {
      requestJson = jsonEncode(request);
    } on JsonUnsupportedObjectError {
      throw const NewIMException('invalid_input');
    }
    final write = const {
      'apply',
      'respond',
      'remark',
      'remove',
    }.contains(operation);
    final reply = await _requestFriend(
      'friendRequest',
      'friend_result',
      {'requestJson': requestJson},
      operation: operation,
      write: write,
    );
    try {
      return Map.unmodifiable(wireMap(reply.data['result']));
    } on NewIMException {
      throw NewIMException(
        write ? 'FRIEND_WRITE_UNCONFIRMED' : 'invalid_response',
      );
    }
  }

  /// Commits one cache page. Continue while the returned hasMore is true.
  Future<NewIMFriendSync> syncFriends({
    bool refresh = false,
    int limit = 10,
  }) async => NewIMFriendSync.fromBody(
    (await _requestFriend('syncFriends', 'friends_synced', {
      'refresh': refresh,
      'limit': limit,
    }, operation: 'sync')).data,
  );

  Future<NewIMFriendPage<NewIMFriend>> listCachedFriends({
    NewIMFriendCursor? after,
    int limit = 10,
  }) => _cachedFriendPage('friends', NewIMFriend.fromBody, after, limit);

  Future<NewIMFriendPage<NewIMFriendApplication>> listCachedFriendApplications(
    NewIMFriendApplicationDirection direction, {
    NewIMFriendCursor? after,
    int limit = 10,
  }) => _cachedFriendPage(
    direction.name,
    NewIMFriendApplication.fromBody,
    after,
    limit,
  );

  Future<NewIMFriendPage<T>> _cachedFriendPage<T>(
    String collection,
    T Function(WireMap) decode,
    NewIMFriendCursor? after,
    int limit,
  ) async => NewIMFriendPage.fromBody(
    (await _requestFriend('listCachedFriends', 'cached_friends', {
      'collection': collection,
      'limit': limit,
      if (after != null) 'afterId': after.id,
      if (after?.requestId case final id?) 'afterRequestId': id,
    }, collection: collection)).data,
    decode,
  );

  Future<NewIMEvent> _requestFriend(
    String method,
    String type,
    WireMap args, {
    String? operation,
    String? collection,
    bool write = false,
  }) async {
    _client._requireCurrent(this);
    if (_friend != null) throw const NewIMException('busy');
    final request = (
      id: 'friend_${++_friendSequence}',
      type: type,
      operation: operation,
      collection: collection,
      write: write,
      result: Completer<NewIMEvent>(),
    );
    _friend = request;
    try {
      final dispatch = _request(method, {...args, 'requestId': request.id});
      final Future<NewIMEvent> response;
      if (write) {
        // A lost method reply can follow a native write. Wait for its result event.
        unawaited(
          dispatch.then<void>(
            (_) {},
            onError: (Object error, StackTrace stack) {
              if (_friend == request &&
                  !request.result.isCompleted &&
                  error is NewIMException &&
                  const {
                    'invalid_input',
                    'closed',
                    'busy',
                    'unsupported_method',
                    'unsupported_version',
                  }.contains(error.code)) {
                request.result.completeError(error, stack);
              }
            },
          ),
        );
        response = request.result.future;
      } else {
        response = Future.wait<Object?>([
          request.result.future,
          dispatch,
        ], eagerError: true).then((replies) => replies.first as NewIMEvent);
      }
      final reply = await response.timeout(
        const Duration(seconds: 25),
        onTimeout: () => throw NewIMException(
          write ? 'FRIEND_WRITE_UNCONFIRMED' : 'FRIEND_UNAVAILABLE',
        ),
      );
      _client._requireCurrent(this);
      if (_friend != request) {
        throw NewIMException(
          write ? 'FRIEND_WRITE_UNCONFIRMED' : 'FRIEND_UNAVAILABLE',
        );
      }
      return reply;
    } finally {
      if (_friend == request) _friend = null;
    }
  }

  void _friendEvent(NewIMEvent event) {
    final request = _friend;
    if (request == null ||
        request.result.isCompleted ||
        event.data['requestId'] != request.id) {
      return;
    }
    if (event.type == 'friend_failed') {
      if (request.operation == null ||
          event.data['operation'] != request.operation)
        return;
      final code = event.data['code'];
      request.result.completeError(
        NewIMException(
          code is String
              ? code
              : (request.write
                    ? 'FRIEND_WRITE_UNCONFIRMED'
                    : 'invalid_response'),
        ),
      );
      return;
    }
    if (event.type != request.type ||
        (event.type == 'friend_result' &&
            event.data['operation'] != request.operation) ||
        (event.type == 'cached_friends' &&
            event.data['collection'] != request.collection)) {
      return;
    }
    request.result.complete(event);
  }

  void _cancelFriend({bool authorizationPending = false}) {
    final request = _friend;
    if (request == null) return;
    // A matched response still confirms a write when this same session renews.
    if (authorizationPending && request.write && request.result.isCompleted)
      return;
    _friend = null;
    if (!request.result.isCompleted) {
      request.result.completeError(
        NewIMException(
          authorizationPending
              ? (request.write
                    ? 'FRIEND_WRITE_UNCONFIRMED'
                    : 'FRIEND_UNAVAILABLE')
              : 'closed',
        ),
      );
    }
  }

  Future<NewIMPage<NewIMConversation>> listConversations({
    String? after,
    int limit = 30,
    bool pinnedFirst = false,
  }) async => NewIMPage.fromBody(
    decodeBody(
      await _request('listConversations', {
        'after': after,
        'limit': limit,
        if (pinnedFirst) 'pinnedFirst': true,
      }),
    ),
    'conversations',
    NewIMConversation.fromBody,
  );

  Future<NewIMPage<NewIMMessage>> listMessages(
    String conversationId, {
    String? after,
    int limit = 30,
  }) async => NewIMPage.fromBody(
    decodeBody(
      await _request('listMessages', {
        'conversationId': conversationId,
        'after': after,
        'limit': limit,
      }),
    ),
    'messages',
    NewIMMessage.fromBody,
    conversationId: conversationId,
  );

  Future<NewIMPage<NewIMPending>> listPending({
    String? after,
    int limit = 30,
  }) async => NewIMPage.fromBody(
    decodeBody(await _request('listPending', {'after': after, 'limit': limit})),
    'pending',
    NewIMPending.fromBody,
  );

  Future<void> _command(String method, [WireMap args = const {}]) async {
    await _request(method, args);
  }

  Future<Object?> _request(String method, WireMap args) async {
    _client._requireCurrent(this);
    final reply = await _client._invoke(_id, method, args);
    _client._requireCurrent(this);
    return reply['body'];
  }

  void _onEvent(NewIMEvent event) {
    if (event.type == 'ready') {
      _ready = true;
    } else if (event.type == 'unavailable' ||
        event.type == 'authorization_pending') {
      _ready = false;
      ++_authorizationRevision;
      _cancelFriend(authorizationPending: true);
    } else if (event.type == 'conversation_settings' ||
        event.type == 'conversation_settings_failed') {
      _settingsEvent(event);
    } else if (const {
      'friend_result',
      'friend_failed',
      'friends_synced',
      'cached_friends',
    }.contains(event.type)) {
      _friendEvent(event);
    }
    _output.add(event);
  }

  void _retire() {
    if (_closed) return;
    _closed = true;
    _cancelSettings();
    _cancelFriend();
    unawaited(_output.close());
  }
}
