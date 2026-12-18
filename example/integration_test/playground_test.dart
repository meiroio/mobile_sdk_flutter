import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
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
      if (find.text('passed').evaluate().isNotEmpty) {
        final identity = MeiroSdk.userId;
        await tester.pumpWidget(const SizedBox.shrink());
        await MeiroSdk.dispose();
        await app.initialize(activeProfile: 'sk');
        // Start before the next frame and await the initial HTTP request.
        // Otherwise teardown can close the socket while it is connecting.
        await MeiroSdk.inAppMessaging!.start();
        expect(MeiroSdk.userId, identity);
        await MeiroSdk.setEnabled(true);
        await app.track('lab_resume');
        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final request = await client.getUrl(Uri.parse('${app.server}/__step'));
        expect(await (await request.close()).transform(utf8.decoder).join(), 'restored');
        return;
      }
      expect(find.textContaining('Failed.'), findsNothing);
    }
    fail('Device checks timed out');
  }, timeout: const Timeout(Duration(minutes: 6)));
}
