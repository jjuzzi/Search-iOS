#if EXTENSION_TESTS && targetEnvironment(simulator)
import WebKit

// Only compiled by tools/smoke-ios.sh in a throwaway simulator.
@available(iOS 18.4, *)
@MainActor
enum ExtensionSmoke {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ detail: String) { description = detail }
    }

    static func run(_ phase: String, browser: Browser) async {
        let manager = ExtensionManager.shared
        let documents = URL.documentsDirectory
        let log = documents.appendingPathComponent("checks.txt")
        func record(_ line: String) {
            let prior = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            try? (prior + line + "\n").write(to: log, atomically: true, encoding: .utf8)
        }

        func check(_ result: Bool, _ detail: String) throws {
            guard result else { throw Failure("\(detail) \(manager.message ?? "") \(manager.entries.first?.error ?? "")") }
            record("OK \(detail)")
        }

        func wait(_ test: () -> Bool) async throws {
            for _ in 0..<600 {
                if test() { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure("Timed out \(manager.message ?? "")")
        }

        let home = URL(string: "http://127.0.0.1:18743/")!
        let other = URL(string: "http://localhost:18743/")!
        func visit(_ url: URL, injected: Bool, _ description: String) async throws {
            record("Loading \(description)")
            browser.editing = false
            guard let tab = browser.active else { throw Failure("No active tab") }
            tab.go(to: url)
            try await wait { tab.web.url == url && !tab.web.isLoading && tab.web.title == "Fixture" }
            try await Task.sleep(for: .seconds(1))
            let result = try await tab.web.evaluateJavaScript("document.body.getAttribute('data-search') || '-'")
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
                for name in ["escape.zip", "link.zip", "broken.zip"] {
                    manager.add(file: documents.appendingPathComponent(name))
                    try await wait { !manager.busy }
                    try check(manager.message != nil && manager.pending == nil, "Rejected \(name)")
                    manager.message = nil
                }
                manager.add(file: documents.appendingPathComponent("test.zip"))
                try await wait { !manager.busy }
                try check(manager.pending?.entry.name == "Page Marker" && manager.entries.isEmpty, "Review before activation")
                manager.install(access: .onTap)
                try await wait { !manager.busy }
                guard let installed = manager.entries.first else { throw Failure(manager.message ?? "No installation") }
                try check(installed.enabled, "Installed \(installed.name)")
                try await visit(home, injected: false, "No access by default")
                manager.allowCurrentSite(for: installed.id)
                try await wait { !manager.busy }
                try await visit(home, injected: true, "Allowed site with Shield")
                Shield.shared.enabled = false
                Shield.shared.apply(to: browser.tabs.map { $0.web.configuration.userContentController })
                try await visit(home, injected: true, "Allowed site without Shield")
                try await visit(other, injected: false, "Unapproved site")
                browser.newTab(private: true)
                try await visit(home, injected: false, "Private page")
                try check(!manager.canRun && browser.active?.web.configuration.webExtensionController == nil,
                          "Private tab isolated")
                if let context = manager.controller.extensionContexts.first {
                    try check(browser.activeTab(for: context) == nil && browser.tabs(for: context).count == 1 &&
                              !context.hasAccessToPrivateData, "No private tab in extension queries")
                }
                if let normal = browser.tabs.first(where: { !$0.isPrivate }) { browser.select(normal) }
                try await visit(home, injected: true, "Normal tab still active")
                manager.reloadOffered = false
                manager.setPinned(true, for: installed.id)
                browser.extensionSheet = true
            } else {
                guard let entry = manager.entries.first else { throw Failure("Lost extension on relaunch") }
                try check(entry.enabled && entry.pinned, "Restored preferences")
                try await visit(home, injected: true, "Restored site grant")
                let presenter = Present.top()
                manager.run(entry.id)
                try await Task.sleep(for: .seconds(4))
                if let top = Present.top(), top !== presenter {
                    record("OK Action presented a popup")
                    top.dismiss(animated: false)
                } else {
                    record("Popup unavailable \(manager.message ?? "")")
                    manager.message = nil
                }
                manager.clearSites(for: entry.id)
                try await wait { !manager.busy }
                try await visit(home, injected: false, "Revoked access")
                manager.remove(entry.id)
                try await wait { !manager.busy }
                try check(manager.entries.isEmpty && manager.controller.extensionContexts.isEmpty, "Uninstalled")
                for offer in manager.catalog {
                    let url = documents.appendingPathComponent(offer.name + ".zip")
                    guard FileManager.default.fileExists(atPath: url.path) else {
                        record("Skipped unavailable \(offer.name)")
                        continue
                    }
                    manager.add(file: url)
                    try await wait { !manager.busy }
                    if let review = manager.pending {
                        record("Parsed \(review.entry.name) \(review.entry.version). Warnings \(review.entry.warnings)")
                        manager.cancelReview()
                    } else {
                        record("Could not parse \(offer.name) \(manager.message ?? "")")
                        manager.message = nil
                    }
                }
                record("Checking Chrome Web Store signature and metadata")
                manager.add(storeLink: "https://chromewebstore.google.com/detail/sponsorblock-for-youtube/mnjggcdmjocbbbhaepdhchncahnbgone")
                for _ in 0..<1200 {
                    if !manager.busy { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                if let review = manager.pending {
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
