import SwiftUI
import UIKit
import WebKit
import QuickLook

// Completed files remain in Files › On My iPhone › Search › Downloads.
// The list stores only local regular-download metadata; requests, resume bytes,
// and private session rows never go into the registry.
enum TransferState: String, Codable {
    case starting, downloading, pausing, paused, complete, failed, cancelled, interrupted

    var ongoing: Bool { self == .starting || self == .downloading || self == .pausing }
    var title: String {
        switch self {
        case .starting: return "Starting…"
        case .downloading: return "Downloading"
        case .pausing: return "Stopping…"
        case .paused: return "Paused"
        case .complete: return "Completed"
        case .failed: return "Didn’t finish"
        case .cancelled: return "Cancelled"
        case .interrupted: return "Interrupted"
        }
    }
}

struct DownloadRecord: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    let date: Date
    var state: TransferState = .starting
    var received: Int64 = 0
    var expected: Int64 = 0
    // Only a basename, never an arbitrary path, URL, or URLRequest.
    var fileName: String?
    var privately = false

    var fraction: Double? {
        expected > 0 ? min(1, Double(max(0, received)) / Double(expected)) : nil
    }

    var file: URL? {
        guard let fileName, !fileName.isEmpty, fileName != ".", fileName != "..",
              !fileName.contains("/"), !fileName.contains("\\"),
              fileName.components(separatedBy: .controlCharacters).count == 1,
              state == .complete else { return nil }
        let url = Downloads.folder.appendingPathComponent(fileName, isDirectory: false)
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values?.isRegularFile == true && values?.isSymbolicLink != true ? url : nil
    }
}

@MainActor
final class Downloads: NSObject, ObservableObject, WKDownloadDelegate {
    static let shared = Downloads()

    enum Shown: Equatable {
        case going
        case done(UUID)
        case failed
    }

    @Published private(set) var records: [DownloadRecord] = []
    @Published private var normalNotice: Shown?
    @Published private var privateNotice: Shown?
    @Published private(set) var issue: String?

    private weak var browser: Browser?
    private var active: [ObjectIdentifier: WKDownload] = [:]
    private var recordIDs: [ObjectIdentifier: UUID] = [:]
    private var watchers: [ObjectIdentifier: [NSKeyValueObservation]] = [:]
    private var staging: [UUID: URL] = [:]
    private var pendingSave: Set<UUID> = []
    private var hiddenPrivate: Set<UUID> = []
    private var leaveNormal: DispatchWorkItem?
    private var leavePrivate: DispatchWorkItem?

    /// The source web view stays weak so we don't keep a private cookie jar
    /// alive after all its tabs have closed. Never serialize these objects.
    @MainActor
    private final class Recovery {
        let request: URLRequest?
        weak var web: WKWebView?
        weak var store: WKWebsiteDataStore?
        var data: Data?
        init(download: WKDownload, web: WKWebView) {
            let request = download.originalRequest
            if let request, (request.httpMethod ?? "GET").uppercased() == "GET",
               let scheme = request.url?.scheme?.lowercased(), ["http", "https"].contains(scheme),
               request.httpBody == nil, request.httpBodyStream == nil {
                self.request = request
            } else { self.request = nil }
            self.web = web
            self.store = web.configuration.websiteDataStore
        }
    }
    private var recovery: [UUID: Recovery] = [:]

