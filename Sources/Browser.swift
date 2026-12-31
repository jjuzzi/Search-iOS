import SwiftUI
import WebKit
import Combine
import Photos

// Everything the app knows: which tabs exist, which one is showing, and what is
// summoned over it.

@MainActor
final class Browser: NSObject, ObservableObject {
    @Published private(set) var tabs: [Tab] = [] {
        didSet { if #available(iOS 18.4, *) { extensionTabsChanged(from: oldValue) } }
    }
    @Published private(set) var activeID: Tab.ID? {
        didSet { if #available(iOS 18.4, *) { extensionActiveChanged(from: oldValue) } }
    }

    @Published var editing = false {
        didSet {
            Keyboard.fieldUp = editing
            // The keyboard leaves the moment the field is put away, not when
            // the field's own exit has finished animating: until then the
            // field would still be first responder, and the keyboard would
            // wait for it.
            if oldValue, !editing {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                NotificationCenter.default.post(name: Keyboard.release, object: nil)
            }
        }
    }
    @Published var typed = "" {
        didSet {
            // Two spaces after a site's name: into that site's search.
            // Taken once the keyboard's own change is through: emptied from
            // inside it, the text field kept its own "red " beside the chip.
            if site == nil, let words = SiteSearch.doubleSpaced(typed), let named = SiteSearch.match(words) {
                let now = typed
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.site == nil, self.typed == now else { return }
                    self.enter(named)
                }
                return
            }
            guess()
        }
    }
    /// The site whose search what is typed goes to (its chip in the field),
    /// or nil for the engine. See SiteSearch.swift.
    @Published private(set) var site: SearchSite?
    /// The site the words typed so far name: offered first as "Search …".
    @Published private(set) var siteOffer: SearchSite?
    @Published private(set) var offers: [Suggestion] = []
    @Published private(set) var ending: String?
    /// Asked for the sheet of every tab. The sheet's own position belongs to
    /// the gesture that moves it; this only says where it should end up.
    @Published var showingTabs = false
    /// Which tabs the tabs screen shows: the private ones, or the others.
    /// Follows the page in front while the screen is away.
    @Published var privateView = false
    /// The pill held: the page's own menu.
    @Published var holding = false
    /// The system's find bar is up; the pill steps aside for it.
    @Published var finding = false
    @Published var settings = false
    @Published var extensionSheet = false
    /// The bookmarks, and the other devices' tabs.
    @Published var showingBookmarks = false
    /// The folder the bookmarks open on (a folder tapped on New tab).
    var bookmarkFolder: Bookmark.ID?
    @Published var showingOthers = false
    /// "This site", out of the page's menu.
    @Published var siteSheet = false
    /// Hide Elements: the page in front is being picked from (Site.swift).
    @Published var zapping: Zapping?
    /// The screen has room for the sidebar (Shell), whether or not it shows.
    @Published var roomy = false
    /// What a private tab took off its pages: for that tab only, never
    /// written down.
    var passingVeils: [UUID: [Veil]] = [:]
    /// The hidden thing shown again, outlined, from This site's list.
    @Published var peekedVeil: String?
    /// Held the count: close every tab?
    @Published var askingCloseAll = false
    /// The flame tapped: asked once before everything goes.
    @Published var askingFire = false
    /// Private tabs behind Face ID until it's given.
    @Published var locked = false
    /// The last tab closed from the tabs and the fresh one that took its
    /// place: the fresh page grows from the closed card's spot at once,
    /// instead of waiting for a card of its own to be laid out first.
    var tookPlace: (old: Tab.ID, new: Tab.ID)?
    /// What the search engine proposes for the words typed, when asked to.
    @Published private(set) var searches: [Suggestion] = []
    private var asking: URLSessionDataTask?
    /// Pages closed lately, newest first, to bring back.
    @Published private(set) var closed: [Session.Entry] = []
    private var findWatch: NSObjectProtocol?
    /// Bumped when what was typed can't be anywhere. The field shivers.
    @Published private(set) var refusals = 0
    /// A word over the pill, and gone: the Mac's toasts.
    @Published private(set) var toast: String?
    /// What a tap on the toast does, when it offers something ("Open").
    @Published private(set) var toastAction: (() -> Void)?
    private var toastTimer: DispatchWorkItem?

    let history = History()
    /// How far the pill is folded. Its own object, so that a page scrolling
    /// redraws the pill and nothing else.
    let chrome = Chrome()
    /// The screen's safe area, for telling each page how much of it the
    /// status bar and the pill cover.
    var safe = EdgeInsets() { didSet { if safe != oldValue { cover(); rail = Rail.of(safe) } } }
    /// The column beside the camera, where the Duo's screens have one.
    @Published private(set) var rail = Rail()
    /// Whether this iPhone has a hinge (iPhone Duo), learned at launch so
    /// pages run the full width under the camera column without affecting
    /// other iPhones.
    private(set) var foldable = false

    func markFoldable() {
        guard !foldable else { return }
        foldable = true
        cover()
    }

    private var bag = Set<AnyCancellable>()
    private var saving = false
    #if EXTENSION_TESTS && targetEnvironment(simulator)
    var browserObserverCount: Int { bag.count }
    #endif

    var active: Tab? { tabs.first { $0.id == activeID } }
    var activeIndex: Int? { tabs.firstIndex { $0.id == activeID } }
    var completed: String { typed + (ending ?? "") }
    var pinnedCount: Int { tabs.filter { $0.pin != nil }.count }

    /// The page either side of this one, as walking the pill reaches them.
    func neighbour(_ step: Int) -> Tab? {
        guard let here = activeIndex else { return nil }
        let there = here + step
        return tabs.indices.contains(there) ? tabs[there] : nil
    }

    override init() {
        super.init()
        if #available(iOS 18.4, *) { ExtensionManager.shared.start(self) }
        defer {
            offering = Offering(self, prefs: .shared)
            Sync.shared.browser = self
            if Prefs.shared.sync { Sync.shared.start() }
        }
        Shield.shared.compile()
        chrome.moved = { [weak self] in
            guard let self, let tab = self.active else { return }
            self.cover(tab)
        }
        Favicons.shared.arrived = { [weak self] key, image in
            for tab in self?.tabs ?? [] where tab.address.flatMap(Favicons.key) == key {
                tab.icon = image
            }
        }
        // Dark pages turned on or off, switched for a site, or Search
        // turned light or dark (Dusk.swift): every open page follows.
        Dusk.shared.$revision
            .dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.redusk() } }
            .store(in: &bag)
        // Whichever tab comes to the front loads, if it hasn't yet: one
        // brought back from yesterday, or a pin from another device.
        $activeID
            .removeDuplicates()
            .sink { [weak self] id in self?.tabs.first { $0.id == id }?.wake() }
            .store(in: &bag)
        let saved = Session.read()
        guard !saved.tabs.isEmpty else {
            adopt(Tab())
            // Not under the welcome: the keyboard came up over it with no
            // field in sight. The welcome opens the field when it's done.
            editing = Prefs.shared.welcomed
            return
        }
        // Every tab comes back with its address, title and picture, and
        // none loads until it's shown: the one in front now, the rest when
        // they're reached. Nine tabs from yesterday cost nothing today.
        // Tabs left alone longer than asked are closed on the way in;
        // pinned ones never.
        let limit = Prefs.shared.autoClose.interval
        for entry in saved.tabs {
            guard let url = URL(string: entry.url) else { continue }
            if let limit, entry.pin == nil, let seen = entry.seen, Date().timeIntervalSince(seen) > limit {
                Snapshots.remove(entry.key ?? "")
                continue
            }
            let tab = Tab(key: entry.key ?? UUID().uuidString)
            prepare(tab)
            tab.pin = entry.pin
            tab.pinID = entry.pinID
            tab.pinHome = entry.home.flatMap(URL.init(string:))
            tab.pinName = entry.pinName
            tab.seen = entry.seen ?? Date()
            tab.restore(url, title: entry.title, history: entry.history)
            if tab.icon == nil { Favicons.shared.prefetch(url) }
            tabs.append(tab)
        }
        closed = Session.readClosed()
        if tabs.isEmpty || saved.active < 0 {
            // Left on a new tab (or a private one): back on a new tab.
            let fresh = Tab()
            prepare(fresh)
            tabs.append(fresh)
            activeID = fresh.id
            editing = Prefs.shared.welcomed
        } else {
            activeID = tabs[min(max(0, saved.active), tabs.count - 1)].id
        }
        active?.wake()
        Snapshots.prune(keeping: Set(tabs.map(\.key)))
    }

    /// The page offered to one's own Mac, while Handoff is on.
    private(set) var offering: Offering?

    /// The app going to the background: the page in front is pictured, so it
    /// is what comes back first next time.
    func rest() {
        active?.capture()
        remember(now: true)
    }

    // MARK: - tabs

    func newTab(private: Bool = false) {
        // Already on an empty new tab: that one, not another beside it.
        if let here = active, here.isBlank, here.pin == nil, here.isPrivate == `private` {
            chrome.unfold(animated: false)
            site = nil
            typed = ""
            editing = true
            showingTabs = false
            return
        }
        // From the tabs, the page in front is hidden under its picture:
        // pictured again it would come out blank.
        if !showingTabs { active?.capture() }
        let tab = `private`
            ? Tab(configuration: Web.configuration(private: true), isPrivate: true)
            : Tab()
        adopt(tab)
        activeID = tab.id
        chrome.unfold(animated: false)
        site = nil
        typed = ""
        editing = true
        showingTabs = false
    }

    /// A link from another app.
    func open(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return }
        // An empty private tab in front (the app icon's New Private Tab)
        // doesn't take a link from another app: that one is ordinary.
        if let active, active.isBlank, !active.isPrivate {
            active.go(to: url)
        } else {
            active?.capture()
            let tab = Tab()
            adopt(tab)
            activeID = tab.id
            tab.go(to: url)
        }
        editing = false
        showingTabs = false
        holding = false
        chrome.unfold(animated: false)
        remember()
    }

    /// Drops an untouched new tab when leaving it for another tab.
    private func dropBlank(leaving next: Tab) {
        guard let here = active, here.isBlank, here.pin == nil, here.id != next.id else { return }
        tabs.removeAll { $0.id == here.id }
        here.close()
        if here.isPrivate, !tabs.contains(where: \.isPrivate) {
            Downloads.shared.privateSessionEnded(); Web.forgetPrivate()
            locked = false
        }
    }

    func select(_ tab: Tab) {
        // Picked from the tabs: the page was pictured as it went into its
        // card, and is hidden under that picture now, so pictured again it
        // would come out blank.
        let fromTabs = showingTabs
        showingTabs = false
        guard tab.id != activeID else { return }
        if !fromTabs { active?.capture() }
        dropBlank(leaving: tab)
        tab.seen = Date()
        activeID = tab.id
        editing = false
        chrome.unfold(animated: false)
        remember()
    }

    func close(_ tab: Tab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        // A pinned tab is put down, not closed: the letter keeps its place.
        if tab.pin != nil {
            tab.close()
            let fresh = Tab()
            prepare(fresh)
            fresh.pin = tab.pin
            fresh.pinID = tab.pinID
            fresh.pinHome = tab.pinHome
            fresh.pinName = tab.pinName
            // Back to the page it was pinned at, as a pin in Arc goes home.
            if let url = tab.pinHome ?? tab.address { fresh.go(to: url) }
            tabs[index] = fresh
            if activeID == tab.id { activeID = fresh.id }
            remember()
            return
        }
        bury(tab)
        tab.close()
        tabs.remove(at: index)
        // The last private tab gone: its cookie jar goes with it.
        if tab.isPrivate, !tabs.contains(where: \.isPrivate) { Downloads.shared.privateSessionEnded(); Web.forgetPrivate() }
        if tabs.isEmpty {
            activeID = nil
            newTab()
            if let fresh = activeID { tookPlace = (tab.id, fresh) }
            return
        }
        if activeID == tab.id { activeID = tabs[min(index, tabs.count - 1)].id }
        if !tabs.contains(where: \.isPrivate) { locked = false }
        remember()
    }

    /// A closed page, kept to be brought back. Never a private one.
    private func bury(_ tab: Tab) {
        guard !tab.isPrivate, let url = tab.address, url.scheme?.hasPrefix("http") == true else { return }
        closed.insert(Session.Entry(url: url.absoluteString, title: tab.title, pin: nil, key: nil), at: 0)
        if closed.count > 20 { closed.removeLast(closed.count - 20) }
        Session.writeClosed(closed)
    }

    /// The last page closed, or the one picked, open again in front.
    func reopen(_ entry: Session.Entry? = nil) {
        guard let entry = entry ?? closed.first, let url = URL(string: entry.url) else {
            say(String(localized: "Nothing to reopen"))
            return
        }
        closed.removeAll { $0.url == entry.url && $0.title == entry.title }
        Session.writeClosed(closed)
        // An empty tab in front takes it; otherwise it comes back beside it.
        if let here = active, here.isBlank, !here.isPrivate {
            here.go(to: url)
        } else {
            active?.capture()
            let tab = Tab()
            prepare(tab)
            let here = activeIndex.map { $0 + 1 } ?? tabs.count
            tabs.insert(tab, at: min(here, tabs.count))
            tab.go(to: url)
            activeID = tab.id
        }
        editing = false
        showingTabs = false
        chrome.unfold(animated: false)
        remember()
    }

    /// The list of closed pages, gone with the history.
    func forgetClosed() {
        closed = []
        Session.writeClosed([])
    }

    /// Every tab but the pinned ones.
    func closeAll() {
        let going = tabs.filter { $0.pin == nil }
        for tab in going.reversed() { bury(tab) }
        for tab in going { tab.close() }
        tabs.removeAll { $0.pin == nil }
        Downloads.shared.privateSessionEnded(); Web.forgetPrivate()
        locked = false
        activeID = nil
        newTab()
        remember()
    }

    /// The Fire button: every tab but the pins, private ones too, the
    /// history, the closed pages, the icons and every site's cookies and
    /// data. Nothing is kept to bring back. Pins stay, back at their page.
    func burn() {
        let going = tabs.filter { $0.pin == nil }
        for tab in going { tab.close() }
        tabs.removeAll { $0.pin == nil }
        Downloads.shared.privateSessionEnded(); Web.forgetPrivate()
        locked = false
        history.forget()
        Favicons.shared.forgetAll()
        forgetClosed()
        activeID = nil
        newTab()
        remember()
        // The pins go home, as when one is closed, once the sites' data is
        // gone: loaded before, they would set their cookies again.
        WKWebsiteDataStore.default().removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast
        ) { [weak self] in
            guard let self else { return }
            for tab in self.tabs where tab.pin != nil { self.close(tab) }
            if let blank = self.tabs.first(where: { $0.pin == nil && $0.isBlank }) { self.activeID = blank.id }
        }
    }

    /// A tab dragged to another place among the others.
    /// The tab in front, picked from the tabs by a drag that's still under
    /// way: the tabs stay, for now.
    func hold(_ tab: Tab) {
        guard tab.id != activeID else { return }
        dropBlank(leaving: tab)
        tab.seen = Date()
        activeID = tab.id
        editing = false
        chrome.unfold(animated: false)
        remember()
    }

    func move(_ tab: Tab, before target: Tab) {
        guard tab.id != target.id,
              let from = tabs.firstIndex(where: { $0.id == tab.id }),
              let to = tabs.firstIndex(where: { $0.id == target.id }),
              (tab.pin == nil) == (target.pin == nil)
        else { return }
        tabs.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        remember()
    }

    func pin(_ tab: Tab) {
        // The sheet lists pins from the tabs; a pin set or taken off is a
        // change to the list even when no tab moves.
        objectWillChange.send()
        guard tab.pin == nil else {
            tab.pin = nil
            tab.pinID = nil
            tab.pinHome = nil
            tab.pinName = nil
            // The last one, by hand: the only empty list iCloud may get.
            if !tabs.contains(where: { $0.pin != nil }) { Sync.shared.pinsClearedByHand = true }
            remember()
            return
        }
        Sync.shared.pinsClearedByHand = false
        let host = tab.address.map { Address.host($0) } ?? ""
        tab.pinID = UUID()
        tab.pinHome = tab.address
        tab.pin = host.first.map { String($0).uppercased() } ?? "•"
        if let here = tabs.firstIndex(where: { $0.id == tab.id }) {
            let home = max(0, pinnedCount - 1)
            if here != home {
                tabs.move(fromOffsets: IndexSet(integer: here), toOffset: home > here ? home + 1 : home)
            }
        }
        remember()
    }

    /// A tab made elsewhere (a pin from iCloud), ready to be put in.
    func bring(_ tab: Tab) { prepare(tab) }

    /// The tabs in a new order, from iCloud's pins.
    func setTabs(_ next: [Tab]) {
        for tab in tabs where !next.contains(tab) { tab.close() }
        tabs = next
        if !tabs.contains(where: { $0.id == activeID }) { activeID = tabs.first?.id }
    }

    private func adopt(_ tab: Tab) {
        prepare(tab)
        tabs.append(tab)
        if activeID == nil { activeID = tab.id }
    }

    /// Tells every page what the status bar and the pill cover, so a page's
    /// fixed bar or button at the bottom sits above the pill, as it does
    /// above Safari's, while the page itself still runs under it.
    func cover() {
        for tab in tabs { cover(tab) }
    }

    private func cover(_ tab: Tab) {
        guard safe.bottom > 0 || safe.top > 0 || foldable else { return }
        let foot = Metrics.foot(safe.bottom)
        let least = Metrics.footFolded(safe.bottom)
        // As in Safari: what the bar covers follows the bar as it folds, so
        // a page's fixed button at the bottom goes down with it.
        let now = foot - (foot - least) * chrome.fold
        tab.cover(top: safe.top, bottom: now, least: least, most: foot, wide: foldable)
    }

    private func prepare(_ tab: Tab) {
        // Re-adopting a tab must not duplicate address observers. Browser-wide
        // observers stay in bag; per-tab ones are released even on close/peek.
        guard !tab.isClosed else { return }
        tab.browserSubscriptions.removeAll()
        tab.web.navigationDelegate = self
        tab.web.uiDelegate = self
        if !tab.web.gestureRecognizers.orEmpty.contains(where: { $0 is Peeker }) {
            tab.web.addGestureRecognizer(Peeker { [weak self, weak tab] target in
                guard let self, let tab, self.peek == nil, self.zapping == nil,
                      self.activeID == tab.id, self.tabs.contains(tab) else { return }
                if target.hasImage {
                    self.imageMenu(target, from: tab)
                } else if let url = target.link {
                    self.peek(url, from: tab)
                }
            })
        }
        if !tab.web.gestureRecognizers.orEmpty.contains(where: { $0 is Swiper }) {
            tab.web.addGestureRecognizer(Swiper(web: tab.web))
        }
        let controller = tab.web.configuration.userContentController
        controller.removeScriptMessageHandler(forName: Zap.handler)
        controller.add(ZapRelay(self), name: Zap.handler)
        cover(tab)
        tab.scrolled = { [weak self, weak tab] event in
            guard let self, let tab, tab.id == self.activeID else { return }
            self.chrome.follow(event)
        }
        tab.$address
            .removeDuplicates { $0.flatMap(Favicons.key) == $1.flatMap(Favicons.key) }
            .sink { [weak tab] url in
                // Another site: its own icon if one is known, its letter if not.
                tab?.icon = url.flatMap { Favicons.shared.cached($0) }
            }
            .store(in: &tab.browserSubscriptions)
        tab.$address
            .dropFirst()
            .sink { [weak self] _ in self?.remember() }
            .store(in: &tab.browserSubscriptions)
    }

    // MARK: - the page's own menu

    /// The article alone, or the page again.
    func read(_ tab: Tab) {
        if tab.reading {
            tab.reading = false
            tab.web.reload()
            return
        }
        tab.web.evaluateJavaScript(Reader.script) { [weak self, weak tab] answer, _ in
            MainActor.assumeIsolated {
                if (answer as? String) == "read" {
                    tab?.reading = true
                } else {
                    Feel.refuse()
                    self?.say(String(localized: "Nothing to read here"))
                }
            }
        }
    }

    /// Ads on or off for the site this tab is on, for this page and every
    /// one after it on the site.
    func shield(_ tab: Tab) {
        guard let host = tab.address?.host()?.lowercased() else { return }
        let off = !Shield.shared.isPaused(on: host)
        Shield.shared.pause(host, off)
        say(off ? String(localized: "Ads allowed on \(Address.host(tab.address!))") : String(localized: "Ads blocked on \(Address.host(tab.address!))"))
        tab.web.reload()
    }

    /// The share sheet, with the page itself among the things shared, so
    /// iOS can offer to add it to the Home Screen.
    func share(_ tab: Tab) {
        guard let url = tab.address else { return }
        let info = UIPrintInfo(dictionary: nil)
        info.jobName = tab.label
        info.outputType = .general
        Present.share([url, tab.web, info, tab.web.viewPrintFormatter()], extra: [PDFActivity(tab: tab)])
    }

    /// The system's own find bar, over the keyboard.
    func find(_ tab: Tab) {
        finding = true
        tab.web.findInteraction?.presentFindNavigator(showingReplace: false)
        // The find bar rides on the keyboard and goes with it.
        findWatch = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                withAnimation(Motion.quick) { self.finding = false }
                if let watch = self.findWatch { NotificationCenter.default.removeObserver(watch) }
                self.findWatch = nil
            }
        }
    }

    func say(_ words: String, action: (() -> Void)? = nil) {
        toastTimer?.cancel()
        withAnimation(Motion.settle) {
            toast = words
            toastAction = action
        }
        let gone = DispatchWorkItem { [weak self] in
            withAnimation(Motion.settle) {
                self?.toast = nil
                self?.toastAction = nil
            }
        }
        toastTimer = gone
        // Longer when it offers something, so there is time to take it.
        DispatchQueue.main.asyncAfter(deadline: .now() + (action == nil ? 1.7 : 5), execute: gone)
    }

    /// The toast tapped: what it offered, then it goes.
    func takeToast() {
        guard let action = toastAction else { return }
        toastTimer?.cancel()
        withAnimation(Motion.settle) {
            toast = nil
            toastAction = nil
        }
        action()
    }

    /// A link held and sent to a tab of its own, in front or behind.
    // MARK: - a link held

    /// A link held: its page, live, over the one it's on.
    struct Peek: Identifiable {
        let id = UUID()
        let tab: Tab
        let url: URL
    }
    @Published var peek: Peek?

    func peek(_ url: URL, from opener: Tab?) {
        let tab = opener?.isPrivate == true
            ? Tab(configuration: Web.configuration(private: true), isPrivate: true)
            : Tab()
        prepare(tab)
        // In its card nothing covers it: no clock over its top, no bar
        // over its foot. Put right when it becomes a tab.
        tab.cover(top: 0, bottom: 0, least: 0, most: 0)
        tab.go(to: url)
        unselect(opener)
        Feel.nudge()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { peek = Peek(tab: tab, url: url) }
    }

    /// The peeked page kept, as it is, scrolled where it was left: a tab
    /// beside this one, in front or behind.
    func keepPeek(behind: Bool) {
        guard let kept = peek?.tab else { return }
        unselect(active)
        PeekTap.remove(from: kept.web)
        let here = activeIndex.map { $0 + 1 } ?? tabs.count
        tabs.insert(kept, at: min(here, tabs.count))
        cover(kept)
        if behind {
            Feel.tick()
            say(String(localized: "Opened in background"))
        } else {
            active?.capture()
            activeID = kept.id
            editing = false
            holding = false
            showingTabs = false
            chrome.unfold(animated: false)
        }
        // At once: the page is already where it will stay, full screen.
        peek = nil
        remember()
    }

    /// The hold that peeked a link also picked a word under it: let it go.
    /// Again when the peek closes, as iOS may pick it after the peek opens.
    private func unselect(_ tab: Tab?) {
        tab?.web.evaluateJavaScript("window.getSelection && window.getSelection().removeAllRanges()")
    }

    func dropPeek() {
        unselect(active)
        let gone = peek?.tab
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { peek = nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { gone?.close() }
    }

    @discardableResult
    func open(_ url: URL, private: Bool, behind: Bool, request: URLRequest? = nil) -> Tab {
        let tab = `private`
            ? Tab(configuration: Web.configuration(private: true), isPrivate: true)
            : Tab()
        prepare(tab)
        let here = activeIndex.map { $0 + 1 } ?? tabs.count
        tabs.insert(tab, at: min(here, tabs.count))
        tab.go(to: request ?? URLRequest(url: url))
        if behind {
            Feel.tick()
            say(String(localized: "Opened in background"))
        } else {
            active?.capture()
            activeID = tab.id
            editing = false
            holding = false
            showingTabs = false
            chrome.unfold(animated: false)
        }
        remember()
        return tab
    }

    // MARK: - the field

    /// The address in front, to paste somewhere else.
    func copyAddress(_ tab: Tab) {
        guard let url = tab.address else { return }
        UIPasteboard.general.url = url
        say(String(localized: "Address copied"))
    }

    /// What was copied: gone to, or searched for.
    func pasteAndGo() {
        let words = UIPasteboard.general.url?.absoluteString ?? UIPasteboard.general.string ?? ""
        guard let url = Address.destination(for: words) else {
            say(String(localized: "Nothing to paste"))
            return
        }
        holding = false
        if active == nil { newTab() }
        typingTab()?.go(to: url)
        putAway()
    }

    func edit() {
        // On a page of search results, the words searched for, to correct
        // them; anywhere else, the address.
        site = nil
        typed = active?.address.map {
            Engine.words(in: $0, custom: Prefs.shared.customEngine) ?? Address.pretty($0)
        } ?? ""
        holding = false
        editing = true
    }

    func dismiss() {
        putAway()
    }

    /// The field goes back to being the pill, on the keyboard's own curve,
    /// whichever way it was put away: tapped outside, dragged down, Go, or a
    /// suggestion. Said here rather than left to whoever watches `editing`,
    /// so no way out of the field can skip the animation.
    private func putAway() {
        // The keyboard is let go first, on its own: giving up the caret
        // inside the animated change made SwiftUI settle the field's exit
        // there and then, unanimated (the field vanished in one frame).
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        withAnimation(UIAccessibility.isReduceMotionEnabled ? Motion.quick : Keyboard.curve(0.3)) {
            editing = false
        }
        // What was typed stays while the field fades: emptied now, the
        // placeholder would flash in it on the way out. `edit` and `newTab`
        // set it afresh.
    }

    /// Into a site's search: its chip in the field, the field emptied for
    /// the words.
    func enter(_ named: SearchSite) {
        Feel.tick()
        siteOffer = nil
        site = named
        typed = ""
        // And out of the text field itself, through the field: set from
        // here, the binding's "" left UIKit's own copy ("red ") showing.
        DispatchQueue.main.async { Keyboard.emptyField() }
        offers = []
        searches = []
        ending = nil
    }

    /// Back to the engine: the chip taken away.
    func leaveSite() {
        site = nil
        guess()
    }

    func submit() {
        if let site {
            let words = typed.trimmingCharacters(in: .whitespaces)
            guard let url = words.isEmpty ? site.home : site.url(for: words) else {
                refusals += 1
                return
            }
            if active == nil { newTab() }
            typingTab()?.go(to: url)
            putAway()
            return
        }
        let target = ending != nil
            ? Address.destination(for: completed)
            : Address.destination(for: typed)
        guard let url = target else {
            refusals += 1
            return
        }
        if active == nil { newTab() }
        typingTab()?.go(to: url)
        putAway()
    }

    /// Where what was typed goes: the tab in front, but never a pin. A pin
    /// keeps its own site; a search or an address typed from it opens in a
    /// tab of its own, so the pin isn't left on the results (a tester found
    /// their searches "inside" a pin, with no way back).
    private func typingTab() -> Tab? {
        guard let here = active, here.pin != nil else { return active }
        here.capture()
        let tab = Tab()
        adopt(tab)
        activeID = tab.id
        return tab
    }

    /// A tab picked from the sidebar while a new tab waited for typing: that
    /// blank tab goes, as when an open tab is picked from the suggestions.
    func pickBeside(_ tab: Tab) {
        if let here = active, here.isBlank, here.pin == nil, here.id != tab.id {
            if editing { putAway() }
            tabs.removeAll { $0.id == here.id }
            here.close()
        }
        select(tab)
    }

    func take(_ offer: Suggestion) {
        if let id = offer.tab, let there = tabs.first(where: { $0.id == id }) {
            putAway()
            // A blank tab that was only ever for typing goes.
            if let here = active, here.isBlank, here.id != there.id {
                tabs.removeAll { $0.id == here.id }
                here.close()
            }
            select(there)
            return
        }
        typingTab()?.go(to: offer.url)
        putAway()
    }

    private func guess() {
        let words = typed.trimmingCharacters(in: .whitespaces)
        // In a site's search the words are that site's: nothing else offered.
        guard !words.isEmpty, site == nil else {
            offers = []
            searches = []
            ending = nil
            siteOffer = nil
            asking?.cancel()
            return
        }
        siteOffer = SiteSearch.match(words)
        let open = openTabs(for: words)
        var taken = Set(open.map(\.key))
        let marked = bookmarked(words).filter { !taken.contains($0.key) }
        taken.formUnion(marked.map(\.key))
        let places = history.suggestions(for: typed, limit: 4).filter { !taken.contains($0.key) }
        offers = Array((open + marked + places).prefix(4))
        ending = history.completion(for: typed, among: places)
        suggestSearches(for: words)
    }

    /// Bookmarks whose name or address has the words in it.
    private func bookmarked(_ words: String) -> [Suggestion] {
        let needle = words.lowercased()
        guard needle.count >= 2 else { return [] }
        return Bookmarks.flat(Bookmarks.shared.roots).compactMap { mark -> Suggestion? in
            guard let raw = mark.url, let url = URL(string: raw) else { return nil }
            let key = Address.pretty(url).lowercased()
            let bare = key.hasPrefix("www.") ? String(key.dropFirst(4)) : key
            guard bare.hasPrefix(needle) || bare.contains("." + needle) || mark.title.lowercased().contains(needle)
            else { return nil }
            return Suggestion(key: bare, title: mark.title, url: url)
        }
        .prefix(2)
        .map { $0 }
    }

    /// Tabs already open on what is being typed, other than this one.
    private func openTabs(for words: String) -> [Suggestion] {
        let needle = words.lowercased()
        guard needle.count >= 2 else { return [] }
        let privately = active?.isPrivate ?? false
        return tabs.compactMap { tab -> Suggestion? in
            guard tab.id != activeID, tab.isPrivate == privately, let url = tab.address else { return nil }
            let key = Address.pretty(url).lowercased()
            let bare = key.hasPrefix("www.") ? String(key.dropFirst(4)) : key
            guard bare.hasPrefix(needle) || bare.contains("." + needle) || tab.title.lowercased().contains(needle)
            else { return nil }
            return Suggestion(key: bare, title: tab.title, url: url, tab: tab.id)
        }
        .prefix(2)
        .map { $0 }
    }

    /// The engine's own suggestions, when they were asked for, and never
    /// from a private tab: what is typed goes to the engine as it is typed.
    private func suggestSearches(for words: String) {
        asking?.cancel()
        guard Prefs.shared.engineSuggestions, active?.isPrivate == false,
              Address.url(from: words) == nil,
              let url = Prefs.shared.engine.suggestions(for: words, custom: Prefs.shared.customSuggest)
        else {
            searches = []
            return
        }
        let template = Prefs.shared.searchTemplate
        let task = URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            let found = data.map(Engine.parseSuggestions) ?? []
            DispatchQueue.main.async {
                guard let self, self.typed.trimmingCharacters(in: .whitespaces) == words else { return }
                self.searches = found.prefix(4).compactMap { phrase in
                    Engine.url(for: phrase, template: template).map {
                        Suggestion(key: phrase, title: "", url: $0, search: true)
                    }
                }
            }
        }
        asking = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard self?.asking === task else { return }
            task.resume()
        }
    }

    // MARK: - between launches

    func remember(now: Bool = false) {
        if now {
            Session.write(shape)
            Sync.shared.publish(self)
            return
        }
        guard !saving else { return }
        saving = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            saving = false
            Session.write(shape)
            Sync.shared.publish(self)
        }
    }

    /// What is written down: every tab that has a web address, private
    /// ones never.
    private var shape: Session.Shape {
        let kept = tabs.filter { !$0.isPrivate && $0.address?.scheme?.hasPrefix("http") == true }
        return Session.Shape(
            tabs: kept.map { tab in
                Session.Entry(
                    url: tab.address!.absoluteString, title: tab.title, pin: tab.pin, key: tab.key,
                    seen: tab.id == activeID ? Date() : tab.seen,
                    pinID: tab.pinID, home: tab.pinHome?.absoluteString, pinName: tab.pinName,
                    history: tab.history
                )
            },
            // On an empty tab or a private one, which aren't written down:
            // -1, so the next launch opens on a new tab, not the first pin.
            active: kept.firstIndex { $0.id == activeID } ?? -1
        )
    }
}

