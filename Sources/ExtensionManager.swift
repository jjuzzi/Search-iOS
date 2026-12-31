import Foundation
import Combine
import WebKit

enum ExtensionAccess: String, Codable {
    case onTap, selected, all
}

struct ExtensionOffer: Identifiable {
    let name: String
    let version: String
    let source: ExtensionSource
    var id: String { name }
}

struct ExtensionRevision: Codable {
    let directory: UUID
    let source: ExtensionSource
    let name: String
    let version: String
    let permissions: [String]
    let optionalPermissions: [String]
    let hosts: [String]
    let warnings: [String]
    let hasOptions: Bool

    init(_ manifest: ExtensionManifest, source: ExtensionSource, directory: UUID) {
        self.directory = directory
        self.source = source
        name = manifest.name
        version = manifest.version
        hasOptions = manifest.hasOptions
        permissions = manifest.permissions
        hosts = manifest.hosts
        optionalPermissions = manifest.optional
        warnings = manifest.warnings
    }
}

struct ExtensionEntry: Codable, Identifiable {
    let id: UUID
    var revision: ExtensionRevision
    var previous: ExtensionRevision?
    var enabled = true
    var pinned = false
    // Optional for backward compatibility: registries written before build 5 lack this key.
    var privateAccess: Bool? = nil
    // Only optional API permissions explicitly approved in Manage; no host grants.
    // Optional field maintains compatibility with previous registries.
    var approvedOptionalPermissions: [String]? = nil
    var access: ExtensionAccess = .onTap
    var sites: [String] = []
    var error: String?

    var name: String { revision.name }
    var version: String { revision.version }
    var permissions: [String] { revision.permissions }
    var optionalPermissions: [String] { revision.optionalPermissions }
    var hosts: [String] { revision.hosts }
    var warnings: [String] { revision.warnings }
    var hasOptions: Bool { revision.hasOptions }
    var canRevert: Bool { previous != nil }
    var canUpdateFromFile: Bool { revision.source.isLocal }
    var canUpdate: Bool {
        if case .chrome = revision.source { return true }
        return false
    }
    var sourceTitle: String {
        switch revision.source {
        case .file(let name): return "Unverified file · \(name)"
        case .signedFile(let id): return "Signed CRX file · \(id)"
        case .chrome(let id): return "Chrome Web Store · \(id)"
        case .publisher(let url, _): return "Verified release · \(url.pathComponents.dropFirst().prefix(2).joined(separator: "/"))"
        }
    }
}

@available(iOS 18.4, *)
struct ExtensionReview: Identifiable {
    let entry: ExtensionEntry
    var updating: Bool { entry.previous != nil }
    var id: UUID { entry.revision.directory }
}

/// Ephemeral diagnostics. Never save URLs, extension output or private-page
/// error descriptions in the extension registry or elsewhere.
enum ExtensionRuntimeCheck: Equatable {
    case checking, backgroundReady, noBackground, backgroundFailed(Int), timedOut

    var label: String {
        switch self {
        case .checking: return "Checking…"
        case .backgroundReady: return "Background started"
        case .noBackground: return "No background needed"
        case .backgroundFailed(let code): return "Couldn’t start background (code \(code))"
        case .timedOut: return "Background check timed out"
        }
    }

    var failed: Bool {
        switch self {
        case .backgroundFailed, .timedOut: return true
        default: return false
        }
    }
}

/// Local to this installation. Extension packages and site permissions never
/// enter Search's synced settings, Downloads or iCloud Drive.
@available(iOS 18.4, *)
@MainActor
final class ExtensionManager: NSObject, ObservableObject {
    static let shared = ExtensionManager()
    let controller = WKWebExtensionController(configuration: .default())
    weak var browser: Browser?
    @Published private(set) var entries: [ExtensionEntry] = []
    @Published private(set) var busy = false
    @Published var message: String?
    @Published private(set) var pending: ExtensionReview?
    @Published var reloadOffered = false
    @Published private(set) var runtimeChecks: [UUID: ExtensionRuntimeCheck] = [:]
    private var checkTokens: [UUID: UUID] = [:]
    private var runtimeObserver: NSObjectProtocol?
    static let darkReaderListing = "https://chromewebstore.google.com/detail/dark-reader/eimadpbcbfnmbkopoojfekhnkhdbieeh"

