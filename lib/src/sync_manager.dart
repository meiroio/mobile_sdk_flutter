import 'dart:async';
import 'dart:convert';
import 'dart:math' show max, min;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'configuration.dart';
import 'event.dart';
import 'events_api.dart';
import 'preferences.dart';

/// Offline queue and synchronization manager.
class MeiroSyncManager {
  /// Creates a sync manager.
  MeiroSyncManager({
    required MeiroEventsApi api,
    required MeiroLogger logger,
    required this.registrationStore,
    Connectivity? connectivity,
    Future<Database> Function()? databaseProvider,
    DateTime Function()? clock,
    Timer Function(Duration, Future<void> Function())? retryTimer,
    String? profile,
    bool Function()? canSync,
  })  : _api = api,
        _logger = logger,
        _connectivity = connectivity ?? Connectivity(),
        _databaseProvider = databaseProvider ?? (() => _openDatabase(profile)),
        _clock = clock ?? DateTime.now,
        _retryTimer = retryTimer ?? _startRetryTimer,
        _canSync = canSync ?? (() => true);

  /// Checks queued registrations and records successful delivery.
  final MeiroPreferences registrationStore;
  final MeiroEventsApi _api;
  final MeiroLogger _logger;
  final Connectivity _connectivity;
  final Future<Database> Function() _databaseProvider;
  final bool Function() _canSync;
  final DateTime Function() _clock;
  final Timer Function(Duration, Future<void> Function()) _retryTimer;

  static Timer _startRetryTimer(Duration delay, Future<void> Function() retry) =>
      Timer(delay, () => unawaited(retry()));

  Database? _database;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  Future<void>? _activeSync;
  bool _disposed = false;
  Timer? _timer;

  /// A server cooldown also applies to newly created events.
  bool get coolingDown =>
      registrationStore.retry.due > _clock().millisecondsSinceEpoch;

  void _schedule(int due) {
    _timer?.cancel();
    if (_disposed || _connectivitySubscription == null || !_canSync()) return;
    final delay = max(0, due - _clock().millisecondsSinceEpoch);
    _timer = _retryTimer(Duration(milliseconds: delay), () => sync());
  }

  /// Retry transient failures starting at 30 seconds, capped at one hour.
  Future<void> deferDelivery(Object error) async {
    final now = _clock();
    final previous = registrationStore.retry;
    final seconds = min(3600, 30 << min(previous.attempt, 7));
    final deadline = error is MeiroApiException ? error.retryDeadline(now) : null;
    final server = max(previous.server, deadline?.millisecondsSinceEpoch ?? 0);
    final due = max(server, now.millisecondsSinceEpoch + seconds * 1000);
    await registrationStore.setRetry(previous.attempt + 1, due, server);
    _schedule(due);
  }

  /// Opens storage before Firebase resolves the current registration.
  Future<void> init() async {
    _database = await _databaseProvider();
  }

  /// Allow delivery only after the startup token and pending rows can be checked together.
  void startDelivery() {
    _connectivitySubscription = _connectivity.onConnectivityChanged.listen((
      results,
    ) {
      if (results.any((result) => result != ConnectivityResult.none)) {
        unawaited(sync());
      }
    });
  }

  /// Disposes subscriptions.
  Future<void> dispose() async {
    _disposed = true;
    _timer?.cancel();
    await _connectivitySubscription?.cancel();
    await _activeSync;
    await _database?.close();
    _database = null;
  }

  /// Keep the outcome of an immediate rejection without storing the report.
  Future<void> recordRejection() async {
    final database = await _requireDatabase();
    await database.insert(_tableName, {
      'created_at': _clock().millisecondsSinceEpoch,
      'payload': '{}',
      'state': 'rejected',
    });
  }

  /// Saves an event payload for later delivery.
  Future<void> savePayload(Map<String, Object?> payload) async {
    final database = await _requireDatabase();
    await database.insert(_tableName, {
      'created_at': _clock().millisecondsSinceEpoch,
      'payload': jsonEncode(payload),
    });
  }

  /// A drain already in progress may have read its rows before the insert.
  Future<void> syncAfterInsert() async {
    await _activeSync;
    await sync();
  }

  /// Counts pending rows and retained outcomes without reading payloads.
  Future<({int pending, int rejected, int expired})> queueStatus() async {
    final database = await _requireDatabase();
    final rows = await database.rawQuery(
        'SELECT state, COUNT(*) AS total FROM $_tableName GROUP BY state');
    final counts = {
      for (final row in rows) row['state'] as String: row['total'] as int,
    };
    return (
      pending: counts['pending'] ?? 0,
      rejected: counts['rejected'] ?? 0,
      expired: counts['expired'] ?? 0,
    );
  }