extension Browser: WKNavigationDelegate, WKUIDelegate {
    /// The page's process ended (iOS took its memory back while Search sat
    /// in the background): the page comes back where it was, history and all.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if let tab = tabs.first(where: { $0.web === webView }), tab.id == activeID {
            webView.reload()
        } else if let tab = tabs.first(where: { $0.web === webView }) {
            tab.needsReload = true
        }
    }

    /// Before each page: the ad blocker goes on or off for the site it's
    /// heading to, so "off for this site" holds for the whole page. Links
    /// that aren't for a browser (mail, phone, the App Store) go to the app
    /// that handles them.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor action: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        guard let url = action.request.url, let scheme = url.scheme?.lowercased() else {
            decisionHandler(.allow, preferences)
            return
        }
        // In a peek a tap is for opening the page, never for following a
        // link inside it.
        if let peek, peek.tab.web === webView, action.navigationType == .linkActivated {
            decisionHandler(.cancel, preferences)
            return
        }
        if scheme == "webkit-extension" {
            // WebKit checks web-accessible subresources. A regular tab can
            // never become a privileged extension page or send it to iOS.
            decisionHandler(action.targetFrame?.isMainFrame == false ? .allow : .cancel, preferences)
            return
        }
        if !["http", "https", "about", "data", "blob", "file"].contains(scheme) {
            decisionHandler(.cancel, preferences)
            if action.navigationType == .linkActivated || action.targetFrame?.isMainFrame != false {
                UIApplication.shared.open(url)
            }
            return
        }
        if action.targetFrame?.isMainFrame == true {
            armHiding(webView, for: url)
            // The computer's version of the site, when it was asked for.
            preferences.preferredContentMode = Sites.shared.prefs(url).desktop == true ? .desktop : .mobile
        }
        decisionHandler(.allow, preferences)
    }

    /// The site's text size and hidden bits, as soon as the page is its own.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let tab = tabs.first(where: { $0.web === webView }) else { return }
        apply(Sites.shared.prefs(tab.address), to: tab)
        tab.readGround()
        tab.readEdge(force: false)
        // A new page: what it measured is its own. Looked at once it has
        // drawn something (Dusk.swift).
        tab.duskNative = nil
        tab.duskFrames = []
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak tab] in
            if let self, let tab { self.duskLook(tab) }
        }
    }

    /// The camera and the microphone: as decided for the site, or asked.
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        let site = URL(string: "\(origin.protocol)://\(origin.host)")
        let prefs = Sites.shared.prefs(site)
        let asked: [Choice]
        switch type {
        case .camera: asked = [prefs.camera ?? .ask]
        case .microphone: asked = [prefs.microphone ?? .ask]
        default: asked = [prefs.camera ?? .ask, prefs.microphone ?? .ask]
        }
        if asked.contains(.deny) {
            decisionHandler(.deny)
        } else if asked.allSatisfy({ $0 == .allow }) {
            decisionHandler(.grant)
        } else {
            decisionHandler(.prompt)
        }
    }

    /// What a page can't show is a download.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor response: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        let attachment = (response.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") ?? false
        decisionHandler(response.canShowMIMEType && !attachment ? .allow : .download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        Downloads.shared.take(download, from: self, web: webView)
        // Keep the source tab alive. Closing a new download-only private tab
        // here used to end its private session before WebKit finished writing.
        // The Download Center is available immediately; the user can close
        // the source tab explicitly after the transfer.
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        Downloads.shared.take(download, from: self, web: webView)
    }

    /// Holding a link: open it in a new tab here or behind, copy it, share it.
    func webView(
        _ webView: WKWebView,
        contextMenuConfigurationForElement element: WKContextMenuElementInfo,
        completionHandler: @escaping @MainActor (UIContextMenuConfiguration?) -> Void
    ) {
        guard let url = element.linkURL, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            // Do not replace native actions for non-web links or image-only elements.
            completionHandler(UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { suggested in
                UIMenu(children: suggested)
            })
            return
        }
        let isPrivate = !webView.configuration.websiteDataStore.isPersistent
        // No preview of our own: WebKit shows the page itself above the menu.
        let menu = UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { suggested in
            var items: [UIMenuElement] = [
                UIAction(title: String(localized: "Open in New Tab"), image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                    self?.open(url, private: isPrivate, behind: false)
                },
                UIAction(title: String(localized: "Open in Background"), image: UIImage(systemName: "square.on.square")) { [weak self] _ in
                    self?.open(url, private: isPrivate, behind: true)
                },
                UIAction(title: String(localized: "Copy Link"), image: UIImage(systemName: "link")) { _ in
                    UIPasteboard.general.url = url
                },
                UIAction(title: String(localized: "Share…"), image: UIImage(systemName: "square.and.arrow.up")) { _ in
                    Present.share([url])
                },
            ]
            if !suggested.isEmpty {
                items.append(UIMenu(title: String(localized: "More Actions"), children: suggested))
            }
            return UIMenu(children: items)
        }
        completionHandler(menu)
    }

    /// The preview tapped: the link opens here.
    func webView(
        _ webView: WKWebView,
        contextMenuForElement element: WKContextMenuElementInfo,
        willCommitWithAnimator animator: UIContextMenuInteractionCommitAnimating
    ) {
        guard let url = element.linkURL else { return }
        animator.addCompletion { [weak webView] in
            webView?.load(URLRequest(url: url))
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        let tab = tabs.first { $0.web === webView }
        tab?.reading = false
        tab?.failure = nil
        // See-through while the new page has nothing drawn yet (see Tab).
        webView.isOpaque = false
    }

    /// A page that couldn't be reached: said, with a way to try again.
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(webView, error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(webView, error)
    }

    private func failed(_ webView: WKWebView, _ error: Error) {
        if !webView.isLoading { webView.isOpaque = true }
        let error = error as NSError
        // Stopped, replaced by another page, or handed to a download or an
        // app: not failures.
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        if error.domain == "WebKitErrorDomain", [102, 204].contains(error.code) { return }
        guard let tab = tabs.first(where: { $0.web === webView }) else { return }
        let url = (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? tab.address
        guard let url else { return }
        tab.failure = Tab.Failure(url: url, reason: Browser.reason(error))
    }

    private static func reason(_ error: NSError) -> String {
        guard error.domain == NSURLErrorDomain else { return error.localizedDescription }
        switch error.code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
            return String(localized: "You're offline.")
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return String(localized: "This site can't be found. Check the address.")
        case NSURLErrorTimedOut:
            return String(localized: "The site took too long to answer.")
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateNotYetValid,
             NSURLErrorServerCertificateHasUnknownRoot:
            return String(localized: "The site's secure connection can't be trusted.")
        case NSURLErrorCannotConnectToHost:
            return String(localized: "The site isn't answering.")
        default:
            return error.localizedDescription
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Drawn: opaque again, so a page without a background of its own
        // stays white under its text, as it was made.
        webView.isOpaque = true
        guard let tab = tabs.first(where: { $0.web === webView }),
              let url = tab.address
        else { return }
        if !tab.isPrivate { history.record(url, title: tab.title) }
        Favicons.shared.fetch(for: tab)
        duskLook(tab)
        tab.readGround()
        // Again once the page is built: a page can set its own text size.
        apply(Sites.shared.prefs(url), to: tab)
    }

    /// A link asking for a new window gets a new tab — a real one, built on
    /// the configuration WebKit hands over, so the page that opened it can
    /// still talk to it ("Sign in with…" windows need `window.opener`).
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for action: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // A full-size window a script opens onto another site, from a tap
        // on anything (the "click anywhere" ads of streaming and download
        // sites), is refused while Shield is on for the opener's site. A
        // real link (target=_blank), a form, a sized window (Sign in with…),
        // a blank one the page writes into, and anything on the opener's own
        // site still open as they always did.
        let openerHost = webView.url?.host()?.lowercased()
        if Shield.shared.enabled, !Shield.shared.isPaused(on: openerHost), Browser.popUnder(action, windowFeatures, from: webView.url) {
            // Refused, but not lost: the toast offers it, to open in a tab
            // of its own, as the Mac's blocked-window sign does. A button
            // opening a restaurant's menu on another host was refused at
            // every tap with no way through (mail, 1 Dec).
            let url = action.request.url
            let isPrivate = !webView.configuration.websiteDataStore.isPersistent
            say(String(localized: "Pop-up blocked"), action: url.map { url in
                { [weak self] in _ = self?.open(url, private: isPrivate, behind: false) }
            })
            return nil
        }
        // The child must not share the opener's content controller: closing
        // the child would strip the opener's scripts (the Mac learned this).
        configuration.userContentController = WKUserContentController()
        // A window opened from a private tab is private too: it shares the
        // opener's store, which WebKit has already put in the configuration.
        let opener = tabs.first { $0.web === webView }
        let tab = Tab(configuration: configuration, isPrivate: !webView.configuration.websiteDataStore.isPersistent)
        active?.capture()
        // Next to the tab it came from, as a link opened from the menu is.
        prepare(tab)
        let here = opener.flatMap { o in tabs.firstIndex { $0 === o } }.map { $0 + 1 } ?? tabs.count
        tabs.insert(tab, at: min(here, tabs.count))
        activeID = tab.id
        chrome.unfold(animated: false)
        return tab.web
    }

    /// A window a script opens, full size, onto a site other than the
    /// opener's: what an ad that takes over a tap looks like.
    static func popUnder(_ action: WKNavigationAction, _ features: WKWindowFeatures, from opener: URL?) -> Bool {
        if action.navigationType == .linkActivated || action.navigationType == .formSubmitted { return false }
        if features.width != nil || features.height != nil { return false }
        guard let target = action.request.url, let scheme = target.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let there = target.host()?.lowercased()
        else { return false }
        guard let here = opener?.host()?.lowercased() else { return false }
        // Signing in or paying somewhere else, in a window of its own, is
        // what such windows are for.
        let path = target.path().lowercased()
        let signing = ["accounts.", "login.", "auth.", "appleid.", "id.", "signin.", "sso."].contains { there.hasPrefix($0) }
            || ["oauth", "authorize", "/login", "/signin", "/sso", "/auth"].contains { path.contains($0) }
            || ["paypal.com", "stripe.com", "apple.com", "google.com", "microsoftonline.com", "live.com"].contains { site(there) == $0 }
        if signing { return false }
        // A document (a menu, a timetable, a form as a PDF) is what the
        // page's button was for: ads lead to pages, not files.
        let documents = ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "csv", "rtf", "pages", "numbers", "key", "epub"]
        if documents.contains(target.pathExtension.lowercased()) { return false }
        return site(here) != site(there)
    }

    /// A host's site, near enough: its last two labels, or three under a
    /// two-letter country's second level (bbc.co.uk, not co.uk).
    static func site(_ host: String) -> String {
        let labels = host.split(separator: ".")
        guard labels.count > 2 else { return host }
        let second = labels[labels.count - 2]
        let keep = labels.last!.count == 2 && ["co", "com", "org", "net", "ac", "gov", "edu", "ne", "or"].contains(second) ? 3 : 2
        return labels.suffix(keep).joined(separator: ".")
    }

    /// A page closing the window it opened.
    func webViewDidClose(_ webView: WKWebView) {
        guard let tab = tabs.first(where: { $0.web === webView }) else { return }
        close(tab)
    }
}

