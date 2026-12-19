import 'dart:async';
import 'dart:convert';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:meiro_sdk/src/event.dart';
import 'package:meiro_sdk/src/events_api.dart';
import 'package:meiro_sdk/src/preferences.dart';
import 'package:meiro_sdk/src/sync_manager.dart';
import 'package:uuid/uuid.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:meiro_sdk/meiro_sdk.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    const connectivity =
        MethodChannel('dev.fluttercommunity.plus/connectivity_status');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(connectivity, (_) async => null);
    const sqlite = MethodChannel('com.tekartik.sqflite');
    final sqliteStore = _MemorySqlite();
    databaseFactory = databaseFactorySqflitePlugin;
    messenger.setMockMethodCallHandler(sqlite, sqliteStore.handle);
    addTearDown(() async {
      await MeiroSdk.dispose();
      databaseFactory = null;
      messenger.setMockMethodCallHandler(sqlite, null);
      messenger.setMockMethodCallHandler(connectivity, null);
    });
  });

  MeiroConfiguration configuration(String profile) => MeiroConfiguration(
        endpoint: Uri.parse('https://$profile.example.com/collect/sdk'),
        appId: 'app',
        pushNotifications:
            const MeiroPushNotificationsConfiguration(pushEnabled: false),
        automaticTrackingOptions: const MeiroAutomaticTrackingOptions(
          lifecycleEventsTracking: false,
          adIdTracking: false,
        ),
      );

  group('push-enabled profile initialization', () {
    const messaging = MethodChannel('plugins.flutter.io/firebase_messaging');
    const local = MethodChannel('dexterous.com/flutter/local_notifications');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final profiles = {
      for (final id in ['first', 'second'])
        id: configuration(id).copyWith(
          pushNotifications: const MeiroPushNotificationsConfiguration(),
        ),
    };
    var launchReads = 0;
    var initialMessageReads = 0;
    String? token;

    setUp(() async {
      AndroidFlutterLocalNotificationsPlugin.registerWith();
      setupFirebaseCoreMocks();
      await Firebase.initializeApp();
      launchReads = initialMessageReads = 0;
      token = 'saved';
      SharedPreferences.setMockInitialValues(
          {'io.meiro.sdk.fcm_token': 'saved'});
      messenger.setMockMethodCallHandler(messaging, (call) async {
        if (call.method == 'Messaging#getToken') return {'token': token};
        if (call.method == 'Messaging#getInitialMessage') initialMessageReads++;
        return null;
      });
      messenger.setMockMethodCallHandler(local, (call) async {
        if (call.method == 'initialize') return true;
        if (call.method != 'getNotificationAppLaunchDetails') return null;
        launchReads++;
        return {
          'notificationLaunchedApp': true,
          'notificationResponse': {
            'notificationResponseType': 0,
            'id': 1,
            'payload': jsonEncode({
              'message_id': 'launch',
              'google_message_id': 'firebase-launch',
              'action': 'app',
              'payload': {'meiro_profile': 'first'},
            }),
          },
        };
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(messaging, null);
        messenger.setMockMethodCallHandler(local, null);
      });
    });

    for (final rotated in [false, true]) {
      test('single backend resolves Firebase before restart delivery (rotated: $rotated)',
          () async {
        var offline = true;
        final attempts = <String>[];
        await http.runWithClient(() async {
          await MeiroSdk.init(configuration: profiles['first']!);
          expect(attempts, ['saved']);
          await MeiroSdk.dispose();
          attempts.clear();
          offline = false;
          if (rotated) token = 'replacement';
          await MeiroSdk.init(configuration: profiles['first']!);
          expect(attempts, isEmpty, reason: 'Retry deadline survives restart');
          await MeiroSdk.performSync();
          expect(attempts, [token]);
          if (!rotated) {
            await MeiroSdk.setFcmToken('saved');
            expect(attempts, ['saved']);
            await MeiroSdk.retryPushRegistration();
            expect(attempts, ['saved', 'saved']);
          }
        },
            () => MockClient((request) async {
                  final body = jsonDecode(request.body);
                  if (body['event_type'] != MeiroEventType.fcmTokenRegistered.id) {
                    return http.Response('', 200);
                  }
                  attempts.add(body['firebase']['registration_token'] as String);
                  if (offline) return http.Response('', 503);
                  return http.Response('', rotated ? 200 : 400);
                }));
      });
    }

    for (final change in ['identity reset', 'token rotation']) {
      test('stale receipts and taps are skipped after $change', () async {
        var offline = true;
        final delivered = <String>[];
        await http.runWithClient(() async {
          await MeiroSdk.initProfiles(profiles: profiles, activeProfile: 'first');
          for (final type in [MeiroEventType.fcmMessageReceived, MeiroEventType.fcmMessageClick]) {
            await MeiroSdk.trackInternal(type, {'meiro_profile': 'first'});
          }
          expect((await MeiroSdk.getQueueStatus()).pending, greaterThanOrEqualTo(3));
          if (change == 'identity reset') {
            await MeiroSdk.resetIdentity();
            await MeiroSdk.retryPushRegistration();
          } else {
            await MeiroSdk.setFcmToken('new-token');
          }
          offline = false;
          await MeiroSdk.performSync();
          expect(delivered, [MeiroEventType.fcmTokenRegistered.id]);
          expect((await MeiroSdk.getQueueStatus()).pending, 0);
        }, () => MockClient((request) async {
          if (offline) return http.Response('', 503);
          delivered.add(jsonDecode(request.body)['event_type'] as String);
          return http.Response('', 200);
        }));
      });
    }

    test('inactive profile receipts respect the destination advertising setting', () async {
      const channel = MethodChannel('advertising_id');
      messenger.setMockMethodCallHandler(channel, (_) async => 'test-id');
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final reports = <String, Map<String, dynamic>>{};
      await http.runWithClient(() async {
        await MeiroSdk.initProfiles(profiles: {
          ...profiles,
          'second': profiles['second']!.copyWith(
            automaticTrackingOptions: const MeiroAutomaticTrackingOptions(
                lifecycleEventsTracking: false, adIdTracking: true),
          ),
        }, activeProfile: 'first');
        await MeiroSdk.activateProfile('second');
        for (final profile in ['first', 'second']) {
          await MeiroSdk.showRemoteMessage(RemoteMessage(data: {
            'is_meiro_message': 'true',
            'message_id': 'receipt',
            'meiro_profile': profile,
          }));
        }
        expect(reports['second.example.com']!['ad_id'], 'test-id');
        expect(reports['first.example.com']!.containsKey('ad_id'), isFalse);
      }, () => MockClient((request) async {
        final body = jsonDecode(request.body);
        if (body['event_type'] == MeiroEventType.fcmMessageReceived.id) {
          reports[request.url.host] = body['app'] as Map<String, dynamic>;
        }
        return http.Response('', 200);
      }));
    });

    test('a rejected Firebase token stays suppressed across profile switches',
        () async {
      final registrations = <String>[];
      await http.runWithClient(() async {
        await MeiroSdk.initProfiles(profiles: profiles, activeProfile: 'first');
        await MeiroSdk.activateProfile('second');
        await MeiroSdk.activateProfile('first');
        expect(registrations, ['first.example.com', 'second.example.com']);
      },
          () => MockClient((request) async {
                if (jsonDecode(request.body)['event_type'] ==
                    MeiroEventType.fcmTokenRegistered.id) {
                  registrations.add(request.url.host);
                  return http.Response('', 400);
                }
                return http.Response('', 200);
              }));
    });

    test(
        'profile changes do not replay the launch tap and cached tokens still register',
        () async {
      token = null;
      final clicks = <String>[];
      final registrations = <String>[];
      await http.runWithClient(() async {
        await MeiroSdk.initProfiles(profiles: profiles, activeProfile: 'first');
        await MeiroSdk.activateProfile('second');
        await MeiroSdk.activateProfile('first');
        expect(clicks, ['first.example.com']);
        expect(launchReads, 1);
        expect(initialMessageReads, 1);
        expect(registrations, ['first.example.com', 'second.example.com']);
      },
          () => MockClient((request) async {
                final type = jsonDecode(request.body)['event_type'];
                if (type == MeiroEventType.fcmMessageClick.id) {
                  clicks.add(request.url.host);
                }
                if (type == MeiroEventType.fcmTokenRegistered.id) {
                  registrations.add(request.url.host);
                }
                return http.Response('', 200);
              }));
    });
  });

  test(
      'background receipts require the owning profile, its identity and consent',
      () async {
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    const local = MethodChannel('dexterous.com/flutter/local_notifications');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(local, (call) async => true);
    addTearDown(() => messenger.setMockMethodCallHandler(local, null));
    final owner = configuration('first').copyWith(
      pushNotifications: const MeiroPushNotificationsConfiguration(),
    );
    final key = const Uuid().v5(
        Namespace.url.value,
        jsonEncode([
          'first',
          owner.endpoint.toString(),
          owner.appId,
          owner.firebaseProjectId,
        ]));
    final reports = <Map<String, dynamic>>[];
    var status = 200;
    final hosts = <String>[];
    Future<void> receive(String? profile) => MeiroSdk.handleBackgroundMessage(
        RemoteMessage(
          notification: const RemoteNotification(title: 'Update'),
          data: {
            'is_meiro_message': 'true',
            'message_id': 'background',
            if (profile != null) 'meiro_profile': profile,
          },
        ),
        configuration: owner,
        profileId: 'first');
    await http.runWithClient(() async {
      await receive('first');
      expect(reports, isEmpty);
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString('io.meiro.sdk.user_uuid.$key', 'owner');
      await receive('first');
      expect(reports, isEmpty);
      await preferences.setString('io.meiro.sdk.fcm_token', 'current');
      await preferences.setBool('io.meiro.sdk.enabled', false);
      await receive('first');
      await preferences.setBool('io.meiro.sdk.enabled', true);
      await receive(null);
      await receive('second');
      expect(reports, isEmpty);
      await receive('first');
      expect(hosts, ['first.example.com']);
      expect(reports.single['user_id'], 'owner');
      expect(
          reports.single['event_type'], MeiroEventType.fcmMessageReceived.id);
      expect(MeiroSdk.isInitialized, isFalse);
      status = 400;
      await receive('first');
      status = 503;
      await receive('first');
      expect(reports, hasLength(3));
      status = 200;
      final api = MeiroEventsApi(endpoint: owner.endpoint);
      final queue = MeiroSyncManager(
        api: api,
        logger: const MeiroConsoleLogger(enabled: false),
        registrationStore: await MeiroPreferences.create(profile: key),
        profile: key,
      );
      try {
        await queue.init();
        queue.startDelivery();
        expect(await queue.queueStatus(), (pending: 1, rejected: 1, expired: 0));
        await queue.sync(manual: true);
        expect(reports, hasLength(4));
        expect(await queue.queueStatus(), (pending: 0, rejected: 1, expired: 0));
      } finally {
        await queue.dispose();
        api.close();
      }
    },
        () => MockClient((request) async {
              hosts.add(request.url.host);
              reports.add(jsonDecode(request.body) as Map<String, dynamic>);
              return http.Response('', status);
            }));
  });

  test('scheduled retry doubles its delay and clears on success', () async {
    // Keep platform-channel futures on the real event loop. Control only retries.
    final retries = <(Duration, Future<void> Function())>[];
    var now = DateTime.utc(2026);
    final preferences = await MeiroPreferences.create();
    var attempts = 0;
    final api = MeiroEventsApi(
      endpoint: configuration('first').endpoint,
      client: MockClient((request) async =>
          http.Response('', ++attempts < 3 ? 503 : 200)),
    );
    final queue = MeiroSyncManager(
      api: api,
      logger: const MeiroConsoleLogger(enabled: false),
      registrationStore: preferences,
      clock: () => now,
      retryTimer: (delay, retry) {
        retries.add((delay, retry));
        return Timer(delay, () {})..cancel();
      },
    );
    try {
      await queue.init();
      queue.startDelivery();
      await queue.savePayload({'event_type': 'event_custom'});
      await queue.sync();
      expect(attempts, 1);
      for (final seconds in [30, 60]) {
        final before = attempts;
        final delay = Duration(seconds: seconds);
        expect(preferences.retry.due, now.add(delay).millisecondsSinceEpoch);
        expect(retries, hasLength(1));
        final scheduled = retries.removeAt(0);
        expect(scheduled.$1, delay);
        now = now.add(delay);
        await scheduled.$2();
        expect(attempts, before + 1);
      }
      expect(retries, isEmpty);
      expect(preferences.retry.attempt, 0);
      expect((await queue.queueStatus()).pending, 0);
    } finally {
      await queue.dispose();
      api.close();
    }
  });

  test('advertising ID lookup waits for consent and respects authorization options', () async {
    const channel = MethodChannel('advertising_id');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.arguments);
      return 'test-id';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await MeiroSdk.init(configuration: configuration('first').copyWith(
      initiallyEnabled: false,
      automaticTrackingOptions: const MeiroAutomaticTrackingOptions(
        lifecycleEventsTracking: false, requestTrackingAuthorization: false),
    ));
    expect(calls, isEmpty);
    await MeiroSdk.setEnabled(true);
    await MeiroSdk.setEnabled(true);
    expect(calls, [false]);
  });

  test('navigation tracks push, replacement and the screen revealed by pop', () async {
    final screens = StreamController<String>();
    addTearDown(screens.close);
    final events = StreamIterator(screens.stream);
    addTearDown(events.cancel);
    final observer = MeiroNavigatorObserver();
    Route<void> route(String name) => PageRouteBuilder<void>(
        settings: RouteSettings(name: name),
        pageBuilder: (_, __, ___) => const SizedBox());
    final home = route('home');
    final detail = route('detail');
    Future<void> check(String name) async {
      expect(await events.moveNext().timeout(const Duration(seconds: 5)), isTrue);
      expect(events.current, name);
    }
    await http.runWithClient(() async {
      await MeiroSdk.init(configuration: configuration('first'));
      observer.didPush(home, null);
      await check('home');
      observer.didReplace(newRoute: detail);
      await check('detail');
      observer.didPop(detail, home);
      await check('home');
      await MeiroSdk.performSync();
    }, () => MockClient((request) async {
      screens.add(jsonDecode(request.body)['event_data']['name'] as String);
      return http.Response('', 200);
    }));
  });

  test('startup consent blocks automatic tracking and forwarding', () async {
    final names = <String>[];
    final requests = <String>[];
    final config = configuration('first').copyWith(
      initiallyEnabled: false,
      automaticTrackingOptions: const MeiroAutomaticTrackingOptions(adIdTracking: false),
      eventForwarding: MeiroEventForwarding(
        eventNamePrefix: 'demo_',
        excludedCustomEventNames: const {'private'},
        forward: (name, data) {
          names.add(name);
          data.clear();
        },
      ),
    );
    await http.runWithClient(() async {
      await MeiroSdk.init(configuration: config);
      await MeiroSdk.trackCustomEvent({'name': 'before'});
      expect(requests, isEmpty);
      expect(names, isEmpty);
      await MeiroSdk.setEnabled(true);
      await MeiroSdk.trackCustomEvent({'name': 'private'});
      await MeiroSdk.trackCustomEvent({'name': 'order'});
      expect(names, ['demo_app_installed', 'demo_order']);
      expect(requests, ['app_installed', 'private', 'order']);
    }, () => MockClient((request) async {
      final data = jsonDecode(request.body);
      requests.add((data['event_data']?['name'] ?? data['event_type']) as String);
      return http.Response('', 200);
    }));
  });

  test('unassigned identity requires an explicit original destination', () async {
    SharedPreferences.setMockInitialValues({'io.meiro.sdk.user_uuid': 'legacy'});
    final second = configuration('second');
    await MeiroSdk.init(configuration: second);
    final otherUser = MeiroSdk.userId;
    expect(otherUser, isNot('legacy'));
    await MeiroSdk.dispose();
    await MeiroSdk.init(configuration: second);
    expect(MeiroSdk.userId, otherUser);
    await MeiroSdk.dispose();
    await MeiroSdk.init(configuration: configuration('first'), adoptLegacyStorage: true);
    expect(MeiroSdk.userId, 'legacy');
    await MeiroSdk.dispose();
    await expectLater(MeiroSdk.init(configuration: second, adoptLegacyStorage: true),
        throwsStateError);
  });

  test('a queue without preferences stays offline until explicitly adopted', () async {
    final hosts = <String>[];
    var offline = true;
    final first = configuration('first');
    await http.runWithClient(() async {
      await MeiroSdk.init(configuration: first);
      await MeiroSdk.trackCustomEvent({'name': 'legacy'});
      await MeiroSdk.dispose();
      SharedPreferences.setMockInitialValues({});
      offline = false;
      await MeiroSdk.init(configuration: configuration('second'));
      await MeiroSdk.performSync();
      expect(hosts, isEmpty);
      await MeiroSdk.dispose();
      await MeiroSdk.init(configuration: first, adoptLegacyStorage: true);
      await MeiroSdk.performSync();
      expect(hosts, ['first.example.com']);
    }, () => MockClient((request) async {
      if (offline) return http.Response('', 503);
      hosts.add(request.url.host);
      return http.Response('', 200);
    }));
  });

  test('only the original backend can adopt its identity and pending queue', () async {
    final hosts = <String>[];
    var offline = true;
    final first = configuration('first');
    final second = configuration('second');
    await http.runWithClient(() async {
      await MeiroSdk.init(configuration: first);
      final user = MeiroSdk.userId;
      await MeiroSdk.trackCustomEvent({'name': 'offline'});
      await MeiroSdk.dispose();
      offline = false;
      await MeiroSdk.init(configuration: second);
      expect(MeiroSdk.userId, isNot(user));
      await MeiroSdk.performSync();
      expect(hosts, isEmpty);
      await MeiroSdk.dispose();
      await MeiroSdk.initProfiles(profiles: {'one': first, 'two': second},
          activeProfile: 'one', legacyProfile: 'one');
      expect(MeiroSdk.userId, user);
      await MeiroSdk.performSync();
      expect(hosts, ['first.example.com']);
      await MeiroSdk.dispose();
      await expectLater(MeiroSdk.initProfiles(profiles: {'two': second},
          activeProfile: 'two', legacyProfile: 'two'), throwsStateError);
    }, () => MockClient((request) async {
      if (offline) return http.Response('', 503);
      hosts.add(request.url.host);
      return http.Response('', 200);
    }));
  });

  test('a running queue reloads the background server deadline', () async {
    final foreground = await MeiroPreferences.create();
    var now = DateTime.utc(2026);
    final deadline = now.add(const Duration(minutes: 2));
    var calls = 0;
    final api = MeiroEventsApi(endpoint: configuration('first').endpoint,
        client: MockClient((_) async {
          calls++;
          return http.Response('', 200);
        }));
    final queue = MeiroSyncManager(api: api, registrationStore: foreground,
        logger: const MeiroConsoleLogger(enabled: false), clock: () => now);
    try {
      await queue.init();
      queue.startDelivery();
      await queue.savePayload({'event_type': 'event_custom'});
      // A second preferences instance has its own cache, like a Firebase isolate.
      SharedPreferences.setMockInitialValues({});
      final background = await MeiroPreferences.create();
      final due = deadline.millisecondsSinceEpoch;
      await background.setRetry(1, due, due);
      expect(foreground.retry.server, 0);
      await queue.sync();
      await queue.sync(manual: true);
      expect(calls, 0);
      now = deadline;
      await queue.sync();
      expect(calls, 1);
    } finally {
      await queue.dispose();
      api.close();
    }
  });

  test('server cooldown blocks manual retry and fresh events across restart', () async {
    var calls = 0;
    await http.runWithClient(() async {
      await MeiroSdk.init(configuration: configuration('first'));
      await MeiroSdk.setFcmToken('token');
      await MeiroSdk.dispose();
      await MeiroSdk.init(configuration: configuration('first'));
      await MeiroSdk.trackCustomEvent({'name': 'new'});
      await MeiroSdk.performSync();
      expect(calls, 1);
      expect((await MeiroSdk.getQueueStatus()).pending, 2);
    }, () => MockClient((request) async {
      calls++;
      return http.Response('', 429, headers: {'retry-after': '120'});
    }));
  });

  test('an inactive profile drains its own queue past a rejected event',
      () async {
    var offline = true;
    final attempted = <(String, String, String)>[];
    await http.runWithClient(() async {
      await MeiroSdk.initProfiles(
        profiles: {
          'first': configuration('first'),
          'second': configuration('second')
        },
        activeProfile: 'first',
      );
      await MeiroSdk.performSync();
      final firstUser = MeiroSdk.userId;
      await MeiroSdk.trackCustomEvent({'name': 'rejected'});
      await MeiroSdk.trackCustomEvent({'name': 'accepted'});
      await MeiroSdk.activateProfile('second');
      final secondUser = MeiroSdk.userId;
      expect(secondUser, isNot(firstUser));

      offline = false;
      attempted.clear();
      await MeiroSdk.trackCustomEvent({'name': 'second'});
      await MeiroSdk.performSync();
      await MeiroSdk.performSync();

      expect(MeiroSdk.activeProfile, 'second');
      expect(attempted, [
        ('second.example.com', 'second', secondUser),
        ('first.example.com', 'rejected', firstUser),
        ('first.example.com', 'accepted', firstUser),
      ]);
    },
        () => MockClient((request) async {
              final event = jsonDecode(request.body) as Map<String, dynamic>;
              final name = (event['event_data'] as Map<String, dynamic>)['name']
                  as String;
              attempted
                  .add((request.url.host, name, event['user_id'] as String));
              if (offline) return http.Response('', 503);
              return http.Response('', name == 'rejected' ? 400 : 200);
            }));
  });
  test('receipt and tap use the named owner even with another profile active',
      () async {
    final owner = configuration('first').copyWith(
      pushNotifications: const MeiroPushNotificationsConfiguration(),
    );
    final key = const Uuid().v5(
        Namespace.url.value,
        jsonEncode([
          'first',
          owner.endpoint.toString(),
          owner.appId,
          owner.firebaseProjectId,
        ]));
    SharedPreferences.setMockInitialValues(
        {'io.meiro.sdk.user_uuid.$key': 'first-user', 'io.meiro.sdk.fcm_token': 'current'});
    final reports = <(String, String, String)>[];
    await http.runWithClient(() async {
      await MeiroSdk.initProfiles(profiles: {
        'first': owner,
        'second': configuration('second'),
      }, activeProfile: 'second');
      for (final type in [
        MeiroEventType.fcmMessageReceived,
        MeiroEventType.fcmMessageClick
      ]) {
        await MeiroSdk.trackInternal(type, {'meiro_profile': 'first'});
        await MeiroSdk.trackInternal(type, {'meiro_profile': 'unknown'});
        await MeiroSdk.trackInternal(type, {});
      }
      expect(reports, [
        ('first.example.com', 'first-user', 'fcm_message_received'),
        ('first.example.com', 'first-user', 'fcm_message_click'),
      ]);
      expect(MeiroSdk.activeProfile, 'second');
    },
        () => MockClient((request) async {
              final data = jsonDecode(request.body) as Map;
              reports.add((
                request.url.host,
                data['user_id'] as String,
                data['event_type'] as String
              ));
              return http.Response('', 200);
            }));
  });

  test(
      'queued and acknowledged registrations deduplicate by profile, user and type',
      () async {
    final reports = <String>[];
    var offline = true;
    await http.runWithClient(() async {
      await MeiroSdk.initProfiles(profiles: {
        'first': configuration('first'),
        'second': configuration('second'),
      }, activeProfile: 'first');
      await MeiroSdk.setFcmToken('token');
      await MeiroSdk.setFcmToken('token');
      offline = false;
      await MeiroSdk.performSync();
      await MeiroSdk.activateProfile('second');
      await MeiroSdk.setFcmToken('token');
      await MeiroSdk.activateProfile('first');
      await MeiroSdk.setFcmToken('token');
      expect(reports, ['first.example.com', 'second.example.com']);
      await MeiroSdk.setFirebaseInstallationId('token');
      await MeiroSdk.setFirebaseInstallationId('token');
      await MeiroSdk.resetIdentity();
      await MeiroSdk.setFirebaseInstallationId('token');
      await MeiroSdk.setFcmToken('replacement');
      await MeiroSdk.setFcmToken('replacement');
      expect(reports.length, 5);
    },
        () => MockClient((request) async {
              if (offline) return http.Response('', 503);
              reports.add(request.url.host);
              return http.Response('', 200);
            }));
  });
  for (final named in [false, true]) {
    final mode = named ? 'named profiles' : 'single backend';
    Future<void> initialize() async {
      if (named) {
        await MeiroSdk.initProfiles(profiles: {
          'first': configuration('first'),
          'second': configuration('second'),
        }, activeProfile: 'first');
      } else {
        await MeiroSdk.init(configuration: configuration('first'));
      }
      await MeiroSdk.performSync();
    }

    test(
        '$mode discards cleared registrations after restart and delivers other events',
        () async {
      final delivered = <String>[];
      final metadata = <Map>[];
      var offline = true;
      await http.runWithClient(() async {
        await initialize();
        await MeiroSdk.setFcmToken('old');
        await MeiroSdk.trackCustomEvent({'name': 'kept'});
        if (named) await MeiroSdk.activateProfile('second');
        await MeiroSdk.clearFcmToken();
        await MeiroSdk.dispose();
        offline = false;
        await initialize();
        expect(delivered, [MeiroEventType.custom.id]);
        expect(metadata.single, isNot(contains('registration_token')));
        expect(metadata.single, isNot(contains('registration_type')));
        await MeiroSdk.setFcmToken('old');
        expect(delivered.last, MeiroEventType.fcmTokenRegistered.id);
      },
          () => MockClient((request) async {
                if (offline) return http.Response('', 503);
                final event = jsonDecode(request.body) as Map<String, dynamic>;
                delivered.add(event['event_type'] as String);
                if (event['event_type'] == MeiroEventType.custom.id) {
                  metadata.add(event['firebase'] as Map);
                }
                return http.Response('', 200);
              }));
    });

    test('$mode retries saved registrations and preserves pending events', () async {
      var status = 200;
      var attempts = 0;
      await http.runWithClient(() async {
        await initialize();
        await MeiroSdk.setFcmToken('token');
        await MeiroSdk.setFcmToken('token');
        expect(attempts, 1);
        await MeiroSdk.setEnabled(false);
        await MeiroSdk.retryPushRegistration();
        expect(attempts, 1);
        await MeiroSdk.setEnabled(true);
        status = 400;
        await MeiroSdk.retryPushRegistration();
        expect(attempts, 2);
        status = 503;
        await MeiroSdk.trackCustomEvent({'name': 'pending'});
        expect(await MeiroSdk.getQueueStatus(),
            (pending: 1, rejected: 1, expired: 0));
        if (named) {
          await MeiroSdk.activateProfile('second');
          expect(await MeiroSdk.discardRetainedEvents(), 0);
          await MeiroSdk.activateProfile('first');
        }
        expect(await MeiroSdk.discardRetainedEvents(), 1);
        expect((await MeiroSdk.getQueueStatus()).pending, 1);
        status = 200;
        await MeiroSdk.performSync();
        expect((await MeiroSdk.getQueueStatus()).pending, 0);
      }, () => MockClient((request) async {
        attempts++;
        return http.Response('', status);
      }));
    });

    test('$mode sends one rejected registration per offline batch', () async {
      final requests = <String>[];
      var offline = true;
      await http.runWithClient(() async {
        await initialize();
        await MeiroSdk.setFcmToken('token');
        await MeiroSdk.setFcmToken('token');
        await MeiroSdk.trackCustomEvent({'name': 'kept'});
        offline = false;
        await MeiroSdk.performSync();
        await MeiroSdk.performSync();
        expect(requests,
            [MeiroEventType.fcmTokenRegistered.id, MeiroEventType.custom.id]);
        await MeiroSdk.dispose();
        await initialize();
        await MeiroSdk.setFcmToken('token');
        expect(requests.length, 2);
        await MeiroSdk.retryPushRegistration();
        expect(requests.length, 3);
        await MeiroSdk.resetIdentity();
        await MeiroSdk.setFcmToken('token');
        await MeiroSdk.setFcmToken('new-token');
        expect(requests.length, 5);
      },
          () => MockClient((request) async {
                if (offline) return http.Response('', 503);
                final event = jsonDecode(request.body) as Map<String, dynamic>;
                requests.add(event['event_type'] as String);
                return http.Response(
                    '', requests.last == MeiroEventType.custom.id ? 200 : 400);
              }));
    });

    test('$mode removes stale FID metadata and keeps the current token',
        () async {
      final received = <Map<String, dynamic>>[];
      var offline = true;
      await http.runWithClient(() async {
        await initialize();
        await MeiroSdk.setFirebaseInstallationId('old-fid');
        await MeiroSdk.trackCustomEvent({'name': 'before'});
        await MeiroSdk.setFcmToken('current');
        await MeiroSdk.trackCustomEvent({'name': 'after'});
        offline = false;
        await MeiroSdk.performSync();
        expect(received.length, 3);
        expect(received.first['event_data']['name'], 'before');
        expect(
            received.first['firebase'], isNot(contains('registration_token')));
        expect(
            received.first['firebase'], isNot(contains('registration_type')));
        expect(received[1]['event_type'], MeiroEventType.fcmTokenRegistered.id);
        expect(received.last['event_data']['name'], 'after');
        for (final event in received.skip(1)) {
          expect(event['firebase']['registration_token'], 'current');
          expect(event['firebase'], isNot(contains('registration_type')));
        }
      },
          () => MockClient((request) async {
                if (offline) return http.Response('', 503);
                received.add(jsonDecode(request.body) as Map<String, dynamic>);
                return http.Response('', 200);
              }));
    });

    test('$mode registers the same installation ID once per identity',
        () async {
      final users = <String>[];
      await http.runWithClient(() async {
        await initialize();
        final first = MeiroSdk.userId;
        await MeiroSdk.setFirebaseInstallationId('same');
        await MeiroSdk.resetIdentity();
        final second = MeiroSdk.userId;
        expect(second, isNot(first));
        await MeiroSdk.setFirebaseInstallationId('same');
        await MeiroSdk.setFirebaseInstallationId('same');
        expect(users, [first, second]);
      },
          () => MockClient((request) async {
                users.add(jsonDecode(request.body)['user_id'] as String);
                return http.Response('', 200);
              }));
    });
  }
}

