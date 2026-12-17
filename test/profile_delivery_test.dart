import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:meiro_sdk/src/event.dart';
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
        {'io.meiro.sdk.user_uuid.$key': 'first-user'});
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
        await MeiroSdk.setFcmToken('old');
        expect(delivered.last, MeiroEventType.fcmTokenRegistered.id);
      },
          () => MockClient((request) async {
                if (offline) return http.Response('', 503);
                delivered.add(jsonDecode(request.body)['event_type'] as String);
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
        if (arguments!['sql'] == 'PRAGMA user_version') {
          return {
            'columns': ['user_version'],
            'rows': [
              [1]
            ]
          };
        }
        return {
          'columns': ['id', 'created_at', 'payload'],
          'rows': _connections[arguments['id']],
        };
      case 'insert':
        final id = ++_nextRowId;
        final values = arguments!['arguments']! as List;
        _connections[arguments['id']]!.add([id, ...values]);
        return id;
      case 'update':
        final rows = _connections[arguments!['id']]!;
        final length = rows.length;
        final parameter = (arguments['arguments']! as List).single as int;
        if ((arguments['sql'] as String).contains('created_at <')) {
          rows.removeWhere((row) => (row[1]! as int) < parameter);
        } else {
          rows.removeWhere((row) => row[0] == parameter);
        }
        return length - rows.length;
      default:
        throw UnsupportedError(call.method);
    }
  }
}