/// The pill's fold: 0 open, 1 folded down to the site's name.
@MainActor
final class Chrome: ObservableObject {
    @Published private(set) var fold: CGFloat = 0 {
        didSet { if fold != oldValue { moved?() } }
    }
    /// Where the fold came to rest: folded or open. Pages are told only
    /// when it settles, so a fixed button doesn't jitter with every scroll.
    private(set) var folded = false {
        didSet { if folded != oldValue { settled?() } }
    }
    var settled: (() -> Void)?
    /// Told whenever the fold changes, for what the page is told it covers.
    var moved: (() -> Void)?

    /// How far a page has to travel to fold the pill all the way.
    private let travel: CGFloat = 44

    func follow(_ event: Scrolled) {
        switch event {
        case .by(let delta):
            let next = min(1, max(0, fold + delta / travel))
            if next != fold { fold = next }
        case .top:
            unfold(animated: true)
        case .rest:
            let target: CGFloat = fold > 0.5 ? 1 : 0
            folded = target == 1
            guard target != fold else { return }
            withAnimation(Motion.settle) { fold = target }
        }
    }

    func unfold(animated: Bool) {
        folded = false
        guard fold != 0 else { return }
        if animated {
            withAnimation(Motion.settle) { fold = 0 }
        } else {
            fold = 0
        }
    }
}

