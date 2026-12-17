set -eu
node testing/playground.mjs &
server=$!
trap 'kill "$server"' EXIT
curl -fsS --retry 10 --retry-connrefused http://127.0.0.1:8787/__step
device=$1
if [ "$device" = android ]; then
  adb reverse tcp:8787 tcp:8787
  device=$(adb get-serialno)
fi
cd example
flutter test integration_test/playground_test.dart -d "$device"
