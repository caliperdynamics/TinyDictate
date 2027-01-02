import AppKit
import SwiftUI

final class PackProgress: ObservableObject {
    let pack: LanguagePack
    @Published private(set) var received: Int64 = 0
    private var lastUpdate = -Double.infinity

    init(_ pack: LanguagePack) { self.pack = pack }

    var fraction: Double { Double(received) / Double(pack.bytes) }

    @MainActor func update(_ bytes: Int64) {
        let now = ProcessInfo.processInfo.systemUptime
        guard bytes > received, bytes >= pack.bytes || now - lastUpdate >= 0.1 else { return }
        lastUpdate = now
        received = min(bytes, Int64(pack.bytes))
    }
}

final class LanguageLibrary: ObservableObject {
    let store: PackStore
    let bundled: [String]
    let optionalPacks: [LanguagePack]
    @Published private(set) var installed = Set<String>()
    @Published var query = ""
    @Published var selected: String
    @Published var tinyActive = true
    @Published var switching = false
    @Published private(set) var downloading: PackProgress?
    @Published var error: String?
    @Published var downloaded: String?
    var select: ((String, (() -> Void)?) -> Void)?
    var changed: (() -> Void)?
    private var task: Task<Void, Never>?

    init(store: PackStore, bundled: [String], selected: String) {
        self.store = store
        self.bundled = bundled
        // A downloaded file can contain English too. Never advertise the bundled
        // language as downloadable or removable, or route it to a cached model.
        let included = Set(bundled.map(LanguagePack.key))
        optionalPacks = store.packs.compactMap { pack in
            let codes = pack.languages.filter { !included.contains(LanguagePack.key($0)) }
            guard !codes.isEmpty else { return nil }
            return LanguagePack(id: pack.id, version: pack.version, languages: codes,
                                bytes: pack.bytes, archive: pack.archive, digest: pack.digest)
        }
        self.selected = selected
        refresh()
    }

    func refresh() {
        installed = Set(optionalPacks.filter(store.installed).map(\.id))
        changed?()
    }

    func isBundled(_ code: String) -> Bool {
        bundled.contains { LanguagePack.key($0) == LanguagePack.key(code) }
    }

    var available: [String] {
        bundled + optionalPacks.filter { installed.contains($0.id) }.flatMap(\.languages)
    }

    func menuLanguages(defaults: UserDefaults = .standard) -> [String] {
        let installed = available
        let recent = defaults.stringArray(forKey: "recentLanguages") ?? []
        var result = [String]()
        for code in [selected] + recent + installed {
            guard installed.contains(code), !result.contains(code) else { continue }
            result.append(code)
            if result.count == 3 { break }
        }
        return result
    }

    func recordSelection(_ code: String, defaults: UserDefaults = .standard) {
        let previous = menuLanguages(defaults: defaults)
        selected = code
        defaults.set([code] + previous.filter { $0 != code }.prefix(2), forKey: "recentLanguages")
        defaults.set(code, forKey: "lang")
    }

    func download(_ pack: LanguagePack) {
        guard task == nil, !installed.contains(pack.id) else { return }
        downloaded = nil
        let progress = PackProgress(pack)
        downloading = progress
        error = nil
        task = Task { @MainActor [self] in
            defer {
                downloading = nil
                task = nil
                refresh()
            }
            do {
                try await store.download(pack) { bytes in
                    Task { @MainActor in progress.update(bytes) }
                }
                downloaded = pack.names
            }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    func cancel() { task?.cancel() }

    func isActive(_ pack: LanguagePack) -> Bool {
        !isBundled(selected) && pack.languages.contains { LanguagePack.key($0) == LanguagePack.key(selected) }
    }

    func canRemove(_ pack: LanguagePack) -> Bool {
        installed.contains(pack.id) && !pack.languages.allSatisfy(isBundled)
            && !switching
    }

    func remove(_ pack: LanguagePack) {
        guard canRemove(pack) else { return }
        let dialog = NSAlert()
        dialog.messageText = "Remove \(pack.names)?"
        dialog.informativeText = pack.languages.count > 1
            ? "This removes the entire shared pack, including all its language variants. You can download it again anytime."
            : "This removes the language pack from this Mac. You can download it again anytime."
        if isActive(pack), let fallback = bundled.first {
            dialog.informativeText += " TinyASR will switch to " + LanguagePack.name(fallback) + " first."
        }
        dialog.addButton(withTitle: "Cancel")
        dialog.addButton(withTitle: "Remove").hasDestructiveAction = true
        guard dialog.runModal() == .alertSecondButtonReturn else { return }
        removeConfirmed(pack)
    }

    func removeConfirmed(_ pack: LanguagePack) {
        guard canRemove(pack) else { return }
        if isActive(pack) {
            guard let fallback = bundled.first else { return }
            select?(fallback) { [weak self] in
                guard let self, self.selected == fallback else { return }
                self.removeConfirmed(pack)
            }
            return
        }
        error = nil
        downloaded = nil
        do { try FileManager.default.removeItem(at: store.file(pack)) }
        catch { self.error = error.localizedDescription }
        refresh()
    }
}

final class LanguageWindow: NSWindow {
    init(library: LanguageLibrary) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 650, height: 570),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                   backing: .buffered, defer: false)
        title = "Manage Languages"
        isReleasedWhenClosed = false
        contentMinSize = NSSize(width: 550, height: 360)
        contentView = NSHostingView(rootView: LanguageList(library: library))
        center()
        setFrameAutosaveName("TinyDictateLanguages")
    }
}