enum Session {
    struct Entry: Codable {
        var url: String
        var title: String
        var pin: String?
        /// The name of its picture on disk.
        var key: String?
        /// When it was last the one in front.
        var seen: Date? = nil
        /// A pin's id, the page it was pinned at, its name: the Mac's.
        var pinID: UUID? = nil
        var home: String? = nil
        var pinName: String? = nil
        /// Its back and forward pages, as WebKit keeps them: so a tab
        /// brought back after iOS closed Search still goes back.
        var history: Data? = nil
    }

    struct Shape: Codable {
        var tabs: [Entry]
        var active: Int
    }

    private static var file: URL { Store.file("session.json") }

    static func read() -> Shape {
        guard let data = try? Data(contentsOf: file),
              let shape = try? JSONDecoder().decode(Shape.self, from: data)
        else { return Shape(tabs: [], active: 0) }
        return shape
    }

    private static var closedFile: URL { Store.file("closed.json") }

    static func readClosed() -> [Entry] {
        guard let data = try? Data(contentsOf: closedFile),
              let list = try? JSONDecoder().decode([Entry].self, from: data)
        else { return [] }
        return list
    }

    static func writeClosed(_ list: [Entry]) {
        let file = closedFile
        DispatchQueue.global(qos: .utility).async {
            guard let data = try? JSONEncoder().encode(list) else { return }
            try? data.write(to: file, options: .atomic)
        }
    }

