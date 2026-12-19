import 'dart:async';
import 'dart:convert';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'audience.dart';
import 'configuration.dart';
import 'event.dart';
import 'events_api.dart';
import 'in_app_message.dart';
import 'in_app_messaging.dart';
import 'notifications.dart';
import 'platform_info.dart';
import 'preferences.dart';
import 'session_manager.dart';
import 'sync_manager.dart';

/// Singleton object for interacting with the Meiro Flutter SDK.
class MeiroSdk {
  const MeiroSdk._();

  static _MeiroSdkImpl? _impl;
  static Map<String, MeiroConfiguration>? _profiles;
  static String? _activeProfile;
  static final _profileDeliveries = <String, _ProfileDelivery>{};
  static bool _switchingProfile = false;

  /// ID of the selected backend when initialized with named profiles.
  static String? get activeProfile => _activeProfile;

  /// Whether the SDK has been initialized.
  static bool get isInitialized => _impl != null;

  /// Current configuration.
  static MeiroConfiguration get configuration => _requireImpl().configuration;

  /// User id of the current user.
  static String get userId => _requireImpl().userId;

  /// Current session id.
  static String get sessionId => _requireImpl().sessionId;

  /// Audience API client.
  static MeiroAudience get audience => _requireImpl().audience;

  /// In-app message controls when enabled.
  static MeiroInAppMessaging? get inAppMessaging =>
      _requireImpl().inAppMessaging;

  /// Initializes the SDK. This must be called once, usually before `runApp`.
  ///
  /// Set [adoptLegacyStorage] only for the verified original backend on upgrade.
  static Future<void> init({
    bool adoptLegacyStorage = false,
    required MeiroConfiguration configuration,
    MeiroLogger? logger,
  }) async {
    if (_impl != null || _switchingProfile) {
      throw StateError('MeiroSdk.init must be called only once');
    }
    WidgetsFlutterBinding.ensureInitialized();
    final resolvedLogger =
        logger ?? MeiroConsoleLogger(enabled: configuration.debugMode);
    _switchingProfile = true;
    late final _MeiroSdkImpl impl;
    try {
      impl = _MeiroSdkImpl(configuration, resolvedLogger,
          profile: await _storageKey(null, configuration,
              initializeSingle: true, adoptLegacy: adoptLegacyStorage));
    } finally {
      _switchingProfile = false;
    }
    _impl = impl;
    try {
      await impl.init();
    } catch (_) {
      _impl = null;
      await impl.dispose();
      rethrow;
    }
  }

  /// Initializes named backend profiles, each with its own identity and offline queue.
  static Future<void> initProfiles({
    required Map<String, MeiroConfiguration> profiles,
    required String activeProfile,
    String? legacyProfile,
    MeiroLogger? logger,
  }) async {
    if (_impl != null || _switchingProfile) {
      throw StateError('The SDK is already initialized or changing profiles.');
    }
    final configuration = profiles[activeProfile];
    if (configuration == null || profiles.keys.any((id) => id.trim().isEmpty)) {
      throw ArgumentError(
        'Backend profiles need non-blank IDs and a known active profile.',
      );
    }
    WidgetsFlutterBinding.ensureInitialized();
    if (legacyProfile != null && !profiles.containsKey(legacyProfile)) {
      throw ArgumentError('Unknown legacy profile.');
    }
    final consent = profiles.values
        .map((config) => config.initiallyEnabled).whereType<bool>().toSet();
    if (consent.length > 1) {
      throw ArgumentError('Profiles must share tracking consent.');
    }
    _switchingProfile = true;
    try {
      if (consent.isNotEmpty) {
        await (await MeiroPreferences.create()).setEnabled(consent.single);
      }
      final resolvedLogger =
          logger ?? MeiroConsoleLogger(enabled: configuration.debugMode);
      final notificationSession = MeiroNotificationSession();
      for (final entry in profiles.entries) {
        final key = await _storageKey(entry.key, entry.value,
            adoptLegacy: entry.key == legacyProfile);
        final delivery = _ProfileDelivery(entry.value, resolvedLogger, key,
            await MeiroPreferences.create(profile: key), notificationSession);
        _profileDeliveries[entry.key] = delivery;
        await delivery.queue.init();
      }
      _impl = await _startProfile(activeProfile, configuration, resolvedLogger);
      for (final delivery in _profileDeliveries.values) {
        delivery.queue.startDelivery();
      }
      _profiles = Map.unmodifiable(profiles);
      _activeProfile = activeProfile;
      for (final entry in _profileDeliveries.entries) {
        if (entry.key != activeProfile) unawaited(entry.value.queue.sync());
      }
      await _profileDeliveries[activeProfile]!.queue.sync();
    } catch (_) {
      await _disposeProfileDeliveries();
      rethrow;
    } finally {
      _switchingProfile = false;
    }
  }