private struct DownloadStatus: View {
    @ObservedObject var progress: PackProgress
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(progress.pack.names).fontWeight(.medium).lineLimit(1)
                Spacer()
                if progress.fraction == 1 {
                    Text("Verifying and installing…")
                } else {
                    Text(String(format: "%.1f / %.1f MB · %d%%",
                                Double(progress.received) / 1_000_000,
                                Double(progress.pack.bytes) / 1_000_000,
                                Int(progress.fraction * 100)))
                        .monospacedDigit()
                }
                Button("Cancel", action: cancel)
            }
            ProgressView(value: progress.fraction)
                .progressViewStyle(.linear)
                .accessibilityLabel("Downloading " + progress.pack.names)
        }
    }
}

private struct LanguageList: View {
    @ObservedObject var library: LanguageLibrary

    private func matches(_ code: String) -> Bool {
        library.query.isEmpty || LanguagePack.name(code).localizedCaseInsensitiveContains(library.query)
            || code.localizedCaseInsensitiveContains(library.query)
    }

    var body: some View {
        let installed = library.available.filter(matches).sorted { LanguagePack.name($0) < LanguagePack.name($1) }
        let packs = library.optionalPacks.filter { pack in
            !library.installed.contains(pack.id) && pack.languages.contains(where: matches)
        }.sorted { $0.names < $1.names }
        VStack(alignment: .leading, spacing: 12) {
            Text("TinyASR languages").font(.title2.bold())
            Text("Choose a language to dictate offline. Languages listed together share one download.")
                .foregroundStyle(.secondary)
            TextField("Search languages or scripts", text: $library.query)
                .textFieldStyle(.roundedBorder)
            if let progress = library.downloading {
                DownloadStatus(progress: progress, cancel: library.cancel)
            }
            if let message = library.error {
                Text(message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if let names = library.downloaded {
                Text("Installed \(names). Choose Use under Installed to switch.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            List {
                if !installed.isEmpty {
                    Section("Installed") {
                        ForEach(installed, id: \.self) { code in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(LanguagePack.name(code))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Group {
                                    if library.isBundled(code) {
                                        Text("Included").foregroundStyle(.secondary)
                                    } else if let pack = library.optionalPacks.first(where: { $0.languages.contains(code) }) {
                                        Button("Remove…", role: .destructive) { library.remove(pack) }
                                            .disabled(!library.canRemove(pack))
                                            .accessibilityLabel("Remove " + pack.names)
                                            .help("Remove " + pack.names)
                                    }
                                }
                                .frame(width: 88)
                                Group {
                                    if library.tinyActive && code == library.selected {
                                        Label("Selected", systemImage: "checkmark").foregroundStyle(Color.accentColor)
                                    } else {
                                        Button { library.select?(code, nil) } label: {
                                            Text("Use").frame(width: 60)
                                        }.disabled(library.switching)
                                    }
                                }
                                .frame(width: 88)
                            }
                            .frame(minHeight: 32)
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                        }
                    }
                }
                if !packs.isEmpty {
                    Section("Available to download") {
                        ForEach(packs) { pack in
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(pack.names)
                                    Text(pack.size + (pack.languages.contains { $0.contains("-") } ? " · " + pack.languages.map(LanguagePack.name).joined(separator: ", ") : ""))
                                        .fixedSize(horizontal: false, vertical: true).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if library.downloading?.pack.id == pack.id {
                                    Text("Downloading…").foregroundStyle(.secondary)
                                } else {
                                    Button("Download") { library.download(pack) }
                                        .disabled(library.downloading != nil)
                                }
                            }
                            .padding(.vertical, 4)
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                        }
                    }
                }
                if installed.isEmpty && packs.isEmpty { Text("No matching languages").foregroundStyle(.secondary) }
            }
            .buttonStyle(.bordered)
            .listStyle(.inset)
            HStack {
                if library.switching { ProgressView().controlSize(.small) }
                Text("TinyASR · " + LanguagePack.name(library.selected))
                Spacer()
            }
        }
        .padding(20)
        .frame(minWidth: 550, minHeight: 360)
    }
}
