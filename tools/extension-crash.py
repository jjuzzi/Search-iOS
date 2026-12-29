"""Print just the exception and frames from this test simulator's Search report."""
import json
from pathlib import Path
import sys


def describe(report, device):
    if report.get("procName") != "Search" or device.lower() not in report.get("procPath", "").lower():
        return []
    if report.get("bundleInfo", {}).get("CFBundleIdentifier") != "com.jjuzzi.search":
        return []
    lines = ["Search simulator termination"]
    for section in ("exception", "termination"):
        data = report.get(section, {})
        for key in ("type", "signal", "namespace", "code", "indicator"):
            if key in data:
                lines.append(f"{key} = {data[key]}")
    images = report.get("usedImages", [])
    for thread in report.get("threads", []):
        if not thread.get("triggered"):
            continue
        for frame in thread.get("frames", [])[:25]:
            i = frame.get("imageIndex", -1)
            image = images[i].get("name", "?") if 0 <= i < len(images) else "?"
            symbol = frame.get("symbol", "offset " + str(frame.get("imageOffset", "?")))
            lines.append(f"{image}  {symbol}")
    return lines


def read_report(file):
    text = file.read_text()
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        return json.loads(text.partition("\n")[2])


def main(device, directory):
    reports = Path.home() / "Library/Logs/DiagnosticReports"
    for file in sorted(reports.glob("Search-*.ips"), reverse=True):
        try:
            if file.stat().st_mtime < directory.stat().st_ctime - 3600:
                continue
            result = describe(read_report(file), device)
            if result:
                print(*result, sep="\n")
                return
        except (OSError, ValueError, TypeError, KeyError, AttributeError):
            continue
    print("No matching Search crash report. See simulator.log and checks.txt.")


if __name__ == "__main__":
    main(sys.argv[1], Path(sys.argv[2]))
