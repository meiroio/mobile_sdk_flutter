import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:meiro_sdk/meiro_sdk.dart';

const server = 'http://127.0.0.1:8787';

final navigator = GlobalKey<NavigatorState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initialize();
  runApp(MaterialApp(navigatorKey: navigator, home: const Playground()));
}

Future<void> initialize({String activeProfile = 'cz'}) async {
  MeiroConfiguration config(String slug) => MeiroConfiguration(
        endpoint: Uri.parse('$server/collect/$slug'),
        appId: 'playground',
        initiallyEnabled: false,
        inAppMessagingEnabled: true,
        navigatorKey: navigator,
        pushNotifications:
            const MeiroPushNotificationsConfiguration(pushEnabled: false),
        automaticTrackingOptions: const MeiroAutomaticTrackingOptions(
          lifecycleEventsTracking: false,
          adIdTracking: false,
        ),
      );
  await MeiroSdk.initProfiles(
    profiles: {'cz': config('rn-example'), 'sk': config('rn-example-sk')},
    activeProfile: activeProfile,
  );
}

Future<void> track(String name) => MeiroSdk.trackCustomEvent({'name': name});

Future<void> runChecks(void Function(String) report) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  var last = '';
  try {
    for (var attempt = 0; attempt < 480; attempt++) {
      final path = last.isEmpty ? '__start' : '__step';
      final request = await client.getUrl(Uri.parse('$server/$path'));
      final response = await request.close().timeout(const Duration(seconds: 5));
      final step = await response.transform(utf8.decoder).join();
      if (step != last) {
        report(step);
        last = step;
        switch (step) {
          case 'passed':
            return;
          case 'consent':
            await MeiroSdk.activateProfile('cz');
            await MeiroSdk.clearFcmToken();
            await MeiroSdk.setEnabled(false);
            await track('lab_blocked');
            await MeiroSdk.setEnabled(true);
          case 'register':
            await MeiroSdk.setFcmToken('playground-token');
          case 'offline':
            await MeiroSdk.setFcmToken('playground-offline');
          case 'blank':
            await MeiroSdk.setFcmToken('  ');
          case 'inline':
            await MeiroSdk.trackScreenView('home');
          case 'clear':
            final result = await MeiroSdk.audience.wbs(
                instanceUrl: Uri.parse(server), segment: 7);
            if (result.data['segment'] != true ||
                result.returnedAttributes['tier'] != 'gold') {
              throw StateError('Unexpected audience response');
            }
            await MeiroSdk.clearFcmToken();
          case 'switch':
            await MeiroSdk.activateProfile('sk');
          case 'reset':
            await MeiroSdk.resetIdentity();
          case 'reject':
          case 'retry':
          case 'cooldown':
            break;
          default:
            throw StateError('Playground check failed');
        }
        if (step != 'inline' && step != 'register' && step != 'offline') {
          await track('lab_$step');
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    throw StateError('Playground timed out');
  } finally {
    client.close(force: true);
  }
}

class Playground extends StatefulWidget {
  const Playground({super.key});

  @override
  State<Playground> createState() => _PlaygroundState();
}

class _PlaygroundState extends State<Playground> {
  String status = 'Tracking off';
  bool busy = false;

  void report(String text) {
    if (mounted) setState(() => status = text);
  }

  Widget action(String label, Future<void> Function() run) => ListTile(
        title: Text(label),
        enabled: !busy,
        onTap: () async {
          setState(() => busy = true);
          report(label);
          try {
            await run();
          } catch (_) {
            report('Failed. Check the mock server and profile settings.');
          } finally {
            if (mounted) setState(() => busy = false);
          }
        },
      );

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Meiro Playground')),
        body: ListView(children: [
          ListTile(title: Text(status), subtitle: const Text(server)),
          MeiroInAppMessageView(placement: 'home_promotion', messaging: MeiroSdk.inAppMessaging),
          MeiroInAppMessageView(placement: 'playground_stories', messaging: MeiroSdk.inAppMessaging),
          action('Survey / cap', () => track('playground_survey')),
          action('Stories', () => track('playground_stories')),
          action('Show inline offer', () => MeiroSdk.trackScreenView('home')),
          action('Run shared checks', () => runChecks(report)),
          action('Enable tracking', () => MeiroSdk.setEnabled(true)),
          action('Disable tracking', () => MeiroSdk.setEnabled(false)),
          for (final id in ['cz', 'sk'])
            action('Select $id', () => MeiroSdk.activateProfile(id)),
          action('Reset identity', MeiroSdk.resetIdentity),
          action('Send event', () => track('manual')),
          action('Register test token', () => MeiroSdk.setFcmToken('manual-token')),
          action('Clear token', MeiroSdk.clearFcmToken),
          action('Queue status', () async {
            final queue = await MeiroSdk.getQueueStatus();
            report('Pending ${queue.pending} • Rejected ${queue.rejected} • Expired ${queue.expired}');
          }),
        ]),
      );
}
