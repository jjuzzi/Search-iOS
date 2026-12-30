import UIKit
import WebKit

// Search displays both kinds of tab in one app window. WebKit must see stable,
// distinct logical windows because privacy is a property of the containing window.
@available(iOS 18.4, *)
@MainActor
final class RegularExtensionWindow: NSObject, WKWebExtensionWindow {
    private weak var manager: ExtensionManager?
    var lastActiveID: UUID?
    init(manager: ExtensionManager) { self.manager = manager }

    func isPrivate(for context: WKWebExtensionContext) -> Bool { false }
    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        manager?.browser?.tabs.filter { !$0.isPrivate } ?? []
    }
    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        guard let browser = manager?.browser else { return nil }
        if let active = browser.active, !active.isPrivate { return active }
        let regular = browser.tabs.filter { !$0.isPrivate }
        return regular.first { $0.id == lastActiveID } ?? regular.first
    }
}

@available(iOS 18.4, *)
@MainActor
final class PrivateExtensionWindow: NSObject, WKWebExtensionWindow {
    private weak var manager: ExtensionManager?
    var lastActiveID: UUID?
    init(manager: ExtensionManager) { self.manager = manager }

    func isPrivate(for context: WKWebExtensionContext) -> Bool { true }
    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        guard context.hasAccessToPrivateData else { return [] }
        return manager?.browser?.tabs.filter(\.isPrivate) ?? []
    }
    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        guard context.hasAccessToPrivateData, let browser = manager?.browser else { return nil }
        if let active = browser.active, active.isPrivate { return active }
        let privately = browser.tabs.filter(\.isPrivate)
        return privately.first { $0.id == lastActiveID } ?? privately.first
    }
}

@available(iOS 18.4, *)
extension Browser: WKWebExtensionWindow {
    var extensionTabs: [Tab] { tabs.filter { !$0.isPrivate } }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] { extensionTabs }
    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        guard let active, !active.isPrivate else { return nil }
        return active
    }
    func isPrivate(for context: WKWebExtensionContext) -> Bool { false }

    func extensionWindow(for tab: Tab, context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        if !tab.isPrivate { return ExtensionManager.shared.regularWindow }
        if context.hasAccessToPrivateData { return ExtensionManager.shared.privateWindow }
        return nil
    }

    func extensionTabsChanged(from before: [Tab]) {
        let manager = ExtensionManager.shared
        let contexts = manager.controller.extensionContexts
        guard !contexts.isEmpty else { return }
        for context in contexts {
            for isPrivate in [false, true] {
                if isPrivate && !context.hasAccessToPrivateData { continue }
                let old = before.filter { $0.isPrivate == isPrivate }
                let next = tabs.filter { $0.isPrivate == isPrivate }
                let window: any WKWebExtensionWindow
                if isPrivate { window = manager.privateWindow } else { window = manager.regularWindow }
                if old.isEmpty && !next.isEmpty { context.didOpenWindow(window) }
                let oldIDs = Set(old.map(\.id))
                let nextIDs = Set(next.map(\.id))
                let removed = old.filter { !nextIDs.contains($0.id) }
                let inserted = next.filter { !oldIDs.contains($0.id) }
                for tab in removed { context.didCloseTab(tab, windowIsClosing: isPrivate && next.isEmpty) }
                for tab in inserted { context.didOpenTab(tab) }
                if removed.isEmpty, inserted.isEmpty,
                   let moved = next.indices.first(where: { old[$0] !== next[$0] }),
                   let was = old.firstIndex(of: next[moved]) {
                    context.didMoveTab(next[moved], from: was, in: window)
                }
                if isPrivate && !old.isEmpty && next.isEmpty { context.didCloseWindow(window) }
            }
        }
    }

    func extensionActiveChanged(from old: UUID?) {
        guard old != activeID else { return }
        let manager = ExtensionManager.shared
        if let active {
            if active.isPrivate { manager.privateWindow.lastActiveID = active.id }
            else { manager.regularWindow.lastActiveID = active.id }
        }
        for context in manager.controller.extensionContexts {
            let previous = tabs.first { $0.id == old && (!$0.isPrivate || context.hasAccessToPrivateData) }
            if let previous { context.didDeselectTabs([previous]) }
            guard let active, let window = extensionWindow(for: active, context: context) else {
                if previous != nil { context.didFocusWindow(nil) }
                continue
            }
            if previous == nil || previous?.isPrivate != active.isPrivate { context.didFocusWindow(window) }
            // previousActiveTab belongs to the same logical window only.
            let previousInWindow = previous?.isPrivate == active.isPrivate ? previous : nil
            context.didActivateTab(active, previousActiveTab: previousInWindow)
            context.didSelectTabs([active])
        }
    }
}

