import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:newim_flutter/newim_flutter.dart';
import 'package:reference_flutter/main.dart';

import 'fixture_credentials.dart';

const _origin = String.fromEnvironment('NEWIM_TEST_ORIGIN');
const _account = String.fromEnvironment('NEWIM_TEST_ACCOUNT');
const _conversation = String.fromEnvironment('NEWIM_TEST_CONVERSATION');
const _pinConversation = String.fromEnvironment('NEWIM_TEST_PIN_CONVERSATION');
const _stage = String.fromEnvironment('NEWIM_TEST_STAGE');
const _iosForegroundDraft = String.fromEnvironment(
  'NEWIM_TEST_IOS_FOREGROUND_DRAFT',
);
const _androidForegroundDraft = String.fromEnvironment(
  'NEWIM_TEST_ANDROID_FOREGROUND_DRAFT',
);
const _sentEdit = String.fromEnvironment('NEWIM_TEST_SENT_EDIT');
const _androidDraft = '安卓写入的草稿';
const _iosDraft = '苹果续写的草稿';

Future<NewIMConversationSettings> _snapshot(NewIMSession session) async {
  final page = await session.listConversations();
  final settings = page.items
      .singleWhere((row) => row.id == _conversation)
      .settings;
  expect(settings, isNotNull);
  return settings!;
}

Future<NewIMSession> _open(NewIMClient client) async {
  final session = await client.open(Uri.parse(_origin), _account);
  await session.waitUntilReady().timeout(const Duration(seconds: 35));
  return session;
}

void _expectSettings(
  NewIMConversationSettings settings,
  String version,
  String draft,
) {
  expect(settings.version, version);
  expect(settings.draft, draft);
  expect(settings.pinned, isTrue);
  expect(settings.muted, isTrue);
}

Future<void> _showDraftAfterForeground(
  WidgetTester tester,
  NewIMClient client, {
  required String before,
  required String after,
  bool pinSecondRoom = false,
  bool turnOffMute = false,
  Future<void> Function(WidgetTester)? afterResume,
}) async {
  expect(after, isNotEmpty);
  expect(after, isNot(before));
  await tester.pumpWidget(ReferenceApp(client: client));
  await tester.enterText(find.byType(TextField).at(0), _origin);
  await tester.enterText(find.byType(TextField).at(1), _account);
  await tester.tap(find.widgetWithText(FilledButton, '打开会话'));
  final room = find.byKey(const ValueKey(_conversation));
  await _waitForWidget(tester, room, 'committed conversation was unavailable');
  final pinRoom = find.byKey(const ValueKey(_pinConversation));
  expect(pinRoom, findsOneWidget);
  final pinIndicator = find.descendant(
    of: pinRoom,
    matching: find.byIcon(Icons.push_pin),
  );
  Finder actionButton(String label) => find.byWidgetPredicate(
    (widget) => widget is IconButton && widget.tooltip == label,
  );
  if (pinSecondRoom) {
    expect(tester.getTopLeft(room).dy, lessThan(tester.getTopLeft(pinRoom).dy));
    await tester.tap(pinRoom);
    final pin = actionButton('置顶会话');
    await _waitForWidget(tester, pin, 'pin action was unavailable');
    await tester.tap(pin);
    await _waitForWidget(tester, actionButton('取消置顶'), 'pin was not confirmed');
    await tester.tap(find.byType(BackButton));
  }
  await _waitForWidget(tester, pinIndicator, 'committed pin was unavailable');
  expect(tester.getTopLeft(pinRoom).dy, lessThan(tester.getTopLeft(room).dy));
  await tester.tap(room);
  await _waitForWidget(
    tester,
    _composerWith(before),
    'initial draft was unavailable',
  );
  if (turnOffMute) {
    await tester.tap(actionButton('关闭免打扰'));
    await _waitForWidget(
      tester,
      actionButton('开启免打扰'),
      'updated notification preference was unavailable',
    );
    expect(_composerWith(before), findsOneWidget);
  }

  final paused = Completer<void>();
  final resumed = Completer<void>();
  final listener = AppLifecycleListener(
    onPause: () {
      if (!paused.isCompleted) paused.complete();
    },
    onResume: () {
      if (paused.isCompleted && !resumed.isCompleted) resumed.complete();
    },
  );
  try {
    print('NEWIM_LIFECYCLE_SETTINGS_READY');
    await paused.future.timeout(const Duration(seconds: 35));
    print('NEWIM_LIFECYCLE_SETTINGS_PAUSED');
    await resumed.future.timeout(const Duration(seconds: 35));
    await _waitForWidget(
      tester,
      _composerWith(after),
      'foreground draft was stale',
    );
    await afterResume?.call(tester);
  } finally {
    listener.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
  }
}

