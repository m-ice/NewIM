import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:newim_flutter/newim_flutter.dart';

import 'fixture_credentials.dart';

const _origin = String.fromEnvironment('NEWIM_TEST_ORIGIN');
const _account = String.fromEnvironment('NEWIM_TEST_ACCOUNT');
const _conversation = String.fromEnvironment('NEWIM_TEST_CONVERSATION');
const _stage = String.fromEnvironment('NEWIM_TEST_STAGE');
const _removePeer = String.fromEnvironment('NEWIM_TEST_REMOVE_PEER');
const _remarkPeer = String.fromEnvironment('NEWIM_TEST_REMARK_PEER');
const _addedPeer = String.fromEnvironment('NEWIM_TEST_ADDED_PEER');
const _retainedPeer = 'flutter_friend_d_retained';
const _pendingPeer = String.fromEnvironment('NEWIM_TEST_PENDING_PEER');
const _pendingRequest = String.fromEnvironment('NEWIM_TEST_PENDING_REQUEST');
const _checkpoint = String.fromEnvironment('NEWIM_TEST_CHECKPOINT');
const _bootstrapRevision = String.fromEnvironment(
  'NEWIM_TEST_BOOTSTRAP_REVISION',
);
const _bootstrapRemark = 'bootstrap remark';
const _iosRemark = 'ios remark';
const _deadline = Duration(seconds: 35);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('commits and resumes a same-account friend view across devices', (
    tester,
  ) async {
    expect(_origin, startsWith('https://'));
    for (final value in [
      _account,
      _conversation,
      _removePeer,
      _remarkPeer,
      _addedPeer,
      _pendingPeer,
      _pendingRequest,
      _checkpoint,
    ]) {
      expect(value, isNotEmpty);
    }
    final ordered = [
      _removePeer,
      _addedPeer,
      _remarkPeer,
      _retainedPeer,
      _pendingPeer,
    ];
    expect(ordered.toSet(), hasLength(ordered.length));
    expect(ordered, [...ordered]..sort());
    if (_stage != 'android_bootstrap') {
      expect(_bootstrapRevision, matches(RegExp(r'^[0-9]+$')));
    }

    await loadFixtureCredentials();
    final client = createNewIMClient();
    try {
      final session = await client.open(Uri.parse(_origin), _account);
      await session.waitUntilReady().timeout(_deadline);
      switch (_stage) {
        case 'android_bootstrap':
          final revision = await _androidBootstrap(session);
          print('NEWIM_FRIENDS_BOOTSTRAP_REVISION $revision');
          break;
        case 'ios_update':
          await _iosUpdate(session);
          break;
        case 'android_reopen':
          await _androidReopen(session);
          break;
        default:
          fail('Unknown paired friends stage: $_stage');
      }
    } finally {
      await client.close();
    }
    print('NEWIM_FRIENDS_${_stage.toUpperCase()}');
  }, timeout: const Timeout(Duration(minutes: 3)));
}

Future<String> _androidBootstrap(NewIMSession session) async {
  final ready = session.events
      .firstWhere((event) => event.type == 'ready')
      .timeout(_deadline);
  await Future.wait<void>([
    ready.then<void>((_) {}),
    session.selectConversation(_conversation),
  ], eagerError: true);

  final anchor = await session.syncFriends(limit: 2);
  expect(anchor.hasMore, isTrue);
  expect(anchor.revision, isNull);
  final staged = await session.syncFriends(limit: 2);
  expect(staged.hasMore, isTrue);
  expect(staged.revision, isNull);
  await _expectUnpublished(session);

  // The host sends the checkpoint after it commits the three friend writes.
  print('NEWIM_FRIENDS_BOOTSTRAP_PAGE');
  await _waitForCheckpoint(session);
  await _expectUnpublished(session);

  final revision = await _syncToHead(session);
  await _expectPublished(session, revision, accepted: false);
  final first = await session.listCachedFriends(limit: 2);
  expect(first.revision, revision);
  expect(first.items.map((peer) => peer.id), [_addedPeer, _remarkPeer]);
  expect(first.next?.id, _remarkPeer);
  final next = await session.listCachedFriends(after: first.next!, limit: 2);
  expect(next.revision, revision);
  expect(next.items.single.id, _retainedPeer);
  expect(next.next, isNull);
  return revision;
}

