import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:meiro_sdk/meiro_sdk.dart';
// ignore: implementation_imports
import 'package:meiro_sdk/src/in_app_message_view.dart';
import 'package:meiro_sdk_example/playground.dart' as app;

Future<void> exerciseMessages(WidgetTester tester) async {
  final client = HttpClient();
  addTearDown(() => client.close(force: true));
  Future<void> waitFor(String marker) async {
    for (var i = 0; i < 100; i++) {
      await tester.pump(const Duration(milliseconds: 200));
      final request = await client.getUrl(Uri.parse('${app.server}/__interactions'));
      final markers = jsonDecode(await (await request.close()).transform(utf8.decoder).join()) as List;
      expect(markers, isNot(contains('failed')));
      if (markers.contains(marker)) return;
    }
    fail('Missing playground report: $marker');
  }

  Future<void> interact(String format, String script) async {
    for (var i = 0; i < 100; i++) {
      await tester.pump(const Duration(milliseconds: 200));
      for (final content in tester.widgetList<MeiroInAppContent>(find.byType(MeiroInAppContent))) {
        final display = content.display;
        if (!display.disposed && display.hasImpression && display.message.format == format) {
          await display.controller!.runJavaScript(script);
          return;
        }
      }
    }
    fail('No visible $format message');
  }

  await MeiroSdk.setEnabled(true);
  await app.track('playground_survey');
  await waitFor('survey');
  await interact('modal', """
    document.querySelector('input[value="demo"]').click();
    document.querySelector('form').requestSubmit();
  """);
  await waitFor('answer');
  await interact('modal', 'window.MeiroInApp.close();');
  await tester.pumpAndSettle();
  await app.track('playground_survey');
  await waitFor('cap');
  await interact('modal', 'window.MeiroInApp.close();');
  await tester.pumpAndSettle();
  await app.track('playground_stories');
  await interact('inline', "document.querySelector('.mpt-story-group').click();");
  await waitFor('open');
  await waitFor('view');
  await waitFor('complete');
  await tester.pumpAndSettle();
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('survey submission, session cap and story playback', (tester) async {
    await app.main();
    addTearDown(MeiroSdk.dispose);
    await tester.pumpAndSettle();
    await exerciseMessages(tester);
    await tester.pumpWidget(const SizedBox.shrink());
  }, timeout: const Timeout(Duration(minutes: 3)));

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
