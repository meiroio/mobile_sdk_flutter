import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:meiro_sdk/meiro_sdk.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:webview_flutter/webview_flutter.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('only the assigned profile inherits the v1 SQLite queue and identity', (_) async {
    final original = await getDatabasesPath();
    final directory = await Directory.systemTemp.createTemp('meiro-migration-');
    addTearDown(() async {
      await MeiroSdk.dispose();
      await databaseFactory.setDatabasesPath(original);
      await directory.delete(recursive: true);
    });
    await databaseFactory.setDatabasesPath(directory.path);
    SharedPreferences.setMockInitialValues({
      'io.meiro.sdk.user_uuid': 'legacy-user',
      'io.meiro.sdk.enabled': false,
    });
    final db = await openDatabase('${directory.path}/meiro_events.db',
        version: 1, onCreate: (db, _) => db.execute(
            'CREATE TABLE events (id INTEGER PRIMARY KEY AUTOINCREMENT, '
            'created_at INTEGER NOT NULL, payload TEXT NOT NULL)'));
    await db.insert('events', {
      'created_at': DateTime.now().millisecondsSinceEpoch,
      'payload': jsonEncode({'event_type': 'custom', 'user_id': 'legacy-user'}),
    });
    await db.close();

    MeiroConfiguration config(String id) => MeiroConfiguration(
      endpoint: Uri.parse('https://$id.example.com/collect/sdk'),
      appId: 'app',
      pushNotifications: const MeiroPushNotificationsConfiguration(pushEnabled: false),
      automaticTrackingOptions: const MeiroAutomaticTrackingOptions(
          lifecycleEventsTracking: false, adIdTracking: false),
    );
    final profiles = {'first': config('first'), 'second': config('second')};
    await MeiroSdk.init(configuration: profiles['second']!);
    expect(MeiroSdk.userId, isNot('legacy-user'));
    expect((await MeiroSdk.getQueueStatus()).pending, 0);
    await MeiroSdk.dispose();
    await MeiroSdk.initProfiles(profiles: profiles,
        activeProfile: 'second', legacyProfile: 'first');
    expect(MeiroSdk.userId, isNot('legacy-user'));
    expect((await MeiroSdk.getQueueStatus()).pending, 0);
    await MeiroSdk.activateProfile('first');
    expect(MeiroSdk.userId, 'legacy-user');
    expect((await MeiroSdk.getQueueStatus()).pending, 1);
    await MeiroSdk.dispose();
    await MeiroSdk.initProfiles(profiles: profiles, activeProfile: 'first');
    expect(MeiroSdk.userId, 'legacy-user');
    expect((await MeiroSdk.getQueueStatus()).pending, 1);
  });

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
