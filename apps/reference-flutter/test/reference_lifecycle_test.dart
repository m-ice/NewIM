import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:newim_flutter/newim_session.dart';
import 'package:reference_flutter/main.dart';

import '../../../sdk/flutter/test/transport_fixture.dart';

Future<void> setLifecycle(WidgetTester tester, AppLifecycleState state) =>
    tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      SystemChannels.lifecycle.name,
      SystemChannels.lifecycle.codec.encodeMessage(state.toString()),
      null,
    );

Future<void> _withDraftRoom(
  WidgetTester tester,
  Future<void> Function(TransportFixture fixture) check,
) async {
  final fixture = TransportFixture();
  var version = 1;
  var draft = '';
  Map<String, Object> settings() => {
    'version': '$version',
    'draft': draft,
    'pinned': false,
    'muted': false,
    'clearThroughSeq': '0',
  };
  fixture.response = (method, args) {
    switch (method) {
      case 'listConversations':
        return jsonEncode({
          'type': 'conversations',
          'items': [
            {
              'conversationId': 'room',
              'latestSeq': '0',
              'settings': settings(),
            },
          ],
        });
      case 'listMessages':
        return '{"type":"messages","conversationId":"room","items":[]}';
      case 'listPending':
        return '{"type":"pending","items":[]}';
      case 'updateConversationSettings':
        if (args['expectedVersion'] != '$version') {
          throw const NewIMException('SYNC_ACCOUNT_STATE_CONFLICT');
        }
        draft = args['draft'] as String;
        version++;
        fixture.emit(
          'conversation_settings',
          data: {
            'requestId': args['requestId'],
            'conversationId': args['conversationId'],
            'settings': settings(),
          },
        );
    }
    return null;
  };
  try {
    await tester.pumpWidget(ReferenceApp(client: NewIMClient(fixture)));
    fixture.attach();
    await setLifecycle(tester, AppLifecycleState.resumed);
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'https://fixture.example');
    await tester.enterText(fields.at(1), 'alice');
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('room'));
    await tester.pumpAndSettle();
    await check(fixture);
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await fixture.dispose();
  }
}

