import 'dart:async';
import 'dart:math' show max;

import 'package:newim_flutter/newim_session.dart';

import 'friend_store.dart';

final class ConversationView {
  const ConversationView({
    required this.account,
    required this.selectedId,
    required this.ready,
    required this.conversations,
    required this.messages,
    required this.pending,
    required this.moreConversations,
    required this.moreMessages,
    required this.morePending,
    required this.error,
    required this.lastAck,
  });

  final String? account;
  final String? selectedId;
  final bool ready;
  final List<NewIMConversation> conversations;
  final List<NewIMMessage> messages;
  final List<NewIMPending> pending;
  final bool moreConversations;
  final bool moreMessages;
  final bool morePending;
  final String? error;
  final String? lastAck;
}

/// The reference UI reads committed SDK pages through one account subscription.
final class ConversationStore {
  ConversationStore(this._client);

  final NewIMClient _client;
  final _updates = StreamController<ConversationView>.broadcast();
  final _conversations = _Pages<NewIMConversation>();
  final _messages = _Pages<NewIMMessage>();
  final _pending = _Pages<NewIMPending>();
  // Keep confirmed actions until the SDK reports the updated pending entry.
  final _pendingActions = <(NewIMSession, String), NewIMPending?>{};
  NewIMSession? _session;
  StreamSubscription<NewIMEvent>? _subscription;
  String? _account;
  String? _selectedId;
  String? _error;
  String? _lastAck;
  Future<void>? _logout;
  int _accountRevision = 0;
  int? _readyAuthorization;
  bool _closed = false;
  int _readyRevision = 0;

  Stream<ConversationView> get updates => _updates.stream;
  int get readyRevision => _readyRevision;
  int? get authorizationRevision => _readyAuthorization;
  FriendStore openFriends() => FriendStore(_requireSession());
  ConversationView get view => ConversationView(
    account: _account,
    selectedId: _selectedId,
    ready:
        _session?.isReady == true &&
        _readyAuthorization == _session?.authorizationRevision,
    conversations: _conversations.items,
    messages: _messages.items,
    pending: _pending.items,
    moreConversations: _conversations.after != null,
    moreMessages: _messages.after != null,
    morePending: _pending.after != null,
    error: _error,
    lastAck: _lastAck,
  );

  Future<void> open(Uri gateway, String account) async {
    if (_logout != null) await _waitForLogout();
    if (_closed) throw const NewIMException('closed');
    final previous = _session;
    final revision = ++_accountRevision;
    _clearAccount(account);
    await previous?.close();
    if (revision != _accountRevision || _closed) return;
    try {
      final session = await _client.open(gateway, account);
      if (revision != _accountRevision || _closed) {
        await session.close();
        return;
      }
      _session = session;
      _subscription = session.events.listen(
        (event) => _receive(session, event),
        onError: (Object error) => _failed(session, error),
      );
      if (session.isReady) _onReady(session);
    } on NewIMException catch (error) {
      if (revision == _accountRevision && !_closed) {
        _error = error.code;
        _publish();
      }
      rethrow;
    }
  }

  Future<void> logout() {
    if (_closed) return Future.error(const NewIMException('closed'));
    return _logout ??= _logoutAccount().whenComplete(() {
      _logout = null;
    });
  }

  Future<void> _logoutAccount() async {
    final session = _session;
    ++_accountRevision;
    _clearAccount(null);
    if (session != null) await _logoutSession(session);
  }

  Future<void> _logoutSession(NewIMSession session) async {
    try {
      await session.logout(waitForPushCleanup: true);
    } finally {
      await session.close();
    }
  }

  Future<void> select(String? conversation) async {
    final session = _requireSession();
    _selectedId = conversation;
    _messages.clear();
    _publish();
    try {
      await session.selectConversation(conversation);
      if (_current(session) && _selectedId == conversation) {
        await _readMessages(session);
      }
    } on NewIMException catch (error) {
      _failed(session, error);
      rethrow;
    }
  }

  Future<void> sendText(String clientId, String text) async {
    final session = _requireSession();
    final conversation = _selectedId;
    if (conversation == null) throw const NewIMException('invalid_input');
    await session.sendText(
      conversationId: conversation,
      clientId: clientId,
      text: text,
    );
  }

  Future<NewIMConversationSettings> readSettings(
    String conversation, {
    bool waitForReady = false,
  }) => waitForReady
      ? _settingsWhenReady(
          (session) => session.getConversationSettings(conversation),
        )
      : _requireSession().getConversationSettings(conversation);

  Future<NewIMConversationSettings> saveDraft(
    String conversation,
    String text,
    String version,
  ) => _requireSession().updateConversationSettings(
    conversation,
    expectedVersion: version,
    draft: text,
  );

