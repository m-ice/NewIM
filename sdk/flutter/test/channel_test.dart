import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:newim_flutter/newim_flutter.dart';

import 'session_scenarios.dart';
import 'transport_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('native session contract', runSessionScenarios);

  test('invalidates old callbacks before delivering session events', () async {
    final fixture = TransportFixture();
    final client = NewIMClient(fixture);
    fixture.attach();
    addTearDown(fixture.dispose);
    addTearDown(client.close);
    final gateway = Uri.parse('https://fixture.example');
    final session = await client.open(gateway, 'alice');
    final original = fixture.session;
    final initial = session.authorizationRevision;
    final events = <String>[];
    final subscription = session.events.listen(
      (event) => events.add(event.type),
    );
    addTearDown(subscription.cancel);

    fixture.emit('authorization_pending');
    expect(session.isReady, isFalse);
    fixture.emit('ready');
    expect(session.isReady, isTrue);
    expect(session.authorizationRevision, isNot(initial));
    expect(events, isEmpty);
    final renewed = session.authorizationRevision;
    fixture.emit('ready');
    expect(session.authorizationRevision, renewed);
    fixture.emit('unavailable');
    expect(session.authorizationRevision, isNot(renewed));
    await Future<void>.delayed(Duration.zero);
    expect(events, ['authorization_pending', 'ready', 'ready', 'unavailable']);

    final next = await client.open(gateway, 'bob');
    final current = next.authorizationRevision;
    fixture.emit('authorization_pending', forSession: original);
    expect(next.authorizationRevision, current);
    expect(next.isReady, isTrue);
  });

  test(
    'friend results retain revision strings, errors and session isolation',
    () async {
      final fixture = TransportFixture();
      final client = NewIMClient(fixture);
      final gateway = Uri.parse('https://fixture.example');
      fixture.attach();
      addTearDown(fixture.dispose);
      addTearDown(client.close);
      final first = await client.open(gateway, 'alice');
      final oldId = fixture.session;
      final retired = expectCode(first.syncFriends(), 'closed');
      await expectCode(first.listCachedFriends(), 'busy');
      final second = await client.open(gateway, 'bob');
      await retired;

      final progress = second.syncFriends(limit: 1);
      final syncArgs = fixture.history.last.$2;
      expect(syncArgs['limit'], 1);
      fixture.emit(
        'friend_failed',
        forSession: oldId,
        data: {
          'requestId': syncArgs['requestId'],
          'operation': 'sync',
          'code': 'FRIEND_UNAVAILABLE',
        },
      );
      fixture.emit(
        'friends_synced',
        data: {
          'requestId': syncArgs['requestId'],
          'revision': '9223372036854775807',
          'hasMore': true,
        },
      );
      expect((await progress).revision, '9223372036854775807');

      final firstPage = second.listCachedFriendApplications(
        NewIMFriendApplicationDirection.incoming,
      );
      final id = fixture.history.last.$2['requestId'];
      fixture.emit(
        'cached_friends',
        data: {
          'requestId': id,
          'collection': 'outgoing',
          'revision': '0',
          'items': [],
        },
      );
      fixture.emit(
        'cached_friends',
        data: {
          'requestId': id,
          'collection': 'incoming',
          'revision': '9223372036854775807',
          'items': [],
          'next': {'id': 'p', 'requestId': 'r'},
        },
      );
      final firstResult = await firstPage;
      final nextPage = second.listCachedFriendApplications(
        NewIMFriendApplicationDirection.incoming,
        after: firstResult.next,
      );
      final nextArgs = fixture.history.last.$2;
      expect([nextArgs['afterId'], nextArgs['afterRequestId']], ['p', 'r']);
      fixture.emit(
        'cached_friends',
        data: {
          'requestId': nextArgs['requestId'],
          'collection': 'incoming',
          'revision': firstResult.revision,
          'items': [],
        },
      );
      expect((await nextPage).next, isNull);

      final remove = expectCode(
        second.friendRequest({'operation': 'remove', 'peerId': 'p'}),
        'FRIEND_WRITE_UNCONFIRMED',
      );
      final write = fixture.history.last.$2;
      expect(jsonDecode(write['requestJson'] as String), {
        'operation': 'remove',
        'peerId': 'p',
      });
      fixture.emit(
        'friend_failed',
        data: {
          'requestId': write['requestId'],
          'operation': 'remark',
          'code': 'FRIEND_NOT_FOUND',
        },
      );
      fixture.emit(
        'friend_failed',
        data: {
          'requestId': write['requestId'],
          'operation': 'remove',
          'code': 'FRIEND_WRITE_UNCONFIRMED',
        },
      );
      await remove;
    },
  );

  test(
    'awaits a confirmed friend write when the method reply is lost',
    () async {
      final fixture = TransportFixture();
      final client = NewIMClient(fixture);
      addTearDown(fixture.dispose);
      addTearDown(client.close);
      fixture.attach();
      final session = await client.open(
        Uri.parse('https://fixture.example'),
        'alice',
      );
      fixture.response = (method, args) {
        if (method == 'friendRequest')
          throw const NewIMException('invalid_response');
        return null;
      };
      final result = session.friendRequest({
        'operation': 'remove',
        'peerId': 'peer',
      });
      final args = fixture.history.last.$2;
      await Future<void>.delayed(Duration.zero);
      fixture.emit(
        'friend_result',
        data: {
          'requestId': args['requestId'],
          'operation': 'remove',
          'result': {'removed': true},
        },
      );
      fixture.emit('authorization_pending');
      expect(await result, {'removed': true});

      fixture.emit('ready');
      final pending = expectCode(
        session.friendRequest({'operation': 'remove', 'peerId': 'peer'}),
        'FRIEND_WRITE_UNCONFIRMED',
      );
      fixture.emit('authorization_pending');
      await pending;
      expect(session.isReady, isFalse);
    },
  );

  test(
    'settings replies use the request, conversation and open session',
    () async {
      final fixture = TransportFixture();
      final client = NewIMClient(fixture);
      final gateway = Uri.parse('https://fixture.example');
      fixture.attach();
      try {
        final old = await client.open(gateway, 'alice');
        final oldId = fixture.session;
        final pending = old.getConversationSettings('room');
        final closed = expectCode(pending, 'closed');
        await expectCode(old.getConversationSettings('room'), 'busy');
        final next = await client.open(gateway, 'bob');
        await closed;
        final reply = next.updateConversationSettings(
          'room',
          expectedVersion: '5',
          pinned: false,
          draft: '',
        );
        final args = fixture.history.last.$2;
        expect(args['pinned'], false);
        expect(args['draft'], '');
        expect(args['expectedVersion'], '5');
        final fields = {
          'requestId': args['requestId'],
          'conversationId': 'room',
        };
        fixture.emit(
          'conversation_settings_failed',
          forSession: oldId,
          data: {...fields, 'code': 'SYNC_SETTINGS_UNCONFIRMED'},
        );
        fixture.emit(
          'conversation_settings_failed',
          data: {
            ...fields,
            'conversationId': 'other',
            'code': 'SYNC_SETTINGS_UNCONFIRMED',
          },
        );
        fixture.emit(
          'conversation_settings',
          data: {
            ...fields,
            'settings': {
              'version': '6',
              'pinned': false,
              'muted': false,
              'draft': '',
              'clearThroughSeq': '0',
              'deleted': false,
            },
          },
        );
        expect((await reply).version, '6');
      } finally {
        await client.close();
        await fixture.dispose();
      }
    },
  );

  test('talks through the Flutter standard codec', () async {
    const methods = MethodChannel('io.newim/flutter/session');
    const events = MethodChannel('io.newim/flutter/events');
    const codec = StandardMethodCodec();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    Future<void> emit(Object value) async {
      await messenger.handlePlatformMessage(
        events.name,
        codec.encodeSuccessEnvelope(value),
        (ByteData? _) {},
      );
    }

    messenger.setMockMethodCallHandler(events, (call) async {
      if (call.method == 'listen') {
        await emit({'version': 1, 'type': 'stream_ready'});
      }
      return null;
    });
    final calls = <String>[];
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call.method);
      final args = call.arguments as Map;
      expect(args['version'], 1);
      if (call.method == 'open') {
        expect(args['origin'], 'https://fixture.example');
        expect(args['account'], 'alice');
        await emit({
          'version': 1,
          'session': args['session'],
          'body': jsonEncode({'type': 'ready'}),
        });
      }
      if (call.method == 'listPending') {
        throw PlatformException(
          code: 'busy',
          message: 'discard platform diagnostics',
        );
      }
      return {'version': 1, 'session': args['session']};
    });

    final client = createNewIMClient(messenger: messenger);
    try {
      final session = await client.open(
        Uri.parse('https://fixture.example'),
        'alice',
      );
      expect(session.isReady, isTrue);
      await expectLater(
        session.listPending(),
        throwsA(isA<NewIMException>().having((e) => e.code, 'code', 'busy')),
      );
      await client.close();
      expect(calls, ['open', 'listPending', 'close']);
    } finally {
      await client.close();
      messenger.setMockMethodCallHandler(methods, null);
      messenger.setMockMethodCallHandler(events, null);
    }
  });
}
