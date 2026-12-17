import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:webview_flutter/webview_flutter.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('bundled renderer prepares HTML through the native bridge', (tester) async {
    final controller = WebViewController();
    final ready = Completer<void>();
    final loaded = Completer<void>();
    await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await controller.addJavaScriptChannel('MeiroInAppNative',
        onMessageReceived: (message) {
      final data = jsonDecode(message.message) as Map;
      if (data.values.contains('ready') && !ready.isCompleted) ready.complete();
    });
    await controller.setNavigationDelegate(NavigationDelegate(onPageFinished: (_) {
      if (!loaded.isCompleted) loaded.complete();
    }));
    await tester.pumpWidget(MaterialApp(home: WebViewWidget(controller: controller)));
    await tester.pump();
    await controller.loadHtmlString('<html><body></body></html>');
    await loaded.future.timeout(const Duration(seconds: 20));
    await controller.runJavaScript(await rootBundle.loadString(
        'packages/meiro_sdk/assets/in_app_runtime.js'));
    await controller.runJavaScript('window.MeiroInApp.prepare(${jsonEncode({
      'displayId': 'test', 'html': '<p>Renderer test</p>',
      'profile': {}, 'requiredProfileAttributes': [],
    })});');
    await ready.future.timeout(const Duration(seconds: 20));
    final text = await controller.runJavaScriptReturningResult('document.body.textContent');
    expect(text.toString(), contains('Renderer test'));
  });
}
