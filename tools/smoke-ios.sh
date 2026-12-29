#!/bin/bash
# Run on an ephemeral macOS runner. Use a fresh simulator, never an existing phone.
set -euo pipefail
cd "$(dirname "$0")/.."

# Use the latest installed Pro Max runtime the selected Xcode supports.
sdk="$(xcrun --sdk iphonesimulator --show-sdk-version)"
pair="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
def version(s):
    return tuple(map(int, s.split(".")))
available = json.load(sys.stdin)["devices"]
pairs = []
for runtime, devices in available.items():
    if ".iOS-" not in runtime:
        continue
    v = version(runtime.split(".iOS-")[1].replace("-", "."))
    if v > version(sys.argv[1]):
        continue
    for device in devices:
        if device["name"].endswith("Pro Max") and device["name"].startswith("iPhone "):
            pairs.append((v, device["name"], runtime, device["deviceTypeIdentifier"]))
if not pairs:
    sys.exit("No compatible iPhone Pro Max simulator runtime installed.")
print(*max(pairs)[2:])
' "$sdk")"
read -r runtime model <<< "$pair"
sim="$(xcrun simctl create SearchSmoke "$model" "$runtime")"
trap 'xcrun simctl delete "$sim" || true' EXIT
echo "Testing $model on $runtime"
# Compile before booting. On Intel runners the simulator and the Swift
# optimizer would otherwise compete for the same limited CPU and memory.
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
    sleep 20
    kill -0 "$pid"
    xcrun simctl io "$sim" screenshot "build/$state.png"
    xcrun simctl terminate "$sim" "$app"
}
launch Welcome
# Exercise the path after onboarding with a previous sync preference on.
launch Browser -welcomed YES -sync YES