class _MemorySqlite {
  final _files = <String, List<List<Object?>>>{};
  final _connections = <int, List<List<Object?>>>{};
  int _nextConnectionId = 0;
  int _nextRowId = 0;

  Future<Object?> handle(MethodCall call) async {
    final arguments = (call.arguments as Map?)?.cast<String, Object?>();
    switch (call.method) {
      case 'getDatabasesPath':
        return '/test';
      case 'databaseExists':
        return _files.containsKey(arguments!['path']);
      case 'openDatabase':
        final id = ++_nextConnectionId;
        _connections[id] =
            _files.putIfAbsent(arguments!['path']! as String, () => []);
        return {'id': id};
      case 'closeDatabase':
        _connections.remove(arguments!['id']);
        return null;
      case 'execute':
        return null;
      case 'query':
        final sql = arguments!['sql'] as String;
        if (sql == 'PRAGMA user_version') {
          return {
            'columns': ['user_version'],
            'rows': [
              [1]
            ]
          };
        }
        final pending = _connections[arguments['id']]!;
        if (sql.contains('GROUP BY state')) {
          return {
            'columns': ['state', 'total'],
            'rows': [
              for (final state in ['pending', 'expired', 'rejected'])
                [state, pending.where((row) => row.last == state).length],
            ],
          };
        }
        return {
          'columns': ['id', 'created_at', 'payload', 'state'],
          'rows': pending.where((row) => row.last == 'pending').toList(),
        };
      case 'insert':
        final id = ++_nextRowId;
        final values = arguments!['arguments']! as List;
        _connections[arguments['id']]!.add([id, ...values, if (values.length == 2) 'pending']);
        return id;
      case 'update':
        final rows = _connections[arguments!['id']]!;
        final length = rows.length;
        final statement = arguments['sql'] as String;
        if (statement.contains('state IN')) {
          rows.removeWhere((row) => row.last != 'pending');
        } else {
          final params = arguments['arguments']! as List;
          final value = params.last as int;
          if (statement.startsWith('UPDATE')) {
            for (final row in rows) {
              final matches = statement.contains('created_at <')
                  ? row.last == 'pending' && (row[1]! as int) < value
                  : row[0] == value;
              if (matches) {
                row[3] = params.first;
                row[2] = params[1];
              }
            }
          } else {
            rows.removeWhere((row) => row[0] == value);
          }
        }
        return length - rows.length;
      default:
        throw UnsupportedError(call.method);
    }
  }
}