  /// Selects the backend for new events. Pending events stay in their original queue.
  static Future<void> activateProfile(String id) async {
    final current = _requireImpl();
    final selected = _profiles?[id];
    final previousId = _activeProfile;
    if (selected == null || previousId == null) {
      throw ArgumentError.value(id, 'id', 'Unknown backend profile.');
    }
    if (previousId == id) return;
    _switchingProfile = true;
    try {
      await current.dispose();
      try {
        _impl = await _startProfile(id, selected, current.logger);
        _activeProfile = id;
      } catch (_) {
        _impl = null;
        _activeProfile = null;
        _impl = await _startProfile(
          previousId,
          current.configuration,
          current.logger,
        );
        _activeProfile = previousId;
        rethrow;
      }
    } finally {
      _switchingProfile = false;
    }
  }

  static Future<_MeiroSdkImpl> _startProfile(
    String id,
    MeiroConfiguration configuration,
    MeiroLogger logger,
  ) async {
    final impl = _MeiroSdkImpl(
      configuration,
      logger,
      profile: _profileStorageKey(id, configuration),
      profileDelivery: _profileDeliveries[id]!,
      syncProfiles: _syncProfiles,
    );
    try {
      await impl.init();
      return impl;
    } catch (_) {
      await impl.dispose();
      rethrow;
    }
  }

  // The old database has no suffix. Bind it once, including across restarts.
  static Future<String?> _storageKey(String? id, MeiroConfiguration config,
      {bool initializeSingle = false, bool adoptLegacy = false}) async {
    final prefs = await SharedPreferences.getInstance();
    const owner = 'io.meiro.sdk.original_destination';
    const migration = 'io.meiro.sdk.legacy_profile';
    final destination = _profileStorageKey(null, config);
    final named = _profileStorageKey(id, config);
    final original = prefs.getString(owner);
    if (adoptLegacy && original != null && original != destination) {
      throw StateError('Legacy storage belongs to another destination.');
    }
    if (initializeSingle && original == null) {
      // A pre-upgrade queue can survive even if preferences were cleared.
      if (prefs.containsKey('io.meiro.sdk.user_uuid.$destination') ||
          await MeiroSyncManager.hasQueue(destination)) {
        if (adoptLegacy) {
          throw StateError('Destination already has separate storage.');
        }
        return destination;
      }
      if (!adoptLegacy &&
          (prefs.containsKey('io.meiro.sdk.user_uuid') ||
              await MeiroSyncManager.hasQueue(null))) {
        return destination;
      }
    }
    if (id != null && adoptLegacy) {
      final previous = prefs.getString(migration);
      if ((previous != null && previous != named) ||
          prefs.containsKey('io.meiro.sdk.user_uuid.$named') ||
          await MeiroSyncManager.hasQueue(named)) {
        throw StateError('Legacy profile conflicts with existing storage.');
      }
      if (!await prefs.setString(migration, named)) {
        throw StateError('Cannot persist legacy profile.');
      }
    }
    if (id != null && prefs.getString(migration) != named) return named;
    if (original == null && (initializeSingle || adoptLegacy) &&
        !await prefs.setString(owner, destination)) {
      throw StateError('Cannot bind the original queue.');
    }
    return prefs.getString(owner) == destination ? null : destination;
  }