Future<void> _sendEditedDraft(WidgetTester tester) async {
  expect(_sentEdit, isNotEmpty);
  await tester.enterText(find.byType(TextField), _sentEdit);
  await tester.tap(find.byTooltip('发送'));
  final delivered = find.ancestor(
    of: find.text(_sentEdit),
    matching: find.byWidgetPredicate(
      (widget) => widget is ListTile && widget.key is ValueKey<String>,
    ),
  );
  await _waitForWidget(
    tester,
    delivered,
    'edited text was not committed as a message',
  );
  final save = find.textContaining(RegExp(r'^保存(?:本机)?草稿$'));
  final cleared = find.byWidgetPredicate(
    (widget) =>
        widget is TextField &&
        widget.controller?.text == '' &&
        save.evaluate().isEmpty,
  );
  await _waitForWidget(tester, cleared, 'published draft was not cleared');
}

Finder _composerWith(String draft) => find.byWidgetPredicate(
  (widget) => widget is TextField && widget.controller?.text == draft,
);

Future<void> _waitForWidget(
  WidgetTester tester,
  Finder finder,
  String reason,
) async {
  final elapsed = Stopwatch()..start();
  final error = find.textContaining('操作失败 ');
  while (finder.evaluate().isEmpty &&
      elapsed.elapsed < const Duration(seconds: 35)) {
    await tester.pump(const Duration(milliseconds: 150));
    if (error.evaluate().isNotEmpty) {
      fail('$reason (${tester.widget<Text>(error).data})');
    }
  }
  expect(finder, findsOneWidget, reason: reason);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('restores the other device’s committed settings', (tester) async {
    expect(_origin, startsWith('https://'));
    expect(_account, isNotEmpty);
    expect(_conversation, isNotEmpty);
    expect(_pinConversation, isNotEmpty);
    await loadFixtureCredentials();
    final client = createNewIMClient();
    try {
      final session = await _open(client);
      switch (_stage) {
        case 'android_write':
          final before = await session.getConversationSettings(_conversation);
          expect(before.version, '0');
          final saved = await session.updateConversationSettings(
            _conversation,
            expectedVersion: before.version,
            draft: _androidDraft,
            pinned: true,
          );
          expect(saved.version, '1');
          expect(saved.draft, _androidDraft);
          expect(saved.pinned, isTrue);
          break;
        case 'ios_update':
          final saved = await _snapshot(session);
          expect(saved.version, '1');
          expect(saved.draft, _androidDraft);
          expect(saved.pinned, isTrue);
          final updated = await session.updateConversationSettings(
            _conversation,
            expectedVersion: saved.version,
            draft: _iosDraft,
            muted: true,
          );
          _expectSettings(updated, '2', _iosDraft);
          await session.close();
          final reopened = await _open(client);
          _expectSettings(await _snapshot(reopened), '2', _iosDraft);
          await reopened.close();
          await _showDraftAfterForeground(
            tester,
            client,
            before: _iosDraft,
            after: _iosForegroundDraft,
            pinSecondRoom: true,
          );
          break;
        case 'android_reopen':
          _expectSettings(await _snapshot(session), '3', _iosForegroundDraft);
          await session.close();
          await _showDraftAfterForeground(
            tester,
            client,
            before: _iosForegroundDraft,
            after: _androidForegroundDraft,
            turnOffMute: true,
            afterResume: _sendEditedDraft,
          );
          break;
        default:
          fail('Unknown paired settings stage: $_stage');
      }
      print('NEWIM_SETTINGS_${_stage.toUpperCase()}');
    } finally {
      await client.close();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
