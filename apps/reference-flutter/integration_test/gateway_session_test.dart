import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:newim_flutter/newim_flutter.dart';

import 'fixture_credentials.dart';

const _origin = String.fromEnvironment('NEWIM_TEST_ORIGIN');
const _account = String.fromEnvironment('NEWIM_TEST_ACCOUNT');
const _conversation = String.fromEnvironment('NEWIM_TEST_CONVERSATION');
const _seededMessage = String.fromEnvironment('NEWIM_TEST_SEED');
const _outboundMessage = String.fromEnvironment('NEWIM_TEST_OUTBOUND');
const _liveMessage = String.fromEnvironment('NEWIM_TEST_LIVE');
const _recoveredMessage = String.fromEnvironment('NEWIM_TEST_RECOVERED');
const _notificationMessage = String.fromEnvironment('NEWIM_TEST_NOTIFICATION');
const _deadline = Duration(seconds: 35);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('verified gateway delivers, acknowledges and resumes a session', (
    tester,
  ) async {
    expect(_origin, startsWith('https://'));
    for (final argument in [
      _account,
      _conversation,
      _seededMessage,
      _outboundMessage,
      _liveMessage,
      _recoveredMessage,
    ]) {
      expect(argument, isNotEmpty);
    }

    await loadFixtureCredentials();
    final client = createNewIMClient();
    try {
      final opened = await _open(client);
      final friendRevision = await _acceptFriend(opened).timeout(_deadline);
      final directory = await opened.listConversations();
      expect(directory.items.map((item) => item.id), contains(_conversation));
      await _saveConversationDraft(opened);
      await opened.selectConversation(_conversation);
      await _committedMessage(opened, _seededMessage);

      final live = _nextConversationChange(opened);
      print('NEWIM_FIXTURE_LIVE');
      await live;
      await _committedMessage(opened, _liveMessage);

      final ack = Completer<void>();
      final subscription = opened.events.listen(
        (event) {
          if (event.type == 'send_ack' &&
              event.data['clientMsgId'] == _outboundMessage &&
              !ack.isCompleted) {
            ack.complete();
          }
        },
        onError: (Object error, StackTrace trace) {
          if (!ack.isCompleted) ack.completeError(error, trace);
        },
      );
      try {
        await Future.wait([
          ack.future.timeout(_deadline),
          opened.sendText(
            conversationId: _conversation,
            clientId: _outboundMessage,
            text: 'Flutter fixture message',
          ),
        ], eagerError: true);
      } finally {
        await subscription.cancel();
      }
      await _committedMessage(opened, _outboundMessage);

      final recovered = Future.wait([
        _nextConversationChange(opened),
        if (_notificationMessage.isNotEmpty) _nextReady(opened),
      ], eagerError: true);
      print('NEWIM_FIXTURE_RECOVER');
      await recovered;
      await _committedMessage(opened, _recoveredMessage);
      if (_notificationMessage.isNotEmpty) {
        await _notificationSync(opened);
      }
      await _resumePushRegistration(opened);
      await opened.close();

      final reopened = await _open(client);
      await _restoreFriend(reopened, friendRevision).timeout(_deadline);
      await _committedMessage(reopened, _seededMessage);
      await _committedMessage(reopened, _outboundMessage);
      await _committedMessage(reopened, _recoveredMessage);
      final restored = await reopened.listConversations();
      expect(
        restored.items
            .singleWhere((row) => row.id == _conversation)
            .settings
            ?.draft,
        '跨设备草稿',
      );
      if (_notificationMessage.isNotEmpty) {
        final page = await reopened.listMessages(_conversation);
        expect(
          page.items.map((message) => message.clientId),
          contains(_notificationMessage),
        );
      }
    } finally {
      await client.close();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}

Future<String> _acceptFriend(NewIMSession session) async {
  await _syncFriends(session);
  final received = await session.listCachedFriendApplications(
    NewIMFriendApplicationDirection.incoming,
  );
  final application = received.items.singleWhere(
    (entry) => entry.id == 'flutter_incoming',
  );
  expect(application.state, 'pending');
  await session.friendRequest({
    'operation': 'respond',
    'applicantId': application.applicantId,
    'requestId': application.id,
    'decision': 'accept',
  });
  await session.friendRequest({
    'operation': 'remark',
    'peerId': application.applicantId,
    'remark': 'Flutter 备注',
  });
  final revision = await _syncFriends(session);
  final page = await session.listCachedFriends(limit: 1);
  expect(page.revision, revision);
  expect(page.items.single.id, application.applicantId);
  expect(page.items.single.remark, 'Flutter 备注');
  return revision;
}

Future<void> _restoreFriend(NewIMSession session, String revision) async {
  final restored = await session.listCachedFriends(limit: 1);
  expect(restored.revision, revision);
  expect(restored.items.single.remark, 'Flutter 备注');
  final removed = await session.friendRequest({
    'operation': 'remove',
    'peerId': restored.items.single.id,
  });
  expect(removed['removed'], isTrue);
  final next = await _syncFriends(session);
  expect(BigInt.parse(next), BigInt.parse(revision) + BigInt.one);
  expect((await session.listCachedFriends()).items, isEmpty);
}

Future<String> _syncFriends(NewIMSession session) async {
  NewIMFriendSync progress;
  do {
    progress = await session.syncFriends(limit: 1);
  } while (progress.hasMore);
  return progress.revision!;
}

Future<void> _saveConversationDraft(NewIMSession session) async {
  final previous = await session.getConversationSettings(_conversation);
  expect(previous.draft, isEmpty);
  final ready = _nextReady(session);
  final updated = await session.updateConversationSettings(
    _conversation,
    expectedVersion: previous.version,
    draft: '跨设备草稿',
    muted: false,
  );
  expect(updated.draft, '跨设备草稿');
  expect(updated.version, isNot(previous.version));
  await ready;
  await expectLater(
    session.updateConversationSettings(
      _conversation,
      expectedVersion: previous.version,
      draft: 'stale device draft',
    ),
    throwsA(
      isA<NewIMException>().having(
        (error) => error.code,
        'code',
        'SYNC_ACCOUNT_STATE_CONFLICT',
      ),
    ),
  );
  expect((await session.getConversationSettings(_conversation)).draft, '跨设备草稿');
  print('NEWIM_SETTINGS_SAVED_AND_CONFLICT_REJECTED');
}

Future<NewIMSession> _open(NewIMClient client) async {
  final session = await client.open(Uri.parse(_origin), _account);
  await session.waitUntilReady().timeout(_deadline);
  return session;
}

Future<void> _resumePushRegistration(NewIMSession session) async {
  Future<void> pushEvent(String type) async {
    await session.events
        .firstWhere((event) => event.type == type)
        .timeout(const Duration(seconds: 12));
  }

  await Future.wait([
    pushEvent('push_unregistered'),
    session.logout(waitForPushCleanup: true),
  ], eagerError: true);
  print('NEWIM_FIXTURE_PUSH_REMOVED');
  await Future.wait([
    pushEvent('push_registered'),
    session.resume(),
  ], eagerError: true);
  await session.waitUntilReady().timeout(_deadline);
  print('NEWIM_FIXTURE_PUSH_RESUMED');
}

Future<void> _notificationSync(NewIMSession session) async {
  // Deselect before the peer sends so there is no realtime subscription.
  final deselected = _nextReady(session);
  await session.selectConversation(null);
  await deselected;
  final before = await _latestSequence(session);

  final refreshed = _nextReady(session);
  print('NEWIM_FIXTURE_NOTIFICATION');
  await refreshed;
  expect(await _latestSequence(session), before + BigInt.one);
  final page = await session.listMessages(_conversation);
  expect(
    page.items.map((message) => message.clientId),
    isNot(contains(_notificationMessage)),
  );

  await session.selectConversation(_conversation);
  await _committedMessage(session, _notificationMessage);
}

Future<BigInt> _latestSequence(NewIMSession session) async {
  final directory = await session.listConversations();
  final item = directory.items.singleWhere((item) => item.id == _conversation);
  return BigInt.parse(item.latestSequence);
}

Future<NewIMEvent> _nextReady(NewIMSession session) => session.events
    .firstWhere((event) => event.type == 'ready')
    .timeout(_deadline);

Future<NewIMEvent> _nextConversationChange(NewIMSession session) => session
    .events
    .firstWhere(
      (event) =>
          event.type == 'messages_changed' &&
          event.data['conversationId'] == _conversation,
    )
    .timeout(_deadline);

Future<void> _committedMessage(NewIMSession session, String clientId) async {
  final elapsed = Stopwatch()..start();
  while (elapsed.elapsed < _deadline) {
    final page = await session.listMessages(_conversation);
    if (page.items.any((message) => message.clientId == clientId)) return;
    await Future<void>.delayed(const Duration(milliseconds: 150));
  }
  fail('The expected message was absent from the committed native page');
}
