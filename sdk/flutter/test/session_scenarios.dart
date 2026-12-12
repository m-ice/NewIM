import 'dart:async';
import 'dart:convert';

import 'package:newim_flutter/newim_session.dart';

import 'transport_fixture.dart';

Future<void> runSessionScenarios() async {
  final gateway = Uri.parse('https://fixture.example');
  final transport = TransportFixture();
  final client = NewIMClient(transport);
  try {
    final firstOpen = client.open(gateway, 'alice');
    await Future<void>.delayed(Duration.zero);
    require(transport.history.isEmpty, 'open waits for the event stream');
    transport.attach();
    final first = await firstOpen;
    require(first.isReady, 'ready before open reply is retained');

    final events = <NewIMEvent>[];
    final listen = first.events.listen(events.add);
    await first.sendText(conversationId: 'r1', clientId: 'c1', text: '你好');
    final (method, args) = transport.history.last;
    final frame = jsonDecode(args['frame'] as String) as Map;
    require(method == 'send', 'sending calls the native session');
    require((frame['body'] as Map)['clientMsgId'] == 'c1', 'stable client id');
    require(events.isEmpty, 'enqueue returns before ACK');
    transport.emit('send_ack', data: {'clientMsgId': 'c1'});
    await Future<void>.delayed(Duration.zero);
    require(events.single.type == 'send_ack', 'ACK comes from SDK event');

    transport.response = (method, args) {
      return jsonEncode({
        'type': 'conversations',
        'items': [
          {
            'conversationId': 'r1',
            'latestSeq': '9223372036854775807',
            'unreadCount': '9007199254740993',
          },
        ],
        'next': 'r1',
      });
    };
    final page = await first.listConversations(limit: 2);
    require(page.next == 'r1', 'cursor preserved');
    require(
      !transport.history.last.$2.containsKey('pinnedFirst'),
      'legacy call',
    );
    transport.response = (method, args) {
      require(method == 'listConversations', 'uses the existing read method');
      require(args['pinnedFirst'] == true, 'requested pinned order');
      require(args['after'] == 'p:r1', 'pinned cursor forwarded verbatim');
      return '{"type":"conversations","items":[],"next":"u:r2"}';
    };
    final pinned = await first.listConversations(
      after: 'p:r1',
      pinnedFirst: true,
    );
    require(pinned.next == 'u:r2', 'pinned cursor preserved');
    require(
      page.items.single.latestSequence == '9223372036854775807',
      'exact sequence',
    );
    require(
      page.items.single.unreadCount == '9007199254740993',
      'exact unread count',
    );

    transport.response = (method, args) => jsonEncode({
      'type': 'messages',
      'conversationId': 'other',
      'items': [],
    });
    await expectCode(first.listMessages('r1'), 'invalid_response');

    final oldId = transport.session!;
    final oldReply = Completer<Object?>();
    transport.response = (method, args) =>
        method == 'listPending' ? oldReply.future : null;
    final pending = expectCode(first.listPending(), 'closed');
    final second = await client.open(gateway, 'bob');
    require(second.account == 'bob' && second.isReady, 'second account ready');
    final switchedEvents = <NewIMEvent>[];
    final secondSubscription = second.events.listen(switchedEvents.add);
    transport.emit('send_ack', forSession: oldId, data: {'clientMsgId': 'old'});
    oldReply.complete('{"type":"pending","items":[]}');
    await pending;
    await Future<void>.delayed(Duration.zero);
    require(switchedEvents.isEmpty, 'old events do not reach new account');
    await expectCode(first.resume(), 'closed');
    await first.close();
    require(
      transport.session != null,
      'old close cannot retire second account',
    );
    await secondSubscription.cancel();
    await listen.cancel();

    await client.close();
    await expectCode(second.refreshDirectory(), 'closed');
    require(transport.session == null, 'native account released');
  } finally {
    await client.close();
    await transport.dispose();
  }
}

Future<void> main() async {
  await runSessionScenarios();
  print('NewIM Dart session contract passed');
}
