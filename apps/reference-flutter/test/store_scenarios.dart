import 'dart:async';
import 'dart:convert';

import 'package:newim_flutter/newim_session.dart';
import 'package:reference_flutter/conversation_store.dart';

import '../../../sdk/flutter/test/transport_fixture.dart';

Future<void> runStoreScenarios() async {
  final transport = TransportFixture();
  final store = ConversationStore(NewIMClient(transport));
  final gateway = Uri.parse('https://fixture.example');
  bool acknowledged = false;
  bool reopened = false;
  final blocked = Completer<Object?>();
  bool blockedRead = false;

  transport.response = (method, args) {
    switch (method) {
      case 'listConversations':
        return jsonEncode({
          'type': 'conversations',
          'items': [
            {
              'conversationId': args['after'] == null ? 'r1' : 'r2',
              'latestSeq': '1',
              'unreadCount': '42',
            },
          ],
          'next': args['after'] == null ? 'r1' : null,
        });
      case 'listMessages':
        if (blockedRead) return blocked.future;
        final id = args['conversationId'];
        return jsonEncode({
          'type': 'messages',
          'conversationId': id,
          'items': [
            {
              'serverMsgId': 'server1',
              'clientMsgId': 'original',
              'senderId': 'peer',
              'conversationSeq': '1',
              'serverTime': '9',
              'messageType': 'text',
              'schemaVersion': 1,
              'payload': '{"text":"已提交"}',
            },
            if (acknowledged)
              {
                'serverMsgId': 'server2',
                'clientMsgId': 'new',
                'senderId': 'alice',
                'conversationSeq': '2',
                'serverTime': '10',
                'messageType': 'text',
                'schemaVersion': 1,
                'payload': '{"text":"已确认"}',
              },
          ],
        });
      case 'listPending':
        return jsonEncode({
          'type': 'pending',
          'items': [
            if (reopened)
              {
                'clientMsgId': 'stored',
                'conversationId': 'r1',
                'state': 'retry_wait',
                'attempts': 1,
                'messageType': 'text',
                'payload': '{"text":"持久待发"}',
              },
          ],
        });
      default:
        return null;
    }
  };

  try {
    transport.attach();
    await store.open(gateway, 'alice');
    await settle();
    require(
      store.view.ready && store.view.conversations.single.id == 'r1',
      'authoritative directory',
    );
    require(
      store.view.conversations.single.unreadCount == '42',
      'SDK unread count',
    );
    await store.loadMoreConversations();
    require(
      store.view.conversations.map((item) => item.id).join(',') == 'r1,r2',
      'cursor page appended',
    );

    await store.select('r1');
    require(
      store.view.messages.single.clientId == 'original',
      'first committed message',
    );
    await store.sendText('new', '已确认');
    require(
      store.view.messages.length == 1 && store.view.lastAck == null,
      'enqueue is not a committed message',
    );
    acknowledged = true;
    transport.emit(
      'send_ack',
      data: {'clientMsgId': 'new', 'conversationId': 'r1'},
    );
    await settle();
    require(
      store.view.lastAck == 'new' && store.view.messages.last.id == 'server2',
      'ACK refreshes the native page',
    );

    blockedRead = true;
    final selection = store.select('r2');
    await settle();
    final oldId = transport.session!;
    await store.open(gateway, 'bob');
    transport.emit(
      'send_ack',
      forSession: oldId,
      data: {'clientMsgId': 'stale'},
    );
    blocked.complete('{"type":"messages","conversationId":"r2","items":[]}');
    await selection;
    await settle();
    require(
      store.view.account == 'bob' &&
          store.view.selectedId == null &&
          store.view.lastAck == null,
      'old snapshots and events are fenced',
    );

    blockedRead = false;
    await store.logout();
    require(
      store.view.account == null && store.view.messages.isEmpty,
      'logout clears presentation',
    );
    reopened = true;
    await store.open(gateway, 'alice');
    await settle();
    require(
      store.view.pending.single.clientId == 'stored',
      'reopen reads persisted outbox from SDK',
    );
    store.releaseViewCache();
    require(
      store.view.pending.isEmpty && store.view.conversations.isEmpty,
      'memory pressure drops display cache',
    );
    store.restoreView();
    await settle();
    require(
      store.view.pending.single.clientId == 'stored',
      'restored view rereads the SDK',
    );

    transport.emit('unavailable', data: {'code': 'store_unavailable'});
    await settle();
    require(
      !store.view.ready &&
          store.view.error == 'store_unavailable' &&
          store.view.pending.isEmpty,
      'unavailable storage suppresses presentation and reports the failure',
    );
    transport.emit('ready');
    await settle();
    require(
      store.view.ready &&
          store.view.error == null &&
          store.view.pending.single.clientId == 'stored',
      'native recovery refreshes the persisted outbox',
    );
  } finally {
    await store.close();
    await transport.dispose();
  }
}

Future<void> settle() async {
  await Future<void>.delayed(Duration.zero);
}

Future<void> main() async {
  await runStoreScenarios();
  print('NewIM reference conversation store passed');
}
