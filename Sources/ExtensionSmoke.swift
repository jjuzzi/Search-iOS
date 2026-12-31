#if EXTENSION_TESTS && targetEnvironment(simulator)
import CryptoKit
import WebKit

// Only compiled by tools/smoke-ios.sh in a throwaway simulator.
@available(iOS 18.4, *)
@MainActor
enum ExtensionSmoke {
    private static var running = false

    static func checkpoint(_ line: String) {
        guard UserDefaults.standard.string(forKey: "extensionSmoke") != nil else { return }
        let log = URL.documentsDirectory.appendingPathComponent("checks.txt")
        let prior = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        try? (prior + line + "\n").write(to: log, atomically: true, encoding: .utf8)
    }

    // A test-only publisher signs the local fixture. No store credentials or
    // network are required to exercise the production CRX verifier.
    private static func verifyChromeFixture(_ archive: Data) throws {
        func varint(_ value: Int) -> Data {
            var n = value
            var bytes = Data()
            repeat {
                let part = UInt8(n & 127)
                n >>= 7
                bytes.append(n == 0 ? part : part | 128)
            } while n != 0
            return bytes
        }
        func field(_ number: Int, _ value: Data) -> Data {
            varint(number * 8 + 2) + varint(value.count) + value
        }
        func length(_ size: Int) -> Data {
            var n = UInt32(size).littleEndian
            return withUnsafeBytes(of: &n) { Data($0) }
        }
        let key = P256.Signing.PrivateKey()
        let publicKey = key.publicKey.derRepresentation
        let identifier = Data(SHA256.hash(data: publicKey).prefix(16))
        let id = Crx.letters(Array(identifier))
        let signed = field(1, identifier)
        var payload = Data("CRX3 SignedData\0".utf8)
        payload.append(length(signed.count))
        payload.append(signed)
        payload.append(archive)
        let signature = try key.signature(for: payload)
        let proof = field(1, publicKey) + field(2, signature.derRepresentation)
        let header = field(3, proof) + field(10_000, signed)
        var file = Data("Cr24".utf8)
        file.append(length(3))
        file.append(length(header.count))
        file.append(header)
        file.append(archive)
        guard try Crx.verifiedZip(file, id: id) == archive else { throw Failure("CRX round trip") }
        let wrongID = (id.hasPrefix("a") ? "b" : "a") + String(id.dropFirst())
        guard (try? Crx.verifiedZip(file, id: wrongID)) == nil else { throw Failure("Accepted the wrong listing") }
        try file.write(to: URL.documentsDirectory.appendingPathComponent("signed.crx"))
        file.append(0)
        guard (try? Crx.verifiedZip(file, id: id)) == nil else { throw Failure("Accepted a modified archive") }
        try file.write(to: URL.documentsDirectory.appendingPathComponent("changed.crx"))
        checkpoint("OK Local CRX verification, wrong ID and modified archive")
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ detail: String) { description = detail }
    }

    static func run(_ phase: String, browser: Browser) async {
        guard !running else { return }
        running = true
        let manager = ExtensionManager.shared
        let documents = URL.documentsDirectory
        func record(_ line: String) { checkpoint(line) }
        record("BEGIN \(phase)")

        func check(_ result: Bool, _ detail: String) throws {
            guard result else { throw Failure("\(detail) \(manager.message ?? "") \(manager.entries.first?.error ?? "")") }
            record("OK \(detail)")
        }

        func wait(_ detail: String = "for extension manager", _ test: () -> Bool) async throws {
            for _ in 0..<600 {
                if test() { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure("Timed out \(detail) \(manager.message ?? "")")
        }

        let home = URL(string: "http://127.0.0.1:18743/")!
        let other = URL(string: "http://localhost:18743/")!
        func visit(_ url: URL, injected: Bool, _ description: String) async throws {
            record("Loading \(description)")
            browser.editing = false
            guard let tab = browser.active else { throw Failure("No active tab") }
            // Every check needs a new document, even on a same-site reload.
            let token = UUID().uuidString
            let target = url.appending(queryItems: [URLQueryItem(name: "visit", value: token)])
            tab.go(to: target)
            try await wait("loading \(description)") {
                tab.web.url == target && !tab.web.isLoading && tab.web.title == token
            }
            var result: Any?
            for _ in 0..<(injected ? 100 : 10) {
                try await Task.sleep(for: .milliseconds(100))
                result = try await tab.web.evaluateJavaScript("document.body.getAttribute('data-search') || '-'")
                if result as? String == "passed" { break }
            }
            try check((result as? String) == (injected ? "passed" : "-"), "\(description) [\(String(describing: result))]")
        }

        // Local repeatable performance baseline, not an Internet speed test.
        // Wall time includes app/WebKit work and 25 ms polling granularity.
        // Timing from navigation entries measures the page; model switches
        // measure only selection work, not on-screen frame presentation.
        func optionalAPIPermission(_ id: UUID, name: String) async throws -> Bool {
            guard let context = manager.diagnosticContext(id), let configuration = context.webViewConfiguration else {
                throw Failure("Missing extension page for optional permission test")
            }
            let view = WKWebView(frame: .zero, configuration: configuration)
            let url = context.baseURL.appendingPathComponent("popup.html")
            view.load(URLRequest(url: url))
            try await wait("for optional-permission query page") {
                view.url == url && !view.isLoading && view.title == "Extension"
            }
            let value = try await view.callAsyncJavaScript(
                "return await browser.permissions.contains({permissions:[name]});",
                arguments: ["name": name], in: nil, contentWorld: .page)
            guard let granted = value as? Bool else { throw Failure("Invalid optional-permission reply") }
            return granted
        }

        func measuredNavigation(_ tab: Tab, tag: String) async throws -> (wall: Double, dom: Double) {
            let token = UUID().uuidString
            let url = home.appending(queryItems: [URLQueryItem(name: "visit", value: token)])
            let start = ProcessInfo.processInfo.systemUptime
            tab.go(to: url)
            for _ in 0..<2400 {
                if tab.web.url == url && !tab.web.isLoading && tab.web.title == token {
                    let wall = (ProcessInfo.processInfo.systemUptime - start) * 1000
                    let value = try await tab.web.evaluateJavaScript("performance.getEntriesByType('navigation')[0]?.domContentLoadedEventEnd || 0")
                    return (wall, (value as? NSNumber)?.doubleValue ?? 0)
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw Failure("Performance fixture failed to load: \(tag)")
        }

        func percentile(_ values: [Double], _ fraction: Double) -> Double {
            let sorted = values.sorted()
            let index = max(0, min(sorted.count - 1, Int(ceil(Double(sorted.count) * fraction)) - 1))
            return sorted[index]
        }

        func navigationBenchmark(_ name: String) async throws {
            guard let tab = browser.active, !tab.isPrivate else { throw Failure("Missing regular performance fixture tab") }
            var wall: [Double] = [], dom: [Double] = []
            _ = try await measuredNavigation(tab, tag: "warmup")
            for _ in 0..<7 {
                let sample = try await measuredNavigation(tab, tag: name)
                wall.append(sample.wall); dom.append(sample.dom)
            }
            record("PERF \(name) n=7 wall_ms_p50=\(Int(percentile(wall, 0.5).rounded())) wall_ms_p90=\(Int(percentile(wall, 0.9).rounded())) dom_ms_p50=\(Int(percentile(dom, 0.5).rounded()))")
        }

        func tabChurnBenchmark() async throws {
            guard let original = browser.active, !original.isPrivate else { throw Failure("Missing regular tab for churn") }
            let base = browser.browserObserverCount
            let initialTabs = browser.tabs.count
            var created: [Tab] = []
            for _ in 0..<4 {
                let tab = browser.open(home, private: false, behind: true)
                browser.bring(tab); browser.bring(tab)
                try check(tab.browserSubscriptions.count == 2, "Repreparing tab does not duplicate observers")
                _ = try await measuredNavigation(tab, tag: "tab churn")
                created.append(tab)
            }
            var switches: [Double] = []
            let pool = [original] + created
            for i in 0..<25 {
                let tab = pool[i % pool.count]
                let start = ProcessInfo.processInfo.systemUptime
                browser.select(tab)
                switches.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                try check(browser.activeID == tab.id, "Switch selected correct tab")
                try await Task.sleep(for: .milliseconds(30))
            }
            browser.select(original)
            for tab in created {
                browser.close(tab)
                try check(tab.browserSubscriptions.isEmpty, "Closed tab releases browser observations")
            }
            try check(browser.tabs.count == initialTabs && browser.browserObserverCount == base, "Tab churn leaves browser observer inventory unchanged")
            record("PERF tab_churn switches=25 model_select_ms_p50=\(String(format: "%.2f", percentile(switches, 0.5))) model_select_ms_p90=\(String(format: "%.2f", percentile(switches, 0.9))) browser_observers_before=\(base) after=\(browser.browserObserverCount) closed_tab_observers=0")
        }

        do {
            browser.editing = false
            try await wait { !manager.busy }
            if phase == "install" {
                let id = "mnjggcdmjocbbbhaepdhchncahnbgone"
                try check(Crx.id(in: "https://chromewebstore.google.com/detail/sponsorblock/\(id)") == id &&
                          Crx.id(in: "https://example.com/detail/sponsorblock/\(id)") == nil,
                          "Chrome listing validation")
                for name in ["escape.zip", "link.zip", "broken.zip", "missing-name.zip", "theme.zip", "empty.zip"] {
                    record("Checking \(name)")
                    manager.add(file: documents.appendingPathComponent(name))
                    try await wait { !manager.busy }
                    try check(manager.message != nil && manager.pending == nil, "Rejected \(name)")
                    manager.message = nil
                }
                let test = documents.appendingPathComponent("test.zip")
                try verifyChromeFixture(Data(contentsOf: test))
                manager.add(file: documents.appendingPathComponent("changed.crx"))
                try await wait { !manager.busy }
                try check(manager.message != nil && manager.pending == nil, "Rejected modified CRX file")
                manager.message = nil
                manager.add(file: documents.appendingPathComponent("wrapped.zip"))
                try await wait { !manager.busy }
                try check(manager.pending?.entry.name == "Page Marker", "Single folder archive")
                manager.cancelReview()
                try check(manager.pending == nil && manager.entries.isEmpty &&
                          manager.controller.extensionContexts.isEmpty, "Cancel leaves no active extension")
                record("Checking test.zip")
                manager.add(file: test)
                try await wait { !manager.busy }
                try check(manager.pending?.entry.name == "Page Marker" && manager.entries.isEmpty &&
                          manager.controller.extensionContexts.isEmpty &&
                          manager.pending?.entry.hosts == ["http://*/*"], "Review before activation")
                manager.install(access: .onTap)
                try await wait { !manager.busy }
                guard let installed = manager.entries.first else { throw Failure(manager.message ?? "No installation") }
                try check(installed.enabled && installed.privateAccess != true, "Installed \(installed.name) with private access off")
                try check(manager.reviewableOptionalPermissions(installed).contains("storage") &&
                          !manager.optionalPermissionActive("storage", for: installed), "Optional API off by default")
                try check(try await optionalAPIPermission(installed.id, name: "storage") == false, "Real extension API sees optional permission denied")
                manager.setOptionalPermission("tabs", enabled: true, for: installed.id)
                try check(!manager.optionalPermissionActive("tabs", for: installed), "Global optional API cannot bypass website scope")
                manager.setOptionalPermission("storage", enabled: true, for: installed.id)
                try await wait { !manager.busy }
                guard let approved = manager.entries.first else { throw Failure("Missing optional permission entry") }
                try check(approved.approvedOptionalPermissions == ["storage"] &&
                          manager.optionalPermissionActive("storage", for: approved), "Explicit optional storage grant registered in WebKit")
                try check(try await optionalAPIPermission(installed.id, name: "storage") == true, "Real extension API sees approved optional permission")
                manager.checkRuntime(installed.id)
                try check(manager.runtimeChecks[installed.id] == .noBackground, "Diagnostic recognises extension without background")
                try await visit(home, injected: false, "No access by default")
                manager.allowCurrentSite(for: installed.id)
                try await wait { !manager.busy }
                try check(manager.entries.first?.sites == ["127.0.0.1"], "Current site saved")
                try await visit(home, injected: true, "Allowed site with Shield")
                Shield.shared.enabled = false
                Shield.shared.apply(to: browser.tabs.map { $0.web.configuration.userContentController })
                try await visit(home, injected: true, "Allowed site without Shield")
                try await visit(other, injected: false, "Unapproved site")
                manager.allowCurrentSite(for: installed.id)
                try await wait { !manager.busy }
                try check(manager.entries.first?.sites.sorted() == ["127.0.0.1", "localhost"], "Two separate approved websites")
                try await visit(other, injected: true, "Second selected website allowed")
                manager.removeSelectedSite("localhost", for: installed.id)
                try await wait { !manager.busy }
                try check(manager.entries.first?.sites == ["127.0.0.1"], "Individual website removed without clearing others")
                try await visit(other, injected: false, "Removed website no longer injects")
                try await visit(home, injected: true, "Other selected website remains allowed")
                // A second real content script remains disallowed while the first is granted.
                manager.add(file: documents.appendingPathComponent("second.zip"))
                try await wait { !manager.busy }
                manager.install(access: .all)
                try await wait { !manager.busy }
                guard let second = manager.entries.first(where: { $0.name == "Second Marker" }) else {
                    throw Failure("Missing second marker")
                }
                func contextFor(_ id: UUID) throws -> WKWebExtensionContext {
                    guard let context = manager.controller.extensionContexts.first(where: { $0.uniqueIdentifier == id.uuidString.lowercased() }) else {
                        throw Failure("Missing context")
                    }
                    return context
                }
                browser.newTab(private: true)
                try await visit(home, injected: false, "Private page denied by default")
                guard let privateTab = browser.active else { throw Failure("Missing private tab") }
                let denied = try contextFor(installed.id)
                guard let normalTab = browser.tabs.first(where: { !$0.isPrivate }) else { throw Failure("Missing normal tab") }
                try check(normalTab.web.configuration.websiteDataStore !== privateTab.web.configuration.websiteDataStore &&
                          normalTab.web.configuration.userContentController !== privateTab.web.configuration.userContentController,
                          "Private and normal cookie stores and content controllers are distinct")
                try check(!manager.canRun && !privateTab.web.configuration.websiteDataStore.isPersistent &&
                          privateTab.web.configuration.webExtensionController === manager.controller,
                          "Private tab uses isolated nonpersistent store")
                try check(browser.activeTab(for: denied) == nil && browser.tabs(for: denied).count == 1 &&
                          !denied.hasAccessToPrivateData && privateTab.webView(for: denied) == nil &&
                          privateTab.window(for: denied) == nil &&
                          manager.webExtensionController(manager.controller, openWindowsFor: denied).count == 1 && denied.openTabs.count == 1,
                          "No private tab in unapproved extension queries")
                manager.setPrivateAccess(true, for: installed.id)
                try await wait { !manager.busy }
                let allowed = try contextFor(installed.id)
                let otherContext = try contextFor(second.id)
                try check(allowed.hasAccessToPrivateData && !otherContext.hasAccessToPrivateData &&
                          manager.canRun(installed.id) && !manager.canRun(second.id) &&
                          privateTab.webView(for: allowed) === privateTab.web &&
                          privateTab.webView(for: otherContext) == nil &&
                          manager.privateWindow.isPrivate(for: allowed) &&
                          manager.privateWindow.tabs(for: allowed).count == 1 &&
                          manager.privateWindow.tabs(for: otherContext).isEmpty &&
                          manager.webExtensionController(manager.controller, openWindowsFor: allowed).count == 2 &&
                          manager.webExtensionController(manager.controller, openWindowsFor: otherContext).count == 1,
                          "Only explicitly approved extension can access private tabs")
                try await visit(home, injected: true, "Private page after explicit grant")
                let secondMarker = try await privateTab.web.evaluateJavaScript("document.body.getAttribute('data-second') || '-'")
                try check(secondMarker as? String == "-", "Other extension did not inject on private page")
                // The native openTabs accessor is an app-side inventory, not
                // the actual WebExtension JavaScript permission boundary
                // (WebKit may include internally tracked tabs in that accessor).
                // Query real tabs from each extension's own page instead.
                record("Native tab inventory: approved \(allowed.openTabs.count), unapproved \(otherContext.openTabs.count)")
                func visibleTabs(_ context: WKWebExtensionContext) async throws -> (normal: Int, privately: Int) {
                    guard let configuration = context.webViewConfiguration else {
                        throw Failure("No extension page configuration")
                    }
                    let view = WKWebView(frame: .zero, configuration: configuration)
                    let url = context.baseURL.appendingPathComponent("popup.html")
                    view.load(URLRequest(url: url))
                    try await wait("for extension query page") {
                        view.url == url && !view.isLoading && view.title == "Extension"
                    }
                    let value = try await view.callAsyncJavaScript(
                        "const list = await browser.tabs.query({}); return list.map(t => Boolean(t.incognito));",
                        arguments: [:], in: nil, contentWorld: .page)
                    guard let flags = value as? [Bool] else { throw Failure("Invalid real tabs.query reply") }
                    return (flags.filter { !$0 }.count, flags.filter { $0 }.count)
                }
                let approvedTabs = try await visibleTabs(allowed)
                let deniedTabs = try await visibleTabs(otherContext)
                record("JS tabs.query: approved regular \(approvedTabs.normal) private \(approvedTabs.privately); unapproved regular \(deniedTabs.normal) private \(deniedTabs.privately)")
                try check(approvedTabs.normal == 1 && approvedTabs.privately == 1 &&
                          deniedTabs.normal == 1 && deniedTabs.privately == 0,
                          "Real WebExtension tabs.query exposes private tabs only with explicit approval")
                try await visit(other, injected: false, "Private grant does not expand selected website access")
                manager.setPrivateAccess(false, for: installed.id)
                try await wait { !manager.busy }
                let revoked = try contextFor(installed.id)
                try check(!revoked.hasAccessToPrivateData && privateTab.webView(for: revoked) == nil,
                          "Private access revoked")
                try await visit(home, injected: false, "Private page after revocation")
                manager.setPrivateAccess(true, for: installed.id)
                try await wait { !manager.busy }
                try await visit(home, injected: true, "Private grant re-enabled")
                manager.remove(second.id)
                try await wait { !manager.busy }
                if let normal = browser.tabs.first(where: { !$0.isPrivate }) { browser.select(normal) }
                try await visit(home, injected: true, "Normal tab still active")
                manager.reloadOffered = false
                manager.setPinned(true, for: installed.id)
                browser.extensionSheet = true
            } else {
                guard let entry = manager.entries.first else { throw Failure("Lost extension on relaunch") }
                try check(entry.enabled && entry.pinned && entry.privateAccess == true, "Restored preferences including private opt-in")
                try check(entry.approvedOptionalPermissions == ["storage"] &&
                          manager.optionalPermissionActive("storage", for: entry), "Optional API approval restored")
                manager.setOptionalPermission("storage", enabled: false, for: entry.id)
                try await wait { !manager.busy }
                try check(!manager.optionalPermissionActive("storage", for: entry), "Optional API revocation registered in WebKit")
                try check(try await optionalAPIPermission(entry.id, name: "storage") == false, "Real extension API no longer sees revoked optional permission")
                try check(!browser.tabs.contains(where: \.isPrivate), "Private tabs not restored")
                try await visit(home, injected: true, "Restored site grant")
                browser.newTab(private: true)
                try await visit(home, injected: true, "Restored private opt-in on new private tab")
                manager.setPrivateAccess(false, for: entry.id)
                try await wait { !manager.busy }
                try await visit(home, injected: false, "Private access disabled after relaunch")
                if let normal = browser.tabs.first(where: { !$0.isPrivate }) { browser.select(normal) }
                try await visit(home, injected: true, "Normal page after private opt-out")
                try await LinkImageSmoke.run(browser: browser, home: home)
                try await visit(home, injected: true, "Normal page after link and image tests")
                manager.setEnabled(false, for: entry.id)
                try await wait { !manager.busy }
                try await visit(home, injected: false, "Disabled")
                manager.setEnabled(true, for: entry.id)
                try await wait { !manager.busy }
                try await visit(home, injected: true, "Enabled again")
                let presenter = Present.top()
                manager.run(entry.id)
                try await wait("for action popup") { Present.top() !== presenter }
                if let top = Present.top(), top !== presenter {
                    record("OK Action presented a popup")
                    top.dismiss(animated: false)
                } else {
                    throw Failure("Popup unavailable \(manager.message ?? "")")
                }
                manager.clearSites(for: entry.id)
                try await wait { !manager.busy }
                try await visit(home, injected: false, "Revoked access")
                manager.remove(entry.id)
                try await wait { !manager.busy }
                try check(manager.entries.isEmpty && manager.controller.extensionContexts.isEmpty, "Uninstalled")
                manager.add(file: documents.appendingPathComponent("signed.crx"))
                try await wait { !manager.busy }
                guard let file = manager.pending, case .signedFile = file.entry.revision.source else {
                    throw Failure("Failed to review signed CRX file")
                }
                manager.install(access: .all)
                try await wait { !manager.busy }
                try check(manager.entries.first?.id == file.entry.id, "Installed signed CRX file")
                try await visit(home, injected: true, "Content script from signed CRX")
                manager.remove(file.entry.id)
                try await wait { !manager.busy }
                try await visit(home, injected: false, "Uninstalled CRX no longer injects")
                // Deterministic local subresource test: no external ad or media traffic.
                try await visit(home, injected: false, "Baseline local rule probe")
                guard let tab = browser.active else { throw Failure("No active tab for rule probe") }
                let baselineProbe = try await tab.web.evaluateJavaScript("document.body.getAttribute('data-rule-probe') || '-'")
                try check(baselineProbe as? String == "loaded", "Local script loads without blocking extension")
                try await navigationBenchmark("no_extensions")
                try await tabChurnBenchmark()
                manager.add(file: documents.appendingPathComponent("blocker.zip"))
                try await wait { !manager.busy }
                manager.install(access: .all)
                try await wait { !manager.busy }
                guard let blocker = manager.entries.first, let blockerContext = manager.diagnosticContext(blocker.id) else {
                    throw Failure("Local rule extension did not load")
                }
                try check(blockerContext.webExtension.hasContentModificationRules, "WebKit recognised local blocking rules")
                manager.checkRuntime(blocker.id)
                try await wait { manager.runtimeChecks[blocker.id] != .checking }
                record("Local background runtime: \(manager.runtimeChecks[blocker.id]?.label ?? "not checked")")
                try await visit(home, injected: false, "Rule probe after install")
                let blockedProbe = try await tab.web.evaluateJavaScript("document.body.getAttribute('data-rule-probe') || '-'")
                try check(blockedProbe as? String == "-", "Declarative rule actually blocked local script")
                try await navigationBenchmark("local_blocker")
                manager.remove(blocker.id)
                try await wait { !manager.busy }
                try await visit(home, injected: false, "Rule probe after uninstall")
                let restoredProbe = try await tab.web.evaluateJavaScript("document.body.getAttribute('data-rule-probe') || '-'")
                try check(restoredProbe as? String == "loaded", "Local rule removal restored script")

                // Exact publisher/digest-pinned samples are installed only in
                // this clean simulator. Report observed runtime status without
                // pretending background load proves end-to-end functionality.
                func probeReviewedSample(_ review: ExtensionReview, darkReader: Bool = false) async throws {
                    let sampleName = review.entry.name
                    let version = review.entry.version
                    manager.install(access: .all)
                    try await wait { !manager.busy }
                    guard let installed = manager.entries.first(where: { $0.id == review.entry.id }),
                          let context = manager.diagnosticContext(installed.id) else {
                        record("Sample runtime NOT loaded: \(sampleName) \(version)")
                        if manager.entries.contains(where: { $0.id == review.entry.id }) {
                            manager.remove(review.entry.id)
                            try await wait { !manager.busy }
                        }
                        manager.message = nil
                        return
                    }
                    manager.checkRuntime(installed.id)
                    try await wait { manager.runtimeChecks[installed.id] != .checking }
                    record("Sample runtime: \(sampleName) \(version) · \(manager.runtimeChecks[installed.id]?.label ?? "not checked") · WebKit errors \(manager.runtimeErrorCodes(installed.id)) · blocking rules \(context.webExtension.hasContentModificationRules)")
                    if darkReader {
                        try await visit(home, injected: false, "Dark Reader local white page")
                        // Dark Reader's supported behavior is visible CSS, not
                        // just successful manifest parsing. It may exclude local
                        // sites or fail to initialize without a supported worker.
                        var detected = false
                        for _ in 0..<30 {
                            let result = try await tab.web.evaluateJavaScript("Boolean(document.documentElement.getAttribute('data-darkreader-mode') || document.querySelector('style.darkreader'))")
                            if result as? Bool == true { detected = true; break }
                            try await Task.sleep(for: .milliseconds(200))
                        }
                        record("Dark Reader local appearance: \(detected ? "dark styling detected" : "not demonstrated")")
                    }
                    manager.remove(installed.id)
                    try await wait { !manager.busy }
                    manager.message = nil
                }
                for offer in manager.catalog {
                    let url = documents.appendingPathComponent(offer.name + ".zip")
                    guard FileManager.default.fileExists(atPath: url.path) else {
                        record("Skipped unavailable \(offer.name)")
                        continue
                    }
                    manager.add(file: url)
                    try await wait { !manager.busy }
                    if let review = manager.pending {
                        _ = try await manager.openPackage(review.entry)
                        record("WebKit read \(review.entry.name) \(review.entry.version). Warnings \(review.entry.warnings)")
                        try await probeReviewedSample(review)
                    } else {
                        throw Failure("Could not parse \(offer.name) \(manager.message ?? "")")
                    }
                }
                let chromeFile = documents.appendingPathComponent("DarkReader.crx")
                if FileManager.default.fileExists(atPath: chromeFile.path) {
                    manager.add(file: chromeFile)
                    try await wait { !manager.busy }
                    guard let review = manager.pending, case .signedFile(let id) = review.entry.revision.source,
                          Crx.id(in: ExtensionManager.darkReaderListing) == id else {
                        throw Failure("Could not verify Dark Reader \(manager.message ?? "")")
                    }
                    _ = try await manager.openPackage(review.entry)
                    record("WebKit read signed \(review.entry.name) \(review.entry.version)")
                    try await probeReviewedSample(review, darkReader: true)
                }
                record("Checking Chrome Web Store signature and metadata")
                manager.add(storeLink: "https://chromewebstore.google.com/detail/sponsorblock-for-youtube/mnjggcdmjocbbbhaepdhchncahnbgone")
                for _ in 0..<1200 {
                    if !manager.busy { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                if let review = manager.pending {
                    _ = try await manager.openPackage(review.entry)
                    record("Verified Chrome package \(review.entry.name) \(review.entry.version)")
                    manager.cancelReview()
                } else {
                    record("Chrome live check unavailable \(manager.message ?? "")")
                    manager.message = nil
                }
                browser.extensionSheet = true
            }
            browser.extensionSheet = false
            try await Downloads.shared.smoke(browser: browser, phase: phase)
            record("PASS \(phase)")
        } catch {
            record("FAIL \(phase) \(error)")
        }
    }
}
#endif