void main() {
  testWidgets(
    'changes mute through versioned settings and reconciles replies',
    (tester) async {
      final fixture = TransportFixture();
      const room = 'room';
      var version = 0;
      var pinned = false;
      var muted = false;
      var remoteDraft = '';
      var loseReply = false;
      var publishBeforeReply = false;
      var notReady = true;
      final firstWrite = Completer<void>();
      Completer<void>? heldWrite = firstWrite;
      Completer<void>? heldSend;
      final writes = <(String, bool)>[];
      final draftVersions = <String>[];
      var sends = 0;
      Map<String, Object> settings() => {
        'version': '$version',
        'pinned': pinned,
        'muted': muted,
        'draft': remoteDraft,
        'clearThroughSeq': '0',
      };
      fixture.response = (method, args) {
        void reply(String type, Map<String, Object> data) => fixture.emit(
          type,
          data: {
            'requestId': args['requestId'],
            'conversationId': args['conversationId'],
            ...data,
          },
        );
        switch (method) {
          case 'listConversations':
            return jsonEncode({
              'type': 'conversations',
              'items': [
                {
                  'conversationId': room,
                  'latestSeq': '0',
                  'unreadCount': '2',
                  if (version != 0) 'settings': settings(),
                },
              ],
            });
          case 'listMessages':
            return '{"type":"messages","conversationId":"room","items":[]}';
          case 'listPending':
            return '{"type":"pending","items":[]}';
          case 'getConversationSettings':
            reply('conversation_settings', {'settings': settings()});
          case 'updateConversationSettings':
            if (notReady) {
              notReady = false;
              throw const NewIMException('busy');
            }
            expect(args, isNot(contains('pinned')));
            final expected = args['expectedVersion'] as String;
            if (args['draft'] case final String text) {
              expect(args, isNot(contains('muted')));
              draftVersions.add(expected);
              expect(expected, '$version');
              remoteDraft = text;
              version++;
              reply('conversation_settings', {'settings': settings()});
              break;
            }
            final next = args['muted'] as bool;
            writes.add((expected, next));
            if (expected != '$version') {
              reply('conversation_settings_failed', {
                'code': 'SYNC_ACCOUNT_STATE_CONFLICT',
              });
              break;
            }
            void commit() {
              muted = next;
              version++;
              if (loseReply) {
                reply('conversation_settings_failed', {
                  'code': 'SYNC_SETTINGS_UNCONFIRMED',
                });
              } else {
                reply('conversation_settings', {'settings': settings()});
              }
            }
            if (heldWrite case final pending?) {
              if (publishBeforeReply) {
                muted = next;
                version++;
                final saved = settings();
                fixture.emit('directory_changed');
                return pending.future.then(
                  (_) => reply('conversation_settings', {'settings': saved}),
                );
              }
              return pending.future.then((_) => commit());
            }
            commit();
          case 'send':
            sends++;
            return heldSend?.future;
        }
        return null;
      };

      Finder button(String tooltip) => find.byWidgetPredicate(
        (widget) => widget is IconButton && widget.tooltip == tooltip,
      );
      final enable = button('开启免打扰');
      final disable = button('关闭免打扰');
      final fields = find.byType(TextField);
      try {
        await tester.pumpWidget(ReferenceApp(client: NewIMClient(fixture)));
        fixture.attach();
        await setLifecycle(tester, AppLifecycleState.resumed);
        await tester.enterText(fields.at(0), 'https://fixture.example');
        await tester.enterText(fields.at(1), 'alice');
        await tester.tap(find.byType(FilledButton));
        await tester.pumpAndSettle();
        await tester.tap(find.text(room));
        await tester.pumpAndSettle();

        await tester.tap(enable);
        await tester.pumpAndSettle();
        expect(writes, isEmpty);
        expect(tester.widget<IconButton>(enable).onPressed, isNull);
        fixture.emit('ready');
        await tester.pumpAndSettle();
        expect(writes, [('0', true)]);
        expect(tester.widget<IconButton>(enable).onPressed, isNull);
        expect(disable, findsNothing);
        firstWrite.complete();
        heldWrite = null;
        await tester.pumpAndSettle();
        expect(disable, findsOneWidget);

        version++;
        remoteDraft = '另一台设备保存的文字';
        pinned = true;
        await tester.tap(disable);
        await tester.pumpAndSettle();
        expect(find.text('操作失败 SYNC_ACCOUNT_STATE_CONFLICT'), findsOneWidget);
        expect(disable, findsOneWidget);
        expect(writes, [('0', true), ('1', false)]);
        expect(tester.widget<TextField>(fields).controller!.text, remoteDraft);
        ScaffoldMessenger.of(tester.element(fields)).hideCurrentSnackBar();
        await tester.pumpAndSettle();

        loseReply = true;
        await tester.tap(disable);
        await tester.pumpAndSettle();
        expect(enable, findsOneWidget);
        expect(writes, [('0', true), ('1', false), ('2', false)]);
        expect(find.text('操作失败 SYNC_SETTINGS_UNCONFIRMED'), findsNothing);

        muted = true;
        version++;
        fixture.emit('directory_changed');
        await tester.pumpAndSettle();
        expect(disable, findsOneWidget);
        await tester.tap(find.byType(BackButton));
        await tester.pumpAndSettle();
        expect(find.byIcon(Icons.notifications_off_outlined), findsOneWidget);
        expect(find.text('2'), findsOneWidget);

        await tester.tap(find.text(room));
        await tester.pumpAndSettle();
        loseReply = true;
        heldWrite = Completer<void>();
        await tester.tap(disable);
        await tester.pumpAndSettle();
        await tester.enterText(fields, '开关提交期间的草稿');
        await tester.pump(const Duration(milliseconds: 800));
        await tester.pumpAndSettle();
        expect(draftVersions, isEmpty);
        heldWrite.complete();
        heldWrite = null;
        await tester.pumpAndSettle();
        expect(writes.last, ('4', false));
        expect(draftVersions, ['5']);
        expect(remoteDraft, '开关提交期间的草稿');

        loseReply = false;
        heldSend = Completer<void>();
        final send = find.byTooltip('发送');
        await tester.tap(send);
        await tester.pumpAndSettle();
        await tester.tap(enable);
        await tester.pumpAndSettle();
        expect(writes.last, ('6', true));
        await tester.tap(send);
        await tester.pumpAndSettle();
        expect(sends, 1);
        heldSend.complete();
        await tester.pumpAndSettle();
        expect(draftVersions, ['5', '7']);
        expect(remoteDraft, isEmpty);
        expect(tester.widget<TextField>(fields).controller!.text, isEmpty);

        remoteDraft = '另一台设备的草稿';
        version++;
        fixture.emit('directory_changed');
        await tester.pumpAndSettle();
        heldSend = Completer<void>();
        heldWrite = Completer<void>();
        publishBeforeReply = true;
        await tester.tap(send);
        await tester.pumpAndSettle();
        await tester.tap(disable);
        await tester.pumpAndSettle();
        pinned = false;
        version++;
        fixture.emit('directory_changed');
        await tester.pumpAndSettle();
        heldSend.complete();
        await tester.pumpAndSettle();
        heldWrite.complete();
        await tester.pumpAndSettle();
        expect(draftVersions, ['5', '7']);
        expect(tester.widget<TextField>(fields).controller!.text, remoteDraft);
      } finally {
        if (!firstWrite.isCompleted) firstWrite.complete();
        if (heldWrite case final pending? when !pending.isCompleted) {
          pending.complete();
        }
        if (heldSend case final pending? when !pending.isCompleted) {
          pending.complete();
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await fixture.dispose();
      }
    },
  );

  testWidgets(
    'restores, saves and clears only the draft version that was sent',
    (tester) async {
      final fixture = TransportFixture();
      var version = 2;
      var remote = '从第二台设备恢复的草稿';
      var loseReplyDuringReauth = false;
      var reauthenticating = false;
      var sending = Completer<void>();
      Completer<void>? heldSettings;
      final writes = <(String, String)>[];
      Map<String, Object> settings() => {
        'version': '$version',
        'draft': remote,
        'pinned': false,
        'muted': false,
        'clearThroughSeq': '0',
        'deleted': false,
      };
      fixture.response = (method, args) {
        final identity = {
          'requestId': args['requestId'],
          'conversationId': args['conversationId'],
        };
        switch (method) {
          case 'listConversations':
            return jsonEncode({
              'type': 'conversations',
              'items': [
                {
                  'conversationId': 'room',
                  'latestSeq': '0',
                  'settings': settings(),
                },
              ],
            });
          case 'listMessages':
            return '{"type":"messages","conversationId":"room","items":[]}';
          case 'listPending':
            return '{"type":"pending","items":[]}';
          case 'getConversationSettings':
            if (reauthenticating) throw const NewIMException('busy');
            fixture.emit(
              'conversation_settings',
              data: {...identity, 'settings': settings()},
            );
          case 'updateConversationSettings':
            final expected = args['expectedVersion'] as String;
            final draft = args['draft'] as String;
            writes.add((expected, draft));
            void finish() {
              if (expected != '$version') {
                fixture.emit(
                  'conversation_settings_failed',
                  data: {...identity, 'code': 'SYNC_ACCOUNT_STATE_CONFLICT'},
                );
              } else {
                remote = draft;
                version++;
                if (loseReplyDuringReauth) {
                  loseReplyDuringReauth = false;
                  reauthenticating = true;
                  fixture.emit(
                    'conversation_settings_failed',
                    data: {...identity, 'code': 'SYNC_SETTINGS_UNCONFIRMED'},
                  );
                  return;
                }
                fixture.emit(
                  'conversation_settings',
                  data: {...identity, 'settings': settings()},
                );
                fixture.emit('directory_changed');
              }
            }
            if (heldSettings case final held?) {
              return held.future.then((_) => finish());
            }
            finish();
          case 'send':
            return sending.future;
        }
        return null;
      };

      final field = find.byType(TextField);
      String draft() => tester.widget<TextField>(field).controller!.text;
      Future<void> settleAutosave() async {
        await tester.pump(const Duration(milliseconds: 800));
        await tester.pumpAndSettle();
      }

      try {
        await tester.pumpWidget(ReferenceApp(client: NewIMClient(fixture)));
        fixture.attach();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.enterText(field.at(0), 'https://fixture.example');
        await tester.enterText(field.at(1), 'alice');
        await tester.tap(find.byType(FilledButton));
        await tester.pumpAndSettle();
        await tester.tap(find.text('room'));
        await tester.pumpAndSettle();
        expect(draft(), remote);

        await tester.enterText(field, '本地输入');
        version++;
        remote = '同步来的较新版本';
        fixture.emit('directory_changed');
        await settleAutosave();
        expect(draft(), '本地输入');
        expect(writes, [('2', '本地输入')]);
        expect(find.text('使用同步草稿'), findsOneWidget);
        version++;
        remote = '确认冲突前又保存了一版';
        fixture.emit('directory_changed');
        await tester.pumpAndSettle();
        final useSynced = find.widgetWithText(TextButton, '使用同步草稿');
        final staleAction = tester.widget<TextButton>(useSynced).onPressed!;
        heldSettings = Completer<void>();
        await tester.tap(find.text('保存本机草稿'));
        await tester.pump();
        expect(tester.widget<TextButton>(useSynced).onPressed, isNull);
        expect(
          tester
              .widget<TextButton>(find.widgetWithText(TextButton, '保存本机草稿'))
              .onPressed,
          isNull,
        );
        staleAction();
        await tester.pump();
        expect(draft(), '本地输入');
        heldSettings.complete();
        heldSettings = null;
        await tester.pumpAndSettle();
        expect(writes.last, ('3', '本地输入'));
        expect(remote, '确认冲突前又保存了一版');
        expect(draft(), '本地输入');

        await tester.tap(find.text('使用同步草稿'));
        await tester.pumpAndSettle();
        expect(draft(), remote);

        await tester.enterText(field, '保存后发送');
        await tester.tap(find.byType(BackButton));
        await tester.pumpAndSettle();
        await settleAutosave();
        expect(writes.last, ('4', '保存后发送'));
        await tester.tap(find.text('room'));
        await tester.pumpAndSettle();
        expect(find.text('保存草稿'), findsNothing);

        await tester.enterText(field, '发送受阻的本地文字');
        await tester.tap(find.byTooltip('发送'));
        await tester.pump();
        sending.completeError(const NewIMException('store_unavailable'));
        await tester.pumpAndSettle();
        await settleAutosave();
        expect(draft(), '发送受阻的本地文字');
        expect(writes.last, ('5', '发送受阻的本地文字'));
        ScaffoldMessenger.of(tester.element(field)).hideCurrentSnackBar();
        await tester.pumpAndSettle();

        sending = Completer<void>();
        await tester.tap(find.byTooltip('发送'));
        await tester.tap(find.byTooltip('发送'));
        await tester.pump();
        expect(
          fixture.history.where((entry) => entry.$1 == 'send'),
          hasLength(2),
        );
        sending.complete();
        await tester.pumpAndSettle();
        expect(writes.last, ('6', ''));
        expect(draft(), isEmpty);

        version++;
        remote = '同样内容的新草稿';
        fixture.emit('directory_changed');
        await tester.pumpAndSettle();
        sending = Completer<void>();
        await tester.tap(find.byTooltip('发送'));
        await tester.pump();
        version++;
        fixture.emit('directory_changed');
        await tester.pumpAndSettle();
        sending.complete();
        await tester.pumpAndSettle();
        expect(writes, [
          ('2', '本地输入'),
          ('3', '本地输入'),
          ('4', '保存后发送'),
          ('5', '发送受阻的本地文字'),
          ('6', ''),
        ]);
        expect(draft(), '同样内容的新草稿');

        final editedBase = '$version';
        sending = Completer<void>();
        await tester.enterText(field, '续写后立即发送');
        await tester.tap(find.byTooltip('发送'));
        await tester.pump();
        sending.complete();
        await tester.pumpAndSettle();
        expect(writes.last, (editedBase, ''));
        expect(remote, isEmpty);
        expect(draft(), isEmpty);

        version++;
        remote = '再次恢复的草稿';
        fixture.emit('directory_changed');
        await tester.pumpAndSettle();
        final previousWrites = writes.length;
        sending = Completer<void>();
        await tester.enterText(field, '续写后立即发送另一条');
        await tester.tap(find.byTooltip('发送'));
        await tester.pump();
        version++;
        remote = '发送期间另一设备保存的新草稿';
        fixture.emit('directory_changed');
        await tester.pumpAndSettle();
        sending.complete();
        await tester.pumpAndSettle();
        expect(writes, hasLength(previousWrites));
        expect(draft(), remote);

        final save = find.widgetWithText(TextButton, '保存草稿');
        final beforeSend = '$version';
        sending = Completer<void>();
        await tester.enterText(field, '正在发送的本机草稿');
        await tester.pump();
        final staleSave = tester.widget<TextButton>(save).onPressed!;
        await tester.tap(find.byTooltip('发送'));
        await tester.pump();
        staleSave();
        await tester.pumpAndSettle();
        expect(writes, hasLength(previousWrites));
        expect(tester.widget<TextButton>(save).onPressed, isNull);
        sending.complete();
        await tester.pumpAndSettle();
        expect(writes.last, (beforeSend, ''));
        expect(remote, isEmpty);
        expect(draft(), isEmpty);

        final beforeNextDraft = '$version';
        sending = Completer<void>();
        await tester.enterText(field, '先入队的消息');
        await tester.tap(find.byTooltip('发送'));
        await tester.pump();
        await tester.enterText(field, '发送期间新写的草稿');
        await tester.pump();
        expect(tester.widget<TextButton>(save).onPressed, isNotNull);
        await tester.tap(save);
        await tester.pumpAndSettle();
        expect(writes.last, (beforeNextDraft, '发送期间新写的草稿'));
        sending.complete();
        await tester.pumpAndSettle();
        expect(remote, '发送期间新写的草稿');
        expect(draft(), remote);

        final writesBeforeRecovery = writes.length;
        final recoveryDraft = '等待鉴权恢复的草稿';
        loseReplyDuringReauth = true;
        await tester.enterText(field, recoveryDraft);
        await settleAutosave();
        expect(writes, hasLength(writesBeforeRecovery + 1));
        expect(draft(), recoveryDraft);
        expect(find.text('使用同步草稿'), findsNothing);

        reauthenticating = false;
        fixture.emit('ready');
        await tester.pumpAndSettle();
        expect(find.text('保存草稿'), findsNothing);
        expect(draft(), recoveryDraft);
        expect(writes, hasLength(writesBeforeRecovery + 1));
      } finally {
        if (heldSettings case final held? when !held.isCompleted) {
          held.complete();
          await tester.pump();
        }
        if (!sending.isCompleted) sending.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await fixture.dispose();
      }
    },
  );

  testWidgets('checks send state again after looking up the draft version', (
    tester,
  ) async {
    final fixture = TransportFixture();
    final reading = Completer<void>();
    final sending = Completer<void>();
    fixture.response = (method, args) {
      void reply(String version, String draft) => fixture.emit(
        'conversation_settings',
        data: {
          'requestId': args['requestId'],
          'conversationId': args['conversationId'],
          'settings': {
            'version': version,
            'draft': draft,
            'pinned': false,
            'muted': false,
            'clearThroughSeq': '0',
          },
        },
      );
      switch (method) {
        case 'listConversations':
          return '{"type":"conversations","items":[{"conversationId":"room","latestSeq":"0"}]}';
        case 'listMessages':
          return '{"type":"messages","conversationId":"room","items":[]}';
        case 'listPending':
          return '{"type":"pending","items":[]}';
        case 'getConversationSettings':
          return reading.future.then((_) => reply('0', ''));
        case 'updateConversationSettings':
          reply('1', args['draft'] as String);
        case 'send':
          return sending.future;
      }
      return null;
    };

    final field = find.byType(TextField);
    final writes = fixture.history.where(
      (entry) => entry.$1 == 'updateConversationSettings',
    );
    try {
      await tester.pumpWidget(ReferenceApp(client: NewIMClient(fixture)));
      fixture.attach();
      await setLifecycle(tester, AppLifecycleState.resumed);
      await tester.enterText(field.at(0), 'https://fixture.example');
      await tester.enterText(field.at(1), 'alice');
      await tester.tap(find.byType(FilledButton));
      await tester.pumpAndSettle();
      await tester.tap(find.text('room'));
      await tester.pumpAndSettle();
      await tester.enterText(field, '等待草稿版本时发送');
      await tester.pump();
      await tester.tap(find.widgetWithText(TextButton, '保存草稿'));
      await tester.pump();
      expect(
        fixture.history.where((entry) => entry.$1 == 'getConversationSettings'),
        hasLength(1),
      );
      await tester.tap(find.byTooltip('发送'));
      await tester.pump();
      expect(
        fixture.history.where((entry) => entry.$1 == 'send'),
        hasLength(1),
      );

      reading.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('操作失败 '), findsNothing);
      expect(writes, isEmpty);
      sending.complete();
      await tester.pumpAndSettle();
      expect(writes, isEmpty);
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    } finally {
      if (!reading.isCompleted) reading.complete();
      if (!sending.isCompleted) sending.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await fixture.dispose();
    }
  });

  testWidgets('editing a queued draft restarts its own debounce', (
    tester,
  ) async {
    final fixture = TransportFixture();
    final firstWrite = Completer<void>();
    final writes = <(String, String)>[];
    Map<String, Object> settings(String version, String draft) => {
      'version': version,
      'draft': draft,
      'pinned': false,
      'muted': false,
      'clearThroughSeq': '0',
    };
    fixture.response = (method, args) {
      final room = args['conversationId'] as String?;
      switch (method) {
        case 'listConversations':
          return jsonEncode({
            'type': 'conversations',
            'items': [
              for (final id in ['a', 'b'])
                {
                  'conversationId': id,
                  'latestSeq': '0',
                  'settings': settings('1', ''),
                },
            ],
          });
        case 'listMessages':
          return jsonEncode({
            'type': 'messages',
            'conversationId': room,
            'items': [],
          });
        case 'listPending':
          return '{"type":"pending","items":[]}';
        case 'updateConversationSettings':
          final draft = args['draft'] as String;
          writes.add((room!, draft));
          void finish() => fixture.emit(
            'conversation_settings',
            data: {
              'requestId': args['requestId'],
              'conversationId': room,
              'settings': settings('2', draft),
            },
          );
          if (room == 'a') return firstWrite.future.then((_) => finish());
          finish();
      }
      return null;
    };
    final field = find.byType(TextField);
    Future<void> select(String conversation) async {
      await tester.tap(find.text(conversation));
      await tester.pumpAndSettle();
    }

    try {
      await tester.pumpWidget(ReferenceApp(client: NewIMClient(fixture)));
      fixture.attach();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.enterText(field.at(0), 'https://fixture.example');
      await tester.enterText(field.at(1), 'alice');
      await tester.tap(find.byType(FilledButton));
      await tester.pumpAndSettle();
      await select('a');
      await tester.enterText(field, 'first');
      await tester.pump(const Duration(milliseconds: 800));
      expect(writes, [('a', 'first')]);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      await select('b');
      await tester.enterText(field, 'queued');
      await tester.pump(const Duration(milliseconds: 800));
      await tester.enterText(field, 'latest');
      firstWrite.complete();
      await tester.pumpAndSettle();
      expect(writes, [('a', 'first')]);
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pumpAndSettle();
      expect(writes, [('a', 'first'), ('b', 'latest')]);
    } finally {
      if (!firstWrite.isCompleted) {
        firstWrite.complete();
        await tester.pump();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await fixture.dispose();
    }
  });

  testWidgets('a pending send remains actionable after paging into its room', (
    tester,
  ) async {
    final fixture = TransportFixture();
    final resumed = Completer<void>();
    final refreshed = Completer<void>();
    var pendingReadBusy = true;
    final states = {
      'manual': 'auth_recovery',
      'failed': 'permanent_failure',
      'active': 'in_flight',
    };
    Map<String, Object> pending(String id, String room, String state) => {
      'clientMsgId': id,
      'conversationId': room,
      'state': state,
      'attempts': 1,
      'messageType': 'text',
      'payload': jsonEncode({'text': '待发 $id'}),
    };
    String pendingPage(String? after) => jsonEncode({
      'type': 'pending',
      'items': after == null
          ? [pending('other', 'other-room', 'in_flight')]
          : states.entries
                .map((entry) => pending(entry.key, 'room', entry.value))
                .toList(),
      if (after == null) 'next': 'other',
    });
    fixture.response = (method, args) {
      switch (method) {
        case 'listConversations':
          return '{"type":"conversations","items":[{"conversationId":"room","latestSeq":"0"}]}';
        case 'listMessages':
          return '{"type":"messages","conversationId":"room","items":[]}';
        case 'listPending':
          final after = args['after'] as String?;
          if (resumed.isCompleted && pendingReadBusy) {
            return refreshed.future.then<String>((_) {
              throw const NewIMException('busy');
            });
          }
          return pendingPage(after);
        case 'resumeSend':
          return resumed.future.then((_) {
            states[args['clientId'] as String] = 'retry_wait';
            fixture.emit('send_wait');
            return null;
          });
        case 'dismissSend':
          states.remove(args['clientId']);
          fixture.emit('send_dismissed');
          return null;
        default:
          return null;
      }
    };

    Finder inPending(String id, String label) => find.descendant(
      of: find.widgetWithText(ListTile, '待发 $id'),
      matching: find.text(label),
    );

    try {
      await tester.pumpWidget(ReferenceApp(client: NewIMClient(fixture)));
      fixture.attach();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.enterText(
        find.byType(TextField).at(0),
        'https://fixture.example',
      );
      await tester.enterText(find.byType(TextField).at(1), 'alice');
      await tester.tap(find.byType(FilledButton));
      await tester.pumpAndSettle();
      await tester.tap(find.text('room'));
      await tester.pumpAndSettle();

      final morePending = find.widgetWithText(TextButton, '加载更多待发');
      expect(morePending, findsOneWidget);
      final loadFromOldView = tester.widget<TextButton>(morePending).onPressed!;
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      final pendingReads = fixture.history
          .where((entry) => entry.$1 == 'listPending')
          .length;
      loadFromOldView();
      await tester.pumpAndSettle();
      expect(
        fixture.history.where((entry) => entry.$1 == 'listPending'),
        hasLength(pendingReads),
      );
      await tester.tap(find.text('room'));
      await tester.pumpAndSettle();
      await tester.tap(morePending);
      await tester.pumpAndSettle();
      expect(find.text('待发 other'), findsNothing);
      expect(inPending('failed', '继续发送'), findsNothing);
      expect(inPending('active', '移除待发'), findsNothing);
      expect(inPending('manual', '继续发送'), findsOneWidget);
      await tester.tap(inPending('manual', '继续发送'));
      await tester.tap(inPending('manual', '继续发送'));
      await tester.pump();
      expect(
        fixture.history
            .where((entry) => entry.$1 == 'resumeSend')
            .map((entry) => entry.$2['clientId']),
        ['manual'],
      );
      expect(fixture.history.where((entry) => entry.$1 == 'send'), isEmpty);
      resumed.complete();
      await tester.pumpAndSettle();
      await tester.tap(inPending('manual', '继续发送'));
      await tester.pump();
      expect(
        fixture.history.where((entry) => entry.$1 == 'resumeSend'),
        hasLength(1),
      );
      refreshed.complete();
      await tester.pumpAndSettle();
      expect(inPending('manual', '继续发送'), findsOneWidget);
      pendingReadBusy = false;
      await tester.tap(inPending('manual', '继续发送'));
      await tester.pumpAndSettle();
      expect(
        fixture.history.where((entry) => entry.$1 == 'resumeSend'),
        hasLength(1),
      );
      expect(inPending('manual', '等待重试'), findsOneWidget);
      expect(inPending('manual', '继续发送'), findsNothing);

      await tester.tap(inPending('failed', '移除待发'));
      await tester.pumpAndSettle();
      expect(find.text('待发 failed'), findsNothing);
      expect(find.text('待发 active'), findsOneWidget);
      expect(
        fixture.history
            .where((entry) => entry.$1 == 'dismissSend')
            .map((entry) => entry.$2['clientId']),
        ['failed'],
      );
    } finally {
      if (!resumed.isCompleted) resumed.complete();
      if (!refreshed.isCompleted) refreshed.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await fixture.dispose();
    }
  });

  testWidgets('a draft and its send result belong to one conversation', (
    tester,
  ) async {
    final fixture = TransportFixture();
    var sending = Completer<void>();
    final frames = <Object?>[];
    fixture.response = (method, args) {
      if (method == 'send') {
        frames.add(jsonDecode(args['frame'] as String));
        return sending.future;
      }
      return switch (method) {
        'listConversations' => jsonEncode({
          'type': 'conversations',
          'items': [
            for (final room in ['room-a', 'room-b'])
              {'conversationId': room, 'latestSeq': '0'},
          ],
        }),
        'listMessages' => jsonEncode({
          'type': 'messages',
          'conversationId': args['conversationId'],
          'items': [],
        }),
        'listPending' => '{"type":"pending","items":[]}',
        _ => null,
      };
    };

    Future<void> select(String room) async {
      await tester.tap(find.text(room));
      await tester.pumpAndSettle();
    }

    Future<void> back() async {
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
    }

    final composer = find.byType(TextField);
    String draft() => tester.widget<TextField>(composer).controller!.text;
    try {
      await tester.pumpWidget(ReferenceApp(client: NewIMClient(fixture)));
      fixture.attach();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.enterText(composer.at(0), 'https://fixture.example');
      await tester.enterText(composer.at(1), 'alice');
      await tester.tap(find.byType(FilledButton));
      await tester.pumpAndSettle();

      await select('room-a');
      await tester.enterText(composer, '同样的文字');
      await back();
      await select('room-b');
      expect(draft(), isEmpty);
      await tester.enterText(composer, '同样的文字');
      await back();
      await select('room-a');
      expect(draft(), '同样的文字');

      final send = find.byTooltip('发送');
      await tester.tap(send);
      await tester.tap(send);
      await tester.pump();
      expect(frames, hasLength(1));
      expect(
        frames.single,
        containsPair('body', containsPair('conversationId', 'room-a')),
      );
      await back();
      await select('room-b');
      sending.complete();
      await tester.pumpAndSettle();
      expect(draft(), '同样的文字');
      await back();
      await select('room-a');
      expect(draft(), isEmpty);

      sending = Completer<void>();
      await tester.enterText(composer, '新输入');
      await tester.tap(send);
      await tester.pump();
      await tester.enterText(composer, '改写后又改回');
      await tester.enterText(composer, '新输入');
      sending.complete();
      await tester.pumpAndSettle();
      expect(draft(), '新输入');
      expect(frames, hasLength(2));

      sending = Completer<void>();
      await tester.tap(send);
      await tester.pump();
      await tester.enterText(composer, '继续编辑');
      sending.completeError(const NewIMException('store_unavailable'));
      await tester.pumpAndSettle();
      expect(find.text('操作失败 store_unavailable'), findsOneWidget);
      expect(draft(), '继续编辑');
    } finally {
      if (!sending.isCompleted) sending.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await fixture.dispose();
    }
  });

  testWidgets(
    'duplicate ready keeps the active keyboard until the next frame',
    (tester) async {
      await _withDraftRoom(tester, (fixture) async {
        final field = find.byType(TextField);
        await tester.enterText(field, '正在输入');
        fixture.emit('ready');
        await tester.idle();
        tester.testTextInput.enterText('正在输入的草稿');
        await tester.pump(const Duration(milliseconds: 800));
        await tester.pumpAndSettle();
        final writes = fixture.history.where(
          (entry) => entry.$1 == 'updateConversationSettings',
        );
        expect(writes.single.$2['draft'], '正在输入的草稿');
        expect(tester.widget<TextField>(field).controller!.text, '正在输入的草稿');
      });
    },
  );

  testWidgets('resumes autosave only after authorization is restored', (
    tester,
  ) async {
    await _withDraftRoom(tester, (fixture) async {
      final field = find.byType(TextField);
      await tester.enterText(field, '等待恢复');
      fixture.emit('authorization_pending');
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 1));
      final writes = fixture.history.where(
        (entry) => entry.$1 == 'updateConversationSettings',
      );
      expect(writes, isEmpty);
      expect(find.byTooltip('发送'), findsNothing);
      fixture.emit('ready');
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pumpAndSettle();
      expect(writes.single.$2['draft'], '等待恢复');
      expect(tester.widget<TextField>(field).controller!.text, '等待恢复');
    });
  });

  testWidgets('rejects callbacks while authorization events are queued', (
    tester,
  ) async {
    await _withDraftRoom(tester, (fixture) async {
      final field = find.byType(TextField);
      await tester.enterText(field, '保留草稿');
      final editor = tester.widget<TextField>(field);
      fixture.emit('authorization_pending');
      fixture.emit('ready');
      editor.onChanged!('迟到的输入');
      editor.onSubmitted!('迟到的输入');
      await tester.pumpAndSettle();
      expect(fixture.history.where((entry) => entry.$1 == 'send'), isEmpty);
      expect(tester.widget<TextField>(field).controller!.text, '保留草稿');
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pumpAndSettle();
      final writes = fixture.history.where(
        (entry) => entry.$1 == 'updateConversationSettings',
      );
      expect(writes.single.$2['draft'], '保留草稿');
    });
  });

  testWidgets('an edit from before recovery cannot overwrite a new draft', (
    tester,
  ) async {
    await _withDraftRoom(tester, (fixture) async {
      final field = find.byType(TextField);
      await tester.enterText(field, '恢复前的草稿');
      final oldEdit = tester.widget<TextField>(field).onChanged!;
      fixture.emit('unavailable', data: {'code': 'store_unavailable'});
      await tester.pumpAndSettle();
      fixture.emit('ready');
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).controller!.text, '恢复前的草稿');

      await tester.enterText(field, '恢复后的编辑');
      oldEdit('迟到的输入');
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pumpAndSettle();
      final writes = fixture.history.where(
        (entry) => entry.$1 == 'updateConversationSettings',
      );
      expect(writes.single.$2['expectedVersion'], '1');
      expect(writes.single.$2['draft'], '恢复后的编辑');
      expect(tester.widget<TextField>(field).controller!.text, '恢复后的编辑');
    });
  });

  testWidgets('a stale submit cannot send the draft after reauthorization', (
    tester,
  ) async {
    await _withDraftRoom(tester, (fixture) async {
      final field = find.byType(TextField);
      await tester.enterText(field, '恢复前的草稿');
      final oldSubmit = tester.widget<TextField>(field).onSubmitted!;
      fixture.emit('authorization_pending');
      fixture.emit('ready');
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).controller!.text, '恢复前的草稿');

      await tester.enterText(field, '恢复后的编辑');
      oldSubmit('恢复前的草稿');
      await tester.pumpAndSettle();
      final sends = fixture.history.where((entry) => entry.$1 == 'send');
      expect(sends, isEmpty);
      expect(tester.widget<TextField>(field).controller!.text, '恢复后的编辑');

      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pumpAndSettle();
      final frame = jsonDecode(sends.single.$2['frame'] as String);
      expect(frame['body']['payload']['text'], '恢复后的编辑');
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    });
  });

  testWidgets('sign-out clears the draft and waits for session open', (
    tester,
  ) async {
    final fixture = TransportFixture();
    final opened = Completer<void>();
    fixture.response = (method, args) => switch (method) {
      'open' when args['account'] == 'alice' => opened.future,
      'listConversations' => '{"type":"conversations","items":[{"conversationId":"room","latestSeq":"0","unreadCount":"0"}]}',
      'listMessages' =>
        '{"type":"messages","conversationId":"room","items":[]}',
      'listPending' => '{"type":"pending","items":[]}',
      _ => null,
    };

    try {
      await tester.pumpWidget(ReferenceApp(client: NewIMClient(fixture)));
      fixture.attach();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.enterText(
        find.byType(TextField).at(0),
        'https://fixture.example',
      );
      await tester.enterText(find.byType(TextField).at(1), 'alice');
      await tester.tap(find.byType(FilledButton));
      await tester.pump();
      final exit = find.widgetWithText(TextButton, '退出');
      expect(tester.widget<TextButton>(exit).onPressed, isNull);
      opened.complete();
      await tester.pumpAndSettle();
      await tester.tap(find.text('room'));
      await tester.pumpAndSettle();
      final composer = find.byType(TextField);
      final draft = tester.widget<TextField>(composer).controller!;
      await tester.enterText(composer, 'Alice 的未发送消息');
      expect(draft.text, 'Alice 的未发送消息');
      await tester.pump();
      final oldEdit = tester.widget<TextField>(composer).onChanged!;
      final oldSave = tester
          .widget<TextButton>(find.widgetWithText(TextButton, '保存草稿'))
          .onPressed!;
      await tester.tap(exit);
      await tester.pumpAndSettle();
      expect(draft.text, isEmpty);
      await tester.enterText(
        find.byType(TextField).at(0),
        'https://fixture.example',
      );
      await tester.enterText(find.byType(TextField).at(1), 'bob');
      final reopen = tester
          .widget<FilledButton>(find.byType(FilledButton))
          .onPressed;
      expect(reopen, isNotNull);
      reopen!();
      await tester.pumpAndSettle();
      expect(
        fixture.history
            .where((entry) => entry.$1 == 'open')
            .map((entry) => entry.$2['account']),
        ['alice', 'bob'],
      );
      await tester.tap(find.text('room'));
      await tester.pumpAndSettle();
      await tester.enterText(composer, 'Bob 的未发送消息');
      oldEdit('来自旧账号的输入');
      oldSave();
      await tester.pumpAndSettle();
      expect(draft.text, 'Bob 的未发送消息');
      expect(
        fixture.history.where((entry) => entry.$1 == 'getConversationSettings'),
        isEmpty,
      );
    } finally {
      if (!opened.isCompleted) opened.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await fixture.dispose();
    }
  });

  testWidgets(
    'restores cache and applies settings committed by the native session',
    (tester) async {
      final fixture = TransportFixture();
      var directoryReads = 0;
      var version = 1;
      var draft = '上次保存的草稿';
      const syncedDraft = '另一台设备保存的草稿';
      var draftWrites = 0;
      fixture.response = (method, _) {
        if (method == 'listConversations') {
          directoryReads++;
          return jsonEncode({
            'type': 'conversations',
            'items': [
              {
                'conversationId': 'conversation',
                'latestSeq': '1',
                'unreadCount': '0',
                'settings': {
                  'version': '$version',
                  'draft': draft,
                  'pinned': false,
                  'muted': false,
                  'clearThroughSeq': '0',
                  'deleted': false,
                },
              },
            ],
          });
        }
        if (method == 'listMessages') {
          return '{"type":"messages","conversationId":"conversation","items":[]}';
        }
        if (method == 'listPending') return '{"type":"pending","items":[]}';
        if (method == 'updateConversationSettings') {
          draftWrites++;
          throw const NewIMException('busy');
        }
        return null;
      };
      int refreshes() =>
          fixture.history.where((call) => call.$1 == 'refreshDirectory').length;

      try {
        await tester.pumpWidget(ReferenceApp(client: NewIMClient(fixture)));
        fixture.attach();
        await setLifecycle(tester, AppLifecycleState.resumed);
        await tester.enterText(
          find.byType(TextField).at(0),
          'https://fixture.example',
        );
        await tester.enterText(find.byType(TextField).at(1), 'fixture');
        await tester.tap(find.byType(FilledButton));
        await tester.pumpAndSettle();
        expect(find.text('conversation'), findsOneWidget);
        await tester.tap(find.text('conversation'));
        await tester.pumpAndSettle();
        final composer = find.byType(TextField);
        expect(tester.widget<TextField>(composer).controller!.text, draft);

        final initial = directoryReads;
        tester.binding.handleMemoryPressure();
        await tester.pumpAndSettle();
        expect(directoryReads, initial + 1);
        expect(refreshes(), 0);
        expect(tester.widget<TextField>(composer).controller!.text, draft);

        await setLifecycle(tester, AppLifecycleState.inactive);
        await setLifecycle(tester, AppLifecycleState.resumed);
        await tester.pumpAndSettle();
        expect(refreshes(), 0);

        final beforeBackground = directoryReads;
        await setLifecycle(tester, AppLifecycleState.paused);
        tester.binding.handleMemoryPressure();
        await tester.pump();
        expect(directoryReads, beforeBackground);
        expect(refreshes(), 0);

        await setLifecycle(tester, AppLifecycleState.resumed);
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(composer).controller!.text, draft);
        version++;
        draft = syncedDraft;
        fixture.emit('directory_changed');
        fixture.emit('ready');
        await tester.pumpAndSettle();
        expect(refreshes(), 0);
        expect(
          tester.widget<TextField>(composer).controller!.text,
          syncedDraft,
        );

        await tester.enterText(composer, '未提交的草稿');
        await tester.pump(const Duration(milliseconds: 800));
        await tester.pumpAndSettle();
        expect(draftWrites, 1);
        tester.binding.handleMemoryPressure();
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 800));
        await tester.pumpAndSettle();
        expect(draftWrites, 1);
        expect(refreshes(), 0);
        expect(tester.widget<TextField>(composer).controller!.text, '未提交的草稿');
      } finally {
        await setLifecycle(tester, AppLifecycleState.resumed);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await fixture.dispose();
      }
    },
  );
}
