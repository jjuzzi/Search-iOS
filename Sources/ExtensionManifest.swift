import Foundation

struct ExtensionFailure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// The review screen needs declarations, not a live extension. Decode only
/// what it displays. WebKit is still the authority on what can actually run.
struct ExtensionManifest: Sendable {
    let name: String
    let version: String
    let permissions: [String]
    let hosts: [String]
    let optional: [String]
    let hasOptions: Bool
    let warnings: [String]

    init(data: Data, messages: (String) -> Data?) throws {
        struct Manifest: Decodable {
            struct Script: Decodable { let matches: [String] }
            struct Background: Decodable { let persistent: Bool? }
            struct Options: Decodable { let page: String? }
            let manifest_version: Int
            let name: String
            let version: String
            let default_locale: String?
            let description: String?
            let permissions, host_permissions, optional_permissions, optional_host_permissions: [String]?
            let content_scripts: [Script]?
            let options_page: String?
            let options_ui: Options?
            let chrome_url_overrides: [String: String]?
            let background: Background?
        }
        guard let value = try? JSONDecoder().decode(Manifest.self, from: data),
              (2...3).contains(value.manifest_version),
              !value.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.version.isEmpty, value.version.utf8.count <= 64 else {
            throw ExtensionFailure("Choose a Manifest V2 or V3 web extension with a name and version.")
        }
        var title = value.name
        if title.hasPrefix("__MSG_"), title.hasSuffix("__"), title.count > 8,
           let locale = value.default_locale, !locale.isEmpty, locale.utf8.count <= 64,
           locale.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
               (48...57).contains($0) || $0 == 45 || $0 == 95 }),
           let catalog = messages(locale),
           let strings = try? JSONSerialization.jsonObject(with: catalog) as? [String: Any] {
            let key = String(title.dropFirst(6).dropLast(2))
            if let item = strings.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame })?.value as? [String: Any],
               let message = item["message"] as? String, !message.isEmpty { title = message }
        }
        name = String(title.prefix(128))
        version = value.version
        func isSite(_ text: String) -> Bool { text == "<all_urls>" || text.contains("://") }
        let required = value.permissions ?? []
        let api = Set(required.filter { !isSite($0) })
        var sites = Set(value.host_permissions ?? [])
        if value.manifest_version == 2 { sites.formUnion(required.filter(isSite)) }
        for script in value.content_scripts ?? [] { sites.formUnion(script.matches) }
        // externally_connectable is an inbound messaging list, not a request
        // to read every matching page. Optional grants stay off as well.
        permissions = api.sorted()
        hosts = sites.sorted()
        optional = Set((value.optional_permissions ?? []) + (value.optional_host_permissions ?? [])).sorted()
        hasOptions = value.options_page != nil || value.options_ui?.page != nil
        var notes: [String] = []
        if value.description?.isEmpty != false { notes.append("The publisher did not provide a description.") }
        if api.contains("nativeMessaging") { notes.append("Companion apps and native messaging are unavailable.") }
        if api.contains("webRequestBlocking") { notes.append("Blocking webRequest listeners are unsupported.") }
        if api.contains("fontSettings") { notes.append("Chrome’s browser-wide font settings are unavailable on iPhone.") }
        if value.background?.persistent == true { notes.append("Always-running background pages are not supported on iPhone.") }
        if api.contains("identity") { notes.append("Browser-managed identity and OAuth APIs may be unavailable.") }
        if api.contains("webRequest") { notes.append("Desktop webRequest interception is not supported on iPhone; prefer declarative blocking rules.") }
        if !api.isDisjoint(with: ["contextMenus", "menus"]) { notes.append("Desktop extension context menus are unavailable on iPhone.") }
        if api.contains("tabs") { notes.append("With all requested sites allowed, this extension can read titles and addresses of permitted tabs, including private tabs only if separately allowed.") }
        if api.contains("declarativeNetRequest") { notes.append("Global blocking rules require access to all requested sites.") }
        if !api.contains("activeTab") && !sites.isEmpty { notes.append("Allow a site and reload it for automatic page changes.") }
        if value.chrome_url_overrides?["newtab"] != nil { notes.append("Search keeps its own new tab page.") }
        warnings = notes
    }
}