    nonisolated static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
    }
    private var registry: URL { Store.file("download-history.json") }
    private var stagingRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("SearchDownloadStaging", isDirectory: true)
    }

    private override init() {
        super.init()
        // A previous process no longer owns any in-flight WebKit download.
        // Do not expose a half-written file as a finished document.
        try? FileManager.default.removeItem(at: stagingRoot)
        do {
            if FileManager.default.fileExists(atPath: registry.path) {
                let old = try JSONDecoder().decode([DownloadRecord].self, from: Data(contentsOf: registry))
                records = old.filter { !$0.privately }.map { item in
                    var item = item
                    if item.state.ongoing || item.state == .paused { item.state = .interrupted }
                    return item
                }
            }
        } catch {
            issue = "Saved download history couldn’t be read."
        }
    }

    nonisolated static func safeName(_ suggested: String) -> String {
        let cleaned = suggested.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Keep names within a filesystem component's UTF-8 limit, without
        // losing the extension or splitting a Unicode character.
        let path = cleaned as NSString
        let ext = String(path.pathExtension.prefix(16))
        let suffix = ext.isEmpty ? "" : "." + ext
        var stem = ext.isEmpty ? cleaned : path.deletingPathExtension
        while stem.utf8.count + suffix.utf8.count > 200 && !stem.isEmpty { stem.removeLast() }
        let name = stem + suffix
        return name.isEmpty || name == "." || name == ".." ? "Download" : name
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(at: Store.folder, withIntermediateDirectories: true)
            let regular = records.filter { !$0.privately }
            try JSONEncoder().encode(regular).write(to: registry, options: .atomic)
        } catch { issue = "Couldn’t save download history." }
    }

    func record(_ id: UUID) -> DownloadRecord? { records.first { $0.id == id } }
    private func change(_ id: UUID, persistNow: Bool = false, _ edit: (inout DownloadRecord) -> Void) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        edit(&records[i])
        if persistNow, !records[i].privately { persist() }
    }

    func visible(privateMode: Bool) -> [DownloadRecord] {
        records.filter { $0.privately == privateMode && !hiddenPrivate.contains($0.id) }
    }
    func shown(privateMode: Bool) -> Shown? {
        if visible(privateMode: privateMode).contains(where: { $0.state.ongoing }) { return .going }
        return privateMode ? privateNotice : normalNotice
    }
    func fraction(privateMode: Bool) -> Double {
        let running = visible(privateMode: privateMode).filter { $0.state.ongoing }
        guard !running.isEmpty else { return 0 }
        return running.reduce(0.0) { $0 + ($1.fraction ?? 0.05) } / Double(running.count)
    }
    private func setNotice(_ value: Shown?, privately: Bool) {
        if privately {
            leavePrivate?.cancel()
            privateNotice = value
        } else {
            leaveNormal?.cancel()
            normalNotice = value
        }
        guard value != nil else { return }
        let work = DispatchWorkItem { [weak self] in
            if privately { self?.privateNotice = nil } else { self?.normalNotice = nil }
        }
        if privately { leavePrivate = work } else { leaveNormal = work }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: work)
    }

    func take(_ download: WKDownload, from browser: Browser, web: WKWebView) {
        self.browser = browser
        let id = UUID()
        let privately = !web.configuration.websiteDataStore.isPersistent
        // Avoid recording URLs, even as fallback names, before the response.
        records.insert(DownloadRecord(id: id, name: "Download", date: Date(), privately: privately), at: 0)
        recovery[id] = Recovery(download: download, web: web)
        if !privately { persist() }
        attach(download, id: id)
        Feel.tick()
    }

    private func attach(_ download: WKDownload, id: UUID) {
        guard record(id) != nil else { download.cancel(nil); return }
        let key = ObjectIdentifier(download)
        active[key] = download
        recordIDs[key] = id
        download.delegate = self
        change(id, persistNow: true) { $0.state = .downloading }
        let update: @Sendable (Progress, NSKeyValueObservedChange<Int64>) -> Void = { [weak self] _, _ in
            Task { @MainActor in self?.progress(key) }
        }
        watchers[key] = [
            download.progress.observe(\.completedUnitCount, changeHandler: update),
            download.progress.observe(\.totalUnitCount, changeHandler: update)
        ]
        progress(key)
    }

    private func progress(_ key: ObjectIdentifier) {
        guard let download = active[key], let id = recordIDs[key] else { return }
        let received = max(0, download.progress.completedUnitCount)
        let expected = max(0, download.progress.totalUnitCount)
        guard let previous = record(id), previous.received != received || previous.expected != expected else { return }
        change(id) { $0.received = received; $0.expected = expected }
    }

    private func detach(_ download: WKDownload) -> UUID? {
        let key = ObjectIdentifier(download)
        progress(key)
        active.removeValue(forKey: key)
        watchers.removeValue(forKey: key)?.forEach { $0.invalidate() }
        return recordIDs.removeValue(forKey: key)
    }

    private func stageFolder(_ id: UUID) -> URL {
        stagingRoot.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func clearStage(_ id: UUID) {
        staging.removeValue(forKey: id)
        pendingSave.remove(id)
        try? FileManager.default.removeItem(at: stageFolder(id))
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        guard let id = recordIDs[ObjectIdentifier(download)] else { return nil }
        let name = Self.safeName(suggestedFilename)
        let folder = stageFolder(id)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var target = folder.appendingPathComponent(UUID().uuidString)
            // Use a unique initially nonexistent path on every start/resume.
            // Existing partial bytes remain until WebKit finishes or gives up.
            while FileManager.default.fileExists(atPath: target.path) {
                target = folder.appendingPathComponent(UUID().uuidString)
            }
            staging[id] = target
            change(id, persistNow: true) {
                $0.name = name
                if response.expectedContentLength > 0 { $0.expected = response.expectedContentLength }
            }
            return target
        } catch {
            issue = "Download storage is unavailable."
            return nil
        }
    }

    private func commitFinishedFile(_ id: UUID) {
        guard let item = record(id), let staged = staging[id] else { return }
        do {
            let files = FileManager.default
            try files.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            let name = Self.safeName(item.name)
            var target = Self.folder.appendingPathComponent(name)
            let stem = target.deletingPathExtension().lastPathComponent
            let ext = target.pathExtension
            var count = 2
            // Move, never overwrite. A concurrent writer can claim a filename
            // after the check, in which case retry using a new suffix.
            while true {
                if files.fileExists(atPath: target.path) {
                    target = Self.folder.appendingPathComponent(ext.isEmpty ? "\(stem) \(count)" : "\(stem) \(count).\(ext)")
                    count += 1
                    continue
                }
                do { try files.moveItem(at: staged, to: target); break }
                catch {
                    guard files.fileExists(atPath: target.path) else { throw error }
                }
            }
            let bytes = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) }
            change(id, persistNow: true) {
                $0.state = .complete; $0.fileName = target.lastPathComponent
                $0.name = target.lastPathComponent
                if let bytes { $0.received = bytes; $0.expected = bytes }
            }
            recovery.removeValue(forKey: id)
            clearStage(id)
            if hiddenPrivate.remove(id) != nil {
                records.removeAll { $0.id == id }
            } else {
                setNotice(.done(id), privately: item.privately)
                Feel.done()
            }
        } catch {
            // The bytes may be complete even when moving into Files fails.
            // Keep them for the explicit Save File Again action this launch.
            pendingSave.insert(id)
            change(id, persistNow: true) { $0.state = .failed }
            if hiddenPrivate.contains(id) {
                clearStage(id); recovery.removeValue(forKey: id)
                records.removeAll { $0.id == id }; hiddenPrivate.remove(id)
            } else {
                setNotice(.failed, privately: item.privately)
                issue = "Couldn’t move the finished download into Files."
            }
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let id = detach(download), let item = record(id) else { return }
        #if EXTENSION_TESTS && targetEnvironment(simulator)
        if #available(iOS 18.4, *), staging[id] == nil { ExtensionSmoke.checkpoint("Download finished without staging destination") }
        #endif
        if staging[id] == nil {
            if hiddenPrivate.remove(id) != nil {
                clearStage(id); records.removeAll { $0.id == id }
            } else {
                change(id, persistNow: true) { $0.state = .failed }
                setNotice(.failed, privately: item.privately)
            }
        } else { commitFinishedFile(id) }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        #if EXTENSION_TESTS && targetEnvironment(simulator)
        if #available(iOS 18.4, *) { let e = error as NSError; ExtensionSmoke.checkpoint("Download error \(e.domain) code \(e.code)") }
        #endif
        guard let id = detach(download), let item = record(id) else { return }
        if hiddenPrivate.remove(id) != nil {
            clearStage(id); recovery.removeValue(forKey: id)
            records.removeAll { $0.id == id }
            return
        }
        recovery[id]?.data = resumeData
        if resumeData == nil { clearStage(id) }
        // Do not persist error descriptions (which may include private URLs).
        change(id, persistNow: true) { $0.state = .failed }
        setNotice(.failed, privately: item.privately)
        Feel.refuse()
    }

    func stop(_ id: UUID, pause: Bool) {
        guard let key = recordIDs.first(where: { $0.value == id })?.key,
              let download = active[key], let item = record(id) else { return }
        change(id, persistNow: true) { $0.state = .pausing }
        _ = detach(download)
        download.cancel { [weak self] data in
            guard let self else { return }
            if self.hiddenPrivate.remove(id) != nil {
                self.clearStage(id); self.recovery.removeValue(forKey: id)
                self.records.removeAll { $0.id == id }
                return
            }
            self.recovery[id]?.data = pause ? data : nil
            if !pause || data == nil { self.clearStage(id) }
            if !pause { self.recovery.removeValue(forKey: id) }
            self.change(id, persistNow: true) {
                // Without resume data this is a restart, not a resumed transfer.
                $0.state = !pause ? .cancelled : (data != nil ? .paused : .interrupted)
            }
            if !pause { self.setNotice(nil, privately: item.privately) }
            Feel.tick()
        }
    }

    private func retryView(_ id: UUID) -> WKWebView? {
        guard let item = record(id), let info = recovery[id] else { return nil }
        if item.privately {
            // Never replay a request in a different private session, or into
            // a normal tab. The original nonpersistent store must still exist.
            guard let store = info.store else { return nil }
            return browser?.tabs.first { $0.isPrivate && $0.web.configuration.websiteDataStore === store }?.web
        }
        if let web = info.web, browser?.tabs.contains(where: { $0.web === web && !$0.isPrivate }) == true { return web }
        return browser?.tabs.first(where: { !$0.isPrivate })?.web
    }

    func retryTitle(_ id: UUID) -> String? {
        guard let item = record(id), !item.state.ongoing, item.state != .complete else { return nil }
        if pendingSave.contains(id) { return "Save File Again" }
        guard retryView(id) != nil, let info = recovery[id] else { return nil }
        if info.data != nil { return "Resume" }
        return info.request != nil ? (item.state == .interrupted ? "Restart" : "Retry") : nil
    }

    func retry(_ id: UUID) {
        guard let item = record(id), !item.state.ongoing, item.state != .complete else { return }
        if pendingSave.contains(id) { commitFinishedFile(id); return }
        guard let web = retryView(id), let info = recovery[id],
              info.data != nil || info.request != nil else { return }
        // Start once, only following the user's tap. Never automatically
        // repeat a request, particularly non-GET navigation.
        let data = info.data
        let request = info.request
        info.data = nil
        if data == nil { clearStage(id) }
        change(id, persistNow: true) {
            $0.state = .starting
            if data == nil { $0.received = 0; $0.expected = 0 }
        }
        // Install the delegate within WebKit's completion callback. Awaiting
        // WKDownload first can miss an immediate destination/finish callback
        // for a cached or very small file.
        let started: @MainActor (WKDownload) -> Void = { [weak self] download in
            guard let self else { download.cancel(nil); return }
            if self.hiddenPrivate.remove(id) != nil {
                download.cancel { [weak self] _ in
                    self?.clearStage(id); self?.records.removeAll { $0.id == id }
                }
                return
            }
            self.attach(download, id: id)
        }
        if let data { web.resumeDownload(fromResumeData: data, completionHandler: started) }
        else if let request { web.startDownload(using: request, completionHandler: started) }
    }

    /// Clear history, never source or completed files. Don't remove a live
    /// transfer and leave it lacking its delegate destination.
    func canDiscardIncomplete(_ id: UUID) -> Bool {
        pendingSave.contains(id) && record(id)?.state == .failed
    }

    // Only an explicit user-confirmed discard removes staged incomplete bytes.
    // Completed Files documents are never touched.
    func discardIncomplete(_ id: UUID) {
        guard canDiscardIncomplete(id), let item = record(id) else { return }
        clearStage(id)
        recovery.removeValue(forKey: id)
        records.removeAll { $0.id == id }
        if !item.privately { persist() }
        setNotice(nil, privately: item.privately)
    }

    func canRemove(_ id: UUID) -> Bool {
        guard let item = record(id) else { return false }
        return !item.state.ongoing && !pendingSave.contains(id)
    }
    func remove(_ id: UUID) {
        guard let item = record(id), canRemove(id) else { return }
        clearStage(id); recovery.removeValue(forKey: id)
        records.removeAll { $0.id == id }
        if !item.privately { persist() }
        if shown(privateMode: item.privately) == .done(id) { setNotice(nil, privately: item.privately) }
    }
    func clear(privateMode: Bool) {
        let removable = visible(privateMode: privateMode).filter { canRemove($0.id) }
        for item in removable {
            clearStage(item.id); recovery.removeValue(forKey: item.id)
        }
        let ids = Set(removable.map(\.id))
        records.removeAll { ids.contains($0.id) }
        setNotice(nil, privately: privateMode)
        if !privateMode { persist() }
    }

    /// End private session history and discard recovery data. An explicitly
    /// started live transfer may finish into Files, but is no longer listed.
    func privateSessionEnded() {
        let items = records.filter(\.privately)
        for item in items {
            recovery.removeValue(forKey: item.id)
            if item.state.ongoing { hiddenPrivate.insert(item.id) }
            else { clearStage(item.id) }
        }
        records.removeAll { $0.privately && !$0.state.ongoing }
        setNotice(nil, privately: true)
    }

    func showCenter(privateMode: Bool) {
        guard let top = Present.top() else { return }
        let controller = UIHostingController(rootView: DownloadCenterSheet(privateMode: privateMode))
        controller.modalPresentationStyle = .pageSheet
        controller.sheetPresentationController?.prefersGrabberVisible = true
        top.present(controller, animated: true)
    }

    func clearIssue() { issue = nil }
}