  static String _profileStorageKey(
    String? id,
    MeiroConfiguration configuration,
  ) =>
      const Uuid().v5(
        Namespace.url.value,
        jsonEncode([
          id,
          configuration.endpoint.toString(),
          configuration.appId,
          configuration.firebaseProjectId,
        ]),
      );

  /// Enables or disables event tracking.
  static Future<void> setEnabled(bool enabled) =>
      _requireImpl().setEnabled(enabled);

  /// Tracks a custom event.
  static Future<void> trackCustomEvent(Map<String, Object?> properties) {
    return _requireImpl().trackCustomEvent(properties);
  }

  /// Resets the anonymous identity and current session.
  static Future<void> resetIdentity() => _requireImpl().resetIdentity();

  /// Tracks a link click.
  static Future<void> trackLinkClick(Uri url) {
    return _requireImpl().trackLinkClick(url);
  }

  /// Tracks a screen view.
  static Future<void> trackScreenView(
    String name, {
    Map<String, Object?> properties = const <String, Object?>{},
  }) {
    return _requireImpl().trackScreenView(name, properties);
  }

  /// Sets a Firebase Cloud Messaging token.
  static Future<void> setFcmToken(String token) =>
      _requireImpl().setFcmToken(token);

  /// Sets the installation ID supplied by Firebase for FID-based registration.
  static Future<void> setFirebaseInstallationId(String installationId) =>
      _requireImpl().setFirebaseInstallationId(installationId);

  /// Forgets the locally saved push token.
  static Future<void> clearFcmToken() => _requireImpl().clearFcmToken();

  /// Resends the current registration for the active profile with consent.
  static Future<void> retryPushRegistration() =>
      _requireImpl().retryPushRegistration();

  /// Counts pending, rejected and expired events for the active profile.
  static Future<({int pending, int rejected, int expired})> getQueueStatus() =>
      _requireImpl()._syncManager!.queueStatus();

  /// Removes retained outcomes for the active profile, keeping pending events.
  static Future<int> discardRetainedEvents() =>
      _requireImpl()._syncManager!.discardRetainedEvents();

  /// Displays and tracks a Meiro Firebase message.
  static Future<void> showRemoteMessage(RemoteMessage message) {
    return _requireImpl().showRemoteMessage(message);
  }

