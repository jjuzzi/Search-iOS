import UIKit
import WebKit

@available(iOS 18.4, *)
extension Browser: WKWebExtensionWindow {
    var extensionTabs: [Tab] { tabs.filter { !$0.isPrivate } }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] { extensionTabs }
    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        guard let active, !active.isPrivate else { return nil }
        return active
    }
    func isPrivate(for context: WKWebExtensionContext) -> Bool { false }

    func extensionTabsChanged(from before: [Tab]) {
        let controller = ExtensionManager.shared.controller
        guard !controller.extensionContexts.isEmpty else { return }
        let old = before.filter { !$0.isPrivate }
        let next = extensionTabs
        let removed = old.filter { !next.contains($0) }
        let inserted = next.filter { !old.contains($0) }
        for tab in removed { controller.didCloseTab(tab, windowIsClosing: false) }
        for tab in inserted { controller.didOpenTab(tab) }
        if removed.isEmpty, inserted.isEmpty,
           let moved = next.indices.first(where: { old[$0] !== next[$0] }),
           let was = old.firstIndex(of: next[moved]) {
            controller.didMoveTab(next[moved], from: was, in: self)
        }
    }

    func extensionActiveChanged(from old: UUID?) {
        guard old != activeID else { return }
        let controller = ExtensionManager.shared.controller
        guard !controller.extensionContexts.isEmpty else { return }
        let previous = extensionTabs.first { $0.id == old }
        if let previous { controller.didDeselectTabs([previous]) }
        guard let active, !active.isPrivate else {
            if previous != nil { controller.didFocusWindow(nil) }
            return
        }
        if previous == nil { controller.didFocusWindow(self) }
        controller.didActivateTab(active, previousActiveTab: previous)
        controller.didSelectTabs([active])
    }
}

@available(iOS 18.4, *)
extension Tab: WKWebExtensionTab {
    private var extensionWindow: Browser? {
        guard !isPrivate, let window = ExtensionManager.shared.browser, window.tabs.contains(self) else { return nil }
        return window
    }

    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? { extensionWindow }
    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        extensionWindow?.extensionTabs.firstIndex(of: self) ?? NSNotFound
    }
    func webView(for context: WKWebExtensionContext) -> WKWebView? { isPrivate ? nil : web }
    func title(for context: WKWebExtensionContext) -> String? { isPrivate ? nil : title }
    func url(for context: WKWebExtensionContext) -> URL? { isPrivate ? nil : (web.url ?? address) }
    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { !loading }
    func isSelected(for context: WKWebExtensionContext) -> Bool { extensionWindow?.activeID == id }
    func isPinned(for context: WKWebExtensionContext) -> Bool { pin != nil }
    func size(for context: WKWebExtensionContext) -> CGSize { web.bounds.size }
    func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext) -> Bool {
        extensionWindow?.activeID == id
    }

    func extensionChanged(_ properties: WKWebExtension.TabChangedProperties) {
        guard !isPrivate else { return }
        let controller = ExtensionManager.shared.controller
        guard !controller.extensionContexts.isEmpty, extensionWindow != nil else { return }
        controller.didChangeTabProperties(properties, for: self)
    }
}

@available(iOS 18.4, *)
extension ExtensionManager: WKWebExtensionControllerDelegate {
    func webExtensionController(_ controller: WKWebExtensionController,
                                openWindowsFor context: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        guard let browser else { return [] }
        return [browser]
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                focusedWindowFor context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        browser?.active?.isPrivate == true ? nil : browser
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                openNewTabUsing configuration: WKWebExtension.TabConfiguration,
                                for context: WKWebExtensionContext) async throws -> (any WKWebExtensionTab)? {
        guard let browser, browser.active?.isPrivate != true, let url = configuration.url else { return nil }
        if url.scheme == "webkit-extension" {
            try present(url, in: context)
            return nil
        }
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? "") else {
            throw ExtensionFailure("Only web addresses can open in a tab.")
        }
        let old = Set(browser.tabs.map(\.id))
        browser.open(url, private: false, behind: !configuration.shouldBeActive)
        return browser.extensionTabs.first { !old.contains($0.id) }
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                openOptionsPageFor context: WKWebExtensionContext) async throws {
        guard let url = context.optionsPageURL else { throw ExtensionFailure("No options page.") }
        try present(url, in: context)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                presentActionPopup action: WKWebExtension.Action,
                                for context: WKWebExtensionContext) async throws {
        guard let top = Present.top(), canRun, let popup = action.popupViewController else {
            throw ExtensionFailure("The extension’s popup is unavailable.")
        }
        popup.modalPresentationStyle = .pageSheet
        popup.sheetPresentationController?.prefersGrabberVisible = true
        top.present(popup, animated: true)
    }

    // WebKit can request grants without a browser button press. Do not turn
    // these callbacks into permanent site access or grant optional capabilities.
    func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissions permissions: Set<WKWebExtension.Permission>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async
        -> (Set<WKWebExtension.Permission>, Date?) {
        (permissions.intersection(context.currentPermissions), nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissionMatchPatterns patterns: Set<WKWebExtension.MatchPattern>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async
        -> (Set<WKWebExtension.MatchPattern>, Date?) {
        (patterns.intersection(context.currentPermissionMatchPatterns), nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissionToAccess urls: Set<URL>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async
        -> (Set<URL>, Date?) {
        (urls.filter { context.hasAccess(to: $0, in: tab) }, nil)
    }

    func present(_ url: URL, in context: WKWebExtensionContext) throws {
        guard controller.extensionContext(for: url) === context,
              let config = context.webViewConfiguration, let top = Present.top() else {
            throw ExtensionFailure("This extension page is unavailable.")
        }
        let view = ExtensionPage()
        let web = WKWebView(frame: .zero, configuration: config)
        view.view = web
        view.title = context.webExtension.displayName
        view.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak view] _ in
            view?.dismiss(animated: true)
        })
        view.origin = context.baseURL
        web.navigationDelegate = view
        top.present(UINavigationController(rootViewController: view), animated: true)
        web.load(URLRequest(url: url))
    }
}

/// Never let a normal website replace a privileged options page.
@available(iOS 18.4, *)
private final class ExtensionPage: UIViewController, WKNavigationDelegate {
    var origin: URL?
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if url.scheme == origin?.scheme && url.host == origin?.host {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated, ["http", "https"].contains(url.scheme ?? ""),
               let browser = ExtensionManager.shared.browser, browser.active?.isPrivate != true {
                browser.open(url, private: false, behind: true)
            }
        }
    }
}