/// UIKit's own sheets, from wherever SwiftUI is.
@MainActor
enum Present {
    static func share(_ items: [Any], extra: [UIActivity]? = nil) {
        guard let top = top() else { return }
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: extra)
        sheet.popoverPresentationController?.sourceView = top.view
        sheet.popoverPresentationController?.sourceRect = CGRect(
            x: top.view.bounds.midX, y: top.view.bounds.maxY - 60, width: 1, height: 1
        )
        top.present(sheet, animated: true)
    }

    /// "Save to Files", for a download that has just arrived.
    static func export(_ file: URL) {
        guard let top = top() else { return }
        let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
        top.present(picker, animated: true)
    }

    static func top() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive } ?? UIApplication.shared.connectedScenes.first as? UIWindowScene
        var top = scene?.keyWindow?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}

/// "Save as PDF" in the share sheet: the whole page, as one PDF, to Files.
final class PDFActivity: UIActivity {
    private weak var tab: Tab?

    @MainActor init(tab: Tab) {
        self.tab = tab
        super.init()
    }

    override var activityTitle: String? { "Save as PDF" }
    override var activityImage: UIImage? { UIImage(systemName: "doc.richtext") }
    override var activityType: UIActivity.ActivityType? { .init("com.officecommun.search.pdf") }
    override class var activityCategory: UIActivity.Category { .action }

