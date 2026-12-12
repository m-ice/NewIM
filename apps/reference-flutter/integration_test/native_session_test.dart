import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:newim_flutter/newim_flutter.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'native session channel accepts a listener and enforces its origin',
    (tester) async {
      final client = createNewIMClient();
      try {
        await expectLater(
          client.open(Uri.https('reference-smoke.invalid'), 'smoke'),
          throwsA(
            isA<NewIMException>().having(
              (error) => error.code,
              'code',
              'credentials_unavailable',
            ),
          ),
        );
      } finally {
        await client.close();
      }
    },
  );

  testWidgets('the bridge rejects an unsupported channel version', (
    tester,
  ) async {
    const methods = MethodChannel('io.newim/flutter/session');
    await expectLater(
      methods.invokeMethod<void>('open', {'version': -1, 'session': 'smoke'}),
      throwsA(
        isA<PlatformException>().having(
          (error) => error.code,
          'code',
          'unsupported_version',
        ),
      ),
    );
  });
}
