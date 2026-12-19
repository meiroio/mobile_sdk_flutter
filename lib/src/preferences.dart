import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// Persistent SDK preference storage.
class MeiroPreferences {
  /// Creates preference storage.
  MeiroPreferences(
    this._sharedPreferences, {
    Uuid uuid = const Uuid(),
    String? profile,
  })  : _uuid = uuid,
        _profile = profile;

  final SharedPreferences _sharedPreferences;
  final Uuid _uuid;
  final String? _profile;

  /// Loads SharedPreferences and returns SDK preference storage.
  static Future<MeiroPreferences> create({String? profile}) async {
    final preferences = await SharedPreferences.getInstance();
    // Firebase background callbacks run in another isolate with its own cache.
    await preferences.reload();
    return MeiroPreferences(preferences, profile: profile);
  }

  /// Whether the foreground SDK has already established an identity.
  bool get hasIdentity => _sharedPreferences.containsKey(_userIdKey);

  /// Persists the identity before a background callback can use it.
  Future<void> ensureIdentity() async {
    if (!hasIdentity) {
      await _sharedPreferences.setString(_userIdKey, _uuid.v4());
    }
  }

  /// Persisted event tracking consent, shared with background callbacks.
  bool get enabled => _sharedPreferences.getBool(_enabledKey) ?? true;

  /// Updates event tracking consent.
  Future<void> setEnabled(bool enabled) async {
    await _sharedPreferences.setBool(_enabledKey, enabled);
  }

  /// Current anonymous user id.
  String get userId {
    final existing = _sharedPreferences.getString(_userIdKey);
    if (existing != null) {
      return existing;
    }
    final generated = _uuid.v4();
    _sharedPreferences.setString(_userIdKey, generated);
    return generated;
  }

  /// Firebase registration token.
  String? get fcmToken {
    final value = _sharedPreferences.getString(_fcmTokenKey);
    return value == null || value.trim().isEmpty ? null : value;
  }

  /// Whether the saved token identifies a Firebase installation.
  bool get isFirebaseInstallationId =>
      fcmToken != null &&
      _sharedPreferences.getString(_firebaseInstallationIdKey) == fcmToken;

  /// Saves only usable registrations and returns whether the value changed.
  Future<bool> setPushRegistration(
    String value, {
    required bool installationId,
  }) async {
    if (value.trim().isEmpty ||
        (fcmToken == value && isFirebaseInstallationId == installationId)) {
      return false;
    }
    if (installationId) {
      await _sharedPreferences.setString(_firebaseInstallationIdKey, value);
    } else {
      await _sharedPreferences.remove(_firebaseInstallationIdKey);
    }
    await _sharedPreferences.setString(_fcmTokenKey, value);
    return true;
  }

  /// Forgets the token and its registration type.
  Future<void> clearFcmToken() async {
    await _sharedPreferences.remove(_fcmTokenKey);
    await _sharedPreferences.remove(_firebaseInstallationIdKey);
  }

  /// Identifies a registration within this backend queue.
  String registrationKey(Map<String, Object?> event) {
    final firebase = event['firebase'] as Map;
    return _uuid.v5(
        Namespace.url.value,
        jsonEncode([
          event['user_id'],
          firebase['registration_token'],
          firebase['registration_type'],
        ]));
  }

  /// A queued registration can outlive a token clear, rotation or identity reset.
  bool isCurrentRegistration(Map<String, Object?> event) {
    final firebase = event['firebase'];
    return hasIdentity &&
        event['user_id'] == userId &&
        firebase is Map &&
        fcmToken != null &&
        firebase['registration_token'] == fcmToken &&
        firebase['registration_type'] ==
            (isFirebaseInstallationId ? 'fid' : null);
  }

  /// Success and permanent rejection both suppress automatic resubmission.
  bool hasRegistrationOutcome(Map<String, Object?> event) =>
      _sharedPreferences.getString(_profileKey('io.meiro.sdk.registration')) ==
      registrationKey(event);

  /// Remember only a fingerprint for this profile, never a rejected payload.
  Future<void> recordRegistrationOutcome(Map<String, Object?> event) async {
    if (!isCurrentRegistration(event)) return;
    await _sharedPreferences.setString(
        _profileKey('io.meiro.sdk.registration'), registrationKey(event));
  }

  /// Allows a cleared token to register again.
  Future<void> forgetRegistration() async {
    await _sharedPreferences.remove(_profileKey('io.meiro.sdk.registration'));
  }

  /// Background Firebase callbacks update retry deadlines in another isolate.
  Future<void> refreshDeliveryState() => _sharedPreferences.reload();

  /// Retry state belongs to this queue, including after process restart.
  ({int attempt, int due, int server}) get retry {
    final raw = _sharedPreferences.getStringList(_profileKey('io.meiro.sdk.retry'));
    if (raw == null) return (attempt: 0, due: 0, server: 0);
    return (attempt: int.parse(raw[0]), due: int.parse(raw[1]), server: int.parse(raw[2]));
  }

  /// Persist the backoff and the independent server deadline together.
  Future<void> setRetry(int attempt, int due, int server) async {
    final key = _profileKey('io.meiro.sdk.retry');
    if (attempt == 0) {
      await _sharedPreferences.remove(key);
    } else {
      await _sharedPreferences.setStringList(key, ['$attempt', '$due', '$server']);
    }
  }

  /// Whether this is the first launch after install.
  bool get freshInstall => _sharedPreferences.getBool(_freshInstallKey) ?? true;

  set freshInstall(bool value) {
    _sharedPreferences.setBool(_freshInstallKey, value);
  }

  /// Resets anonymous identity.
  Future<void> resetIdentity() async {
    await _sharedPreferences.setString(_userIdKey, _uuid.v4());
  }

  String get _userIdKey => _profileKey('io.meiro.sdk.user_uuid');
  String get _freshInstallKey => _profileKey('io.meiro.sdk.fresh_install');

  String _profileKey(String key) => _profile == null ? key : '$key.$_profile';
  static const _fcmTokenKey = 'io.meiro.sdk.fcm_token';
  static const _firebaseInstallationIdKey = 'io.meiro.sdk.fcm_installation_id';
  static const _enabledKey = 'io.meiro.sdk.enabled';
}