    override func canPerform(withActivityItems activityItems: [Any]) -> Bool { true }

    override func perform() {
        MainActor.assumeIsolated {
            guard let tab else {
                activityDidFinish(false)
                return
            }
            let name = (tab.title.isEmpty ? "Page" : tab.title)
                .replacingOccurrences(of: "/", with: "-")
                .prefix(80)
            tab.web.createPDF { [weak self] result in
                guard case .success(let data) = result else {
                    self?.activityDidFinish(false)
                    return
                }
                let file = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".pdf")
                try? data.write(to: file, options: .atomic)
                self?.activityDidFinish(true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { Present.export(file) }
            }
        }
    }
}


/// A genuine list of downloads stays reachable from Settings even after the
/// thumb button fades. A private tab sees only its live private session.
struct DownloadCenter: View {
    @ObservedObject private var downloads = Downloads.shared
    let privateMode: Bool
    init(privateMode: Bool) { self.privateMode = privateMode }
    @State private var clearing = false
    @State private var preview: PreviewFile?
    @State private var discardID: UUID?

    private struct PreviewFile: Identifiable {
        let url: URL
        var id: URL { url }
    }

    private var records: [DownloadRecord] { downloads.visible(privateMode: privateMode) }
    private var running: [DownloadRecord] { records.filter { $0.state.ongoing } }
    private var earlier: [DownloadRecord] { records.filter { !$0.state.ongoing } }

