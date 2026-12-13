import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:newim_flutter/newim_session.dart';
import 'package:reference_flutter/friend_store.dart';
import 'package:reference_flutter/friends_screen.dart';
import 'package:reference_flutter/main.dart';

import '../../../sdk/flutter/test/transport_fixture.dart';

Map<String, Object> friend(String id, [String remark = '']) => {
  'profile': {'userId': id, 'nickname': id},
  'remark': remark,
};

Map<String, Object?> cache(
  Map<String, Object?> args,
  String revision,
  List<Map<String, Object>> items, {
  String? next,
}) => {
  'requestId': args['requestId'],
  'collection': args['collection'],
  'revision': revision,
  'items': items,
  if (next != null) 'next': {'id': next},
};

List<String> peers(FriendView view) =>
    view.items.cast<NewIMFriend>().map((row) => row.id).toList();

void main() {
  test(
    'keeps an applied page after failure and restarts on a different revision',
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
      final store = FriendStore(session);
      addTearDown(store.close);
      var fail = false;
      var advanced = false;
      final cursors = <Object?>[];
      fixture.response = (method, args) {
        if (method == 'syncFriends') {
          fixture.emit(
            'friends_synced',
            data: {
              'requestId': args['requestId'],
              'revision': '1',
              'hasMore': false,
            },
          );
        } else if (method == 'listCachedFriends') {
          final after = args['afterId'];
          cursors.add(after);
          if (after != null && fail)
            throw const NewIMException('store_unavailable');
          if (advanced) {
            fixture.emit(
              'cached_friends',
              data: cache(
                args,
                '2',
                after == null ? [friend('carol', '新备注')] : [friend('dave')],
              ),
            );
          } else {
            fixture.emit(
              'cached_friends',
              data: cache(args, '1', [friend('bob')], next: 'bob'),
            );
          }
        }
        return null;
      };
      await store.refresh();
      expect(peers(store.view), ['bob']);
      fail = true;
      await store.loadMore();
      expect(peers(store.view), ['bob']);
      expect(store.view.revision, '1');
      expect(store.view.more, isTrue);
      expect(store.view.error, 'store_unavailable');
      fail = false;
      advanced = true;
      await store.loadMore();
      expect(cursors, [null, null, 'bob', 'bob', null]);
      expect(peers(store.view), ['carol']);
      expect(store.view.revision, '2');
      expect(store.view.more, isFalse);
    },
  );

  test('coalesces foreground refreshes while loading a friend page', () async {
    final fixture = TransportFixture();
    final client = NewIMClient(fixture);
    addTearDown(fixture.dispose);
    addTearDown(client.close);
    fixture.attach();
    final session = await client.open(
      Uri.parse('https://fixture.example'),
      'alice',
    );
    final store = FriendStore(session);
    addTearDown(store.close);
    final reading = Completer<Map<String, Object?>>();
    var syncs = 0;
    fixture.response = (method, args) {
      switch (method) {
        case 'syncFriends':
          ++syncs;
          fixture.emit(
            'friends_synced',
            data: {
              'requestId': args['requestId'],
              'revision': '$syncs',
              'hasMore': false,
            },
          );
        case 'listCachedFriends':
          if (args['afterId'] != null) {
            reading.complete(args);
          } else if (syncs >= 2) {
            fixture.emit(
              'cached_friends',
              data: cache(args, '2', [friend('dave')]),
            );
          } else {
            fixture.emit(
              'cached_friends',
              data: cache(args, '1', [friend('bob')], next: 'bob'),
            );
          }
      }
      return null;
    };
    await store.refresh();
    final pending = store.loadMore();
    final page = await reading.future;
    unawaited(store.refresh());
    unawaited(store.refresh());
    expect(syncs, 1);
    fixture.emit('cached_friends', data: cache(page, '1', [friend('carol')]));
    await pending;
    if (store.view.busy) {
      await store.updates
          .firstWhere((view) => !view.busy && view.revision == '2')
          .timeout(const Duration(seconds: 2));
    }
    expect(syncs, 2);
    expect(store.view.revision, '2');
    expect(peers(store.view), ['dave']);
    expect(store.view.busy, isFalse);
  });

  test(
    'keeps each ambiguous application ID and discards old account replies',
    () async {
      final fixture = TransportFixture();
      final client = NewIMClient(fixture);
      final origin = Uri.parse('https://fixture.example');
      addTearDown(fixture.dispose);
      addTearDown(client.close);
      fixture.attach();
      final session = await client.open(origin, 'alice');
      final original = fixture.session;
      final store = FriendStore(session);
      addTearDown(store.close);
      final requests = <String>[];
      final reading = Completer<Map<String, Object?>>();
      var holdRead = false;
      var syncs = 0;
      fixture.response = (method, args) {
        switch (method) {
          case 'friendRequest':
            final body = jsonDecode(args['requestJson'] as String) as Map;
            requests.add(body['requestId'] as String);
            final accepted = body['peerId'] == 'dave';
            fixture.emit(
              accepted ? 'friend_result' : 'friend_failed',
              data: {
                'requestId': args['requestId'],
                'operation': 'apply',
                if (accepted)
                  'result': <String, Object?>{}
                else
                  'code': 'FRIEND_WRITE_UNCONFIRMED',
              },
            );
          case 'syncFriends':
            ++syncs;
            fixture.emit(
              'friends_synced',
              data: {
                'requestId': args['requestId'],
                'revision': '1',
                'hasMore': false,
              },
            );
          case 'listCachedFriends':
            if (holdRead) {
              reading.complete(args);
            } else {
              fixture.emit('cached_friends', data: cache(args, '1', []));
            }
        }
        return null;
      };
      await store.apply('bob', '你好');
      expect(store.view.writeState, FriendWriteState.unconfirmed);
      await store.apply('dave', '你好');
      expect(store.view.writeState, isNull);
      await store.apply('bob', '你好');
      expect(requests.length, 3);
      expect(requests[1], isNot(requests.first));
      expect(requests.last, requests.first);
      expect(syncs, 3);
      expect(store.view.writeState, FriendWriteState.unconfirmed);
      expect(store.view.error, isNull);
      holdRead = true;
      final pending = store.refresh();
      final args = await reading.future;
      await client.open(origin, 'carol');
      fixture.emit(
        'cached_friends',
        forSession: original,
        data: cache(args, '1', [friend('bob')]),
      );
      await pending;
      await Future<void>.delayed(Duration.zero);
      expect(store.view.closed, isTrue);
      expect(store.view.items, isEmpty);
    },
  );

  test(
    'clears private rows during reauthorization and retries only the refresh',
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
      final store = FriendStore(session);
      addTearDown(store.close);
      var failRefresh = false;
      var writes = 0;
      fixture.response = (method, args) {
        switch (method) {
          case 'friendRequest':
            ++writes;
            fixture.emit(
              'friend_result',
              data: {
                'requestId': args['requestId'],
                'operation': 'remark',
                'result': <String, Object?>{},
              },
            );
          case 'syncFriends':
            if (failRefresh) throw const NewIMException('store_unavailable');
            fixture.emit(
              'friends_synced',
              data: {
                'requestId': args['requestId'],
                'revision': '${writes + 1}',
                'hasMore': false,
              },
            );
          case 'listCachedFriends':
            fixture.emit(
              'cached_friends',
              data: cache(args, '${writes + 1}', [
                friend('bob', writes > 0 ? '已保存' : '原备注'),
              ]),
            );
        }
        return null;
      };
      await store.refresh();
      expect(peers(store.view), ['bob']);
      failRefresh = true;
      await store.remark('bob', '已保存');
      expect(store.view.writeState, FriendWriteState.refreshPending);
      expect(store.view.error, 'store_unavailable');
      fixture.emit('authorization_pending');
      await Future<void>.delayed(Duration.zero);
      expect(store.view.available, isFalse);
      expect(store.view.items, isEmpty);
      final requested = fixture.history.length;
      await store.refresh();
      expect(fixture.history.length, requested);
      failRefresh = false;
      fixture.emit('ready');
      await Future<void>.delayed(Duration.zero);
      expect(store.view.available, isTrue);
      expect(store.view.writeState, isNull);
      expect(store.view.items.cast<NewIMFriend>().single.remark, '已保存');
      expect(writes, 1);

      fixture.emit('unavailable');
      fixture.emit('ready');
      final available = store.view.available;
      await store.remark('bob', '过期的修改');
      await Future<void>.delayed(Duration.zero);
      expect(writes, 1);
      expect(available, isFalse);
      expect(store.view.available, isTrue);
      expect(store.view.items.cast<NewIMFriend>().single.remark, '已保存');
    },
  );

  testWidgets(
    'friend dialogs expire with the session even if ready follows immediately',
    (tester) async {
      final fixture = TransportFixture();
      final client = NewIMClient(fixture);
      fixture.attach();
      final origin = Uri.parse('https://fixture.example');
      final store = FriendStore(await client.open(origin, 'alice'));
      fixture.response = (method, args) {
        switch (method) {
          case 'syncFriends':
            fixture.emit(
              'friends_synced',
              data: {
                'requestId': args['requestId'],
                'revision': '1',
                'hasMore': false,
              },
            );
          case 'listCachedFriends':
            fixture.emit(
              'cached_friends',
              data: cache(args, '1', [friend('bob', '原备注')]),
            );
        }
        return null;
      };
      try {
        await tester.pumpWidget(MaterialApp(home: FriendsScreen(store: store)));
        await tester.pumpAndSettle();
        final menu = tester.widget<PopupMenuButton<String>>(
          find.byType(PopupMenuButton<String>),
        );
        await tester.tap(find.byTooltip('好友操作'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('修改备注'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextFormField), '待保存的备注');
        final save = tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '保存'))
            .onPressed!;
        fixture.emit('authorization_pending');
        fixture.emit('ready');
        save();
        expect(
          fixture.history.where((call) => call.$1 == 'friendRequest'),
          isEmpty,
        );
        await tester.idle();
        menu.onSelected!('remark');
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.text('待保存的备注'), findsNothing);
        expect(find.text('原备注'), findsOneWidget);

        await tester.tap(find.byTooltip('添加好友'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '申请内容');
        final navigator = Navigator.of(
          tester.element(find.byType(FriendsScreen)),
        );
        unawaited(
          navigator.push<void>(
            MaterialPageRoute(
              builder: (_) => const Scaffold(body: Text('其他页面')),
            ),
          ),
        );
        await tester.pumpAndSettle();
        fixture.emit('unavailable');
        await tester.pumpAndSettle();
        expect(find.text('其他页面'), findsOneWidget);
        navigator.pop();
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.text('申请内容'), findsNothing);
        expect(find.text('正在恢复会话授权'), findsOneWidget);
        fixture.emit('ready');
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('好友操作'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除好友'));
        await tester.pumpAndSettle();
        expect(find.text('删除 bob？'), findsOneWidget);
        await client.open(origin, 'carol');
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.text('会话已结束'), findsOneWidget);
        expect(
          fixture.history.where((call) => call.$1 == 'friendRequest'),
          isEmpty,
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        unawaited(client.close());
        await tester.pump();
        await fixture.dispose();
      }
    },
  );

  testWidgets(
    'reference app sends, accepts, remarks and removes through the SDK',
    (tester) async {
      final fixture = TransportFixture();
      final client = NewIMClient(fixture);
      var revision = 1;
      var outgoing = '';
      var state = 'pending';
      var remark = '';
      var removed = false;
      final operations = <String>[];
      fixture.response = (method, args) {
        switch (method) {
          case 'listConversations':
            return '{"type":"conversations","items":[]}';
          case 'listPending':
            return '{"type":"pending","items":[]}';
          case 'syncFriends':
            fixture.emit(
              'friends_synced',
              data: {
                'requestId': args['requestId'],
                'revision': '$revision',
                'hasMore': false,
              },
            );
          case 'listCachedFriends':
            final rows = switch (args['collection']) {
              'friends' =>
                removed ? <Map<String, Object>>[] : [friend('bob', remark)],
              'incoming' => [
                {
                  'requestId': 'r2',
                  'applicantId': 'carol',
                  'recipientId': 'alice',
                  'message': '',
                  'state': state,
                },
              ],
              'outgoing' => [
                if (outgoing.isNotEmpty)
                  {
                    'requestId': 'r1',
                    'applicantId': 'alice',
                    'recipientId': outgoing,
                    'message': '',
                    'state': 'pending',
                  },
              ],
              _ => <Map<String, Object>>[],
            };
            fixture.emit(
              'cached_friends',
              data: cache(args, '$revision', rows),
            );
          case 'friendRequest':
            final data = jsonDecode(args['requestJson'] as String) as Map;
            final operation = data['operation'] as String;
            operations.add(operation);
            switch (operation) {
              case 'apply':
                outgoing = data['peerId'] as String;
              case 'respond':
                expect(data['applicantId'], 'carol');
                expect(data['requestId'], 'r2');
                state = data['decision'] == 'accept' ? 'accepted' : 'rejected';
              case 'remark':
                remark = data['remark'] as String;
              case 'remove':
                removed = true;
            }
            revision++;
            fixture.emit(
              'friend_result',
              data: {
                'requestId': args['requestId'],
                'operation': operation,
                'result': <String, Object>{},
              },
            );
        }
        return null;
      };
      try {
        await tester.pumpWidget(ReferenceApp(client: client));
        fixture.attach();
        final login = find.byType(TextField);
        await tester.enterText(login.at(0), 'https://fixture.example');
        await tester.enterText(login.at(1), 'alice');
        await tester.tap(find.text('打开会话'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('好友'));
        await tester.pumpAndSettle();
        expect(find.text('bob'), findsOneWidget);
        await tester.tap(find.byTooltip('添加好友'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find
              .descendant(
                of: find.byType(AlertDialog),
                matching: find.byType(TextField),
              )
              .first,
          'dave',
        );
        await tester.tap(find.text('发送申请'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('发出的申请'));
        await tester.pumpAndSettle();
        expect(find.text('dave'), findsOneWidget);
        await tester.tap(find.text('收到的申请'));
        await tester.pumpAndSettle();
        final oldActions = [
          for (final label in ['拒绝', '接受'])
            tester
                .widget<TextButton>(find.widgetWithText(TextButton, label))
                .onPressed!,
        ];
        fixture.emit('authorization_pending');
        fixture.emit('ready');
        for (final action in oldActions) {
          action();
        }
        await tester.pumpAndSettle();
        expect(operations, ['apply']);
        for (final action in oldActions) {
          action();
          await tester.pumpAndSettle();
          expect(operations, ['apply']);
        }
        await tester.tap(find.text('接受'));
        await tester.pumpAndSettle();
        expect(find.text('已接受'), findsOneWidget);
        await tester.tap(
          find.descendant(
            of: find.byType(SegmentedButton<FriendList>),
            matching: find.text('好友'),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('好友操作'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('修改备注'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextFormField), '新备注');
        final save = find.widgetWithText(FilledButton, '保存');
        final previousSave = tester.widget<FilledButton>(save).onPressed!;
        final respond = fixture.response!;
        final reading = Completer<Map<String, Object?>>();
        fixture.response = (method, args) {
          if (method == 'listCachedFriends') {
            reading.complete(args);
            return null;
          }
          return respond(method, args);
        };
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.idle();
        expect(reading.isCompleted, isTrue);
        previousSave();
        await tester.pump();
        expect(tester.widget<FilledButton>(save).onPressed, isNull);
        expect(find.text('新备注'), findsOneWidget);
        expect(operations, ['apply', 'respond']);
        fixture.response = respond;
        await respond('listCachedFriends', await reading.future);
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('新备注'), findsOneWidget);
        expect(operations, ['apply', 'respond']);
        expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(operations, ['apply', 'respond', 'remark']);
        expect(find.text('新备注'), findsOneWidget);
        await tester.tap(find.byTooltip('好友操作'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除好友'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();
        expect(find.text('新备注'), findsNothing);
        expect(operations, ['apply', 'respond', 'remark', 'remove']);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await fixture.dispose();
      }
    },
  );
}