    static func write(_ shape: Shape) {
        let file = Session.file
        DispatchQueue.global(qos: .utility).async {
            guard let data = try? JSONEncoder().encode(shape) else { return }
            try? data.write(to: file, options: .atomic)
        }
    }
}


/// A link or image held on the page. The isolated content world retains the
/// exact image element and source for the duration of this interaction only.
struct HeldElement {
    let token: String
    let link: URL?
    let image: URL?
    let hasImage: Bool
    let point: CGPoint
}

@MainActor
final class Peeker: UILongPressGestureRecognizer, UIGestureRecognizerDelegate {
    private let found: (HeldElement) -> Void

    init(found: @escaping (HeldElement) -> Void) {
        self.found = found
        super.init(target: nil, action: nil)
        minimumPressDuration = 0.4
        cancelsTouchesInView = false
        delegate = self
        addTarget(self, action: #selector(held))
    }

    fileprivate static let probe = """
    const e = document.elementFromPoint(x - window.scrollX, y - window.scrollY);
    const a = e && e.closest && e.closest('a[href]');
    const img = e && e.closest && e.closest('img');
    const src = img && (img.currentSrc || img.src);
    // Keep only one image per gesture, and never transmit anything on hold.
    const hasImage = !!(/^https?:$/.test(location.protocol) && src && /^(https?:|data:|blob:)/i.test(src));
    globalThis.__searchHeldImage = hasImage ? { token: token, img: img, src: src } : null;
    return {
      link: a && /^https?:/i.test(a.href) ? a.href : '',
      image: hasImage && /^https?:/i.test(src) && src.length < 8000 ? src : '',
      hasImage: hasImage
    };
    """

    @objc private func held() {
        guard state == .began, let web = view as? WKWebView else { return }
        let scroll = web.scrollView
        let at = location(in: scroll)
        let zoom = max(0.01, scroll.zoomScale)
        let point = location(in: web)
        let token = UUID().uuidString
        web.callAsyncJavaScript(Self.probe, arguments: ["x": at.x / zoom, "y": at.y / zoom, "token": token],
                                in: nil, in: .defaultClient) { [found] result in
            guard case .success(let value) = result, let values = value as? [String: Any] else { return }
            func webURL(_ key: String) -> URL? {
                guard let raw = values[key] as? String, !raw.isEmpty,
                      let url = URL(string: raw), let host = url.host, !host.isEmpty,
                      ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
                return url
            }
            let link = webURL("link")
            let image = webURL("image")
            let hasImage = values["hasImage"] as? Bool == true
            guard link != nil || hasImage else { return }
            found(HeldElement(token: token, link: link, image: image, hasImage: hasImage, point: point))
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// Google's own Chromium image-search form uses these URL and file upload
/// routes. The service is not a public versioned API; if it rejects a request,
/// the user can still save the image and open Google Images to upload manually.
@MainActor
enum GoogleImageSearch {
    static let home = URL(string: "https://images.google.com/")!
    static let maxBytes = 20 * 1024 * 1024

    static func byAddress(_ image: URL) -> URL? {
        guard ["http", "https"].contains(image.scheme?.lowercased() ?? ""),
              image.user == nil, image.password == nil, let host = image.host, publicAddressHost(host),
              image.absoluteString.utf8.count <= 2000 else { return nil }
        var endpoint = URLComponents(string: "https://lens.google.com/v3/upload")!
        endpoint.queryItems = [
            URLQueryItem(name: "url", value: image.absoluteString),
            URLQueryItem(name: "ep", value: "cntpubu"),
            URLQueryItem(name: "hl", value: Locale.current.identifier)
        ]
        // HTML GET forms treat a literal plus as a space; preserve signed and
        // other exact image addresses rather than mutating their query strings.
        endpoint.percentEncodedQuery = endpoint.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return endpoint.url
    }

    // Do not send obvious intranet, loopback or private IP image addresses
    // to Google. The selected image pixels or manual upload remain available.
    private static func publicAddressHost(_ raw: String) -> Bool {
        let host = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard host.contains("."), !host.contains(":"),
              ![".localhost", ".local", ".internal", ".home.arpa", ".test", ".invalid"].contains(where: { host.hasSuffix($0) }) else { return false }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        let labels = host.split(separator: ".")
        let numericHost = labels.allSatisfy { label in
            if label.hasPrefix("0x") { return UInt64(label.dropFirst(2), radix: 16) != nil }
            return !label.isEmpty && label.allSatisfy(\.isNumber)
        }
        // Reject noncanonical numeric hosts (127.1, hexadecimal/octal,
        // overflow, etc.), which browsers may normalize into local IPs.
        if numericHost && (parts.count != 4 || labels.contains(where: { $0.count > 1 && $0.first == "0" }) ||
                           !parts.allSatisfy({ (0...255).contains($0) })) { return false }
        if parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) {
            let a = parts[0], b = parts[1]
            if a == 0 || a == 10 || a == 127 || a >= 224 ||
                (a == 169 && b == 254) || (a == 172 && (16...31).contains(b)) ||
                (a == 192 && b == 168) || (a == 100 && (64...127).contains(b)) { return false }
        }
        return true
    }

    static func upload(_ image: UIImage) -> URLRequest? {
        // Upload only the selected image's pixels (no URL, page contents,
        // cookies or metadata). Downsample very large originals for Lens.
        let side = max(image.size.width, image.size.height)
        guard side > 0 else { return nil }
        let scale = min(1, 2048 / side)
        let size = CGSize(width: max(1, image.size.width * scale),
                          height: max(1, image.size.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let clean = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let data = clean.jpegData(compressionQuality: 0.92), data.count <= maxBytes else { return nil }
        let boundary = "SearchImage-" + UUID().uuidString
        let endpoint = URL(string: "https://lens.google.com/v3/upload?ep=cntpubb")!
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"encoded_image\"; filename=\"image.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8)
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body
        return request
    }
}

@MainActor
private extension Browser {
    enum HeldImageAction: Equatable { case save, copy, share, search }

    func imageMenu(_ target: HeldElement, from tab: Tab) {
        guard let presenter = Present.top() else { return }
        let sheet = UIAlertController(title: String(localized: "Image"), message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: String(localized: "Search Image with Google Lens"), style: .default) { [weak self, weak tab] _ in
            guard let self, let tab else { return }
            self.confirmImageSearch(target, from: tab)
        })
        if let link = target.link {
            sheet.addAction(UIAlertAction(title: String(localized: "Open in New Tab"), style: .default) { [weak self] _ in
                self?.open(link, private: tab.isPrivate, behind: false)
            })
            sheet.addAction(UIAlertAction(title: String(localized: "Open in Background"), style: .default) { [weak self] _ in
                self?.open(link, private: tab.isPrivate, behind: true)
            })
            sheet.addAction(UIAlertAction(title: String(localized: "Copy Link"), style: .default) { _ in
                UIPasteboard.general.url = link
            })
        }
        if let image = target.image {
            sheet.addAction(UIAlertAction(title: String(localized: "Open Image in New Tab"), style: .default) { [weak self] _ in
                self?.open(image, private: tab.isPrivate, behind: false)
            })
            sheet.addAction(UIAlertAction(title: String(localized: "Copy Image Address"), style: .default) { _ in
                UIPasteboard.general.url = image
            })
        }
        let actions: [(String, HeldImageAction)] = [
            (String(localized: "Save to Photos"), .save),
            (String(localized: "Copy Image"), .copy),
            (String(localized: "Share Image…"), .share)
        ]
        for (title, action) in actions {
            sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self, weak tab] _ in
                guard let self, let tab else { return }
                self.performImageAction(action, target: target, from: tab)
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        sheet.popoverPresentationController?.sourceView = tab.web
        sheet.popoverPresentationController?.sourceRect = CGRect(origin: target.point, size: CGSize(width: 1, height: 1))
        presenter.present(sheet, animated: true)
    }

    func confirmImageSearch(_ target: HeldElement, from tab: Tab) {
        // Wait for the action sheet's dismissal before presenting confirmation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak tab] in
            guard let self, let tab, self.tabs.contains(tab), let presenter = Present.top() else { return }
            let alert = UIAlertController(
                title: String(localized: "Search with Google Lens?"),
                message: String(localized: "Google will receive this image. Searching by address sends its full URL instead; avoid sharing restricted or signed links. Google may retain search data. If direct search fails, save the image and use Open Google Images to upload manually."),
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "Search Image"), style: .default) { [weak self, weak tab] _ in
                guard let self, let tab else { return }
                self.performImageAction(.search, target: target, from: tab)
            })
            if let url = target.image.flatMap(GoogleImageSearch.byAddress) {
                alert.addAction(UIAlertAction(title: String(localized: "Search by Image Address"), style: .default) { [weak self] _ in
                    self?.open(url, private: tab.isPrivate, behind: false)
                })
            }
            alert.addAction(UIAlertAction(title: String(localized: "Open Google Images"), style: .default) { [weak self] _ in
                self?.open(GoogleImageSearch.home, private: tab.isPrivate, behind: false)
            })
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
            presenter.present(alert, animated: true)
        }
    }

    func performImageAction(_ action: HeldImageAction, target: HeldElement, from tab: Tab) {
        // No image request is sent until the user selects an explicit action.
        Task { [weak self, weak tab] in
            guard let self, let tab, self.tabs.contains(tab) else { return }
            guard let data = await self.heldImageData(target, from: tab),
                  let image = UIImage(data: data) else {
                if action == .search { self.offerImageSearchFallback(target, from: tab) }
                else { self.say(String(localized: "Couldn’t read the image. Try opening its address in a new tab.")) }
                return
            }
            guard self.tabs.contains(tab) else { return }
            switch action {
            case .copy:
                UIPasteboard.general.image = image
                self.say(String(localized: "Image copied"))
            case .share:
                Present.share([image])
            case .save:
                do {
                    try await PHPhotoLibrary.shared().performChanges {
                        PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
                    }
                    self.say(String(localized: "Saved to Photos"))
                } catch {
                    self.say(String(localized: "Couldn’t save to Photos. Check photo access in Settings."))
                }
            case .search:
                guard self.tabs.contains(tab),
                      let request = GoogleImageSearch.upload(image), let url = request.url else {
                    self.offerImageSearchFallback(target, from: tab)
                    return
                }
                self.open(url, private: tab.isPrivate, behind: false, request: request)
            }
        }
    }

    func offerImageSearchFallback(_ target: HeldElement, from tab: Tab) {
        guard tabs.contains(tab), let presenter = Present.top() else { return }
        let alert = UIAlertController(title: String(localized: "Image couldn’t be read"),
            message: String(localized: "This site may restrict image access. You can search by image address or open Google Images and upload a saved image."), preferredStyle: .alert)
        if let url = target.image.flatMap(GoogleImageSearch.byAddress) {
            alert.addAction(UIAlertAction(title: String(localized: "Send Image Address to Google"), style: .default) { [weak self] _ in
                self?.open(url, private: tab.isPrivate, behind: false)
            })
        }
        alert.addAction(UIAlertAction(title: String(localized: "Open Google Images"), style: .default) { [weak self] _ in
            self?.open(GoogleImageSearch.home, private: tab.isPrivate, behind: false)
        })
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        presenter.present(alert, animated: true)
    }

    fileprivate func heldImageData(_ target: HeldElement, from tab: Tab) async -> Data? {
        // Read only the exact image captured at hold time. For loaded images a
        // same-origin/data/blob fetch retains the original bytes. A canvas
        // fallback may work where the original fetch is unavailable.
        let page = tab.web.url
        let script = """
        const held = globalThis.__searchHeldImage;
        if (!held || held.token !== token || !held.img.isConnected || held.src !== (held.img.currentSrc || held.img.src))
          return {valid:false};
        globalThis.__searchHeldImage = null;
        const limit = 20 * 1024 * 1024;
        function encode(blob) {
          if (!blob || blob.size > limit || !blob.type.startsWith('image/')) return null;
          return new Promise((resolve) => {
            const reader = new FileReader();
            reader.onload = () => resolve(String(reader.result).split(',')[1]);
            reader.onerror = () => resolve(null);
            reader.readAsDataURL(blob);
          });
        }
        try {
          const response = await fetch(held.src, {credentials: 'same-origin', signal: AbortSignal.timeout(10000)});
          if (response.ok) {
            const length = Number(response.headers.get('Content-Length'));
            if (!length || length <= limit) {
              // Bound a streaming body even when the server omits Content-Length.
              const reader = response.body.getReader();
              const chunks = [];
              let size = 0;
              while (true) {
                const part = await reader.read();
                if (part.done) break;
                size += part.value.length;
                if (size > limit) { await reader.cancel(); break; }
                chunks.push(part.value);
              }
              if (size <= limit) {
                const blob = new Blob(chunks, {type: response.headers.get('Content-Type') || 'image/png'});
                const found = await encode(blob);
                if (found) return {valid:true, data:found};
              }
            }
          }
        } catch (_) {}
        try {
          const img = held.img;
          const w = img.naturalWidth, h = img.naturalHeight;
          if (!w || !h || w * h > 16000000) return {valid:true};
          const canvas = document.createElement('canvas');
          canvas.width = w; canvas.height = h;
          canvas.getContext('2d').drawImage(img, 0, 0);
          return {valid:true, data:await encode(await new Promise(resolve => canvas.toBlob(resolve, 'image/png')))};
        } catch (_) { return {valid:true}; }
        """
        // A stale, consumed or disconnected image is not permission to
        // fetch the old URL again. Fall back only after a valid live selection
        // was confirmed by the page script.
        guard let value = try? await tab.web.callAsyncJavaScript(script, arguments: ["token": target.token], in: nil, contentWorld: .defaultClient),
              let result = value as? [String: Any], result["valid"] as? Bool == true,
              tabs.contains(tab), tab.web.url == page else { return nil }
        if let encoded = result["data"] as? String, encoded.utf8.count <= GoogleImageSearch.maxBytes * 2,
           let data = Data(base64Encoded: encoded), data.count <= GoogleImageSearch.maxBytes,
           UIImage(data: data) != nil { return data }

        // The CORS-limited page may still show a publicly reachable image.
        // Retry only the explicitly selected URL with no cookie jar, cache,
        // credentials or source-page Referer. No private cookies leave WebKit.
        guard let url = target.image, url.user == nil, url.password == nil else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  response.mimeType?.hasPrefix("image/") == true,
                  response.expectedContentLength <= Int64(GoogleImageSearch.maxBytes) else { return nil }
            var data = Data()
            for try await byte in bytes {
                guard data.count < GoogleImageSearch.maxBytes else { return nil }
                data.append(byte)
            }
            return tabs.contains(tab) && tab.web.url == page && UIImage(data: data) != nil ? data : nil
        } catch { return nil }
    }
}


