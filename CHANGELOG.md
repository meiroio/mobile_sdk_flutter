# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/), and this project adheres to
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

- Start story playback after the player is ready.
- Suppress repeated permanent registration failures and respect retry deadlines set by background delivery.

- Scope notification IDs and taps to their profile and respect the receiving profile’s advertising ID setting.

- Require an explicit original backend to adopt unlabelled identities and queues on upgrade.

- Resolve the advertising ID when consent is granted after startup.
- Retain only a redacted outcome for permanent background notification rejections.

- Apply startup consent before tracking, isolate backend queues and support legacy profile adoption.
- Add event forwarding, scheduled retry with server cooldowns and the shared in-app renderer.
- Skip stale notification receipts and taps after a token or identity change.
- Add registration retry, queue counts and cleanup of rejected and expired outcomes.

- Resolve the Firebase token before replaying offline registrations on restart.
- Avoid duplicate push registrations during startup and prevent profile switches from replaying notification taps.
- Remove obsolete push tokens from offline events and send duplicate pending registrations only once per sync.
- Skip obsolete queued registrations and allow the same Firebase token or installation ID to register a new identity.
- Ignore blank Firebase push tokens and keep any valid token already saved.
- Allow app integrations to supply a Firebase Installation ID for push registration.
- Add named backend profiles with separate identities and offline queues.
- Require HTTPS for event endpoints, with a loopback exception for local tests.

## Unreleased

### Added

- Pipes v2 in-app messaging for HTML, images, surveys, sticky banners, inline placements, and stories on Android and iOS.
- Native in-app content: image, text, button, and spacer blocks drawn with Flutter widgets and no WebView, in modal, sticky,
  and inline formats.
- Shared frequency admission, profile targeting, installation caps, and interaction reporting.
- `MeiroAutomaticTrackingOptions.requestTrackingAuthorization` (default `true`). Set it to `false` to show the iOS App
  Tracking Transparency prompt from your app instead of during `MeiroSdk.init`.
- README documents the mandatory `NSUserTrackingUsageDescription` key for iOS apps that use the default.

### Fixed

- Apps without Firebase configured no longer crash during `MeiroSdk.init` when push is disabled.
- Avoid duplicate push click reports when a notification opens the app from a closed state.

## [0.1.0-stage] - 2026-06-02

### Added

- Initial Flutter SDK implementation.
- Event collection compatible with the Meiro mobile event endpoint.
- Persistent anonymous identity, session management, app lifecycle events, screen tracking observer, and link/custom events.
- Offline event queue with 24-hour retention and connectivity-triggered sync.
- Firebase Cloud Messaging token tracking and Meiro notification receive/click handling.
- Audience WBS API client.