  Future<NewIMConversationSettings> setMuted(
    String conversation,
    bool muted,
    String version,
  ) => _settingsWhenReady(
    (session) => session.updateConversationSettings(
      conversation,
      expectedVersion: version,
      muted: muted,
    ),
  );

  Future<NewIMConversationSettings> setPinned(
    String conversation,
    bool pinned,
    String version,
  ) => _settingsWhenReady(
    (session) => session.updateConversationSettings(
      conversation,
      expectedVersion: version,
      pinned: pinned,
    ),
  );

  Future<NewIMConversationSettings> _settingsWhenReady(
    Future<NewIMConversationSettings> Function(NewIMSession session) request,
  ) async {
    final session = _requireSession();
    final revision = _readyRevision;
    try {
      return await request(session);
    } on NewIMException catch (error) {
      if (error.code != 'busy' || !_current(session)) rethrow;
      // The SDK rejects settings commands before the connection can send them.
      if (_readyRevision == revision) {
        try {
          await _updates.stream
              .where((_) => !_current(session) || _readyRevision != revision)
              .timeout(const Duration(seconds: 5))
              .first;
        } on TimeoutException {
          throw error;
        } on StateError {
          throw const NewIMException('closed');
        }
      }
      if (!_current(session)) throw const NewIMException('closed');
      return request(session);
    }
  }

  Future<void> loadMoreConversations() =>
      _readConversations(_requireSession(), append: true);

  Future<void> loadMoreMessages() =>
      _readMessages(_requireSession(), append: true);

  Future<void> loadMorePending(ConversationView snapshot) {
    if (!identical(snapshot.pending, _pending.items) ||
        snapshot.selectedId != _selectedId) {
      return Future.value();
    }
    return _readPending(_requireSession(), append: true);
  }

  Future<void> resumePending(NewIMPending item) =>
      _changePending(item, (session) => session.resumeSend(item.clientId));

  Future<void> dismissPending(NewIMPending item) =>
      _changePending(item, (session) => session.dismissSend(item.clientId));

  Future<void> _changePending(
    NewIMPending item,
    Future<void> Function(NewIMSession session) change,
  ) async {
    if (_selectedId != item.conversationId || !_pending.items.contains(item)) {
      return;
    }
    final session = _requireSession();
    final action = (session, item.clientId);
    if (_pendingActions.containsKey(action)) {
      if (_pendingActions[action] != null) await _readPending(session);
      return;
    }
    _pendingActions[action] = null;
    var committed = false;
    try {
      await change(session);
      committed = true;
      if (!_current(session)) return;
      _pendingActions[action] = item;
      await _readPending(session);
    } on NewIMException {
      if (_current(session) && _selectedId == item.conversationId) rethrow;
    } finally {
      if (!committed) _pendingActions.remove(action);
    }
  }

  void releaseViewCache() {
    _conversations.clear();
    _messages.clear();
    _pending.clear();
    _publish();
  }