@available(iOS 18.4, *)
extension Tab: WKWebExtensionTab {
    private var extensionBrowser: Browser? {
        guard let window = ExtensionManager.shared.browser, window.tabs.contains(self) else { return nil }
        return window
    }
    private func accessible(_ context: WKWebExtensionContext) -> Bool {
        !isPrivate || context.hasAccessToPrivateData
    }

    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        extensionBrowser?.extensionWindow(for: self, context: context)
    }
    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        guard accessible(context) else { return NSNotFound }
        return extensionBrowser?.tabs.filter { $0.isPrivate == isPrivate }.firstIndex(of: self) ?? NSNotFound
    }
    func webView(for context: WKWebExtensionContext) -> WKWebView? { accessible(context) ? web : nil }
    func title(for context: WKWebExtensionContext) -> String? { accessible(context) ? title : nil }
    func url(for context: WKWebExtensionContext) -> URL? { accessible(context) ? (web.url ?? address) : nil }
    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { accessible(context) && !loading }
    func isSelected(for context: WKWebExtensionContext) -> Bool { accessible(context) && extensionBrowser?.activeID == id }
    func isPinned(for context: WKWebExtensionContext) -> Bool { accessible(context) && pin != nil }
    func size(for context: WKWebExtensionContext) -> CGSize { accessible(context) ? web.bounds.size : .zero }
    func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext) -> Bool {
        accessible(context) && extensionBrowser?.activeID == id
    }

    func extensionChanged(_ properties: WKWebExtension.TabChangedProperties) {
        guard extensionBrowser != nil else { return }
        for context in ExtensionManager.shared.controller.extensionContexts where accessible(context) {
            context.didChangeTabProperties(properties, for: self)
        }
    }
}

@available(iOS 18.4, *)
extension ExtensionManager: WKWebExtensionControllerDelegate {
    func webExtensionController(_ controller: WKWebExtensionController,
                                openWindowsFor context: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        guard let browser else { return [] }
        var windows: [any WKWebExtensionWindow] = [regularWindow]
        if context.hasAccessToPrivateData, browser.tabs.contains(where: \.isPrivate) { windows.append(privateWindow) }
        return windows
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                focusedWindowFor context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        guard let browser, let active = browser.active else { return nil }
        return browser.extensionWindow(for: active, context: context)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                openNewTabUsing configuration: WKWebExtension.TabConfiguration,
                                for context: WKWebExtensionContext) async throws -> (any WKWebExtensionTab)? {
        guard let browser, let url = configuration.url else { return nil }
        let privately = browser.active?.isPrivate == true || configuration.window is PrivateExtensionWindow
        guard !privately || context.hasAccessToPrivateData else { return nil }
        if url.scheme == "webkit-extension" {
            try present(url, in: context)
            return nil
        }
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? "") else {
            throw ExtensionFailure("Only web addresses can open in a tab.")
        }
        return browser.open(url, private: privately, behind: !configuration.shouldBeActive)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                openOptionsPageFor context: WKWebExtensionContext) async throws {
        guard let url = context.optionsPageURL else { throw ExtensionFailure("No options page.") }
        try present(url, in: context)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                presentActionPopup action: WKWebExtension.Action,
                                for context: WKWebExtensionContext) async throws {
        guard let top = Present.top(), canRun(in: context), let popup = action.popupViewController else {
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
        guard (tab as? Tab)?.isPrivate != true || context.hasAccessToPrivateData else { return ([], nil) }
        return (permissions.intersection(context.currentPermissions), nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissionMatchPatterns patterns: Set<WKWebExtension.MatchPattern>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async
        -> (Set<WKWebExtension.MatchPattern>, Date?) {
        guard (tab as? Tab)?.isPrivate != true || context.hasAccessToPrivateData else { return ([], nil) }
        return (patterns.intersection(context.currentPermissionMatchPatterns), nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissionToAccess urls: Set<URL>,
                                in tab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext) async
        -> (Set<URL>, Date?) {
        guard (tab as? Tab)?.isPrivate != true || context.hasAccessToPrivateData else { return ([], nil) }
        return (urls.filter { context.hasAccess(to: $0, in: tab) }, nil)
    }

    func present(_ url: URL, in context: WKWebExtensionContext) throws {
        let privately = browser?.active?.isPrivate == true
        guard !privately || context.hasAccessToPrivateData,
              controller.extensionContext(for: url) === context,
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
        view.privateMode = privately
        web.navigationDelegate = view
        top.present(UINavigationController(rootViewController: view), animated: true)
        web.load(URLRequest(url: url))
    }
}

/// Never let a normal website replace a privileged options page.
@available(iOS 18.4, *)
private final class ExtensionPage: UIViewController, WKNavigationDelegate {
    var origin: URL?
    var privateMode = false
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if url.scheme == origin?.scheme && url.host == origin?.host {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated, ["http", "https"].contains(url.scheme ?? ""),
               let browser = ExtensionManager.shared.browser {
                browser.open(url, private: privateMode || browser.active?.isPrivate == true, behind: true)
            }
        }
    }
}
