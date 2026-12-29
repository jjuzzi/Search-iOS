#!/bin/bash
# Run on an ephemeral macOS runner. Use a fresh simulator, never an existing phone.
set -euo pipefail
cd "$(dirname "$0")/.."

runtime="$(xcrun simctl list devices available -j | python3 -c '
import json,sys
devices = json.load(sys.stdin)["devices"]
print(next(k for k in sorted(devices) if ".iOS-27-" in k
           and any(d["name"] == "iPhone 18 Pro Max" for d in devices[k])))
')"
sim="$(xcrun simctl create SearchSmoke com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro-Max "$runtime")"
trap 'xcrun simctl delete "$sim" || true' EXIT
echo "Testing iPhone 18 Pro Max on $runtime"
xcrun simctl boot "$sim"
xcodebuild -project Search.xcodeproj -scheme Search -configuration Release \
    -destination "platform=iOS Simulator,id=$sim" \
    -derivedDataPath "$PWD/build/Simulator" -quiet build

xcrun simctl bootstatus "$sim" -b
xcrun simctl install "$sim" build/Simulator/Build/Products/Release-iphonesimulator/Search.app
app=com.jjuzzi.search
launch() {
    local state="$1" result pid
    shift
    result="$(xcrun simctl launch "$sim" "$app" "$@")"
    pid="${result##*: }"
    echo "$result ($state)"
    [[ "$pid" =~ ^[0-9]+$ ]]
    sleep 10
    kill -0 "$pid"
    xcrun simctl io "$sim" screenshot "build/$state.png"
    xcrun simctl terminate "$sim" "$app"
}
launch Welcome
# Exercise the path after onboarding with a previous sync preference on.
launch Browser -welcomed YES -sync YES
