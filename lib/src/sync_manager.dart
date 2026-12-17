import 'dart:async';
import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'configuration.dart';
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
    String? profile,
    bool Function()? canSync,
  })  : _api = api,
        _logger = logger,
        _connectivity = connectivity ?? Connectivity(),
        _databaseProvider = databaseProvider ?? (() => _openDatabase(profile)),
        _clock = clock ?? DateTime.now,
        _canSync = canSync ?? (() => true);

  /// Checks queued registrations and records successful delivery.
  final MeiroPreferences registrationStore;
  final MeiroEventsApi _api;
  final MeiroLogger _logger;
  final Connectivity _connectivity;
  final Future<Database> Function() _databaseProvider;
  final DateTime Function() _clock;
  final bool Function() _canSync;

  Database? _database;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  Future<void>? _activeSync;
  bool _disposed = false;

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
    await _connectivitySubscription?.cancel();
    await _activeSync;
    await _database?.close();
    _database = null;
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

  /// Sends queued events and removes events older than 24 hours.
  Future<void> sync() async {
    if (_connectivitySubscription == null || _disposed || !_canSync()) return;
    await (_activeSync ??= _sync().whenComplete(() {
      _activeSync = null;
    }));
  }

  Future<void> _sync() async {
    try {
      final database = await _requireDatabase();
      final oldestAllowed =
          _clock().subtract(_eventLifetime).millisecondsSinceEpoch;
      await database.delete(
        _tableName,
        where: 'created_at < ?',
        whereArgs: [oldestAllowed],
      );

      final rows = await database.query(_tableName, orderBy: 'id ASC');
      // A permanent rejection must also consume duplicates in this batch.
      // Retryable failures stop the drain and leave the registration pending.
      final attempted = <String>{};
      for (final row in rows) {
        if (_disposed || !_canSync()) break;
        final id = row['id']! as int;
        final payload = jsonDecode(row['payload']! as String);
        final event = (payload as Map).cast<String, Object?>();
        final registration =
            event['event_type'] == 'fcm_registration_token_registered';
        if (registration) {
          if (!registrationStore.isCurrentRegistration(event) ||
              registrationStore.hasRegistration(event) ||
              !attempted.add(registrationStore.registrationKey(event))) {
            await database.delete(_tableName, where: 'id = ?', whereArgs: [id]);
            continue;
          }
        } else if (!registrationStore.isCurrentRegistration(event)) {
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
            await registrationStore.acknowledgeRegistration(event);
          }
        } on MeiroApiException catch (error) {
          if (error.retryable) rethrow;
          _logger.log('Queued event rejected with HTTP ${error.statusCode}');
        }
        await database.delete(_tableName, where: 'id = ?', whereArgs: [id]);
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

  static Future<Database> _openDatabase(String? profile) async {
    final databasePath = await getDatabasesPath();
    return openDatabase(
      p.join(
        databasePath,
        profile == null ? 'meiro_events.db' : 'meiro_events_$profile.db',
      ),
      // Each Flutter engine owns its connection; background cleanup must not
      // close the foreground SDK's connection to the same durable queue.
      singleInstance: false,
      version: 1,
      onCreate: (database, version) async {
        await database.execute('''
          CREATE TABLE $_tableName (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            created_at INTEGER NOT NULL,
            payload TEXT NOT NULL
          )
        ''');
      },
    );
  }

  static const _tableName = 'events';
  static const _eventLifetime = Duration(hours: 24);
}
