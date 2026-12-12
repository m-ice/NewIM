import 'package:flutter/services.dart';

const _androidFixture = bool.fromEnvironment('NEWIM_TEST_ANDROID_FIXTURE');
const _channel = MethodChannel('io.newim.reference_flutter/test_fixture');

Future<void> loadFixtureCredentials() async {
  if (!_androidFixture) return;
  print('NEWIM_FIXTURE_WAITING_FOR_CREDENTIALS');
  final elapsed = Stopwatch()..start();
  while (elapsed.elapsed < const Duration(seconds: 20)) {
    if (await _channel.invokeMethod<bool>('loadCredentials') == true) return;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw StateError('Timed out loading Android fixture credentials');
}