  /// Handles Meiro messages from the app's Firebase background callback.
  ///
  /// Initialize Firebase in that callback and pass the same configuration as
  /// [init]. This does not initialize the foreground SDK, track lifecycle events,
  /// register Firebase listeners, or replace the application's callback.
  static Future<void> handleBackgroundMessage(
    RemoteMessage message, {
    required MeiroConfiguration configuration,
    String? profileId,
    MeiroLogger? logger,
  }) async {
    if (!configuration.pushNotifications.pushEnabled ||
        !MeiroNotifications.isMeiroMessage(message)) {
      return;
    }
    WidgetsFlutterBinding.ensureInitialized();
    final profile = await _storageKey(profileId, configuration);
    final preferences = await MeiroPreferences.create(profile: profile);
    if (!preferences.hasIdentity) {
      return;
    }
    final resolvedLogger =
        logger ?? MeiroConsoleLogger(enabled: configuration.debugMode);
    final platformInfo = MeiroPlatformInfo();
    final sessionManager = MeiroSessionManager();
    final client = http.Client();
    final api = MeiroEventsApi(
      endpoint: configuration.endpoint,
      client: client,
    );
    final syncManager = MeiroSyncManager(
      api: api,
      logger: resolvedLogger,
      registrationStore: preferences,
      profile: profile,
    );
    final notifications = MeiroNotifications(
      configuration: configuration.pushNotifications,
      logger: resolvedLogger,
      httpClient: client,
      eventTracker: (type, properties) async {
        if (profileId != null && message.data['meiro_profile'] != profileId) {
          return;
        }
        if (!preferences.enabled || preferences.fcmToken == null) {
          return;
        }
        await platformInfo.warm(configuration, includeAdvertisingId: false);
        final event = MeiroEvent(
          type: type,
          properties: properties,
          timestamp: DateTime.now(),
          app: platformInfo.appInfo(configuration),
          os: platformInfo.osInfo(),
          device: platformInfo.deviceInfo(),
          firebase: MeiroFirebaseInfo(
            projectId: configuration.firebaseProjectId,
            token: preferences.fcmToken,
            isInstallationId: preferences.isFirebaseInstallationId,
          ),
          user: MeiroUserInfo(
            userId: preferences.userId,
            sessionId: sessionManager.getSessionId(),
          ),
        );
        if (syncManager.coolingDown) {
          await syncManager.savePayload(event.toPayload());
          return;
        }
        try {
          await api.sendEvent(event).timeout(_backgroundRequestTimeout);
          resolvedLogger.log('Background event ${type.id} sent');
        } catch (error, stackTrace) {
          if (error is MeiroApiException && !error.retryable) {
            await syncManager.recordRejection();
            resolvedLogger.log('Background event rejected with HTTP ${error.statusCode}');
            return;
          }
          resolvedLogger.log(
            'Background event ${type.id} send failed; saving offline',
            error,
            stackTrace,
          );
          await syncManager.savePayload(event.toPayload());
          await syncManager.deferDelivery(error);
        }
      },
    );
    try {
      await notifications.init(background: true);
      await notifications.show(message);
    } finally {
      await notifications.dispose();
      await syncManager.dispose();
      client.close();
    }
  }

  /// Internal event tracking used by notification helpers.
  static Future<void> trackInternal(
    MeiroEventType type,
    Map<String, Object?> properties,
  ) {
    return _requireImpl().trackEventInternal(type, properties);
  }

  /// Performs queued event sync.
  static Future<void> performSync() => _requireImpl().performSync();

  static Future<void> _syncProfiles(bool manual) async {
    await Future.wait(
        _profileDeliveries.values.map((delivery) => delivery.queue.sync(manual: manual)));
  }

  static Future<void> _disposeProfileDeliveries() async {
    final deliveries = _profileDeliveries.values.toList();
    _profileDeliveries.clear();
    await Future.wait(deliveries.map((delivery) => delivery.dispose()));
  }

  /// Disposes resources. Intended for tests and controlled app shutdown.
  static Future<void> dispose() async {
    if (_switchingProfile) {
      throw StateError('A backend profile change is in progress.');
    }
    _switchingProfile = true;
    final impl = _impl;
    _impl = null;
    _profiles = null;
    _activeProfile = null;
    try {
      try {
        await impl?.dispose();
      } finally {
        await _disposeProfileDeliveries();
      }
    } finally {
      _switchingProfile = false;
    }
  }

  static _MeiroSdkImpl _requireImpl() {
    if (_switchingProfile) {
      throw StateError('A backend profile change is in progress.');
    }
    final impl = _impl;
    if (impl == null) {
      throw StateError('MeiroSdk.init must be called before using the SDK');
    }
    return impl;
  }

  static const _backgroundRequestTimeout = Duration(seconds: 5);
}

class _ProfileDelivery {
  _ProfileDelivery(this.configuration, MeiroLogger logger, String? profile,
      this.preferences, this.notificationSession)
      : api = MeiroEventsApi(endpoint: configuration.endpoint) {
    queue = MeiroSyncManager(
      api: api,
      logger: logger,
      profile: profile,
      registrationStore: preferences,
      canSync: () => preferences.enabled,
    );
  }

  final MeiroConfiguration configuration;
  final MeiroPreferences preferences;
  final MeiroNotificationSession notificationSession;
  final session = MeiroSessionManager();
  final MeiroEventsApi api;
  late final MeiroSyncManager queue;

  Future<void> dispose() async {
    try {
      await queue.dispose();
    } finally {
      api.close();
    }
  }
}

