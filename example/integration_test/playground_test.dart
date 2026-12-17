import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:meiro_sdk/meiro_sdk.dart';
import 'package:meiro_sdk_example/playground.dart' as app;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('SDK meets the shared delivery contract', (tester) async {
    await app.main();
    addTearDown(MeiroSdk.dispose);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Run shared checks'));
    for (var i = 0; i < 510; i++) {
      await tester.pump(const Duration(milliseconds: 500));
      if (find.text('passed').evaluate().isNotEmpty) return;
      expect(find.textContaining('Failed.'), findsNothing);
    }
    fail('Device checks timed out');
  }, timeout: const Timeout(Duration(minutes: 6)));
}
