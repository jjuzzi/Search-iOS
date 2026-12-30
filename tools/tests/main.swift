import Foundation

var checks = 0
func check(_ condition: Bool, _ name: String) {
    guard condition else { fatalError("Failed: " + name) }
    checks += 1
    print("PASS " + name)
}
func parse(_ text: String) throws -> ExtensionManifest {
    try ExtensionManifest(data: Data(text.utf8)) { _ in nil }
}

let modern = try parse(#"""
{"manifest_version":3,"name":"Page Marker","version":"1.2","description":"Local test",
 "permissions":["activeTab","storage","activeTab"],"optional_permissions":["tabs"],
 "host_permissions":["https://example.com/*"],"optional_host_permissions":["https://later.example/*"],
 "content_scripts":[{"matches":["https://example.com/*","http://localhost/*"]}],
 "externally_connectable":{"matches":["https://messages.example/*"]},"options_ui":{"page":"options.html"}}
"""#)
check(modern.hosts == ["http://localhost/*", "https://example.com/*"], "Content matches are deduplicated and inbound-only sites are excluded")
check(modern.permissions == ["activeTab", "storage"], "Required and optional APIs are separate")
check(modern.optional == ["https://later.example/*", "tabs"], "Optional hosts remain optional")
check(modern.hasOptions && modern.warnings.isEmpty, "Options page and no spurious warnings")
let legacy = try parse(#"""
{"manifest_version":2,"name":"Legacy","version":"1.0","permissions":["<all_urls>","tabs","https://*.example.com/*"],
 "optional_permissions":["http://later.example/*"],"background":{"persistent":true},"options_page":"index.html"}
"""#)
check(legacy.permissions == ["tabs"] && legacy.hosts == ["<all_urls>", "https://*.example.com/*"], "Manifest V2 host syntax")
check(legacy.hasOptions && legacy.warnings.count >= 3, "Legacy background and absent description reported")
let desktop = try parse(#"{"manifest_version":3,"name":"Desktop only","version":"1","description":"test","permissions":["identity","contextMenus","webRequest","webRequestBlocking"]}"#)
check(desktop.warnings.contains(where: { $0.contains("identity") }) &&
      desktop.warnings.contains(where: { $0.contains("context menus") }) &&
      desktop.warnings.contains(where: { $0.contains("webRequest") }), "Desktop-only API compatibility notes")
let localized = try ExtensionManifest(data: Data(#"{"manifest_version":3,"name":"__MSG_name__","version":"1","default_locale":"en_US"}"#.utf8)) {
    check($0 == "en_US", "Safe default locale")
    return Data(#"{"Name":{"message":"Localized extension"}}"#.utf8)
}
check(localized.name == "Localized extension", "Locale catalog lookup")
let traversal = try ExtensionManifest(data: Data(#"{"manifest_version":3,"name":"__MSG_name__","version":"1","default_locale":"../bad"}"#.utf8)) {
    _ in fatalError("Opened a path outside the locale catalog")
}
check(traversal.name == "__MSG_name__", "Unsafe locale is never read")
for item in ["{}", "null", "not json", #"{"manifest_version":1,"name":"Test","version":"1"}"#,
             #"{"manifest_version":4,"name":"Test","version":"1"}"#, #"{"manifest_version":3,"name":"   ","version":"1"}"#,
             #"{"manifest_version":3,"name":"Test","version":""}"#, #"{"manifest_version":3,"name":"Test","version":"1","permissions":[{}]}"#] {
    check((try? parse(item)) == nil, "Malformed or unsupported manifest rejected")
}
for file in CommandLine.arguments.dropFirst() {
    let root = URL(fileURLWithPath: file, isDirectory: true)
    let info = try ExtensionManifest(data: Data(contentsOf: root.appendingPathComponent("manifest.json"))) { locale in
        try? Data(contentsOf: root.appendingPathComponent("_locales/\(locale)/messages.json"))
    }
    check(!info.name.isEmpty && !info.version.isEmpty, "Package \(info.name) \(info.version), \(info.hosts.count) requested sites")
}
print("Passed \(checks) manifest checks")
