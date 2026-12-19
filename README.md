# Meiro Flutter SDK

Meiro Flutter SDK collects mobile events from Flutter applications and sends them to Meiro Data Platform.

The SDK supports Android and iOS.

## Installation

Add the package to your app:

```yaml
dependencies:
  meiro_sdk:
    git:
      url: https://github.com/meiroio/mobile_sdk_flutter.git
```

The repository is currently private and `publish_to` is disabled.

### iOS setup

By default the SDK shows the iOS App Tracking Transparency prompt to resolve the
advertising ID. Adding a usage description to `ios/Runner/Info.plist` is
**mandatory**; iOS terminates the app during `MeiroSdk.init` without it:

```xml
<key>NSUserTrackingUsageDescription</key>
<string>Explain why your app uses the advertising identifier.</string>
```

Apple reviews this text and users see it in the prompt. If you do not want the
SDK to show the prompt, see [Advertising ID](#advertising-id).

## Getting Started

Initialize the SDK before `runApp`:

```dart
import 'package:flutter/material.dart';
import 'package:meiro_sdk/meiro_sdk.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await MeiroSdk.init(
    configuration: MeiroConfiguration(
      endpoint: Uri.parse('https://my.meiro.endpoint/'),
      appId: 'your-app-id',
      firebaseProjectId: 'your-firebase-project-id',
      debugMode: true,
    ),
  );

  runApp(const App());
}
```

## Configuration

```dart
MeiroConfiguration(
  endpoint: Uri.parse('https://my.meiro.endpoint/'),
  appId: 'your-app-id',
  debugMode: false,
  language: 'en',
  firebaseProjectId: 'firebase-project-id',
  automaticTrackingOptions: const MeiroAutomaticTrackingOptions(
    screenViewTracking: true,
    lifecycleEventsTracking: true,
    adIdTracking: true,
    requestTrackingAuthorization: true,
  ),
  pushNotifications: const MeiroPushNotificationsConfiguration(
    pushEnabled: true,
    channelId: 'meiro_notifications',
    channelName: 'Meiro',
    channelDescription: 'Notifications',
    androidSmallIcon: '@mipmap/ic_launcher',
  ),
)
```

## Event Tracking

```dart
await MeiroSdk.trackCustomEvent({
  'name': 'App opened',
  'product_id': '123',
});

await MeiroSdk.trackLinkClick(Uri.parse('https://example.com'));

await MeiroSdk.trackScreenView(
  'product_detail',
  properties: {'product_id': '123'},
);
```

The SDK automatically attaches app, OS, device, Firebase, user, and session metadata.

## Screen Tracking

For Flutter navigation, add `MeiroNavigatorObserver`:

```dart
MaterialApp(
  navigatorObservers: [MeiroNavigatorObserver()],
  routes: {
    '/': (_) => const HomeScreen(),
    '/details': (_) => const DetailsScreen(),
  },
)
```

The default observer uses `route.settings.name` as the screen name. For custom routers, provide a custom resolver or call `MeiroSdk.trackScreenView` manually.

## Push Messaging

The SDK integrates with `firebase_messaging` and `flutter_local_notifications`.

When `endpoint` is a Pipes `/collect/:sourceSlug` URL, the SDK automatically
sends Mobile Push reports to `/api/channels/push/events` on the same host.

When `pushEnabled` is true:

- FCM token refreshes are passed to `MeiroSdk.setFcmToken`.
- Meiro foreground messages are displayed locally.
- `fcm_message_received` and `fcm_message_click` events are tracked.
- Click actions support `app`, `browser`, and `deeplink`.

The SDK does not request notification permissions. Your app must request permissions on Android 13+ and iOS.

### Background and closed-app notifications

Register a Firebase background callback before `runApp`. Initialize Firebase
there and pass the same Meiro configuration used by your foreground app:

```dart
@pragma('vm:entry-point')
Future<void> firebaseBackgroundMessage(RemoteMessage message) async {
  await Firebase.initializeApp();
  await MeiroSdk.handleBackgroundMessage(
    message,
    configuration: meiroConfiguration,
  );
}

// In main(), after Firebase.initializeApp() and before runApp():
FirebaseMessaging.onBackgroundMessage(firebaseBackgroundMessage);
```

Import `firebase_core` and `firebase_messaging` in the app. Define
`meiroConfiguration` as a top-level constant, getter, or function result that
can be recreated in the background isolate, not a value assigned only in
`main()`. Use the same Firebase initialization options in both entry points.
Do not call `MeiroSdk.init` in this background callback.

If your app already has a Firebase background callback, call
`MeiroSdk.handleBackgroundMessage` from it instead of registering another one.
Non-Meiro messages are ignored. The SDK displays data-only messages, reports
receipt using the stored user ID and FCM token, and queues failed reports for
the next foreground sync. Messages with a Firebase notification payload are
not displayed a second time. Local notification taps are also reported when
they start the app from a closed state.

The SDK must have been initialized once in the foreground. Tracking disabled
with `MeiroSdk.setEnabled(false)` remains disabled across restarts and background
callbacks; it does not disable notification display. Set `pushEnabled: false`
to disable Meiro push handling. Android Force stop blocks delivery until the
user manually opens the app again. iOS background delivery depends on the app's
capabilities and APNs configuration and is not guaranteed.

For custom FCM handling, check messages with:

```dart
if (MeiroNotifications.isMeiroMessage(message)) {
  await MeiroSdk.showRemoteMessage(message);
}
```

## In-app Messaging

Use a complete Pipes `/collect/<source>` URL and enable in-app messaging. Give
the SDK the same navigator key used by your app so it can show modals, sticky
banners, and full-screen stories:

```dart
final navigatorKey = GlobalKey<NavigatorState>();

await MeiroSdk.init(configuration: MeiroConfiguration(
  endpoint: Uri.parse('https://pipes.example.com/collect/mobile'),
  appId: 'your-app-id',
  inAppMessagingEnabled: true,
  navigatorKey: navigatorKey,
));

MaterialApp(
  navigatorKey: navigatorKey,
  navigatorObservers: [MeiroNavigatorObserver()],
  home: Column(children: [
    MeiroInAppMessageView(
      placement: 'home_promotion',
      messaging: MeiroSdk.inAppMessaging,
    ),
    MeiroInAppMessageView(
      placement: 'home_stories',
      messaging: MeiroSdk.inAppMessaging,
    ),
  ]),
);

await MeiroSdk.trackCustomEvent({'name': 'show_offer'});
MeiroSdk.inAppMessaging?.pause();
MeiroSdk.inAppMessaging?.resume();
```

Place inline containers before sending their trigger. Report every screen change
through `MeiroNavigatorObserver` or `MeiroSdk.trackScreenView`. Flutter supports
v2 HTML, image, survey, sticky, inline, and story messages. It uses the same
Pipes configuration and frequency policy as the native SDKs; a new display
requires an online admission check. Apply Mobile SDK source template
`2026-09-22.1` or later so Pipes accepts in-app and story event types. Set
`onDiagnostic` on `MeiroSdk.inAppMessaging` to inspect delivery failures while
testing.

Messages with **Native** content use Flutter widgets and no WebView. They need no
extra setup.

Authored HTML can call `MeiroInApp.close()` to dismiss a message,
`MeiroInApp.navigate(url)` to open an HTTPS URL or app deep link, and
`MeiroInApp.getProfile()` to fetch the current profile. Call
`MeiroInApp.completeAction()` after a sticky banner action succeeds; it closes
the sticky banner but does not close a modal or inline message. A button with
`data-mpt-close` also dismisses its message. Clicks and form submissions are
tracked automatically; they do not by themselves dismiss a message.

## V1 Audience API

```dart
final result = await MeiroSdk.audience.wbs(
  instanceUrl: Uri.parse('https://cdp.client-instance.meiro.app'),
  segment: 42,
  parameters: {'category_id': '1305'},
);

print(result.returnedAttributes);
print(result.data);
```

## V2 Profile API

Create a Profile API endpoint in V2 Pipes that allows the `mobile_user_id`
identifier type. Pass its complete endpoint URL and use the SDK user ID for the
lookup:

```dart
import 'package:meiro_sdk/meiro_sdk.dart';

final profileApi = MeiroProfile(
  endpoint: Uri.parse(
    'https://pipes.example.com/profile-api/mobile-app',
  ),
  apiKey: 'optional-profile-api-key',
);

final profile = await profileApi.getProfile(
  identifierValue: MeiroSdk.userId,
);

print(profile.profileId);
print(profile.attributes);
print(profile.audiences);
```

Profile API keys embedded in a mobile application can be extracted. Use a
backend proxy when the returned profile data requires real authorization.

## Startup consent and forwarding

Set `initiallyEnabled: false` in MeiroConfiguration to start without sending events or forwarding them. Omit it to restore saved consent. All profiles share consent. Use `await MeiroSdk.setEnabled(true)` after consent.

Configure `eventForwarding: MeiroEventForwarding(forward: (name, properties) { /* call another SDK */ })` for foreground events. The callback receives a copy of the event properties, once at enqueue time. Filter with `excludedEventTypes` and `excludedCustomEventNames`. Set `eventNamePrefix` or `customEventNameKey` to customize names.

## Offline Support

Foreground events enter the destination's SQLite queue before delivery. Transient failures retry after 30 seconds, doubling up to one hour. Retry deadlines survive restarts. Explicit performSync can bypass local backoff but always honors Retry-After. Only the original destination can drain a queue.

On upgrade, unlabelled queues and identities stay untouched by default. To retain them, call `MeiroSdk.init(configuration: original, adoptLegacyStorage: true)` on the first launch with the verified original backend. A destination that already has separate storage cannot adopt the old queue. To switch to named profiles, pass `legacyProfile` to initProfiles with the original backend's profile ID. It inherits the identity and queue. A conflicting assignment is rejected.

## Advertising ID

When `adIdTracking` is enabled, the SDK attempts to resolve the advertising ID using the `advertising_id` plugin.

Apps are responsible for platform policy and permission requirements:

- Android apps using advertising ID must satisfy Google Play AD_ID declaration requirements.
- iOS apps must obtain App Tracking Transparency authorization before the IDFA can be returned.

By default the SDK shows the iOS tracking prompt during `MeiroSdk.init`, which
requires `NSUserTrackingUsageDescription` in `ios/Runner/Info.plist` (see
[iOS setup](#ios-setup)). iOS terminates apps that request tracking
authorization without it.

To show the prompt yourself instead, for example with the
`app_tracking_transparency` package at a moment that suits your onboarding,
disable `requestTrackingAuthorization`:

```dart
automaticTrackingOptions: const MeiroAutomaticTrackingOptions(
  adIdTracking: true,
  requestTrackingAuthorization: false,
),
```

The SDK then only reads the IDFA if the app obtained authorization before
`MeiroSdk.init`. It reads the IDFA once per launch, so authorization granted
after `init` takes effect from the next app launch. Apps that never use the
advertising ID can set `adIdTracking: false` and omit the usage description.
The option has no effect on Android.

## Development

Expected checks:

```sh
flutter pub get
flutter analyze
flutter test
```

## Backend profiles

Use MeiroSdk.initProfiles with a map of profile IDs to MeiroConfiguration objects and an activeProfile ID. Await MeiroSdk.activateProfile to switch. Each profile has its own identity and offline queue. Pending events drain for both active and inactive profiles, only to the backend that created them. For an existing unlabelled single-backend queue, follow the explicit adoption instructions above before first initialization.

For named profiles, include the owning profile ID as `meiro_profile` in the push data. Receipts and clicks use that profile’s saved identity and queue. Missing or unknown owners skip tracking. After success or permanent rejection, automatic submission stops for the same user, token and registration type. Call `MeiroSdk.retryPushRegistration()` to explicitly retry.

If the app handles Firebase messages in a background isolate, pass the matching configuration and profileId to MeiroSdk.handleBackgroundMessage. Enable usesFirebaseInstallationId in the push configuration and call MeiroSdk.setFirebaseInstallationId when Firebase registers the app by installation ID, or use MeiroSdk.setFcmToken for a legacy FCM token. MeiroSdk.clearFcmToken clears the stored token and invalidates pending registrations. After resetting identity, supply the token or installation ID again to register the new identity.

Event collection endpoints require HTTPS. Local loopback endpoints can use HTTP for testing.

## Shared push tests

Use the [shared acceptance checks](https://github.com/meiroio/mobile_sdk_android/blob/main/SHARED_RELEASE.md#acceptance-checks)
for registration, token rotation, clearing, profile switching, identity reset and offline recovery.

### Offline queue controls

Use `MeiroSdk.retryPushRegistration()` to resend the active profile's saved token or Firebase installation ID when tracking is enabled.
`MeiroSdk.getQueueStatus()` returns pending, rejected and expired counts for that profile.
On sync, events older than 24 hours expire. The SDK keeps only the outcome of rejected and expired rows.
`MeiroSdk.discardRetainedEvents()` removes these rows and returns their count. Pending events stay in the queue.
Queued registrations, receipts and taps are skipped if their token or user is no longer current.
