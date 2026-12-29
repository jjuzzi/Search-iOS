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
    -derivedDataPath "$PWD/build/Simulator" -quiet \
    SWIFT_ACTIVE_COMPILATION_CONDITIONS="SIDELOAD EXTENSION_TESTS" \
    SWIFT_OPTIMIZATION_LEVEL=-Onone SWIFT_COMPILATION_MODE=incremental build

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

documents="$(xcrun simctl get_app_container "$sim" "$app" data)/Documents"
mkdir -p "$documents" build/www
echo '<!doctype html><title>Fixture</title><body>Page for extension tests</body>' > build/www/index.html
python3 -m http.server 18743 --bind 127.0.0.1 --directory build/www > build/server.log 2>&1 &
server=$!
trap 'kill "$server" || true; xcrun simctl delete "$sim" || true' EXIT
python3 - "$documents" <<'PY'
import json, pathlib, stat, sys, zipfile
d = pathlib.Path(sys.argv[1])
m = json.dumps(dict(name="Page Marker", version="1.0", manifest_version=3,
                    host_permissions=["http://*/*"], permissions=["activeTab"],
                    action={"default_popup":"popup.html"},
                    content_scripts=[dict(matches=["http://*/*"], js=["marker.js"],run_at="document_end")]))
for name in ("test", "escape", "link"):
    with zipfile.ZipFile(d/(name+".zip"), "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("manifest.json", m)
        z.writestr("marker.js", "document.body.setAttribute('data-search','passed')")
        z.writestr("popup.html", "<body>Page Marker is running.</body>")
        if name == "escape":
            z.writestr("../bad", "invalid")
        if name == "link":
            item = zipfile.ZipInfo("link")
            item.create_system = 3
            item.external_attr = (stat.S_IFLNK | 0o777) << 16
            z.writestr(item, "marker.js")
(d/"broken.zip").write_bytes(b"missing central directory")
PY

# Download only digest-pinned publisher archives for offline metadata tests.
# These never run in this job. Network failures don't hide core test results.
fetch_fixture() {
    local url="$1" digest="$2" name="$3"
    if curl -fsSL --proto '=https' --max-time 30 "$url" -o build/sample.zip &&
       echo "$digest  build/sample.zip" | shasum -a 256 -c -; then
        mv build/sample.zip "$documents/$name.zip"
    else
        echo "Could not retrieve verified fixture $name"
    fi
}
fetch_fixture https://github.com/ajayyy/SponsorBlock/releases/download/6.1.7/SafariExtension.zip \
    f2f4d67467ca61161f38d65668539cbda0ada0df179459038a52fd4007a11b17 SponsorBlock
fetch_fixture https://github.com/uBlockOrigin/uBOL-home/releases/download/2026.1228.1533/uBOLite_2026.1228.1533.safari.zip \
    12d656e88777a71b850a0ba3b06ea8f41be9f21d8a071ee8869a2cd1b3162a9b 'uBlock Origin Lite'
for phase in install restore; do
    result="$(xcrun simctl launch "$sim" "$app" -welcomed YES -extensionSmoke "$phase")"
    echo "$result ($phase)"
    pid="${result##*: }"
    for i in {1..160}; do
        sleep 2
        if ! kill -0 "$pid" || grep -Eq "^(PASS|FAIL) $phase" "$documents/checks.txt" 2>/dev/null; then break; fi
    done
    sleep 3
    xcrun simctl io "$sim" screenshot "build/Extensions-$phase.png"
    cp "$documents/checks.txt" build/checks.txt
    cat build/checks.txt
    grep -q "^PASS $phase" build/checks.txt
    xcrun simctl terminate "$sim" "$app"
done
