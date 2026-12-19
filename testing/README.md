# SDK playground

Run `node testing/playground.mjs` from the SDK root. In example/ run `flutter run -t lib/playground.dart`. On Android first run `adb reverse tcp:8787 tcp:8787`. The usual example entry point remains separate.

Use a fresh install and one device at a time. Select **Run shared checks**. The app enables tracking, changes the active profile and resets its test identity. Only synthetic tokens and local loopback endpoints belong in these checks.

The server checks tracking consent, registration, blank token handling, token clearing after a failed registration, HTTP 400, 503 and 429 handling, profile routing and identity reset. Wait for **passed**. A retry can take several minutes. On failure check the last phase in the terminal. The test does not send an actual push through Firebase or APNs.

Update the server from [mobile_sdk_testing](https://github.com/meiroio/mobile_sdk_testing) with its sync script. Keep the four copies identical.

## Survey, frequency cap and story checks

Start a fresh local mock and a fresh app session. Enable tracking on one profile.
Select **Survey / cap**, choose **Demo**, submit and dismiss. Select **Survey / cap**
again. The session limit of one should show **Session cap reached** instead of
the survey. Dismiss it, select **Stories**, then tap **Demo story**. Check
`curl http://127.0.0.1:8787/__interactions` for `survey`, `answer`, `cap`, `open`
`view` and `complete`, without `failed`. Stay on the same backend and identity for all steps.
