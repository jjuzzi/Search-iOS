import SwiftUI
import UniformTypeIdentifiers

/// Keep changes to the extension list out of the address bar and the rest of the page.
@available(iOS 18.4, *)
struct ExtensionPins<Row: View>: View {
    @ObservedObject private var manager = ExtensionManager.shared
    let row: (ExtensionEntry) -> Row

    private var pinned: [ExtensionEntry] {
        manager.entries.filter { $0.enabled && $0.pinned && $0.error == nil && manager.canRun($0.id) }
    }

    var body: some View {
        ForEach(pinned) { entry in row(entry) }
            .disabled(manager.busy)
    }
}

/// Both Settings and the address menu present this form. Keep a single presenter
/// for imports, updates and reviews, including when an installed item is replaced.
@available(iOS 18.4, *)
struct ExtensionList: View {
    @ObservedObject private var manager = ExtensionManager.shared
    @State private var picking = false
    @State private var replacing: UUID?

    var body: some View {
        Form {
            ForEach(manager.entries) { entry in
                InstalledExtension(manager: manager, entry: entry) {
                    pickFile(replacing: entry.id)
                }
            }

            Section {
                Button {
                    pickFile(replacing: nil)
                } label: {
                    Label("Add from Files", systemImage: "folder")
                }
            } header: {
                Text("Import an extension")
            } footer: {
                Text("Choose a signed CRX, a ZIP, or a folder with manifest.json. Search can’t copy extensions from Safari. Some desktop features may be unavailable on iPhone.")
            }

            Section {
                ChromeStoreImport { manager.add(storeLink: $0) }
                Button {
                    manager.add(storeLink: ExtensionManager.darkReaderListing)
                } label: {
                    HStack {
                        Label("Dark Reader", systemImage: "moon")
                        Spacer()
                        Image(systemName: "arrow.down.circle").accessibilityHidden(true)
                    }
                }
                .accessibilityHint("Download Dark Reader from the Chrome Web Store and review its permissions")
            } header: {
                Text("Chrome Web Store")
            } footer: {
                Text("Search checks the package signature and listing ID. Extensions that depend on desktop Chrome features may only work in part.")
            }

            if !manager.catalog.isEmpty {
                Section {
                    ForEach(manager.catalog) { offer in
                        Button {
                            manager.add(offer: offer)
                        } label: {
                            HStack {
                                Text(offer.name)
                                Spacer()
                                Text(offer.version).font(.footnote).foregroundStyle(.secondary)
                                Image(systemName: "arrow.down.circle").accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                        }
                        .accessibilityHint("Download and review before installing")
                    }
                } header: {
                    Text("Safari web extensions")
                } footer: {
                    Text("Download directly from the developer and review permissions before installing. Extensions are off in private tabs by default. You can allow individual extensions under Manage.")
                }
            }
        }
        .disabled(manager.busy)
        .navigationTitle("Extensions")
        .navigationBarTitleDisplayMode(.inline)
        .tint(Palette.ink)
        .safeAreaInset(edge: .bottom) { status }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.zip, .folder, UTType(filenameExtension: "crx") ?? .data]) { result in
            switch result {
            case .success(let file): manager.add(file: file, replacing: replacing)
            case .failure(let error): manager.message = error.localizedDescription
            }
        }
        .alert("Extensions", isPresented: Binding(
            get: { manager.message != nil },
            set: { if !$0 { manager.message = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(manager.message ?? "")
        }
        .sheet(item: Binding(
            get: { manager.pending },
            set: { if $0 == nil, manager.pending != nil { manager.cancelReview() } }
        )) { review in
            ExtensionReviewSheet(manager: manager, review: review)
        }
    }

    @ViewBuilder private var status: some View {
        if manager.busy {
            ProgressView("Working…")
                .padding().frame(maxWidth: .infinity).background(.regularMaterial)
        } else if manager.reloadOffered {
            VStack(spacing: 6) {
                Text("Reload to apply extension changes. You can reload only this tab, or all open tabs. Unsaved work may be lost.")
                    .font(.footnote).multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Button("Later") { manager.reloadOffered = false }
                    Button("This Tab") { manager.reloadCurrentPage() }
                        .disabled(!manager.canReloadCurrentPage)
                    Button("All Tabs") { manager.reloadPages() }
                        .fontWeight(.semibold)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
            .padding().frame(maxWidth: .infinity).background(.regularMaterial)
        }
    }

    private func pickFile(replacing id: UUID?) {
        replacing = id
        picking = true
    }
}

private struct ChromeStoreImport: View {
    let review: (String) -> Void
    @State private var link = ""
    @FocusState private var typing: Bool

    private var trimmed: String { link.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        DisclosureGroup {
            TextField("Paste an extension link", text: $link)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($typing)
                .submitLabel(.go)
                .onSubmit(submit)
            Button("Download and Review", action: submit)
                .disabled(trimmed.isEmpty)
        } label: {
            Label("Paste a listing link or ID", systemImage: "link")
        }
    }

    private func submit() {
        guard !trimmed.isEmpty else { return }
        typing = false
        review(trimmed)
    }
}

@available(iOS 18.4, *)
private struct InstalledExtension: View {
    @ObservedObject var manager: ExtensionManager
    let entry: ExtensionEntry
    let replace: () -> Void
    @State private var removing = false
    @State private var confirmingPrivate = false

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { entry.enabled },
                set: { manager.setEnabled($0, for: entry.id) }
            )) {
                VStack(alignment: .leading, spacing: 4) {
                    ExtensionIdentity(entry: entry)
                    Text(manager.runtimeStatus(entry))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            .tint(.green)
            if let error = entry.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout)
            }
            if entry.enabled, manager.canRun(entry.id) {
                Button {
                    manager.run(entry.id)
                } label: {
                    Label("Run on This Page", systemImage: "play.circle")
                }
                .accessibilityLabel("Run \(entry.name) on this page")
            }
            DisclosureGroup("Manage") {
                Toggle("Pin to address menu", isOn: Binding(
                    get: { entry.pinned },
                    set: { manager.setPinned($0, for: entry.id) }
                )).tint(.green)
                Toggle("Allow in Private Tabs", isOn: Binding(
                    get: { entry.privateAccess == true },
                    set: { value in
                        if value { confirmingPrivate = true }
                        else { manager.setPrivateAccess(false, for: entry.id) }
                    }
                ))
                .tint(.green)
                .confirmationDialog("Allow \(entry.name) in private tabs?", isPresented: $confirmingPrivate, titleVisibility: .visible) {
                    Button("Allow in Private Tabs") { manager.setPrivateAccess(true, for: entry.id) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This extension may read and change permitted private webpages and may save or share browsing activity. Search does not save private history. Reload open pages after changing this setting.")
                }
                if entry.hasOptions, entry.enabled {
                    Button("Extension Options") { manager.options(entry.id) }
                }
                ExtensionSites(manager: manager, entry: entry)
                let optional = manager.reviewableOptionalPermissions(entry)
                if !optional.isEmpty {
                    DisclosureGroup("Optional Permissions") {
                        ForEach(optional, id: \.self) { permission in
                            let approved = entry.approvedOptionalPermissions?.contains(permission) == true
                            let blocked = manager.optionalPermissionRequiresAllSites(permission) && entry.access != .all
                            Toggle(isOn: Binding(
                                get: { approved },
                                set: { manager.setOptionalPermission(permission, enabled: $0, for: entry.id) }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(permission)
                                    if blocked { Text("Requires All Requested Sites").font(.caption2).foregroundStyle(.secondary) }
                                }
                            }
                            .tint(.green)
                            .disabled(blocked && !approved)
                        }
                        Text("Only enable capabilities you trust. Optional website access and unsupported desktop APIs are not granted here. Changing an extension version requires a new review.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                DisclosureGroup("Compatibility & troubleshooting") {
                    ExtensionDiagnostics(manager: manager, entry: entry)
                }
                DisclosureGroup("Package details") {
                    ExtensionPermissions(entry: entry)
                }
                if entry.enabled {
                    Button("Reload Extension") { manager.reload(entry.id) }
                }
                if entry.canUpdate {
                    Button("Check for Update") { manager.update(entry.id) }
                } else if entry.canUpdateFromFile {
                    Button("Update from Files", action: replace)
                }
                if entry.canRevert {
                    Button("Review Previous Version") { manager.revert(entry.id) }
                }
                Button("Remove Extension", role: .destructive) { removing = true }
                    .confirmationDialog(
                        "Remove \(entry.name)?", isPresented: $removing, titleVisibility: .visible
                    ) {
                        Button("Remove", role: .destructive) { manager.remove(entry.id) }
                    } message: {
                        Text("This deletes the extension and its saved data from Search.")
                    }
            }
            .accessibilityHint("Options and website access for \(entry.name)")
        }
    }
}

@available(iOS 18.4, *)
private struct ExtensionDiagnostics: View {
    @ObservedObject var manager: ExtensionManager
    let entry: ExtensionEntry

    var body: some View {
        LabeledContent("Engine", value: manager.runtimeStatus(entry))
        LabeledContent("This page", value: manager.pageAccessStatus(entry))
        let errors = manager.runtimeErrorCodes(entry.id)
        if !errors.isEmpty {
            Label("WebKit reported issues (codes: \(errors.map(String.init).joined(separator: ", ")))",
                  systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        if let check = manager.runtimeChecks[entry.id] {
            LabeledContent("Background", value: check.label)
        }
        let missing = manager.ungrantedPermissions(entry)
        if !missing.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Not granted").font(.subheadline.weight(.medium))
                Text(missing.joined(separator: ", ")).font(.footnote).foregroundStyle(.secondary)
                Text("Some APIs are unsupported or require your reviewed website access. Checking does not grant anything.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        if entry.enabled {
            Button {
                manager.checkRuntime(entry.id)
            } label: {
                Label("Check Extension Runtime", systemImage: "stethoscope")
            }
            .disabled(manager.diagnosticContext(entry.id) == nil || manager.runtimeChecks[entry.id] == .checking)
            Text("A loaded extension or a successful background check does not guarantee every feature works. If a page is broken, review website access, then reload the extension and page. Search’s Shield is also managed in Site settings.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

@available(iOS 18.4, *)
private struct ExtensionSites: View {
    @ObservedObject var manager: ExtensionManager
    let entry: ExtensionEntry

    var body: some View {
        Picker("Website access", selection: Binding(
            get: { entry.access },
            set: { manager.setAccess($0, for: entry.id) }
        )) {
            Text("On Tap").tag(ExtensionAccess.onTap)
            if !entry.sites.isEmpty || entry.access == .selected {
                Text("Selected Sites").tag(ExtensionAccess.selected)
            }
            Text("All Requested Sites").tag(ExtensionAccess.all)
        }
        if manager.canAllowCurrentSite(for: entry), let site = manager.currentSite {
            Button("Allow on \(site)") { manager.allowCurrentSite(for: entry.id) }
        }
        if !entry.sites.isEmpty {
            DisclosureGroup("Saved sites") {
                if entry.access != .selected {
                    Text("Saved sites apply in Selected Sites mode.").font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(entry.sites, id: \.self) { site in
                    HStack {
                        Text(site).textSelection(.enabled)
                        Spacer()
                        Button(role: .destructive) { manager.removeSelectedSite(site, for: entry.id) } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove saved site \(site)")
                    }
                }
                Button("Clear Saved Sites", role: .destructive) { manager.clearSites(for: entry.id) }
            }
        }
    }
}

@available(iOS 18.4, *)
private struct ExtensionReviewSheet: View {
    @ObservedObject var manager: ExtensionManager
    let review: ExtensionReview
    @State private var allowAll = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ExtensionIdentity(entry: review.entry)
                } footer: {
                    Text("Only install extensions you trust. WebKit checks compatibility when you install. An extension may read and change information on websites you allow.")
                }
                Section {
                    Toggle("Allow all requested sites", isOn: $allowAll).tint(.green)
                } header: {
                    Text("Website access")
                } footer: {
                    if allowAll {
                        Text("The extension can run automatically on all requested sites, including future visits.")
                    } else {
                        Text("Start with access on tap. To allow a site later, open it and hold the address bar, then choose Extensions and Manage.")
                    }
                }
                Section {
                    ExtensionPermissions(entry: review.entry)
                }
                Section {
                    if manager.busy {
                        ProgressView("Checking compatibility…").frame(maxWidth: .infinity)
                    } else {
                        Button {
                            manager.install(access: allowAll ? .all : .onTap)
                        } label: {
                            Text(review.updating ? "Update Extension" : "Install Extension")
                                .fontWeight(.semibold).frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .disabled(manager.busy)
            .navigationTitle("Review Extension")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { manager.cancelReview() }
                        .disabled(manager.busy)
                }
            }
        }
        .tint(Palette.ink)
        .interactiveDismissDisabled(manager.busy)
    }
}

@available(iOS 18.4, *)
private struct ExtensionIdentity: View {
    let entry: ExtensionEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(entry.name).font(.headline)
            Text("Version \(entry.version)").font(.subheadline)
            Text(entry.sourceTitle).font(.footnote).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

@available(iOS 18.4, *)
private struct ExtensionPermissions: View {
    let entry: ExtensionEntry

    var body: some View {
        if !entry.warnings.isEmpty {
            Label("Compatibility", systemImage: "exclamationmark.triangle")
                .font(.headline)
            values(entry.warnings)
        }
        Text("Required permissions").font(.headline)
        values(entry.permissions)
        Text("Requested websites").font(.headline)
        values(entry.hosts)
        if !entry.optionalPermissions.isEmpty {
            Text("Optional permissions").font(.headline)
            values(entry.optionalPermissions)
        }
    }

    @ViewBuilder private func values(_ items: [String]) -> some View {
        if items.isEmpty {
            Text("None").foregroundStyle(.secondary)
        } else {
            ForEach(Array(Set(items)).sorted(), id: \.self) { value in
                Text(value).font(.callout).textSelection(.enabled)
            }
        }
    }
}
