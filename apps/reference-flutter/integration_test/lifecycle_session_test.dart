import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:newim_flutter/newim_flutter.dart';

import 'fixture_credentials.dart';

const _origin = String.fromEnvironment('NEWIM_TEST_ORIGIN');
const _account = String.fromEnvironment('NEWIM_TEST_ACCOUNT');
const _conversation = String.fromEnvironment('NEWIM_TEST_CONVERSATION');
const _seed = String.fromEnvironment('NEWIM_TEST_SEED');
const _background = String.fromEnvironment('NEWIM_TEST_BACKGROUND');
const _offline = String.fromEnvironment('NEWIM_TEST_OFFLINE');
const _outbox = String.fromEnvironment('NEWIM_TEST_OUTBOX');
const _lowMemory = String.fromEnvironment('NEWIM_TEST_LOW_MEMORY');
const _phase = String.fromEnvironment('NEWIM_TEST_PHASE');
const _deadline = Duration(seconds: 35);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('system lifecycle preserves the native session and outbox', (
    tester,
  ) async {
    expect(_origin, startsWith('https://'));
    expect(_account, isNotEmpty);
    expect(_conversation, isNotEmpty);
    for (final id in [_seed, _background, _offline, _outbox]) {
      expect(id, isNotEmpty);
    }
    expect(_phase, anyOf('before', 'after'));
    print('NEWIM_LIFECYCLE_PID $pid');

    await loadFixtureCredentials();
    final client = createNewIMClient();
    try {
      final session = await client.open(Uri.parse(_origin), _account);
      await session.waitUntilReady().timeout(_deadline);
      await session.selectConversation(_conversation);
      await _expectMessage(session, _seed);
      if (_phase == 'before') {
        if (Platform.isAndroid) {
          expect(_lowMemory, isNotEmpty);
          await tester.pumpWidget(const SizedBox.expand());
          await _checkMemoryPressure(session);
        }
        await _roundTrip('BACKGROUND');
        await _expectMessage(session, _background);

        await _roundTrip('OFFLINE');
        await session.sendText(
          conversationId: _conversation,
          clientId: _outbox,
          text: 'Flutter persisted outbox fixture',
        );
        final pending = await session.listPending();
        expect(pending.items.map((item) => item.clientId), contains(_outbox));
        print('NEWIM_LIFECYCLE_QUEUED');
        // The host terminates this process before the SDK closes the session.
        await Completer<void>().future.timeout(_deadline);
      } else {
        await _expectMessage(session, _offline);
        await _expectMessage(session, _outbox);
        final pending = await session.listPending();
        expect(
          pending.items.map((item) => item.clientId),
          isNot(contains(_outbox)),
        );
        print('NEWIM_LIFECYCLE_RESTORED');
      }
    } finally {
      await client.close();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}

final class _MemoryObserver with WidgetsBindingObserver {
  final received = Completer<void>();

  @override
  void didHaveMemoryPressure() {
    if (!received.isCompleted) received.complete();
  }
}

Future<void> _checkMemoryPressure(NewIMSession session) async {
  final observer = _MemoryObserver();
  WidgetsBinding.instance.addObserver(observer);
  try {
    print('NEWIM_LIFECYCLE_MEMORY_PRESSURE');
    await observer.received.future.timeout(_deadline);
  } finally {
    WidgetsBinding.instance.removeObserver(observer);
  }
  await _expectMessage(session, _seed);
  print('NEWIM_LIFECYCLE_MEMORY_PRESSURE_DELIVERED');
  await _expectMessage(session, _lowMemory);
  print('NEWIM_LIFECYCLE_MEMORY_PRESSURE_RECOVERED');
}

Future<void> _roundTrip(String stage) async {
  final background = Completer<void>();
  final foreground = Completer<void>();
  final listener = AppLifecycleListener(
    onPause: () {
      if (!background.isCompleted) background.complete();
    },
    onResume: () {
      if (background.isCompleted && !foreground.isCompleted)
        foreground.complete();
    },
  );
  try {
    print('NEWIM_LIFECYCLE_$stage');
    await background.future.timeout(_deadline);
    print('NEWIM_LIFECYCLE_${stage}_PAUSED');
    await foreground.future.timeout(_deadline);
  } finally {
    listener.dispose();
  }
}

Future<void> _expectMessage(NewIMSession session, String id) async {
  final elapsed = Stopwatch()..start();
  while (elapsed.elapsed < _deadline) {
    try {
      final page = await session.listMessages(_conversation);
      if (page.items.where((item) => item.clientId == id).length == 1) return;
    } on NewIMException catch (error) {
      if (error.code != 'busy') rethrow;
    }
    await Future<void>.delayed(const Duration(milliseconds: 150));
  }
  fail('The expected unique message was absent from the committed native page');
}