    var body: some View {
        List {
            if records.isEmpty {
                ContentUnavailableView("No Downloads", systemImage: "arrow.down.circle",
                                       description: Text(privateMode ? "Files downloaded in this private session appear here while it is open." : "Files you download will appear here. Completed files are available in the Files app."))
                    .listRowBackground(Color.clear)
            }
            if !running.isEmpty {
                Section("In Progress") {
                    ForEach(running) { item in row(item) }
                }
            }
            if !earlier.isEmpty {
                Section("Recent Downloads") {
                    ForEach(earlier) { item in row(item) }
                }
            }
            Section {
                Text(privateMode ? "Private download activity isn’t saved to Search’s history. Completed files still remain in Files. Closing the last private tab clears this list." : "Downloaded files are saved in Files › On My iPhone › Search › Downloads. Removing history keeps the files. Resume and retry are available during this launch when the source allows it.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(privateMode ? "Private Downloads" : "Downloads")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Clear") { clearing = true }
                    .disabled(!earlier.contains { downloads.canRemove($0.id) })
            }
        }
        .confirmationDialog("Clear download history?", isPresented: $clearing, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { downloads.clear(privateMode: privateMode) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Completed files and active transfers are kept.")
        }
        .confirmationDialog("Discard the incomplete download?", isPresented: Binding(
            get: { discardID != nil }, set: { if !$0 { discardID = nil } }
        ), titleVisibility: .visible) {
            Button("Discard", role: .destructive) {
                if let id = discardID { downloads.discardIncomplete(id) }
                discardID = nil
            }
            Button("Cancel", role: .cancel) { discardID = nil }
        } message: {
            Text("This discards only the unfinished staged transfer. Completed files are kept.")
        }
        .alert("Downloads", isPresented: Binding(get: { downloads.issue != nil },
                                                   set: { if !$0 { downloads.clearIssue() } })) {
            Button("OK", role: .cancel) { downloads.clearIssue() }
        } message: { Text(downloads.issue ?? "") }
        .sheet(item: $preview) { selected in
            NavigationStack {
                FilePreview(url: selected.url)
                    .navigationTitle(selected.url.lastPathComponent)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { preview = nil }
                        }
                    }
            }
        }
        .tint(Palette.ink)
    }

    private func byteCount(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func detail(_ item: DownloadRecord) -> String {
        if item.state == .complete {
            return item.file == nil ? "File moved or removed" : byteCount(item.received) + " · " + item.date.formatted(date: .abbreviated, time: .shortened)
        }
        if item.state == .downloading {
            if item.expected > 0 { return byteCount(item.received) + " of " + byteCount(item.expected) }
            if item.received > 0 { return byteCount(item.received) + " downloaded" }
        }
        if [.failed, .paused, .interrupted].contains(item.state), downloads.retryTitle(item.id) == nil {
            return item.state.title + " · Restart from original page"
        }
        return item.state.title
    }

    private func row(_ item: DownloadRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.10))
                    Image(systemName: item.state == .complete ? "doc.fill" : "arrow.down.circle")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.ink)
                }
                .frame(width: 44, height: 50)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    if let file = item.file, QLPreviewController.canPreview(file as NSURL) {
                        Button { preview = PreviewFile(url: file) } label: {
                            Text(item.name).font(.subheadline.weight(.semibold))
                                .lineLimit(2).multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                    }
                    Text(detail(item)).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if item.state == .downloading {
                    Button { downloads.stop(item.id, pause: true) } label: {
                        Image(systemName: "pause.circle").font(.system(size: 22))
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Pause \(item.name)")
                } else if let title = downloads.retryTitle(item.id) {
                    Button(title) { downloads.retry(item.id) }
                        .font(.caption.weight(.semibold)).buttonStyle(.borderless)
                }
                Menu {
                    if let file = item.file {
                        if QLPreviewController.canPreview(file as NSURL) {
                            Button { preview = PreviewFile(url: file) } label: { Label("Preview", systemImage: "eye") }
                        }
                        Button { Present.share([file]) } label: { Label("Share…", systemImage: "square.and.arrow.up") }
                        Button { Present.export(file) } label: { Label("Save a Copy to Files", systemImage: "folder") }
                    }
                    if item.state == .downloading {
                        Button(role: .destructive) { downloads.stop(item.id, pause: false) } label: {
                            Label("Cancel Download", systemImage: "xmark.circle")
                        }
                    }
                    if downloads.canDiscardIncomplete(item.id) {
                        Button(role: .destructive) { discardID = item.id } label: {
                            Label("Discard Incomplete Download", systemImage: "trash")
                        }
                    }
                    if downloads.canRemove(item.id) {
                        Button(role: .destructive) { downloads.remove(item.id) } label: {
                            Label("Remove from History", systemImage: "clock.arrow.circlepath")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 22))
                }
                .buttonStyle(.borderless)
                .disabled(item.state == .starting || item.state == .pausing || (!downloads.canRemove(item.id) && !downloads.canDiscardIncomplete(item.id) && item.state != .downloading))
                .accessibilityLabel("Actions for \(item.name)")
            }
            if item.state.ongoing {
                if item.state == .downloading, let fraction = item.fraction {
                    ProgressView(value: fraction).accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel(item.state.title)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// Native Quick Look previews are file-local. Unsupported formats can still
/// be exported and shared directly.
private struct FilePreview: UIViewControllerRepresentable {
    let url: URL

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let preview = QLPreviewController()
        preview.dataSource = context.coordinator
        return preview
    }
    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}
}

private struct DownloadCenterSheet: View {
    let privateMode: Bool
    var body: some View {
        NavigationStack {
            DownloadCenter(privateMode: privateMode)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Done") { Present.top()?.dismiss(animated: true) }
                    }
                }
        }
    }
}

