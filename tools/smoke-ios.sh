#!/bin/bash
# Use a new simulator on this Mac. Leave existing devices and tabs untouched.
set -euo pipefail
cd "$(dirname "$0")/.."

mkdir -p build
xcrun swiftc -swift-version 5 Sources/ExtensionManifest.swift tools/tests/main.swift -o build/manifest-tests
build/manifest-tests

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
server=
server6=
documents=
diagnostics="$(mktemp -d "$PWD/build/extension-diagnostics.XXXXXX")"
cleanup() {
    local result=$?
    trap - EXIT
    set +e
    if [[ -n "$server" ]]; then kill "$server" 2>/dev/null; fi
    if [[ -n "$server6" ]]; then kill "$server6" 2>/dev/null; fi
    if [[ -n "$documents" && -r "$documents/checks.txt" ]]; then
        cp "$documents/checks.txt" "$diagnostics/checks.txt"
    fi
    if [[ "$result" -ne 0 ]]; then
        echo "Simulator check failed. Details in $diagnostics"
        for logfile in build/server.log build/server6.log; do if [[ -f "$logfile" ]]; then echo "$logfile"; tail -n 25 "$logfile"; fi; done
        if [[ -e "$diagnostics/checks.txt" ]]; then tail -n 40 "$diagnostics/checks.txt"; fi
        xcrun simctl io "$sim" screenshot "$diagnostics/Failure.png" 2>/dev/null
        # Query only this throwaway simulator. Do not export host logs.
        xcrun simctl spawn "$sim" log show --last 12m --style compact \
            --predicate 'process == "Search" OR (eventMessage CONTAINS "com.jjuzzi.search" AND (process == "runningboardd" OR process == "SpringBoard"))' \
            2>&1 | tail -n 300 > "$diagnostics/simulator.log"
        tail -n 45 "$diagnostics/simulator.log"
        python3 tools/extension-crash.py "$sim" "$diagnostics" > "$diagnostics/crash.txt"
        cat "$diagnostics/crash.txt"
        {
            if [[ -f "$diagnostics/checks.txt" ]]; then cat "$diagnostics/checks.txt"; fi
            cat "$diagnostics/crash.txt"
            tail -n 120 "$diagnostics/simulator.log"
        } > build/checks.txt
    fi
    xcrun simctl delete "$sim" || true
    exit "$result"
}
trap cleanup EXIT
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
cat > build/www/index.html <<'HTML'
<!doctype html><meta charset="utf-8"><title>Fixture</title>
<body style="background:white;color:black">Local extension test page
<script>const token = new URLSearchParams(location.search).get('visit') || 'Fixture'; document.title = token;
const probe = document.createElement('script'); probe.src = '/search-extension-probe.js?visit=' + encodeURIComponent(token); document.body.appendChild(probe);</script>
</body>
HTML
printf '%s\n' "document.body.setAttribute('data-rule-probe','loaded')" > build/www/search-extension-probe.js
printf 'Search download fixture\n' > build/www/download-fixture.bin
mkdir -p build/www/second build/www/private build/www/direct
cp build/www/download-fixture.bin build/www/second/download-fixture.bin
cp build/www/download-fixture.bin build/www/private/download-fixture.bin
cp build/www/download-fixture.bin build/www/direct/download-fixture.bin
python3 - <<'PNG'
import struct, zlib
def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag+data))
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1,1,8,2,0,0,0)) + chunk(b"IDAT", zlib.compress(b"\x00\xff\x00\x00")) + chunk(b"IEND", b"")
with open("build/www/image-fixture.png", "wb") as f: f.write(png)
PNG
python3 -m http.server 18743 --bind 127.0.0.1 --directory build/www > build/server.log 2>&1 &
server=$!
# localhost can resolve to ::1, whereas the selected host fixture is IPv4.
# Serve identical content on both address families so host-permission checks
# never depend on the runner DNS order or WebKit IPv6 fallback.
python3 -m http.server 18743 --bind ::1 --directory build/www > build/server6.log 2>&1 &
server6=$!
python3 tools/extension-fixtures.py "$documents"
for attempt in {1..30}; do
    kill -0 "$server"
    if curl --silent --fail --max-time 2 http://127.0.0.1:18743/ | grep -q 'Local extension test page'; then break; fi
    sleep 1
done
kill -0 "$server"
kill -0 "$server6"
curl --silent --fail --max-time 2 http://127.0.0.1:18743/ | grep -q 'Local extension test page'
curl --silent --fail --max-time 2 --noproxy "*" -6 http://localhost:18743/ | grep -q 'Local extension test page'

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
fetch_fixture 'https://clients2.google.com/service/update2/crx?response=redirect&prodversion=156.0.0.0&acceptformat=crx3&x=id%3Deimadpbcbfnmbkopoojfekhnkhdbieeh%26installsource%3Dondemand%26uc' \
    7fd7c9bd78d7a4bff7880758a1179761b854c6d8bb052c4c7a633e31836e4770 DarkReader
if [[ -f "$documents/DarkReader.zip" ]]; then
    mv "$documents/DarkReader.zip" "$documents/DarkReader.crx"
fi
failed=0
for phase in install restore; do
    result="$(xcrun simctl launch "$sim" "$app" -welcomed YES -extensionSmoke "$phase")"
    echo "$result ($phase)"
    pid="${result##*: }"
    [[ "$pid" =~ ^[0-9]+$ ]]
    for i in {1..210}; do
        sleep 2
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "Search exited during $phase. Collecting the simulator report."
            exit 1
        fi
        if grep -Eq "^(PASS|FAIL) $phase$|^FAIL $phase " "$documents/checks.txt" 2>/dev/null; then break; fi
    done
    sleep 3
    xcrun simctl io "$sim" screenshot "build/Extensions-$phase.png"
    cp "$documents/checks.txt" build/checks.txt
    cat build/checks.txt
    if ! grep -qx "PASS $phase" build/checks.txt; then failed=1; fi
    kill -0 "$pid"
    xcrun simctl terminate "$sim" "$app"
done
if [[ "$failed" -ne 0 ]]; then exit 1; fi
echo "Extension installation and restoration passed."
