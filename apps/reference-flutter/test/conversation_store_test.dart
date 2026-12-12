import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:newim_flutter/newim_session.dart';
import 'package:reference_flutter/conversation_store.dart';

import '../../../sdk/flutter/test/transport_fixture.dart';
import 'store_scenarios.dart';

void main() {
  test(
    'conversation and outbox snapshots belong to the current account',
    runStoreScenarios,
  );

  test(
    'committed updates preserve the loaded conversation and message pages',
    () async {
      final transport = TransportFixture();
      final store = ConversationStore(NewIMClient(transport));
      final messages = [1, 2];
      var unread = '0';
      var conversations = ['r1', 'r2'];
      transport.response = (method, args) {
        final cursor = args['after'] as String?;
        switch (method) {
          case 'listConversations':
            expect(args['pinnedFirst'], isTrue);
            final first = conversations.first;
            final next = '${first == 'r2' ? 'p' : 'u'}:$first';
            expect(cursor, anyOf(isNull, next));
            return jsonEncode({
              'type': 'conversations',
              'items': [
                {
                  'conversationId': cursor == null ? first : conversations.last,
                  'latestSeq': '1',
                  'unreadCount': unread,
                },
              ],
              'next': cursor == null ? next : null,
            });
          case 'listMessages':
            return messagePage(messages, cursor);
          case 'listPending':
            return '{"type":"pending","items":[]}';
          default:
            return null;
        }
      };
      transport.attach();
      addTearDown(transport.dispose);
      addTearDown(store.close);
      await store.open(Uri.parse('https://fixture.example'), 'alice');
      await settle();
      await store.select('r1');
      await store.loadMoreConversations();
      await store.loadMoreMessages();
      expect(store.view.conversations.map((item) => item.id), ['r1', 'r2']);
      expect(store.view.messages.map((item) => item.sequence), ['1', '2']);
      expect(store.view.moreMessages, isFalse);

      messages.add(3);
      unread = '3';
      conversations = ['r2', 'r1'];
      transport.emit('messages_changed', data: {'conversationId': 'r1'});
      transport.emit('send_ack', data: {'clientMsgId': 'm3'});
      transport.emit('directory_changed');
      await settle();

      expect(store.view.messages.map((item) => item.sequence), ['1', '2', '3']);
      expect(store.view.conversations.map((item) => item.id), ['r2', 'r1']);
      expect(store.view.conversations.last.unreadCount, '3');
      expect(store.view.lastAck, 'm3');
      expect(store.view.moreConversations || store.view.moreMessages, isFalse);
    },
  );

  test(
    'refresh preserves the page requested before a history change',
    () async {
      final transport = TransportFixture();
      final store = ConversationStore(NewIMClient(transport));
      final oldPage = Completer<String>();
      var messages = [1, 2, 3];
      var held = false;
      transport.response = (method, args) {
        switch (method) {
          case 'listMessages':
            final cursor = args['after'] as String?;
            if (cursor == '1' && !held) {
              held = true;
              return oldPage.future;
            }
            return messagePage(messages, cursor);
          case 'listConversations':
            return '{"type":"conversations","items":[]}';
          case 'listPending':
            return '{"type":"pending","items":[]}';
          default:
            return null;
        }
      };
      transport.attach();
      addTearDown(transport.dispose);
      addTearDown(store.close);
      await store.open(Uri.parse('https://fixture.example'), 'alice');
      await store.select('r1');
      final loading = store.loadMoreMessages();
      await settle();
      expect(held, isTrue);

      messages = [2, 3];
      transport.emit('messages_changed', data: {'conversationId': 'r1'});
      oldPage.complete(messagePage([1, 2, 3], '1'));
      await loading;
      await settle();
      expect(store.view.messages.map((item) => item.sequence), ['2', '3']);
      expect(store.view.moreMessages, isFalse);
    },
  );

  test(
    'a history change discards an older refresh before publication',
    () async {
      final transport = TransportFixture();
      final store = ConversationStore(NewIMClient(transport));
      final stale = Completer<String>();
      final latest = Completer<String>();
      final staleError = Completer<String>();
      final recovery = Completer<String>();
      final delayed = <Completer<String>>[];
      transport.response = (method, args) => switch (method) {
        'listMessages' when delayed.isNotEmpty => delayed.removeAt(0).future,
        'listMessages' => messagePage([1], null),
        'listConversations' => '{"type":"conversations","items":[]}',
        'listPending' => '{"type":"pending","items":[]}',
        _ => null,
      };
      transport.attach();
      addTearDown(transport.dispose);
      addTearDown(store.close);
      addTearDown(() {
        if (!stale.isCompleted) stale.complete(messagePage([2], null));
        if (!latest.isCompleted) latest.complete(messagePage([3], null));
        if (!staleError.isCompleted)
          staleError.complete(messagePage([4], null));
        if (!recovery.isCompleted) recovery.complete(messagePage([5], null));
      });
      await store.open(Uri.parse('https://fixture.example'), 'alice');
      await store.select('r1');
      delayed.addAll([stale, latest]);
      transport.emit('messages_changed', data: {'conversationId': 'r1'});
      await settle();
      expect(delayed, [latest]);

      transport.emit('messages_changed', data: {'conversationId': 'r1'});
      stale.complete(messagePage([2], null));
      await settle();
      expect(delayed, isEmpty);
      expect(store.view.messages.map((item) => item.sequence), ['1']);

      latest.complete(messagePage([3], null));
      await settle();
      expect(store.view.messages.map((item) => item.sequence), ['3']);

      delayed.addAll([staleError, recovery]);
      transport.emit('messages_changed', data: {'conversationId': 'r1'});
      await settle();
      transport.emit('messages_changed', data: {'conversationId': 'r1'});
      staleError.completeError(const NewIMException('store_unavailable'));
      await settle();
      expect(store.view.error, isNull);
      recovery.complete(messagePage([5], null));
      await settle();
      expect(store.view.messages.map((item) => item.sequence), ['5']);
    },
  );

  test(
    'logout keeps the old session until push cleanup is confirmed',
    () async {
      final transport = TransportFixture();
      final store = ConversationStore(NewIMClient(transport));
      final gateway = Uri.parse('https://fixture.example');
      final cleanup = Completer<void>();
      transport.response = (method, args) => switch (method) {
        'logout' when args['waitForPushCleanup'] == true => cleanup.future,
        'listConversations' => '{"type":"conversations","items":[]}',
        'listPending' => '{"type":"pending","items":[]}',
        _ => null,
      };
      transport.attach();
      try {
        await store.open(gateway, 'alice');
        final oldId = transport.session;
        final signingOut = store.logout();
        await settle();
        expect(store.view.account, isNull);
        expect(
          transport.session,
          oldId,
          reason: 'cleanup can still use the session',
        );

        final signingIn = store.open(gateway, 'bob');
        await settle();
        expect(
          transport.session,
          oldId,
          reason: 'switch waits for old cleanup',
        );
        transport.emit('push_unregistered', forSession: oldId);
        cleanup.complete();
        await Future.wait([signingOut, signingIn]);
        expect(store.view.account, 'bob');
        expect(transport.session, isNot(oldId));
      } finally {
        if (!cleanup.isCompleted) cleanup.complete();
        await store.close();
        await transport.dispose();
      }
    },
  );

  test(
    'unconfirmed push cleanup is reported and the old session closes',
    () async {
      final transport = TransportFixture();
      final store = ConversationStore(NewIMClient(transport));
      final gateway = Uri.parse('https://fixture.example');
      transport.response = (method, args) => switch (method) {
        'logout' when args['waitForPushCleanup'] == true =>
          throw const NewIMException('push_cleanup_unconfirmed'),
        'listConversations' => '{"type":"conversations","items":[]}',
        'listPending' => '{"type":"pending","items":[]}',
        _ => null,
      };
      transport.attach();
      try {
        await store.open(gateway, 'alice');
        await expectCode(store.logout(), 'push_cleanup_unconfirmed');
        expect(store.view.account, isNull);
        expect(transport.session, isNull);
        await store.open(gateway, 'bob');
        expect(store.view.account, 'bob');
      } finally {
        await store.close();
        await transport.dispose();
      }
    },
  );
}

String messagePage(List<int> messages, String? cursor) {
  final after = int.parse(cursor ?? '0');
  final batch = messages.where((sequence) => sequence > after).take(2).toList();
  return jsonEncode({
    'type': 'messages',
    'conversationId': 'r1',
    'items': [
      if (batch.isNotEmpty)
        {
          'serverMsgId': 'server${batch.first}',
          'clientMsgId': 'm${batch.first}',
          'senderId': 'peer',
          'conversationSeq': '${batch.first}',
          'serverTime': '10',
          'messageType': 'text',
          'schemaVersion': 1,
          'payload': '{"text":"已提交"}',
        },
    ],
    'next': batch.length > 1 ? '${batch.first}' : null,
  });
}
