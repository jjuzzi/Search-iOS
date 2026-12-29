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
                try check(installed.enabled, "Installed \(installed.name)")
                try await visit(home, injected: false, "No access by default")
                manager.allowCurrentSite(for: installed.id)
                try await wait { !manager.busy }
                try check(manager.entries.first?.sites == ["127.0.0.1"], "Current site saved")
                try await visit(home, injected: true, "Allowed site with Shield")
                Shield.shared.enabled = false
                Shield.shared.apply(to: browser.tabs.map { $0.web.configuration.userContentController })
                try await visit(home, injected: true, "Allowed site without Shield")
                try await visit(other, injected: false, "Unapproved site")
                browser.newTab(private: true)
                try await visit(home, injected: false, "Private page")
                try check(!manager.canRun && browser.active?.web.configuration.webExtensionController == nil,
                          "Private tab isolated")
                guard let context = manager.controller.extensionContexts.first else { throw Failure("Missing context") }
                try check(browser.activeTab(for: context) == nil && browser.tabs(for: context).count == 1 &&
                          !context.hasAccessToPrivateData, "No private tab in extension queries")
                if let normal = browser.tabs.first(where: { !$0.isPrivate }) { browser.select(normal) }
                try await visit(home, injected: true, "Normal tab still active")
                manager.reloadOffered = false
                manager.setPinned(true, for: installed.id)
                browser.extensionSheet = true
            } else {
                guard let entry = manager.entries.first else { throw Failure("Lost extension on relaunch") }
                try check(entry.enabled && entry.pinned, "Restored preferences")
                try await visit(home, injected: true, "Restored site grant")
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
                        manager.cancelReview()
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
                    manager.cancelReview()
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
            record("PASS \(phase)")
        } catch {
            record("FAIL \(phase) \(error)")
        }
    }
}
#endif