    let catalog = [
        ExtensionOffer(name: "SponsorBlock", version: "6.1.7", source: .publisher(
            URL(string: "https://github.com/ajayyy/SponsorBlock/releases/download/6.1.7/SafariExtension.zip")!,
            "f2f4d67467ca61161f38d65668539cbda0ada0df179459038a52fd4007a11b17")),
        ExtensionOffer(name: "uBlock Origin Lite", version: "2026.1228.1533", source: .publisher(
            URL(string: "https://github.com/uBlockOrigin/uBOL-home/releases/download/2026.1228.1533/uBOLite_2026.1228.1533.safari.zip")!,
            "12d656e88777a71b850a0ba3b06ea8f41be9f21d8a071ee8869a2cd1b3162a9b"))
    ]

    lazy var regularWindow = RegularExtensionWindow(manager: self)
    lazy var privateWindow = PrivateExtensionWindow(manager: self)
    private var loaded: [UUID: WKWebExtensionContext] = [:]
    private let root = Store.folder.appendingPathComponent("WebExtensions", isDirectory: true)
    private var registry: URL { root.appendingPathComponent("installed.json") }
    private var startup = false
    private var wakeups: [() -> Void] = []

    private var readyForChanges: Bool { !busy && pending == nil }

    // Only emit fixed phase names, never URLs or an extension's contents.
    private func checkpoint(_ step: String) {
        #if EXTENSION_TESTS && targetEnvironment(simulator)
        ExtensionSmoke.checkpoint(step)
        #endif
    }