Future<void> _iosUpdate(NewIMSession session) async {
  await _expectUnpublished(session);
  final before = await _syncToHead(session);
  expect(before, _bootstrapRevision);
  await _expectPublished(session, before, accepted: false);

  final result = await session.friendRequest({
    'operation': 'respond',
    'applicantId': _pendingPeer,
    'requestId': _pendingRequest,
    'decision': 'accept',
  });
  expect(result['application'], containsPair('state', 'accepted'));
  expect(result['application'], containsPair('requestId', _pendingRequest));
  final remark = await session.friendRequest({
    'operation': 'remark',
    'peerId': _remarkPeer,
    'remark': _iosRemark,
  });
  expect(remark['friend'], containsPair('remark', _iosRemark));
  final revision = await _syncToHead(session);
  expect(BigInt.parse(revision), greaterThan(BigInt.parse(before)));
  await _expectPublished(session, revision, accepted: true);
}

Future<void> _androidReopen(NewIMSession session) async {
  await _expectPublished(session, _bootstrapRevision, accepted: false);
  final revision = await _syncToHead(session);
  expect(BigInt.parse(revision), greaterThan(BigInt.parse(_bootstrapRevision)));
  await _expectPublished(session, revision, accepted: true);
}

Future<void> _expectUnpublished(NewIMSession session) async {
  final friends = await session.listCachedFriends();
  expect(friends.revision, isNull);
  expect(friends.items, isEmpty);
  final incoming = await session.listCachedFriendApplications(
    NewIMFriendApplicationDirection.incoming,
  );
  expect(incoming.revision, isNull);
  expect(incoming.items, isEmpty);
}

Future<void> _expectPublished(
  NewIMSession session,
  String revision, {
  required bool accepted,
}) async {
  final friends = await session.listCachedFriends();
  expect(friends.revision, revision);
  expect(friends.next, isNull);
  expect(friends.items.map((peer) => (peer.id, peer.remark)), [
    (_addedPeer, ''),
    (_remarkPeer, accepted ? _iosRemark : _bootstrapRemark),
    (_retainedPeer, ''),
    if (accepted) (_pendingPeer, ''),
  ]);

  final incoming = await session.listCachedFriendApplications(
    NewIMFriendApplicationDirection.incoming,
  );
  expect(incoming.revision, revision);
  final added = incoming.items.singleWhere(
    (application) => application.applicantId == _addedPeer,
  );
  expect(added.state, 'accepted');
  final pending = incoming.items.singleWhere(
    (application) => application.id == _pendingRequest,
  );
  expect(pending.applicantId, _pendingPeer);
  expect(pending.recipientId, _account);
  expect(pending.state, accepted ? 'accepted' : 'pending');
}

Future<void> _waitForCheckpoint(NewIMSession session) async {
  final elapsed = Stopwatch()..start();
  while (elapsed.elapsed < _deadline) {
    final page = await session.listMessages(_conversation);
    if (page.items.any((message) => message.clientId == _checkpoint)) return;
    await Future<void>.delayed(const Duration(milliseconds: 150));
  }
  fail('Friend mutations checkpoint was absent from committed messages');
}

Future<String> _syncToHead(NewIMSession session) async {
  for (var page = 0; page < 20; page++) {
    final progress = await session.syncFriends(limit: 1);
    if (!progress.hasMore) {
      expect(progress.revision, isNotNull);
      return progress.revision!;
    }
  }
  fail('Friend sync did not reach the head');
}