class _MeiroSdkImpl with WidgetsBindingObserver {
  _MeiroSdkImpl(this.configuration, this.logger,
      {this.profile, this.profileDelivery, this.syncProfiles});

  final MeiroConfiguration configuration;
  final MeiroLogger logger;
  final String? profile;
  final _ProfileDelivery? profileDelivery;
  final Future<void> Function(bool)? syncProfiles;

  late final MeiroPreferences _preferences;
  late final MeiroSessionManager _sessionManager;
  late final MeiroPlatformInfo _platformInfo;
  MeiroEventsApi? _api;
  MeiroSyncManager? _syncManager;
  final Set<Future<void>> _pendingEvents = {};
  late final MeiroAudience _audience;
  MeiroNotifications? _notifications;
  bool _disposed = false;
  MeiroInAppMessaging? _inAppMessaging;

  bool _enabled = true;
  AppLifecycleState? _lastLifecycleState;

  String get userId => _preferences.userId;
  String get sessionId => _sessionManager.getSessionId();
  MeiroAudience get audience => _audience;
  MeiroInAppMessaging? get inAppMessaging => _inAppMessaging;

  Future<void> init() async {
    _preferences = profileDelivery?.preferences ??
        await MeiroPreferences.create(profile: profile);
    if (profileDelivery == null && configuration.initiallyEnabled != null) {
      await _preferences.setEnabled(configuration.initiallyEnabled!);
    }
    await _preferences.ensureIdentity();
    _enabled = _preferences.enabled;
    _sessionManager = MeiroSessionManager();
    _platformInfo = MeiroPlatformInfo();
    final api = profileDelivery?.api ??
        MeiroEventsApi(endpoint: configuration.endpoint);
    _api = api;
    final syncManager = profileDelivery?.queue ??
        MeiroSyncManager(
          api: api,
          logger: logger,
          profile: profile,
          registrationStore: _preferences,
          canSync: () => _enabled && !_disposed,
        );
    _syncManager = syncManager;
    _audience = MeiroAudienceImpl(userIdProvider: () => userId);
    var receivedToken = false;
    final notifications = MeiroNotifications(
      configuration: configuration.pushNotifications,
      logger: logger,
      session: profileDelivery?.notificationSession,
      eventTracker: trackEventInternal,
      tokenUpdated: (token) {
        if (token.trim().isNotEmpty) receivedToken = true;
        return setFcmToken(token);
      },
    );
    _notifications = notifications;

    await _platformInfo.warm(configuration, includeAdvertisingId: _enabled);
    if (configuration.inAppMessagingEnabled) {
      _inAppMessaging = MeiroInAppMessaging(
        store: MeiroInAppStore(
          endpoint: configuration.endpoint,
          preferences: await SharedPreferences.getInstance(),
          client: http.Client(),
        ),
        configuration: configuration,
        appVersion: _platformInfo.appInfo(configuration).version,
        userId: () => userId,
        sessionId: () => sessionId,
        emit: (type, properties, messageUserId, messageSessionId) =>
            trackEventInternal(
          type,
          properties,
          MeiroUserInfo(userId: messageUserId, sessionId: messageSessionId),
        ),
        logger: logger,
      );
      _inAppMessaging!.setEnabled(_enabled);
    }
    if (profileDelivery == null) {
      await syncManager.init();
    }

    WidgetsBinding.instance.addObserver(this);
    if (configuration.automaticTrackingOptions.lifecycleEventsTracking) {
      await _trackAppInstalledIfNecessary();
    }

    await notifications.init();
    // Only fall back to the cached registration if Firebase supplied none.
    if (profileDelivery != null &&
        configuration.pushNotifications.pushEnabled &&
        !receivedToken &&
        _preferences.fcmToken != null) {
      await trackEventInternal(MeiroEventType.fcmTokenRegistered);
    }
    if (profileDelivery == null) {
      syncManager.startDelivery();
      await syncManager.sync();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_inAppMessaging != null) unawaited(_inAppMessaging!.start());
    });
  }

  Future<void> dispose() async {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    await _notifications?.dispose();
    _inAppMessaging?.dispose();
    _inAppMessaging = null;
    try {
      await Future.wait(_pendingEvents.toList());
    } catch (error, stackTrace) {
      logger.log(
        'An event could not be saved before shutdown',
        error,
        stackTrace,
      );
    } finally {
      if (profileDelivery == null) {
        await _syncManager?.dispose();
        _api?.close();
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_lastLifecycleState == state) {
      return;
    }
    _lastLifecycleState = state;
    switch (state) {
      case AppLifecycleState.resumed:
        _sessionManager.appForegrounded();
        if (configuration.automaticTrackingOptions.lifecycleEventsTracking) {
          unawaited(trackEventInternal(MeiroEventType.appForeground));
        }
        unawaited(performSync(manual: false));
        if (_inAppMessaging != null) unawaited(_inAppMessaging!.foreground());
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _sessionManager.appBackgrounded();
        _inAppMessaging?.background();
        if (configuration.automaticTrackingOptions.lifecycleEventsTracking) {
          unawaited(trackEventInternal(MeiroEventType.appBackground));
        }
        break;
    }
  }

  @override
  Future<bool> didPopRoute() async => _inAppMessaging?.dismissOnBack() ?? false;

  Future<void> setEnabled(bool enabled) async {
    final enabling = !_enabled && enabled;
    final shouldUpdateToken = enabling && _preferences.fcmToken != null;
    _enabled = enabled;
    await _preferences.setEnabled(enabled);
    final options = configuration.automaticTrackingOptions;
    if (enabling && options.adIdTracking) {
      await _platformInfo.resolveAdId(
          requestTrackingAuthorization: options.requestTrackingAuthorization);
      if (!_enabled) return;
    }
    _inAppMessaging?.setEnabled(enabled);
    if (enabled && configuration.automaticTrackingOptions.lifecycleEventsTracking) {
      await _trackAppInstalledIfNecessary();
    }
    if (enabled) await performSync(manual: false);
    if (shouldUpdateToken) {
      await trackEventInternal(MeiroEventType.fcmTokenRegistered);
    }
  }

  Future<void> trackCustomEvent(Map<String, Object?> properties) {
    _inAppMessaging?.trackEvent(properties);
    return trackEventInternal(MeiroEventType.custom, properties);
  }

  Future<void> resetIdentity() async {
    if (!_enabled) {
      return;
    }
    await _preferences.resetIdentity();
    _sessionManager.clear();
    _inAppMessaging?.reset();
  }

  Future<void> trackLinkClick(Uri url) {
    return trackEventInternal(MeiroEventType.linkClick, <String, Object?>{
      'url': url.toString(),
    });
  }

  Future<void> trackScreenView(String name, Map<String, Object?> properties) {
    _inAppMessaging?.trackScreen(name);
    return trackEventInternal(MeiroEventType.screenView, <String, Object?>{
      ...properties,
      'name': name,
    });
  }

  Future<void> setFcmToken(String token) =>
      _setPushRegistration(token, installationId: false);

  Future<void> setFirebaseInstallationId(String installationId) {
    if (installationId.trim().isEmpty) {
      throw ArgumentError('The Firebase installation ID must not be blank.');
    }
    return _setPushRegistration(installationId, installationId: true);
  }

  Future<void> retryPushRegistration() async {
    if (!_enabled || _preferences.fcmToken == null) return;
    await _preferences.forgetRegistration();
    await trackEventInternal(MeiroEventType.fcmTokenRegistered);
  }

  Future<void> clearFcmToken() async {
    await _preferences.clearFcmToken();
    if (profileDelivery == null) await _preferences.forgetRegistration();
    for (final delivery in MeiroSdk._profileDeliveries.values) {
      await delivery.preferences.forgetRegistration();
    }
  }

  Future<void> _setPushRegistration(
    String value, {
    required bool installationId,
  }) async {
    if (value.trim().isEmpty) return;
    await _preferences.setPushRegistration(
      value,
      installationId: installationId,
    );
    if (_enabled) {
      await trackEventInternal(MeiroEventType.fcmTokenRegistered);
    }
  }

  Future<void> showRemoteMessage(RemoteMessage message) {
    return _notifications!.show(message);
  }

  Future<void> performSync({bool manual = true}) async {
    if (!_enabled || _disposed) return;
    if (syncProfiles != null) {
      await syncProfiles!(manual);
    } else {
      await _syncManager?.sync(manual: manual);
    }
  }

  Future<void> trackEventInternal(
    MeiroEventType type, [
    Map<String, Object?> properties = const <String, Object?>{},
    MeiroUserInfo? messageUserInfo,
  ]) {
    if (_disposed ||
        !_enabled ||
        (type == MeiroEventType.fcmTokenRegistered &&
            _preferences.fcmToken == null)) {
      return Future.value();
    }
    final pending = _sendEvent(type, properties, messageUserInfo);
    _pendingEvents.add(pending);
    return pending.whenComplete(() => _pendingEvents.remove(pending));
  }

  Future<void> _sendEvent(
    MeiroEventType type,
    Map<String, Object?> properties,
    MeiroUserInfo? messageUserInfo,
  ) async {
    var target = profileDelivery;
    if (target != null &&
        (type == MeiroEventType.fcmMessageReceived ||
            type == MeiroEventType.fcmMessageClick)) {
      target = MeiroSdk._profileDeliveries[properties['meiro_profile']];
      if (target == null ||
          !target.configuration.pushNotifications.pushEnabled ||
          !target.preferences.hasIdentity ||
          !target.preferences.enabled) {
        return;
      }
    }
    final destination = target?.configuration ?? configuration;
    final preferences = target?.preferences ?? _preferences;
    if ((type == MeiroEventType.fcmMessageReceived ||
            type == MeiroEventType.fcmMessageClick) &&
        preferences.fcmToken == null) {
      return;
    }
    final session =
        target == profileDelivery ? _sessionManager : target!.session;
    final event = MeiroEvent(
      type: type,
      properties: properties,
      timestamp: DateTime.now(),
      app: _platformInfo.appInfo(destination),
      os: _platformInfo.osInfo(),
      device: _platformInfo.deviceInfo(),
      firebase: MeiroFirebaseInfo(
        projectId: destination.firebaseProjectId,
        token: preferences.fcmToken,
        isInstallationId: preferences.isFirebaseInstallationId,
      ),
      user: messageUserInfo ??
          MeiroUserInfo(
              userId: preferences.userId, sessionId: session.getSessionId()),
    );

    final queue = target?.queue ?? _syncManager!;
    final payload = event.toPayload();
    final registration = type == MeiroEventType.fcmTokenRegistered;
    if (registration && preferences.hasRegistrationOutcome(payload)) return;
    await queue.savePayload(payload);
    _forward(destination, type, payload);
    if (!registration) session.eventSent();
    await queue.syncAfterInsert();
  }

  void _forward(MeiroConfiguration destination, MeiroEventType type,
      Map<String, Object?> payload) {
    final settings = destination.eventForwarding;
    if (!_enabled || settings == null || settings.excludedEventTypes.contains(type.id)) return;
    try {
      final properties = (jsonDecode(jsonEncode(payload['event_data'] ?? {})) as Map)
          .cast<String, Object?>();
      final custom = type == MeiroEventType.custom;
      final value = properties[settings.customEventNameKey];
      final name = custom && value is String && value.isNotEmpty ? value : type.id;
      if (custom && settings.excludedCustomEventNames.contains(name)) return;
      settings.forward('${settings.eventNamePrefix}$name', properties);
    } catch (_) {
      logger.log('Event forwarding failed');
    }
  }

  Future<void> _trackAppInstalledIfNecessary() async {
    if (!_enabled || !_preferences.freshInstall) {
      return;
    }
    await trackEventInternal(MeiroEventType.appInstalled);
    _preferences.freshInstall = false;
  }
}