  void restoreView() {
    if (_session case final session?) {
      if (session.isReady) _readView(session);
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (_logout != null) await _waitForLogout();
    ++_accountRevision;
    _clearAccount(null);
    try {
      await _client.close();
    } finally {
      await _updates.close();
    }
  }

  Future<void> _waitForLogout() async {
    await _logout?.then<void>((_) {}, onError: (Object _, StackTrace _) {});
  }

  void _clearAccount(String? nextAccount) {
    final subscription = _subscription;
    _subscription = null;
    _session = null;
    _account = nextAccount;
    _selectedId = null;
    _readyAuthorization = null;
    _error = null;
    _lastAck = null;
    _conversations.clear();
    _messages.clear();
    _pending.clear();
    _pendingActions.clear();
    _publish();
    unawaited(subscription?.cancel());
  }

  void _receive(NewIMSession session, NewIMEvent event) {
    if (!_current(session)) return;
    switch (event.type) {
      case 'ready':
        _onReady(session);
      case 'authorization_pending':
      case 'unavailable':
        _readyAuthorization = null;
        if (event.data['code'] case final String code) _error = code;
        releaseViewCache();
      case 'directory_changed':
        unawaited(_readConversations(session));
      case 'messages_changed':
        if (event.data['conversationId'] == _selectedId) {
          unawaited(_readMessages(session));
        }
      case 'send_ack':
        if (event.data['clientMsgId'] case final String id) {
          _lastAck = id;
          _publish();
        }
        unawaited(_readPending(session));
        unawaited(_readMessages(session));
        unawaited(_readConversations(session));
      case 'send_queued':
      case 'send_wait':
      case 'send_failed':
      case 'send_dismissed':
        unawaited(_readPending(session));
    }
  }

  void _onReady(NewIMSession session) {
    if (!_current(session)) return;
    ++_readyRevision;
    _readyAuthorization = session.authorizationRevision;
    _error = null;
    _publish();
    _readView(session);
  }

  void _readView(NewIMSession session) {
    unawaited(_readConversations(session));
    unawaited(_readPending(session));
    unawaited(_readMessages(session));
  }

  Future<void> _readConversations(
    NewIMSession session, {
    bool append = false,
  }) => _read(
    session,
    _conversations,
    (cursor) => session.listConversations(after: cursor, pinnedFirst: true),
    append: append,
  );

  Future<void> _readMessages(NewIMSession session, {bool append = false}) {
    final selected = _selectedId;
    if (selected == null) return Future.value();
    return _read(
      session,
      _messages,
      (cursor) => session.listMessages(selected, after: cursor),
      append: append,
      followTail: true,
    );
  }

  Future<void> _readPending(NewIMSession session, {bool append = false}) async {
    final previousPage = _pending.items;
    final revision = _pending.revision;
    await _read(
      session,
      _pending,
      (cursor) => session.listPending(after: cursor),
      append: append,
    );
    if (!_current(session) ||
        _pendingActions.isEmpty ||
        _pending.revision != revision ||
        identical(_pending.items, previousPage)) {
      return;
    }
    final visible = {for (final item in _pending.items) item.clientId: item};
    _pendingActions.removeWhere((action, previous) {
      if (previous == null) return false;
      final latest = visible[action.$2];
      return latest == null ||
          latest.state != previous.state ||
          latest.attempts != previous.attempts ||
          latest.deadlineMs != previous.deadlineMs ||
          latest.lastCode != previous.lastCode;
    });
  }

  Future<void> _read<T>(
    NewIMSession session,
    _Pages<T> target,
    Future<NewIMPage<T>> Function(String? cursor) query, {
    required bool append,
    bool followTail = false,
  }) {
    if (!_current(session) || (append && target.after == null)) {
      return Future.value();
    }
    if (target.reading case final reading?) {
      if (!append) target.refreshPending = true;
      return reading;
    }
    return target.reading = _readPages(
      session,
      target,
      query,
      append: append,
      followTail: followTail,
    );
  }

  Future<void> _readPages<T>(
    NewIMSession session,
    _Pages<T> target,
    Future<NewIMPage<T>> Function(String? cursor) query, {
    required bool append,
    required bool followTail,
  }) async {
    final revision = target.revision;
    bool current() => _current(session) && revision == target.revision;
    final minimumPages = append ? target.pageCount + 1 : 1;
    var appendPage = append;
    try {
      do {
        target.refreshPending = false;
        final items = appendPage ? [...target.items] : <T>[];
        var cursor = appendPage ? target.after : null;
        var pages = appendPage ? target.pageCount : 0;
        // The last loaded message page can grow into another page.
        final keepTail = followTail && target.after == null;
        final pageLimit = appendPage
            ? minimumPages
            : max(minimumPages, target.pageCount + (keepTail ? 1 : 0));
        try {
          do {
            final page = await query(cursor);
            if (!current()) return;
            if (target.refreshPending) break;
            items.addAll(page.items);
            cursor = page.next;
            pages++;
          } while (cursor != null && pages < pageLimit);

          // Rebuild an invalidated window before publishing any of its pages.
          if (!target.refreshPending) {
            target.items = List.unmodifiable(items);
            target.after = cursor;
            target.pageCount = pages;
            _publish();
          }
        } on NewIMException catch (error) {
          if (current() && !target.refreshPending) _failed(session, error);
        }
        appendPage = false;
      } while (current() && target.refreshPending);
    } finally {
      if (current()) target.reading = null;
    }
  }

  void _failed(NewIMSession session, Object error) {
    if (!_current(session)) return;
    if (error is NewIMException && error.code == 'busy') return;
    _error = error is NewIMException ? error.code : 'internal_failure';
    _publish();
  }

  NewIMSession _requireSession() {
    final session = _session;
    if (session == null || _closed) throw const NewIMException('closed');
    return session;
  }

  bool _current(NewIMSession session) =>
      !_closed && identical(session, _session);

  void _publish() {
    if (!_closed) _updates.add(view);
  }
}

final class _Pages<T> {
  List<T> items = List.empty();
  String? after;
  int revision = 0;
  int pageCount = 0;
  Future<void>? reading;
  bool refreshPending = false;

  void clear() {
    ++revision;
    items = List.empty();
    after = null;
    pageCount = 0;
    reading = null;
    refreshPending = false;
  }
}