  /// Deletes only rejected and expired rows.
  Future<int> discardRetainedEvents() async {
    final database = await _requireDatabase();
    return database.delete(_tableName, where: "state IN ('rejected', 'expired')");
  }

  /// Sends pending events. Retain only the outcome for terminal failures.
  Future<void> sync({bool manual = false}) async {
    if (_connectivitySubscription == null || _disposed || !_canSync()) return;
    await registrationStore.refreshDeliveryState();
    if (_disposed || !_canSync()) return;
    final retry = registrationStore.retry;
    if ((manual ? retry.server : retry.due) > _clock().millisecondsSinceEpoch) {
      _schedule(retry.due);
      return;
    }
    _timer?.cancel();
    await (_activeSync ??= _sync().whenComplete(() {
      _activeSync = null;
    }));
  }

  Future<void> _sync() async {
    try {
      final database = await _requireDatabase();
      final oldestAllowed =
          _clock().subtract(_eventLifetime).millisecondsSinceEpoch;
      await database.update(
        _tableName,
        {'state': 'expired', 'payload': '{}'},
        where: "state = 'pending' AND created_at < ?",
        whereArgs: [oldestAllowed],
      );

      final rows = await database.query(_tableName,
          where: "state = 'pending'", orderBy: 'id ASC');
      // A permanent rejection must also consume duplicates in this batch.
      // Retryable failures stop the drain and leave the registration pending.
      final attempted = <String>{};
      for (final row in rows) {
        if (_disposed || !_canSync()) break;
        final id = row['id']! as int;
        final payload = jsonDecode(row['payload']! as String);
        final event = (payload as Map).cast<String, Object?>();
        final type = event['event_type'];
        final registration = type == MeiroEventType.fcmTokenRegistered.id;
        final push = registration ||
            type == MeiroEventType.fcmMessageReceived.id ||
            type == MeiroEventType.fcmMessageClick.id;
        final current = registrationStore.isCurrentRegistration(event);
        if ((push && !current) ||
            (registration &&
                (registrationStore.hasRegistrationOutcome(event) ||
                    !attempted.add(registrationStore.registrationKey(event))))) {
          await database.delete(_tableName, where: 'id = ?', whereArgs: [id]);
          continue;
        }
        if (!current) {
          // Keep the original event and project without replaying stale credentials.
          final firebase = event['firebase'];
          if (firebase is Map) {
            firebase.remove('registration_token');
            firebase.remove('registration_type');
          }
        }
        try {
          await _api.sendPayload(event);
          if (registration) {
            await registrationStore.recordRegistrationOutcome(event);
          }
        } on MeiroApiException catch (error) {
          if (error.retryable) {
            await deferDelivery(error);
            return;
          }
          if (registration) {
            await registrationStore.recordRegistrationOutcome(event);
          }
          await database.update(
            _tableName,
            {'state': 'rejected', 'payload': '{}'},
            where: 'id = ?',
            whereArgs: [id],
          );
          _logger.log('Queued event rejected with HTTP ${error.statusCode}');
          continue;
        } on Exception catch (error) {
          await deferDelivery(error);
          return;
        }
        await database.delete(_tableName, where: 'id = ?', whereArgs: [id]);
      }
      if (!_disposed && _canSync() && registrationStore.retry.attempt != 0) {
        await registrationStore.setRetry(0, 0, 0);
      }
    } catch (error, stackTrace) {
      _logger.log('Event sync failed', error, stackTrace);
    }
  }

  Future<Database> _requireDatabase() async {
    final existing = _database;
    if (existing != null) {
      return existing;
    }
    return _database = await _databaseProvider();
  }

  static Future<String> _databasePath(String? profile) async => p.join(
        await getDatabasesPath(),
        profile == null ? 'meiro_events.db' : 'meiro_events_$profile.db',
      );

  /// Checks for a queue without creating or migrating it.
  static Future<bool> hasQueue(String? profile) async =>
      databaseExists(await _databasePath(profile));

  static Future<Database> _openDatabase(String? profile) async {
    return openDatabase(
      await _databasePath(profile),
      // Each Flutter engine owns its connection; background cleanup must not
      // close the foreground SDK's connection to the same durable queue.
      singleInstance: false,
      version: 2,
      onUpgrade: (database, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await database.execute(
              "ALTER TABLE $_tableName ADD COLUMN state TEXT NOT NULL DEFAULT 'pending'");
        }
      },
      onCreate: (database, version) async {
        await database.execute('''
          CREATE TABLE $_tableName (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            created_at INTEGER NOT NULL,
            payload TEXT NOT NULL,
            state TEXT NOT NULL DEFAULT 'pending'
          )
        ''');
      },
    );
  }

  static const _tableName = 'events';
  static const _eventLifetime = Duration(hours: 24);
}