/// Keep the existing thumb-side transient button, but link to the persistent
/// list instead of requiring the user to catch a brief completion notice.
struct DownloadButton: View {
    @ObservedObject private var downloads = Downloads.shared
    let privateMode: Bool
    init(privateMode: Bool) { self.privateMode = privateMode }

    var body: some View {
        if let shown = downloads.shown(privateMode: privateMode) {
            Menu {
                Button {
                    downloads.showCenter(privateMode: privateMode)
                } label: { Label("Download Center", systemImage: "list.bullet") }
                if case .done(let id) = shown, let file = downloads.record(id)?.file {
                    Button { Present.export(file) } label: { Label("Save to Files", systemImage: "folder") }
                    Button { Present.share([file]) } label: { Label("Share…", systemImage: "square.and.arrow.up") }
                }
            } label: {
                ZStack {
                    switch shown {
                    case .going:
                        Filling(value: downloads.fraction(privateMode: privateMode))
                    case .done:
                        Image(systemName: "checkmark").font(.scaled(15, weight: .semibold))
                    case .failed:
                        Image(systemName: "exclamationmark").font(.scaled(15, weight: .semibold))
                    }
                }
                .foregroundStyle(Palette.ink)
                .frame(width: 44, height: 44)
                .glass(Circle(), interactive: true, else: .clear)
                .background { if #unavailable(iOS 26.0) { Glass(shape: Circle()) } }
                .contentShape(Circle())
            }
            .accessibilityLabel("Downloads")
            .transition(.scale(scale: 0.4).combined(with: .opacity))
        }
    }
}

private struct Filling: View {
    let value: Double
    var body: some View {
        ZStack {
            Circle().stroke(Palette.faint.opacity(0.35), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: max(0.04, value))
                .stroke(Palette.ink, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.2), value: value)
            Image(systemName: "arrow.down").font(.scaled(11, weight: .bold))
        }
        .frame(width: 26, height: 26)
    }
}

