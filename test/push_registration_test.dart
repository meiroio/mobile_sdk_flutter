import 'package:flutter_test/flutter_test.dart';
import 'package:meiro_sdk/src/event.dart';
import 'package:meiro_sdk/src/preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'ignores a blank token and preserves an existing registration',
    () async {
      final preferences = await MeiroPreferences.create();
      expect(
        await preferences.setPushRegistration('', installationId: false),
        isFalse,
      );
      expect(preferences.fcmToken, isNull);
      expect(
        await preferences.setPushRegistration('valid', installationId: false),
        isTrue,
      );
      expect(
        await preferences.setPushRegistration(' \t', installationId: false),
        isFalse,
      );
      expect(preferences.fcmToken, 'valid');
      expect(preferences.isFirebaseInstallationId, isFalse);
    },
  );

  test('treats a cached blank as absent', () async {
    SharedPreferences.setMockInitialValues({'io.meiro.sdk.fcm_token': ' \t'});
    expect((await MeiroPreferences.create()).fcmToken, isNull);
  });

  test(
    'identifies FID reports and clears the registration kind with the token',
    () async {
      final preferences = await MeiroPreferences.create();
      await preferences.setPushRegistration(
        'installation',
        installationId: true,
      );
      expect(
        MeiroFirebaseInfo(
          projectId: 'project',
          token: preferences.fcmToken,
          isInstallationId: preferences.isFirebaseInstallationId,
        ).toJson(),
        {
          'project_id': 'project',
          'registration_token': 'installation',
          'registration_type': 'fid',
        },
      );
      await preferences.clearFcmToken();
      expect(preferences.fcmToken, isNull);
      expect(preferences.isFirebaseInstallationId, isFalse);
    },
  );

  test(
    'profiles keep separate identities and share installation consent',
    () async {
      final first = await MeiroPreferences.create(profile: 'first');
      final second = await MeiroPreferences.create(profile: 'second');
      await first.ensureIdentity();
      await second.ensureIdentity();
      expect(first.userId, isNot(second.userId));
      await first.setEnabled(false);
      expect(second.enabled, isFalse);
      await first.setPushRegistration('valid', installationId: false);
      expect(second.fcmToken, 'valid');
    },
  );
}