    private override init() {
        super.init()
        controller.delegate = self
        runtimeObserver = NotificationCenter.default.addObserver(forName: WKWebExtensionContext.errorsDidUpdateNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.objectWillChange.send() }
        }
    }

    private func directory(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func save(_ updated: [ExtensionEntry]) throws {
        let data = try JSONEncoder().encode(updated)
        try data.write(to: registry, options: .atomic)
        entries = updated
    }

    private func discard(_ id: UUID) {
        guard !entries.contains(where: { $0.revision.directory == id || $0.previous?.directory == id }) else { return }
        let unused = directory(id)
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: unused) }
    }

    func start(_ window: Browser) {
        guard browser == nil else { return }
        browser = window
        do {
            var folder = root
            let files = FileManager.default
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try folder.setResourceValues(flags)
            if files.fileExists(atPath: registry.path) {
                entries = try JSONDecoder().decode([ExtensionEntry].self, from: Data(contentsOf: registry))
            }
            for name in try files.contentsOfDirectory(atPath: root.path) {
                if let unused = UUID(uuidString: name) { discard(unused) }
            }
        } catch {
            message = "Couldn’t read extensions. \(error.localizedDescription)"
            return
        }
        guard entries.contains(where: \.enabled) else { return }
        startup = true
        busy = true
        Task {
            defer {
                startup = false
                busy = false
                let queue = wakeups
                wakeups.removeAll()
                queue.forEach { $0() }
            }
            for var entry in entries where entry.enabled {
                let marker = root.appendingPathComponent("starting-" + entry.id.uuidString)
                do {
                    defer { try? FileManager.default.removeItem(at: marker) }
                    guard !FileManager.default.fileExists(atPath: marker.path) else {
                        throw ExtensionFailure("Startup was interrupted. Enable this extension to try again.")
                    }
                    try Data().write(to: marker)
                    let package = try await openPackage(entry)
                    try load(entry, package)
                } catch {
                    entry.enabled = false
                    entry.error = error.localizedDescription
                    do { try replace(entry) } catch { message = error.localizedDescription }
                }
            }
        }
    }

    /// Delay a restored page only for the initial set of enabled extensions.
    func deferWake(_ tab: Tab) -> Bool {
        guard startup, !tab.isPrivate || entries.contains(where: { $0.enabled && $0.privateAccess == true }) else { return false }
        wakeups.append { [weak tab] in tab?.wake() }
        return true
    }

    func add(file: URL, replacing: UUID? = nil) {
        if let replacing, let old = entries.first(where: { $0.id == replacing }) {
            guard old.revision.source.isLocal else {
                message = "Install this file separately. Verified installations keep their original source."
                return
            }
        }
        review(replacing: replacing) { try await ExtensionPackage.stage(file: file, to: $0) }
    }

    func add(storeLink: String) {
        review { try await ExtensionPackage.stage(storeLink: storeLink, to: $0) }
    }

    func add(offer: ExtensionOffer) {
        if let entry = entries.first(where: { $0.revision.source == offer.source }) {
            message = "\(entry.name) \(entry.version) is already installed."
            return
        }
        review { try await ExtensionPackage.stage(source: offer.source, to: $0) }
    }

    func update(_ id: UUID) {
        guard let entry = entries.first(where: { $0.id == id }), entry.canUpdate else { return }
        review(replacing: id) { try await ExtensionPackage.stage(source: entry.revision.source, to: $0) }
    }

    private func review(replacing id: UUID? = nil, stage: @escaping (URL) async throws -> ExtensionSource) {
        guard readyForChanges else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            let fresh = UUID()
            let destination = directory(fresh)
            do {
                checkpoint("Staging package")
                let source = try await stage(destination)
                checkpoint("Reading manifest")
                let manifest = try await ExtensionPackage.inspect(destination)
                let revision = ExtensionRevision(manifest, source: source, directory: fresh)
                let previous = entries.first { entry in
                    if let id { return entry.id == id }
                    if case .file = source { return false }
                    return entry.revision.source == source
                }
                if let previous, case .signedFile = previous.revision.source, previous.revision.source != source {
                    throw ExtensionFailure("The signing key does not match the installed extension.")
                }
                if let previous, source.isLocal, previous.name != revision.name {
                    throw ExtensionFailure("This file belongs to a different extension. Install it separately.")
                }
                if let previous, previous.version == revision.version, !source.isUnsigned {
                    throw ExtensionFailure("\(previous.name) \(previous.version) is already installed.")
                }
                var entry = ExtensionEntry(id: previous?.id ?? UUID(), revision: revision)
                entry.previous = previous?.revision
                entry.pinned = previous?.pinned ?? false
                pending = ExtensionReview(entry: entry)
                checkpoint("Ready for permission review")
            } catch {
                discard(fresh)
                message = error.localizedDescription
            }
        }
    }

    func cancelReview() {
        guard !busy, let review = pending else { return }
        pending = nil
        discard(review.id)
    }

    func install(access: ExtensionAccess) {
        guard !busy, var entry = pending?.entry else { return }
        entry.access = access
        busy = true
        Task {
            defer {
                busy = false
                cancelReview()
            }
            do {
                // Finish validation before unloading an existing, working version.
                let package = try await openPackage(entry)
                commit(entry, package)
            } catch {
                message = error.localizedDescription
            }
        }
    }

    func openPackage(_ entry: ExtensionEntry) async throws -> WKWebExtension {
        let url = directory(entry.revision.directory)
        checkpoint("Opening approved package in WebKit")
        let package = try await WKWebExtension(resourceBaseURL: url)
        checkpoint("Checking WebKit metadata")
        guard package.version == entry.version, (2...3).contains(package.manifestVersion) else {
            throw ExtensionFailure("WebKit could not verify this extension’s version. Install a fresh copy.")
        }
        return package
    }

    func revert(_ id: UUID) {
        guard readyForChanges, var entry = entries.first(where: { $0.id == id }),
              let prior = entry.previous else { return }
        entry.previous = entry.revision
        entry.revision = prior
        entry.sites = []
        entry.access = .onTap
        entry.privateAccess = nil // A different revision must be explicitly trusted again.
        entry.approvedOptionalPermissions = nil
        entry.error = nil
        pending = ExtensionReview(entry: entry)
    }

    private func replace(_ entry: ExtensionEntry) throws {
        var updated = entries
        if let index = updated.firstIndex(where: { $0.id == entry.id }) { updated[index] = entry }
        else { updated.append(entry) }
        try save(updated)
    }

    private func commit(_ entry: ExtensionEntry, _ package: WKWebExtension?) {
        let before = entries.first { $0.id == entry.id }
        let context = loaded[entry.id]
        do {
            try unload(entry.id)
            if entry.enabled, let package { try load(entry, package) }
            try replace(entry)
            if let unused = before?.previous?.directory { discard(unused) }
            offerReload()
        } catch {
            if let before, let context, loaded[entry.id] !== context {
                try? unload(entry.id)
                do { try load(before, context.webExtension) }
                catch {
                    var paused = before
                    paused.enabled = false
                    paused.error = error.localizedDescription
                    try? replace(paused)
                }
            } else if context == nil { try? unload(entry.id) }
            message = error.localizedDescription
        }
    }

    private func change(_ id: UUID, _ edit: (inout ExtensionEntry) -> Void) {
        guard readyForChanges, var entry = entries.first(where: { $0.id == id }) else { return }
        edit(&entry)
        entry.error = nil
        if !entry.enabled || loaded[id] != nil {
            commit(entry, loaded[id]?.webExtension)
        } else {
            busy = true
            Task {
                defer { busy = false }
                do {
                    let package = try await openPackage(entry)
                    commit(entry, package)
                } catch { message = error.localizedDescription }
            }
        }
    }

    func setEnabled(_ value: Bool, for id: UUID) { change(id) { $0.enabled = value } }
    func reload(_ id: UUID) { change(id) { $0.enabled = true } }
    func setPrivateAccess(_ value: Bool, for id: UUID) {
        change(id) { $0.privateAccess = value }
    }
    func setPinned(_ value: Bool, for id: UUID) {
        guard readyForChanges, var entry = entries.first(where: { $0.id == id }) else { return }
        entry.pinned = value
        do { try replace(entry) } catch { message = error.localizedDescription }
    }

    func setAccess(_ access: ExtensionAccess, for id: UUID) {
        change(id) { $0.access = access }
    }

    private static let supportedOptionalAPIs: Set<String> = [
        "storage", "alarms", "activeTab", "scripting", "tabs", "cookies", "webNavigation",
        "declarativeNetRequest", "declarativeNetRequestWithHostAccess"
    ]
    private static let globalOptionalAPIs: Set<String> = [
        "tabs", "cookies", "webNavigation", "declarativeNetRequest", "declarativeNetRequestWithHostAccess"
    ]

    func reviewableOptionalPermissions(_ entry: ExtensionEntry) -> [String] {
        guard let package = loaded[entry.id]?.webExtension else { return [] }
        let supported = Set(package.optionalPermissions.map(\.rawValue))
        return entry.optionalPermissions.filter {
            supported.contains($0) && Self.supportedOptionalAPIs.contains($0)
        }.sorted()
    }

    func optionalPermissionRequiresAllSites(_ name: String) -> Bool { Self.globalOptionalAPIs.contains(name) }

    func optionalPermissionActive(_ name: String, for entry: ExtensionEntry) -> Bool {
        loaded[entry.id]?.currentPermissions.contains { $0.rawValue == name } == true
    }

    func setOptionalPermission(_ name: String, enabled: Bool, for id: UUID) {
        guard let entry = entries.first(where: { $0.id == id }),
              reviewableOptionalPermissions(entry).contains(name),
              !enabled || !Self.globalOptionalAPIs.contains(name) || entry.access == .all else { return }
        change(id) {
            var approved = Set($0.approvedOptionalPermissions ?? [])
            if enabled { approved.insert(name) } else { approved.remove(name) }
            $0.approvedOptionalPermissions = approved.sorted()
        }
    }

    var currentSite: String? {
        guard let tab = browser?.active, !tab.isPrivate, let url = tab.web.url,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host, !host.isEmpty else { return nil }
        return host.lowercased()
    }
    private var activeWebTab: Tab? {
        guard let tab = browser?.active, let url = tab.web.url,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return tab
    }
    var canRun: Bool { entries.contains { canRun($0.id) } }
    func canRun(_ id: UUID) -> Bool {
        guard let tab = activeWebTab, let context = loaded[id] else { return false }
        return !tab.isPrivate || context.hasAccessToPrivateData
    }
    func canRun(in context: WKWebExtensionContext) -> Bool {
        guard let tab = activeWebTab, controller.extensionContexts.contains(where: { $0 === context }) else { return false }
        return !tab.isPrivate || context.hasAccessToPrivateData
    }

    func diagnosticContext(_ id: UUID) -> WKWebExtensionContext? { loaded[id] }

    // Status reports WebKit evidence, not a promise that every extension
    // feature is compatible. Only numeric error codes are shown, as error
    // descriptions may include URLs or extension-provided text.
    func runtimeErrorCodes(_ id: UUID) -> [Int] {
        guard let context = loaded[id] else { return [] }
        return Array(Set(context.errors.map { ($0 as NSError).code })).sorted()
    }

    func runtimeStatus(_ entry: ExtensionEntry) -> String {
        if entry.error != nil { return "Needs attention" }
        guard entry.enabled else { return "Off" }
        guard loaded[entry.id] != nil else { return "Not loaded" }
        if !runtimeErrorCodes(entry.id).isEmpty || runtimeChecks[entry.id]?.failed == true { return "Limited / needs attention" }
        return entry.warnings.isEmpty ? "Loaded · not fully tested" : "Loaded · compatibility notes"
    }

    func pageAccessStatus(_ entry: ExtensionEntry) -> String {
        guard let context = loaded[entry.id] else { return "Extension is not active" }
        guard let tab = activeWebTab, let url = tab.web.url else { return "Open a web page to check" }
        guard !tab.isPrivate || context.hasAccessToPrivateData else { return "Private access is off" }
        if context.hasAccess(to: url, in: tab) {
            return context.hasInjectedContent(for: url) ? "Granted · page script declared" : "Granted"
        }
        if entry.access == .onTap { return "On tap · use Run on This Page" }
        return entry.hosts.contains(where: { (try? WKWebExtension.MatchPattern(string: $0))?.matches(url) == true })
            ? "Not granted · review Website access" : "Website not requested"
    }

    func ungrantedPermissions(_ entry: ExtensionEntry) -> [String] {
        guard let context = loaded[entry.id] else { return [] }
        let granted = Set(context.currentPermissions.map(\.rawValue))
        return entry.permissions.filter { !granted.contains($0) }
    }

    /// Explicit check on an extension the user already installed and enabled.
    /// No new permissions or remote packages are granted. An unavailable
    /// background is not retried indefinitely or misrepresented as working.
    func checkRuntime(_ id: UUID) {
        guard let context = loaded[id], !busy, checkTokens[id] == nil else { return }
        guard context.webExtension.hasBackgroundContent else {
            runtimeChecks[id] = .noBackground
            return
        }
        let token = UUID()
        checkTokens[id] = token
        runtimeChecks[id] = .checking
        Task { @MainActor in
            let result: ExtensionRuntimeCheck
            do { try await context.loadBackgroundContent(); result = .backgroundReady }
            catch { result = .backgroundFailed((error as NSError).code) }
            guard checkTokens[id] == token, loaded[id] === context else { return }
            checkTokens.removeValue(forKey: id)
            runtimeChecks[id] = result
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(15))
            guard checkTokens[id] == token else { return }
            checkTokens.removeValue(forKey: id)
            runtimeChecks[id] = .timedOut
        }
    }

    func canAllowCurrentSite(for entry: ExtensionEntry) -> Bool {
        guard entry.access != .all, let site = currentSite, let url = browser?.active?.web.url,
              entry.access != .selected || !entry.sites.contains(site) else { return false }
        return entry.hosts.contains { (try? WKWebExtension.MatchPattern(string: $0))?.matches(url) == true }
    }

    func allowCurrentSite(for id: UUID) {
        guard let site = currentSite, let url = browser?.active?.web.url,
              let entry = entries.first(where: { $0.id == id }), canAllowCurrentSite(for: entry) else { return }
        guard entry.hosts.contains(where: { (try? WKWebExtension.MatchPattern(string: $0))?.matches(url) == true }) else {
            message = "\(entry.name) did not request this website."
            return
        }
        change(id) {
            $0.access = .selected
            if !$0.sites.contains(site) { $0.sites.append(site) }
        }
    }

    func removeSelectedSite(_ site: String, for id: UUID) {
        guard let entry = entries.first(where: { $0.id == id }), entry.sites.contains(site) else { return }
        change(id) {
            $0.sites.removeAll { $0 == site }
            if $0.access == .selected && $0.sites.isEmpty { $0.access = .onTap }
        }
    }

    func clearSites(for id: UUID) {
        change(id) {
            $0.sites = []
            if $0.access == .selected { $0.access = .onTap }
        }
    }

    private func offerReload() {
        reloadOffered = browser?.tabs.contains { $0.web.url != nil } == true
    }

    var canReloadCurrentPage: Bool { browser?.active?.web.url != nil }

    func reloadCurrentPage() {
        guard let tab = browser?.active, tab.web.url != nil else { return }
        tab.reload()
        reloadOffered = false
    }

    func reloadPages() {
        for tab in browser?.tabs ?? [] where tab.web.url != nil {
            if tab.id == browser?.activeID { tab.reload() }
            else { tab.needsReload = true }
        }
        reloadOffered = false
    }

    private func load(_ entry: ExtensionEntry, _ package: WKWebExtension) throws {
        checkpoint("Creating extension context")
        let context = WKWebExtensionContext(for: package)
        let key = entry.id.uuidString.lowercased()
        context.uniqueIdentifier = key
        context.baseURL = URL(string: "webkit-extension://\(key)/")!
        context.hasAccessToPrivateData = entry.privateAccess == true
        checkpoint("Applying reviewed permissions")
        let declared = Set(entry.permissions)
        for permission in package.requestedPermissions where declared.contains(permission.rawValue) {
            // These APIs have effects outside the selected website.
            let global = ["tabs", "declarativeNetRequest", "cookies", "webNavigation", "webRequest"]
            if global.contains(permission.rawValue) && entry.access != .all { continue }
            if ["nativeMessaging", "webRequestBlocking"].contains(permission.rawValue) { continue }
            context.setPermissionStatus(.grantedExplicitly, for: permission)
        }
        // WebKit's optional declarations are not grants. Restore only the
        // exact APIs the user explicitly switched on for this revision.
        let approved = Set(entry.approvedOptionalPermissions ?? [])
        let optionalDeclarations = Set(entry.optionalPermissions)
        for permission in package.optionalPermissions
            where approved.contains(permission.rawValue) && optionalDeclarations.contains(permission.rawValue) &&
                  Self.supportedOptionalAPIs.contains(permission.rawValue) {
            if Self.globalOptionalAPIs.contains(permission.rawValue) && entry.access != .all { continue }
            context.setPermissionStatus(.grantedExplicitly, for: permission)
        }
        if entry.access != .onTap {
            let reviewed = Set(entry.hosts.compactMap { (try? WKWebExtension.MatchPattern(string: $0))?.string })
            for pattern in package.allRequestedMatchPatterns where reviewed.contains(pattern.string) {
                // Grant only the intersection of requested sites and the user's
                // choice. Never translate <all_urls> to file: or internal URLs.
                for scheme in ["http", "https"] {
                    guard pattern.matchesAllURLs || pattern.scheme == "*" || pattern.scheme == scheme else { continue }
                    let path = pattern.path ?? "/*"
                    let hosts = entry.access == .all ? [pattern.host ?? "*"] : entry.sites
                    for host in hosts {
                        let narrowed = try WKWebExtension.MatchPattern(scheme: scheme, host: host, path: path)
                        if entry.access == .all || pattern.matches(narrowed) {
                            context.setPermissionStatus(.grantedExplicitly, for: narrowed)
                        }
                    }
                }
            }
        }
        checkpoint("Loading extension into the browser")
        try controller.load(context)
        // Explicitly reconcile existing tab/window inventory on context reload.
        // Opening a known window/tab is idempotent in WebKit. Only enumerate
        // private tabs for contexts whose reviewed setting permits it.
        let windows = webExtensionController(controller, openWindowsFor: context)
        for window in windows {
            context.didOpenWindow(window)
            let privately = window is PrivateExtensionWindow
            for tab in browser?.tabs.filter({ $0.isPrivate == privately }) ?? [] { context.didOpenTab(tab) }
        }
        context.didFocusWindow(webExtensionController(controller, focusedWindowFor: context))
        loaded[entry.id] = context
        runtimeChecks.removeValue(forKey: entry.id)
        checkpoint("Extension active")
    }

    private func unload(_ id: UUID) throws {
        guard let context = loaded[id] else { return }
        try controller.unload(context)
        loaded.removeValue(forKey: id)
        runtimeChecks.removeValue(forKey: id)
        checkTokens.removeValue(forKey: id)
    }

    func remove(_ id: UUID) {
        guard readyForChanges, let entry = entries.first(where: { $0.id == id }) else { return }
        do {
            try unload(id)
            try save(entries.filter { $0.id != id })
        } catch {
            message = error.localizedDescription
            if entry.enabled && loaded[id] == nil { reload(id) }
            return
        }
        discard(entry.revision.directory)
        if let old = entry.previous { discard(old.directory) }
        offerReload()
        busy = true
        Task {
            defer { busy = false }
            let types = WKWebExtensionController.allExtensionDataTypes
            let records = await controller.dataRecords(ofTypes: types)
                .filter { $0.uniqueIdentifier == id.uuidString.lowercased() }
            if !records.isEmpty { await controller.removeData(ofTypes: types, from: records) }
        }
    }

    func run(_ id: UUID) {
        guard canRun(id), let tab = activeWebTab, let context = loaded[id] else {
            message = "Open a webpage where this extension is allowed. Private tabs require separate permission."
            return
        }
        guard let action = context.action(for: tab), action.isEnabled else {
            message = "There’s no button for this page. For automatic extensions, allow the site under Manage and reload it."
            return
        }
        context.userGesturePerformed(in: tab)
        context.performAction(for: tab)
    }

    func options(_ id: UUID) {
        guard let context = loaded[id], let url = context.optionsPageURL else { return }
        guard browser?.active?.isPrivate != true || context.hasAccessToPrivateData else {
            message = "This extension is not allowed in private tabs."
            return
        }
        do { try present(url, in: context) } catch { message = error.localizedDescription }
    }
}

private extension ExtensionSource {
    var isUnsigned: Bool {
        if case .file = self { return true }
        return false
    }
    var isLocal: Bool {
        if case .signedFile = self { return true }
        return isUnsigned
    }
}