#if EXTENSION_TESTS && targetEnvironment(simulator)
@available(iOS 18.4, *)
extension Downloads {
    /// Uses the same production WKDownload delegate and directory path as a
    /// normal attachment. No network except the simulator fixture server.
    func smoke(browser: Browser, phase: String) async throws {
        func verify(_ condition: Bool, _ label: String) throws {
            guard condition else { throw ExtensionSmoke.Failure("Download Center: " + label) }
            ExtensionSmoke.checkpoint("OK Download Center: " + label)
        }
        func retrieve(_ tab: Tab, path: String = "download-fixture.bin") async throws -> DownloadRecord {
            let web = tab.web
            let url = URL(string: "http://127.0.0.1:18743/\(path)")!
            let existing = Set(records.map(\.id))
            // Production response delegate handles the binary MIME type.
            // Every test starts from an already loaded document.
            tab.go(to: url)
            var id: UUID?
            for _ in 0..<300 {
                if id == nil { id = records.first(where: { !existing.contains($0.id) })?.id }
                if let id, let item = record(id), !item.state.ongoing {
                    try verify(item.state == .complete, "WebKit transfer completed (\(item.state.rawValue), received \(item.received), expected \(item.expected))")
                    guard let file = item.file else { throw ExtensionSmoke.Failure("Download file missing") }
                    let data = try Data(contentsOf: file)
                    try verify(data == Data("Search download fixture\n".utf8), "Exact file bytes saved into Files folder")
                    return item
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            let state = id.flatMap { record($0) }.map { "\($0.state.rawValue), received \($0.received), expected \($0.expected)" } ?? "no new transfer record"
            throw ExtensionSmoke.Failure("Download Center: timed out (\(state), private store \(!web.configuration.websiteDataStore.isPersistent))")
        }

        try verify(Self.safeName("../outside") != "../outside" && Self.safeName("..") == "Download",
                   "Filename sanitized")
        if phase == "install" {
            if let normal = browser.tabs.first(where: { !$0.isPrivate }) { browser.select(normal) }
            guard let normal = browser.active, !normal.isPrivate else { throw ExtensionSmoke.Failure("Missing normal tab") }
            let first = try await retrieve(normal)
            let second = try await retrieve(normal, path: "second/download-fixture.bin")
            try verify(first.id != second.id && first.file != second.file, "Conflicting filenames never overwrite")
            guard let firstFile = first.file else { throw ExtensionSmoke.Failure("Missing first downloaded file") }
            remove(first.id)
            try verify(record(first.id) == nil && FileManager.default.fileExists(atPath: firstFile.path), "Removing history keeps file")

            for tab in browser.tabs.filter(\.isPrivate) { browser.close(tab) }
            browser.newTab(private: true)
            guard let privateTab = browser.active, privateTab.isPrivate else { throw ExtensionSmoke.Failure("Missing private download tab") }
            browser.editing = false
            let page = URL(string: "http://127.0.0.1:18743/")!
                .appending(queryItems: [URLQueryItem(name: "visit", value: UUID().uuidString)])
            privateTab.go(to: page)
            for _ in 0..<300 {
                if privateTab.web.url == page && !privateTab.web.isLoading { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            try verify(privateTab.web.url == page && !privateTab.web.isLoading &&
                       !privateTab.web.configuration.websiteDataStore.isPersistent,
                       "Private source document loaded")
            let privateItem = try await retrieve(privateTab, path: "private/download-fixture.bin")
            let disk = try JSONDecoder().decode([DownloadRecord].self, from: Data(contentsOf: registry))
            try verify(privateItem.privately && !visible(privateMode: false).contains(where: { $0.id == privateItem.id }) &&
                       !disk.contains(where: { $0.privately || $0.id == privateItem.id }),
                       "Private history isolated in memory; never written to registry")
            guard let privateFile = privateItem.file else { throw ExtensionSmoke.Failure("Missing private file") }
            browser.close(privateTab)
            try verify(visible(privateMode: true).isEmpty && FileManager.default.fileExists(atPath: privateFile.path),
                       "Closing last private tab forgets history, not downloaded files")
            try FileManager.default.removeItem(at: privateFile)
            // A direct binary link in a fresh private tab must not auto-close
            // the last private session before the download has been saved.
            browser.newTab(private: true)
            browser.editing = false
            guard let direct = browser.active, direct.isPrivate else { throw ExtensionSmoke.Failure("Missing direct private tab") }
            let directItem = try await retrieve(direct, path: "direct/download-fixture.bin")
            try verify(browser.tabs.contains(direct) && directItem.privately, "Direct private download retains source session")
            guard let directFile = directItem.file else { throw ExtensionSmoke.Failure("Missing direct download file") }
            browser.close(direct)
            try verify(visible(privateMode: true).isEmpty && FileManager.default.fileExists(atPath: directFile.path),
                       "Direct private history clears only after explicit close")
            try FileManager.default.removeItem(at: directFile)
            try FileManager.default.removeItem(at: firstFile)
            try verify(record(second.id)?.file != nil, "Regular record retained for relaunch test")
        } else {
            let restored = visible(privateMode: false)
            guard let item = restored.first(where: { $0.state == .complete && $0.name.hasPrefix("download-fixture") }),
                  let file = item.file else { throw ExtensionSmoke.Failure("Regular download history missing after relaunch") }
            try verify(visible(privateMode: true).isEmpty, "Private rows absent after relaunch")
            try verify(item.received > 0 && FileManager.default.fileExists(atPath: file.path),
                       "Regular history and file restored after relaunch")
            clear(privateMode: false)
            try verify(visible(privateMode: false).isEmpty && FileManager.default.fileExists(atPath: file.path),
                       "Clear History preserves completed file")
            try FileManager.default.removeItem(at: file)
        }
    }
}
#endif
