"""Build synthetic, local-only WebExtension fixtures for an empty simulator."""
import json
from pathlib import Path
import stat
import sys
import zipfile


def make(directory):
    directory.mkdir(exist_ok=True, parents=True)
    manifest = dict(
        name="Page Marker", description="Marks the local fixture page during the Search extension tests.",
        version="1.0", manifest_version=3, permissions=["activeTab"], optional_permissions=["storage", "tabs"],
        host_permissions=["http://*/*"], action={"default_popup": "popup.html"},
        content_scripts=[dict(matches=["http://*/*"], js=["marker.js"], run_at="document_end")],
    )
    for name in ("test", "second", "escape", "link", "wrapped", "missing-name", "theme", "empty"):
        current = manifest.copy()
        if name == "second":
            current["name"] = "Second Marker"
        if name == "missing-name":
            del current["name"]
        if name == "theme":
            current["theme"] = {"colors": {}}
        prefix = "PageMarker/" if name == "wrapped" else ""
        with zipfile.ZipFile(directory / (name + ".zip"), "w", zipfile.ZIP_DEFLATED) as z:
            if name == "empty":
                continue
            z.writestr(prefix + "manifest.json", json.dumps(current))
            marker = "data-second" if name == "second" else "data-search"
            z.writestr(prefix + "marker.js", f"document.body.setAttribute('{marker}','passed')")
            z.writestr(prefix + "popup.html", "<!doctype html><title>Extension</title><body>Page Marker is running.</body>")
            if name == "escape":
                z.writestr("../bad", "invalid")
            if name == "link":
                item = zipfile.ZipInfo("link")
                item.create_system = 3
                item.external_attr = (stat.S_IFLNK | 0o777) << 16
                z.writestr(item, "marker.js")
    blocker = dict(
        name="Local Rule Probe", description="Tests a local static rule and background page.",
        version="1.0", manifest_version=3,
        permissions=["declarativeNetRequest", "storage"],
        host_permissions=["http://*/*"],
        declarative_net_request=dict(rule_resources=[dict(id="local_rule", enabled=True, path="rules.json")]),
        background=dict(scripts=["background.js"], persistent=False),
    )
    with zipfile.ZipFile(directory / "blocker.zip", "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("manifest.json", json.dumps(blocker))
        z.writestr("rules.json", json.dumps([dict(id=1, priority=1,
            action=dict(type="block"),
            condition=dict(urlFilter="search-extension-probe.js", resourceTypes=["script"]))]))
        z.writestr("background.js", "globalThis.browser.storage.local.set({searchProbe: 'ready'});")
    (directory / "broken.zip").write_bytes(b"missing central directory")


if __name__ == "__main__":
    make(Path(sys.argv[1]))