#if EXTENSION_TESTS && targetEnvironment(simulator)
/// Called from the existing simulator smoke runner after its local page has
/// loaded in a regular tab. All navigation below is to the same local fixture;
/// no image is ever submitted to Google by these tests.
@available(iOS 18.4, *)
@MainActor
enum LinkImageSmoke {
    struct Failure: Error { let detail: String }

    static func run(browser: Browser, home: URL) async throws {
        func check(_ result: Bool, _ detail: String) throws {
            guard result else { throw Failure(detail: detail) }
            ExtensionSmoke.checkpoint("OK \(detail)")
        }
        let imageAddress = URL(string: "https://example.com/image%2Bfile.png?q=one+two&token=x%2By")!
        guard let query = GoogleImageSearch.byAddress(imageAddress), let components = URLComponents(url: query, resolvingAgainstBaseURL: false) else {
            throw Failure(detail: "Google image address URL")
        }
        try check(components.host == "lens.google.com" && components.scheme == "https" &&
                  components.queryItems?.first(where: { $0.name == "url" })?.value == imageAddress.absoluteString &&
                  components.percentEncodedQuery?.contains("%2B") == true, "Google Lens URL preserves encoded image query")
        try check(GoogleImageSearch.byAddress(URL(string: "data:image/png;base64,AA==")!) == nil &&
                  GoogleImageSearch.byAddress(URL(string: "blob:https://example.test/id")!) == nil &&
                  GoogleImageSearch.byAddress(URL(string: "file:///private/test.png")!) == nil &&
                  GoogleImageSearch.byAddress(URL(string: "https://user:pass@example.com/image.png")!) == nil &&
                  GoogleImageSearch.byAddress(URL(string: "http://192.168.1.1/image.png")!) == nil &&
                  GoogleImageSearch.byAddress(URL(string: "http://localhost/image.png")!) == nil &&
                  GoogleImageSearch.byAddress(URL(string: "http://127.1/image.png")!) == nil &&
                  GoogleImageSearch.byAddress(URL(string: "http://0x7f.0.0.1/image.png")!) == nil,
                  "Google address search rejects local and credential-bearing URLs")
        let testImage = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let upload = GoogleImageSearch.upload(testImage)
        try check(upload?.httpMethod == "POST" && upload?.url?.host == "lens.google.com" &&
                  upload?.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true &&
                  upload?.httpBody?.range(of: Data("name=\"encoded_image\"".utf8)) != nil &&
                  upload?.httpBody?.range(of: Data("Content-Type: image/jpeg".utf8)) != nil,
                  "Google Lens image upload request prepared locally")
        guard let original = browser.active, !original.isPrivate else { throw Failure(detail: "Regular local fixture required") }
        let background = browser.open(home, private: false, behind: true)
        try check(browser.activeID == original.id && browser.tabs.contains(background), "Open in Background retains selected tab")
        browser.close(background)
        let foreground = browser.open(home, private: false, behind: false)
        try check(browser.activeID == foreground.id, "Open in New Tab focuses opened tab")
        browser.close(foreground)
        browser.select(original)
        browser.peek(home, from: original)
        guard let peekBehind = browser.peek?.tab else { throw Failure(detail: "Missing peek") }
        browser.keepPeek(behind: true)
        try check(browser.activeID == original.id && browser.tabs.contains(peekBehind), "Long-press preview opens in background")
        browser.close(peekBehind)
        browser.peek(home, from: original)
        guard let peekFront = browser.peek?.tab else { throw Failure(detail: "Missing peek") }
        browser.keepPeek(behind: false)
        try check(browser.activeID == peekFront.id, "Long-press preview focuses new tab")
        browser.close(peekFront)
        browser.select(original)
        let privateResult = browser.open(home, private: true, behind: false, request: URLRequest(url: home))
        try check(browser.activeID == privateResult.id && privateResult.isPrivate &&
                  !privateResult.web.configuration.websiteDataStore.isPersistent,
                  "Private result routing retains nonpersistent store")
        browser.close(privateResult)
        browser.select(original)

        // Exercise the actual hit-test and byte reader with a public test
        // fixture page (not a remote URL), linked inline image and data/blob.
        // The DOM is restored immediately and no Google route is loaded.
        let web = original.web
        let fixtureToken = UUID().uuidString
        let fixtureURL = home.appending(queryItems: [URLQueryItem(name: "visit", value: fixtureToken)])
        browser.editing = false
        original.go(to: fixtureURL)
        for _ in 0..<300 {
            if web.url == fixtureURL && !web.isLoading && web.title == fixtureToken { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try check(web.url == fixtureURL && !web.isLoading && web.title == fixtureToken, "Image test source document loaded")
        guard let png = testImage.pngData() else { throw Failure(detail: "Image fixture PNG") }
        let fixture = """
        const a = document.createElement('a');
        a.id = 'search-hold-test';
        a.href = '/hold-target';
        const img = document.createElement('img');
        img.src = 'data:image/png;base64,' + png;
        img.style.cssText = 'display:block;width:40px;height:40px;';
        a.style.cssText = 'position:fixed;left:8px;top:8px;z-index:2147483647;';
        a.appendChild(img); document.body.appendChild(a);
        await img.decode();
        return true;
        """
        _ = try await web.callAsyncJavaScript(fixture, arguments: ["png": png.base64EncodedString()], in: nil, contentWorld: .defaultClient)
        let cleanup = "const a = document.getElementById('search-hold-test'); if (a) a.remove();"
        do {
            func probe(_ token: String) async throws -> [String: Any] {
                let result = try await web.callAsyncJavaScript(Peeker.probe, arguments: [
                    "x": 16.0, "y": 16.0, "token": token
                ], in: nil, contentWorld: .defaultClient)
                guard let fields = result as? [String: Any] else { throw Failure(detail: "Image hit test") }
                return fields
            }
            let dataToken = UUID().uuidString
            let held = try await probe(dataToken)
            try check(held["hasImage"] as? Bool == true &&
                      held["image"] as? String == "" &&
                      (held["link"] as? String)?.hasSuffix("/hold-target") == true,
                      "Long-press linked data image keeps both image and link actions")
            let heldTarget = HeldElement(token: dataToken, link: nil, image: nil, hasImage: true, point: .zero)
            let data = await browser.heldImageData(heldTarget, from: original)
            try check(data != nil && UIImage(data: data ?? Data()) != nil, "Data image obtained locally for copy, save or upload")
            let wrong = await browser.heldImageData(heldTarget, from: original)
            try check(wrong == nil, "Consumed held image cannot be reused by stale gesture")
            let staleURL = home.appendingPathComponent("image-fixture.png")
            let stale = await browser.heldImageData(HeldElement(token: dataToken, link: nil, image: staleURL,
                                                              hasImage: true, point: .zero), from: original)
            try check(stale == nil, "Stale public image token cannot trigger address fallback")
            let blob = """
            const img = document.getElementById('search-hold-test').querySelector('img');
            const bytes = await (await fetch(img.src)).blob();
            img.src = URL.createObjectURL(bytes);
            await img.decode();
            return true;
            """
            _ = try await web.callAsyncJavaScript(blob, arguments: [:], in: nil, contentWorld: .defaultClient)
            let blobToken = UUID().uuidString
            let heldBlob = try await probe(blobToken)
            try check(heldBlob["hasImage"] as? Bool == true && heldBlob["image"] as? String == "",
                      "Long-press blob image uses local image action, not public URL")
            let blobData = await browser.heldImageData(HeldElement(token: blobToken, link: nil, image: nil, hasImage: true, point: .zero), from: original)
            try check(blobData != nil, "Blob image read from current page")
        } catch {
            _ = try? await web.callAsyncJavaScript(cleanup, arguments: [:], in: nil, contentWorld: .defaultClient)
            throw error
        }
        _ = try? await web.callAsyncJavaScript(cleanup, arguments: [:], in: nil, contentWorld: .defaultClient)
    }
}
#endif

private extension Optional where Wrapped == [UIGestureRecognizer] {
    var orEmpty: [UIGestureRecognizer] { self ?? [] }
}
