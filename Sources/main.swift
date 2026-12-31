import AppKit
import Sparkle
import SwiftUI
import CoreAudio
import Darwin
import Foundation

/// Menu-bar dictation app: hold Option (⌥), speak, release. Text is pasted at the cursor.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var setup: SetupWindow?
    private var practiceReceiver: ((String) -> Void)?
    private let updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
    private var statusItem: NSStatusItem!
    private var monitor: HotkeyMonitor!
    private let recorder = Recorder()
    private let vocabulary = Vocabulary()
    private let watch = CorrectionWatch()
    private let termsMenu = NSMenu()
    private var termPages: [ObjectIdentifier: [Vocabulary.Entry]] = [:]
    private let modelsMenu = NSMenu()
    private var preparingApple = false
    private var recordingModel = SpeechModel.tiny
    private let settingsMenu = NSMenu()
    private let agentsMenu = NSMenu()
    private let integrations = AgentIntegrations()
    private var configuredAgents: [CodingAgent] = []
    private let terminalToggle = NSMenuItem()
    private let terminalApp = NSMenuItem()
    private let hud = RecordingHUD()
    private let sounds = Sounds()
    private var hudTimer: Timer?
    private var transcriber: Transcriber?
    private var warnedAboutPaste = false
    private var continuation = Continuation()
    private var inputRevision = 0
    private var streaming = StreamingPreference()
    private var live: LiveDictation?
    private var dictationFocus: DictationFocus?

    private var state: State = .idle
    private var hotkeyActive = false
    private var lang: String = "en"
    private var lastTranscript: String?
    private var languageMenu: NSMenu!
    private var microphoneMenu: NSMenu!
    private var toggleItem: NSMenuItem!
    private var permissionItem: NSMenuItem!
    private var lastItem: NSMenuItem!
    private lazy var languagePacks = LanguagePackStore(bundledModelURL: modelDir.appendingPathComponent("model.tzf"))
    private var bundledLanguages: [String] = []
    private var currentModelURL: URL?
    private var downloadingPackID: String?
    private var switchingModel = false

    private enum State { case idle, recording, transcribing, needsPermission, noModel }

    private var modelDir: URL {
        Bundle.main.resourceURL!.appendingPathComponent("models")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.write("launch granted=\(Permissions.granted) split=\(Permissions.isSplit) list=\(Permissions.listName)")
        watch.onStatus = { Log.write("learning status=\($0)") }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        buildMenu()
        setTitle("T")
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.dictationFocus?.invalidate()
            self?.setup?.activated(app)
            if app.processIdentifier != getpid() {
                self?.watch.reset()
                self?.noteUserInput()
            }
        }

        if CommandLine.arguments.contains("--hudtest") {
            runHudTest()
            return
        }

        updater.startUpdater()
        if SetupWindow.needed { showSetup() }

        // Load the model off the main thread so the icon appears immediately.
        let bundledURL = modelDir.appendingPathComponent("model.tzf")
        let savedLang = UserDefaults.standard.string(forKey: "lang")
        let cachedBundled = Self.cachedBundledLanguages(for: bundledURL)
        let initialURL: URL
        if let savedLang, let cachedBundled, !cachedBundled.contains(savedLang),
           let packURL = languagePacks.modelURL(for: savedLang, bundledLanguages: cachedBundled) {
            bundledLanguages = cachedBundled
            initialURL = packURL
        } else {
            initialURL = bundledURL
        }
        loadModel(at: initialURL, selecting: savedLang, isStartup: true)
    }

    private static func bundledSignature(for url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return nil }
        return "\(url.path):\(size.int64Value)"
    }

    private static func cachedBundledLanguages(for url: URL) -> [String]? {
        guard let sig = bundledSignature(for: url),
              UserDefaults.standard.string(forKey: "bundledModelSignature") == sig,
              let langs = UserDefaults.standard.stringArray(forKey: "bundledModelLanguages"),
              !langs.isEmpty else { return nil }
        return langs
    }

    private static func saveBundledLanguages(_ langs: [String], for url: URL) {
        guard let sig = bundledSignature(for: url), !langs.isEmpty else { return }
        UserDefaults.standard.set(sig, forKey: "bundledModelSignature")
        UserDefaults.standard.set(langs, forKey: "bundledModelLanguages")
    }

    private func loadModel(at url: URL, selecting preferredLang: String?, isStartup: Bool = false) {
        switchingModel = true
        let dir = modelDir
        let bundledURL = dir.appendingPathComponent("model.tzf")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let threads = Self.performanceCores()
            let envBeam = UInt32(ProcessInfo.processInfo.environment["TINYDICTATE_BEAM"] ?? "")
            var loadedURL = url
            var t = Transcriber(modelPath: url.path,
                                vadPath: dir.appendingPathComponent("silero_vad.onnx").path,
                                paraPath: dir.appendingPathComponent("tinypar.tpar").path,
                                threads: threads, beam: envBeam ?? 16)
            if t.languages.isEmpty && url != bundledURL {
                loadedURL = bundledURL
                t = Transcriber(modelPath: bundledURL.path,
                                vadPath: dir.appendingPathComponent("silero_vad.onnx").path,
                                paraPath: dir.appendingPathComponent("tinypar.tpar").path,
                                threads: threads, beam: envBeam ?? 16)
            }
            let langs = t.languages
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.switchingModel = false
                Log.write("model loaded path=\(loadedURL.lastPathComponent) langs=\(langs)")
                guard !langs.isEmpty else {
                    if isStartup {
                        self.state = .noModel
                        self.setTitle("T?")
                    } else {
                        self.alert("Could not load the selected language pack.")
                    }
                    self.updateMenuState()
                    return
                }
                if loadedURL == bundledURL {
                    self.bundledLanguages = langs
                    Self.saveBundledLanguages(langs, for: bundledURL)
                }
                self.transcriber = t
                self.currentModelURL = loadedURL
                if let preferredLang, langs.contains(preferredLang) {
                    self.lang = preferredLang
                } else if !langs.contains(self.lang) {
                    self.lang = langs.contains("en") ? "en" : langs[0]
                }
                UserDefaults.standard.set(self.lang, forKey: "lang")
                Log.write("learning enabled=\(self.vocabulary.learningEnabled) axRead=\(CaretSpacing.canRead) language=\(self.lang) terms=\(self.vocabulary.entries.count)")
                self.populateLanguages()
                self.updateMenuState()
                if isStartup {
                    self.startHotkey()
                }
            }
        }
    }

    private func runHudTest() {
        let sounds = Sounds()
        sounds.play("start")
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let t = Date().timeIntervalSince1970
            let level = CGFloat(0.35 + 0.4 * abs(sin(t * 5.0)) + 0.15 * abs(sin(t * 13.0)))
            self.hud.update(mode: .recording, level: level)
        }
        RunLoop.main.add(timer, forMode: .common)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
            timer.invalidate()
            sounds.play("stop")
            self.hud.update(mode: .transcribing, level: 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self.hud.update(mode: .hidden, level: 0)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { exit(0) }
            }
        }
    }

    private static func performanceCores() -> UInt32 {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 {
            return UInt32(count)
        }
        return UInt32(max(1, ProcessInfo.processInfo.activeProcessorCount))
    }

    private func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self
        // State is driven by the recorder and permission checks below.
        menu.autoenablesItems = false
        toggleItem = menu.addItem(withTitle: "Start Dictation", action: #selector(toggleDictation), keyEquivalent: "")
        toggleItem.target = self
        toggleItem.isEnabled = false
        lastItem = menu.addItem(withTitle: "Copy Last Transcript", action: #selector(copyLast), keyEquivalent: "")
        lastItem.target = self
        lastItem.isEnabled = false
        lastItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        permissionItem = menu.addItem(withTitle: "Allow Tiny Dictate…", action: #selector(openPermissionSettings), keyEquivalent: "")
        permissionItem.target = self
        permissionItem.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
        menu.addItem(.separator())
        let models = menu.addItem(withTitle: "Models", action: nil, keyEquivalent: "")
        models.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
        models.submenu = modelsMenu
        modelsMenu.autoenablesItems = false
        modelsMenu.delegate = self
        refreshModels()
        let terms = menu.addItem(withTitle: "Personal Vocabulary", action: nil, keyEquivalent: "")
        terms.image = NSImage(systemSymbolName: "book.closed", accessibilityDescription: nil)
        terms.submenu = termsMenu
        let settings = menu.addItem(withTitle: "Settings", action: nil, keyEquivalent: "")
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        settings.submenu = settingsMenu
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Quit Tiny Dictate", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        quit.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)

        languageMenu = NSMenu()
        microphoneMenu = NSMenu()
        settingsMenu.addItem(withTitle: "Language", action: nil, keyEquivalent: "").submenu = languageMenu
        settingsMenu.addItem(withTitle: "Microphone", action: nil, keyEquivalent: "").submenu = microphoneMenu
        settingsMenu.addItem(.separator())
        let stream = settingsMenu.addItem(withTitle: "Stream While Speaking", action: #selector(toggleStreaming(_:)), keyEquivalent: "")
        stream.target = self
        stream.state = streaming.enabled ? .on : .off
        stream.toolTip = "Show live text with TinyASR. Turn off to paste once after releasing Option."
        let learning = settingsMenu.addItem(withTitle: "Learn from Corrections", action: #selector(toggleLearning(_:)), keyEquivalent: "")
        learning.target = self
        learning.state = vocabulary.learningEnabled ? .on : .off
        learning.toolTip = "Longer dictations get more editing time. Standard text fields require Accessibility."
        terminalToggle.title = "Learn Terminal Edits"
        terminalToggle.action = #selector(toggleTerminal)
        terminalToggle.target = self
        terminalToggle.toolTip = "Track one replacement until Return. Longer dictations get more editing time."
        settingsMenu.addItem(terminalToggle)
        terminalApp.action = #selector(toggleTerminalApp(_:))
        terminalApp.target = self
        terminalApp.toolTip = "Applies to this whole app, including embedded terminals. Turn off to use standard text fields."
        settingsMenu.addItem(terminalApp)
        settingsMenu.addItem(.separator())
        settingsMenu.addItem(withTitle: "Set Up Agent Hooks", action: nil, keyEquivalent: "").submenu = agentsMenu
        settingsMenu.addItem(.separator())
        let check = settingsMenu.addItem(withTitle: "Check for Updates…",
                                         action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "")
        check.target = updater
        agentsMenu.delegate = self
        refreshAgents()
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === modelsMenu { refreshModels() }
        if menu === agentsMenu { refreshAgents() }
        if let page = termPages[ObjectIdentifier(menu)], menu.items.isEmpty {
            populateTerms(page, in: menu)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        refreshModels()
        populateLanguages()
        updateMenuState()
        rebuildMicrophoneMenu()
        terminalToggle.state = TerminalEdit.enabled ? .on : .off
        let front = NSWorkspace.shared.frontmostApplication
        terminalApp.isHidden = true
        if let bundle = front?.bundleIdentifier, let name = front?.localizedName, bundle != Bundle.main.bundleIdentifier {
            terminalApp.title = "Use Terminal Mode in \(name)"
            terminalApp.state = TerminalEdit.supported(bundle) ? .on : .off
            terminalApp.representedObject = bundle
            terminalApp.isHidden = false
        }
        termPages.removeAll()
        termsMenu.removeAllItems()
        let add = termsMenu.addItem(withTitle: "Add Term…", action: #selector(addTerm), keyEquivalent: "")
        add.target = self
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        termsMenu.addItem(.separator())
        let status = learningStatus(for: front?.bundleIdentifier ?? "")
        termsMenu.supermenu?.items.first { $0.submenu === termsMenu }?.toolTip = status
        if !vocabulary.entries.isEmpty, let status, status.hasPrefix("No prompt received") {
            termsMenu.addItem(withTitle: status, action: nil, keyEquivalent: "")
        }
        if vocabulary.entries.isEmpty {
            termsMenu.addItem(withTitle: status ?? "No terms yet", action: nil, keyEquivalent: "")
            return
        }
        let sorted = vocabulary.entries.values.sorted { $0.term.localizedCaseInsensitiveCompare($1.term) == .orderedAscending }
        let pageSize = 50
        if sorted.count <= pageSize {
            populateTerms(sorted, in: termsMenu)
        } else {
            for start in stride(from: 0, to: sorted.count, by: pageSize) {
                let page = Array(sorted[start..<min(start + pageSize, sorted.count)])
                let label = page.first!.term + " – " + page.last!.term
                let submenu = NSMenu()
                submenu.delegate = self
                termPages[ObjectIdentifier(submenu)] = page
                termsMenu.addItem(withTitle: label, action: nil, keyEquivalent: "").submenu = submenu
            }
        }
    }

    private func populateTerms(_ entries: [Vocabulary.Entry], in menu: NSMenu) {
        for entry in entries {
            let term = entry.term
            let pending = !entry.manual && entry.observations < Vocabulary.threshold
            let title = pending ? "\(term) (\(entry.observations)/\(Vocabulary.threshold))" : term
            let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            item.toolTip = entry.manual ? "Manually added" : "Corrections: \(entry.observations)"
            let actions = NSMenu()
            let edit = actions.addItem(withTitle: "Edit…", action: #selector(editTerm(_:)), keyEquivalent: "")
            edit.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)
            let delete = actions.addItem(withTitle: "Delete…", action: #selector(deleteTerm(_:)), keyEquivalent: "")
            delete.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
            for action in [edit, delete] {
                action.target = self
                action.representedObject = term
            }
            item.submenu = actions
        }
    }

    private func learningStatus(for bundle: String) -> String? {
        guard vocabulary.learningEnabled else { return "Automatic learning is off" }
        guard lang == "en" else { return "Automatic learning requires English" }
        if bundle == "com.google.antigravity" && configuredAgents.contains(.antigravity) { return watch.status }
        if TerminalEdit.supported(bundle) {
            if !TerminalEdit.enabled { return "Terminal learning is off" }
        } else if !CaretSpacing.canRead {
            return "Learning needs Accessibility access"
        }
        return watch.status
    }

    @objc private func toggleTerminal() {
        watch.reset()
        TerminalEdit.enabled.toggle()
    }

    @objc private func toggleTerminalApp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        watch.reset()
        var overrides = UserDefaults.standard.dictionary(forKey: "terminalBundles") as? [String: Bool] ?? [:]
        overrides[id] = !TerminalEdit.supported(id)
        UserDefaults.standard.set(overrides, forKey: "terminalBundles")
    }

    @discardableResult
    private func refreshAgents() -> [CodingAgent] {
        let found = integrations.installedAgents()
        configuredAgents = found.filter(integrations.configured)
        agentsMenu.removeAllItems()
        for agent in found {
            let item = agentsMenu.addItem(withTitle: agent.name, action: #selector(selectAgent(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = agent.rawValue
            item.state = configuredAgents.contains(agent) ? .on : .off
            item.toolTip = item.state == .on ? "Configured locally. Click to remove." : "Click to set up."
        }
        if !found.isEmpty { agentsMenu.addItem(.separator()) }
        let detect = agentsMenu.addItem(withTitle: "Detect Installed Agents…", action: #selector(detectAgents), keyEquivalent: "")
        detect.target = self
        return found
    }

    @objc private func selectAgent(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, let agent = CodingAgent(rawValue: id) else { return }
        presentAgents([agent])
    }

    @objc private func detectAgents() {
        let found = refreshAgents()
        guard !found.isEmpty else { alert("No supported agents detected. Install an agent and try again."); return }
        presentAgents(found)
    }

    // Keep first-run preferences reachable by reopening the running app in Finder.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSetup()
        return false
    }

    private func showSetup() {
        if setup?.isVisible != true {
            let learning = Binding(get: { [weak self] in self?.vocabulary.learningEnabled ?? false },
                                   set: { [weak self] enabled in
                self?.watch.reset()
                self?.vocabulary.learningEnabled = enabled
                self?.settingsMenu.item(withTitle: "Learn from Corrections")?.state = enabled ? .on : .off
            })
            setup = SetupWindow(learning: learning, updater: updater.updater,
                                agents: refreshAgents().map(\.name),
                                model: SetupModel(listenerActive: { [weak self] in self?.hotkeyActive == true },
                                                  canRestart: { [weak self] in self?.state == .needsPermission })
            ) { [weak self] in self?.detectAgents() }
        }
        NSApp.activate(ignoringOtherApps: true)
        setup?.makeKeyAndOrderFront(nil)
    }

    private func presentAgents(_ agents: [CodingAgent]) {
        watch.reset()
        NSApp.activate(ignoringOtherApps: true)
        let dialog = makeAlert()
        dialog.messageText = "Set Up Agent Hooks"
        dialog.informativeText = "Choose which agents share submitted prompts with Tiny Dictate for local correction checks. Tiny Dictate saves only vocabulary."
        let picker = AgentPicker(agents: agents, integrations: integrations)
        dialog.accessoryView = picker
        dialog.addButton(withTitle: "Save")
        dialog.addButton(withTitle: "Cancel")
        guard dialog.runModal() == .alertFirstButtonReturn else { return }
        var messages = [String]()
        var changed = [CodingAgent]()
        for (agent, button) in zip(agents, picker.buttons) {
            let enabled = button.state == .on
            guard integrations.configured(agent) != enabled else { continue }
            do {
                try integrations.set(agent, enabled: enabled)
                changed.append(agent)
                if enabled && agent == .codex { messages.append("Review the Codex hook in /hooks.") }
            } catch { messages.append("\(agent.name) — \(error.localizedDescription)") }
        }
        refreshAgents()
        if !changed.isEmpty {
            messages.insert(changed == [.pi] ? "Run /reload in Pi to apply the change." : "Restart the agents you changed.", at: 0)
        }
        if !messages.isEmpty { alert(messages.joined(separator: "\n")) }
    }

    @objc private func toggleLearning(_ sender: NSMenuItem) {
        watch.reset()
        vocabulary.learningEnabled.toggle()
        sender.state = vocabulary.learningEnabled ? .on : .off
    }

    @objc private func addTerm() { showTermEditor(original: nil) }

    @objc private func editTerm(_ sender: NSMenuItem) {
        guard let term = sender.representedObject as? String else { return }
        showTermEditor(original: term)
    }

    private func showTermEditor(original: String?) {
        watch.reset()
        let previous = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)
        defer {
            if NSApp.isActive, previous?.processIdentifier != getpid() { previous?.activate() }
        }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = original ?? ""
        field.placeholderString = "SwiftUI or Caliper Dynamics"
        field.setAccessibilityLabel("Vocabulary term")
        var message = "Saved terms apply to your next dictation."
        while true {
            let dialog = makeAlert()
            dialog.messageText = original == nil ? "Add to Personal Vocabulary" : "Edit Term"
            dialog.informativeText = message
            dialog.accessoryView = field
            dialog.addButton(withTitle: original == nil ? "Add" : "Save")
            dialog.addButton(withTitle: "Cancel")
            dialog.window.initialFirstResponder = field
            guard dialog.runModal() == .alertFirstButtonReturn else { return }
            do {
                try vocabulary.addManual(field.stringValue, replacing: original)
                return
            } catch Vocabulary.AddError.full {
                alert(Vocabulary.AddError.full.localizedDescription)
                return
            } catch {
                message = error.localizedDescription
            }
        }
    }

    @objc private func deleteTerm(_ sender: NSMenuItem) {
        guard let term = sender.representedObject as? String else { return }
        watch.reset()
        let dialog = makeAlert()
        dialog.messageText = "Delete “\(term)”?"
        dialog.informativeText = "This removes the term from your vocabulary."
        dialog.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        let delete = dialog.addButton(withTitle: "Delete")
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        if dialog.runModal() == .alertSecondButtonReturn { vocabulary.remove(term) }
    }

    private func updateMenuState() {
        toggleItem.title = (state == .recording) ? "Stop Dictation" : "Start Dictation"
        toggleItem.isEnabled = (transcriber != nil) && !switchingModel && (state == .idle || state == .recording || state == .needsPermission)
        lastItem.isEnabled = lastTranscript != nil
        toggleItem.image = NSImage(systemSymbolName: state == .recording ? "stop.fill" : "mic", accessibilityDescription: nil)
        let granted = Permissions.granted
        permissionItem.isHidden = granted
        permissionItem.toolTip = "Open System Settings → Privacy & Security → \(Permissions.listName)"
    }

    @objc private func openPermissionSettings() {
        showSetup()
        setup?.openShortcutSettings()
    }

    private func showPermissionInstructions() {
        showSetup()
        setup?.showPermissions()
    }

    @objc private func toggleStreaming(_ sender: NSMenuItem) {
        streaming.enabled.toggle()
        sender.state = streaming.enabled ? .on : .off
    }

    private func setState(_ newState: State) {
        if newState != .recording && newState != .transcribing {
            if dictationFocus?.lost == true { continuation.clear() }
            dictationFocus?.invalidate()
            dictationFocus = nil
            live = nil
        }
        state = newState
        switch newState {
        case .recording: break // Show only once the microphone has started.
        case .transcribing: hud.update(mode: .transcribing, level: 0)
        default: hud.update(mode: .hidden, level: 0)
        }
        updateMenuState()
    }

    @objc private func toggleDictation() {
        if state == .recording {
            finishDictation()
        } else {
            startDictation()
        }
    }

    private func refreshModels() {
        modelsMenu.removeAllItems()
        let current = SpeechModel.selected(for: lang)
        let ready = transcriber != nil && (state == .idle || state == .needsPermission)
        for model in SpeechModel.allCases {
            let item = modelsMenu.addItem(withTitle: model.rawValue, action: #selector(selectModel(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = model.rawValue
            item.state = model == current ? .on : .off
            item.isEnabled = ready && !preparingApple
            if model == .apple {
                if #unavailable(macOS 26) {
                    item.title += " (requires macOS 26)"
                    item.isEnabled = false
                } else if preparingApple {
                    item.title += " — Preparing…"
                }
            }
        }
    }

    @objc private func selectModel(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, let model = SpeechModel(rawValue: name),
              !preparingApple else { return }
        let language = lang
        if model == .tiny {
            model.save(for: language)
            return
        }
        guard #available(macOS 26, *) else { return }
        preparingApple = true
        Task { @MainActor in
            defer { preparingApple = false }
            let title = Locale.current.localizedString(forLanguageCode: language) ?? language
            if await AppleSpeech.installed(language) == nil {
                guard let locale = await AppleSpeech.downloadable(language) else {
                    self.alert("Apple Speech is unavailable for \(title) on this Mac. Choose another language in Settings or use TinyASR.")
                    return
                }
                let dialog = self.makeAlert()
                dialog.messageText = "Download Apple Speech for \(title)?"
                dialog.informativeText = "macOS needs to download the language model once. Dictation stays on this Mac."
                dialog.addButton(withTitle: "Download")
                dialog.addButton(withTitle: "Cancel")
                guard dialog.runModal() == .alertFirstButtonReturn else { return }
                do {
                    try await AppleSpeech.install(locale)
                    guard await AppleSpeech.installed(language) != nil else { throw AppleSpeech.Failure.missingAsset }
                } catch {
                    self.alert("Apple Speech couldn’t be installed. Try again later or use TinyASR.")
                    return
                }
            }
            model.save(for: language)
        }
    }

    private func populateLanguages() {
        languageMenu.removeAllItems()
        languageMenu.autoenablesItems = false
        let busy = state == .recording || state == .transcribing || switchingModel
        let baseLanguages = bundledLanguages.isEmpty ? (transcriber?.languages ?? []) : bundledLanguages
        let available = languagePacks.availableLanguages(bundledLanguages: baseLanguages)
            .sorted { LanguagePack.languageName(for: $0).localizedCaseInsensitiveCompare(LanguagePack.languageName(for: $1)) == .orderedAscending }
        for code in available {
            let item = NSMenuItem(title: LanguagePack.languageName(for: code), action: #selector(selectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = code
            item.state = (code == lang) ? .on : .off
            item.isEnabled = !busy
            languageMenu.addItem(item)
        }

        let downloadable = languagePacks.downloadablePacks(bundledLanguages: baseLanguages)
        let downloaded = languagePacks.downloadedPacks()
        if !downloadable.isEmpty || !downloaded.isEmpty || downloadingPackID != nil {
            languageMenu.addItem(.separator())
        }

        if let id = downloadingPackID, let pack = LanguagePackStore.catalog.first(where: { $0.id == id }) {
            let status = NSMenuItem(title: "Downloading \(pack.displayName())…", action: nil, keyEquivalent: "")
            status.isEnabled = false
            languageMenu.addItem(status)
        }

        if !downloadable.isEmpty {
            let downloadItem = NSMenuItem(title: "Download Languages…", action: nil, keyEquivalent: "")
            downloadItem.isEnabled = !busy && downloadingPackID == nil
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for pack in downloadable {
                let item = NSMenuItem(title: pack.displayName(), action: #selector(downloadLanguagePack(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = pack.id
                item.isEnabled = !busy && downloadingPackID == nil
                item.toolTip = "Download tinyasr pack '\(pack.id)' (~35 MB) from github.com/dkaraush/tinyasr"
                submenu.addItem(item)
            }
            downloadItem.submenu = submenu
            languageMenu.addItem(downloadItem)
        }

        if !downloaded.isEmpty {
            let removeItem = NSMenuItem(title: "Remove Downloaded Pack…", action: nil, keyEquivalent: "")
            removeItem.isEnabled = !busy && downloadingPackID == nil
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for pack in downloaded {
                let item = NSMenuItem(title: pack.displayName(), action: #selector(removeLanguagePack(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = pack.id
                item.isEnabled = !busy && downloadingPackID == nil
                submenu.addItem(item)
            }
            removeItem.submenu = submenu
            languageMenu.addItem(removeItem)
        }
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String else { return }
        guard state != .recording && state != .transcribing && !switchingModel else { return }
        if let transcriber, transcriber.languages.contains(code) {
            lang = code
            UserDefaults.standard.set(code, forKey: "lang")
            populateLanguages()
            return
        }
        guard let url = languagePacks.modelURL(for: code, bundledLanguages: bundledLanguages) else {
            alert("No installed language pack supports \(LanguagePack.languageName(for: code)).")
            return
        }
        loadModel(at: url, selecting: code)
    }

    @objc private func downloadLanguagePack(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let pack = LanguagePackStore.catalog.first(where: { $0.id == id }),
              downloadingPackID == nil else { return }
        NSApp.activate(ignoringOtherApps: true)
        let dialog = makeAlert()
        dialog.messageText = "Download \(pack.displayName())?"
        dialog.informativeText = "Downloads the official tinyasr model pack (\(pack.id), ~35 MB) from GitHub. Once installed, dictation runs completely offline on this Mac."
        dialog.addButton(withTitle: "Download")
        dialog.addButton(withTitle: "Cancel")
        guard dialog.runModal() == .alertFirstButtonReturn else { return }

        downloadingPackID = pack.id
        populateLanguages()
        let store = languagePacks
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let url = try await store.download(pack)
                self.downloadingPackID = nil
                Log.write("downloaded language pack id=\(pack.id)")
                let bundledSet = Set(self.bundledLanguages)
                let preferred = pack.languages.first { !bundledSet.contains($0) } ?? pack.languages.first
                if pack.languages.count == 1, let preferred {
                    self.loadModel(at: url, selecting: preferred)
                } else {
                    self.populateLanguages()
                }
            } catch {
                self.downloadingPackID = nil
                self.populateLanguages()
                Log.write("language pack download failed id=\(pack.id) error=\(error)")
                self.alert("Could not download \(pack.displayName()): \(error.localizedDescription)")
            }
        }
    }

    @objc private func removeLanguagePack(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let pack = LanguagePackStore.catalog.first(where: { $0.id == id }),
              state != .recording && state != .transcribing && !switchingModel else { return }
        NSApp.activate(ignoringOtherApps: true)
        let dialog = makeAlert()
        dialog.messageText = "Remove \(pack.displayName())?"
        dialog.informativeText = "Deletes the downloaded tinyasr model pack (\(pack.id)) from this Mac. You can download it again later."
        dialog.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        let remove = dialog.addButton(withTitle: "Remove")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        guard dialog.runModal() == .alertSecondButtonReturn else { return }

        let removedURL = languagePacks.localURL(for: pack)
        do {
            try languagePacks.remove(pack)
            Log.write("removed language pack id=\(pack.id)")
            if currentModelURL == removedURL {
                let bundledURL = modelDir.appendingPathComponent("model.tzf")
                loadModel(at: bundledURL, selecting: bundledLanguages.contains("en") ? "en" : bundledLanguages.first)
            } else {
                populateLanguages()
            }
        } catch {
            alert("Could not remove \(pack.displayName()): \(error.localizedDescription)")
        }
    }

    private func rebuildMicrophoneMenu() {
        microphoneMenu.removeAllItems()
        let automatic = NSMenuItem(title: "Automatic", action: #selector(selectMicrophone(_:)), keyEquivalent: "")
        automatic.toolTip = "Prefer the built-in microphone when the default input is Bluetooth."
        automatic.target = self
        automatic.representedObject = 0
        automatic.state = Microphones.selectedChoice() == nil ? .on : .off
        microphoneMenu.addItem(automatic)
        microphoneMenu.addItem(.separator())
        let chosen = Microphones.selectedChoice()
        for device in Microphones.inputDevices() {
            let item = NSMenuItem(title: device.name, action: #selector(selectMicrophone(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = Int(device.id)
            item.state = (chosen == device.id) ? .on : .off
            microphoneMenu.addItem(item)
        }
    }

    @objc private func selectMicrophone(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? Int else { return }
        Microphones.select(id == 0 ? nil : AudioDeviceID(id))
        Log.write("microphone selected=\(id == 0 ? "automatic" : String(id))")
    }

    @objc private func copyLast() {
        if let t = lastTranscript { Paster.copy(t) }
    }

    private lazy var menuMark: NSImage? = {
        guard let url = Bundle.main.url(forResource: "Mark", withExtension: "svg"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        return image
    }()

    private func setTitle(_ title: String) {
        DispatchQueue.main.async {
            guard let button = self.statusItem.button else { return }
            button.image = title.hasPrefix("T") ? self.menuMark : nil
            button.imagePosition = .imageLeading
            button.title = button.image == nil ? title : String(title.dropFirst())
            button.setAccessibilityLabel("TinyDictate " + button.title)
        }
    }

    private func startHotkey() {
        monitor = HotkeyMonitor()
        monitor.onOptionDown = { [weak self] in self?.startDictation() }
        monitor.onOptionUp = { [weak self] in self?.finishDictation() }
        monitor.onFocusInterruption = { [weak self] in self?.dictationFocus?.invalidate() }
        monitor.onCancelPending = { [weak self] in self?.live?.pauseWrites() }
        monitor.onCancel = { [weak self] in self?.cancel() }
        monitor.onTerminalEvent = { [weak self] event in
            guard let self else { return }
            self.watch.terminalEvent(event, vocabulary: self.vocabulary)
        }
        monitor.onDiscardCorrection = { [weak self] in self?.watch.reset() }
        monitor.onUserInput = { [weak self] in self?.noteUserInput() }
        if !Permissions.granted {
            Log.write("permission not granted (\(Permissions.listName))")
            state = .needsPermission
            setTitle("T🔒")
            updateMenuState()
            if !Permissions.isSplit {
                if setup?.isVisible != true { Permissions.request() }
                // Below 27.3 the AX grant is live: poll until it flips.
                Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
                    guard let self = self else { timer.invalidate(); return }
                    if !self.hotkeyActive, Permissions.granted, self.monitor.start() {
                        Log.write("permission granted; event tap started")
                        self.hotkeyActive = true
                        if self.state == .needsPermission {
                            self.setState(.idle)
                            self.setTitle("T")
                        }
                        timer.invalidate()
                    }
                }
            } else {
                if setup?.isVisible != true { showPermissionInstructions() }
            }
            return
        }
        if !monitor.start() {
            Log.write("event tap creation failed despite permission; requesting again")
            state = .needsPermission
            setTitle("T🔒")
            updateMenuState()
            return
        }
        Log.write("event tap started")
        hotkeyActive = true
    }

    private var idleState: State { hotkeyActive ? .idle : .needsPermission }
    private var idleTitle: String { hotkeyActive ? "T" : "T🔒" }

    private func startDictation() {
        guard (state == .idle || state == .needsPermission), transcriber != nil, !switchingModel else {
            Log.write("startDictation ignored state=\(state)")
            return
        }
        watch.reset()
        recordingModel = SpeechModel.selected(for: lang)
        practiceReceiver = setup?.practiceReceiver()
        if practiceReceiver == nil {
            guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
            let focus = DictationFocus(pid: pid)
            guard !focus.lost else { continuation.clear(); return }
            dictationFocus = focus
        }
        Log.write("startDictation state=\(state)")
        setState(.recording)
        setTitle("●")
        Recorder.ensureMicPermission { [weak self] granted in
            guard let self = self, self.state == .recording else { return }
            Log.write("mic permission granted=\(granted)")
            if !granted {
                self.sounds.play("error")
                self.setState(self.idleState)
                self.setTitle(self.idleTitle)
                self.alert("Microphone access is needed. Allow Tiny Dictate in System Settings › Privacy & Security › Microphone.")
                return
            }
            let live = self.makeLiveDictation()
            self.live = live
            do {
                try self.recorder.start(onChunk: live?.push)
                Log.write("recorder started live=\(live != nil)")
                self.sounds.play("start")
                self.startHudDriver()
                self.hud.update(mode: .recording, level: CGFloat(self.recorder.level))
            } catch {
                self.live = nil
                live?.discard()
                Log.write("recorder start failed: \(error)")
                self.sounds.play("error")
                self.setState(self.idleState)
                self.setTitle(self.idleTitle)
                self.alert("Could not start recording: \(error.localizedDescription)")
            }
        }
    }

    /// Live typing into the focused field for TinyASR dictation: streaming text
    /// with the full-context second pass. Nil keeps the batch paste path.
    private func makeLiveDictation() -> LiveDictation? {
        guard streaming.enabled, recordingModel == .tiny, let transcriber = transcriber,
              practiceReceiver == nil, let focus = dictationFocus, !focus.lost, Permissions.granted,
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != getpid(),
              !PasteSite.secureField(front.processIdentifier) else { return nil }
        let pid = front.processIdentifier
        let canRead = CaretSpacing.canRead
        let contextTitle = canRead ? CaretSpacing.focusedWindowTitle(pid: pid) : nil
        let contextText = canRead ? CaretSpacing.textBeforeCaret(pid: pid) : nil
        let caretChar = canRead ? CaretSpacing.charBeforeCaret(pid: pid) : nil
        let terms = vocabulary.hints(for: lang, context: [contextTitle, contextText].compactMap { $0 }.joined(separator: " "))
        let envScore = Float(ProcessInfo.processInfo.environment["TINYDICTATE_CONTEXT_SCORE"] ?? "") ?? 0
        // Cancellation needs the original field even when learning is disabled.
        let site = canRead ? PasteSite.current(pid) : nil
        return LiveDictation(transcriber: transcriber, lang: lang, pid: pid, revision: inputRevision,
                             continuation: continuation, caretChar: caretChar,
                             contextTitle: contextTitle, contextText: contextText, contextScore: envScore,
                             vocabulary: terms, startSite: site,
                             currentRevision: { [weak self] in self?.inputRevision ?? -1 },
                             focus: focus)
    }

    /// Watch text put in the field for the user's corrections (learning is English only).
    private func observeInsertion(_ insertion: String, frontPid: pid_t, learning: Bool, site: PasteSite?) {
        let observe = learning && vocabulary.learningEnabled && insertion.utf16.count <= 1000
        let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let standalone = observe && bundle == "com.google.antigravity" && configuredAgents.contains(.antigravity)
        let terminal = observe && !standalone && TerminalEdit.supported(bundle)
        let resolved = observe && !terminal && !standalone ? site : nil
        if standalone && !PasteSite.secureField(frontPid) {
            watch.pastedInAgent(insertion, pid: frontPid, agent: .antigravity, vocabulary: vocabulary)
        } else if terminal {
            if TerminalEdit.enabled && !PasteSite.secureField(frontPid) {
                watch.pastedInTerminal(insertion, pid: frontPid, agents: configuredAgents.filter { $0 != .antigravity })
            } else { watch.reset("Terminal observation unavailable") }
        } else if learning && vocabulary.learningEnabled && resolved == nil {
            watch.reset(insertion.utf16.count > 1000 ? "Dictation too long" : "Cannot verify this field or selection")
        }
        if let resolved {
            watch.pasted(insertion: insertion, vocabulary: vocabulary, read: resolved.read)
        }
    }

    private func finishDictation() {
        guard state == .recording else { return }
        let practice = practiceReceiver
        practiceReceiver = nil
        let samples = recorder.stop()
        let live = self.live
        Log.write("finishDictation samples=\(samples.count) (\(Double(samples.count) / 16000.0) s) live=\(live != nil)")
        stopHudDriver()
        sounds.play("stop")
        setState(.transcribing)
        setTitle("…")
        // Drop taps shorter than ~0.1 s of audio.
        guard samples.count > 1600, let transcriber = transcriber else {
            Log.write("dictation too short or no model; dropped")
            live?.cancel()
            setState(idleState)
            setTitle(idleTitle)
            return
        }
        if let live = live {
            let revision = live.revision
            let pid = live.pid
            live.finish { [weak self] text, insertion in
                guard let self = self else { return }
                defer {
                    self.setState(self.idleState)
                    self.setTitle(self.idleTitle)
                }
                guard self.inputRevision == revision,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                    self.continuation.clear()
                    return
                }
                guard !text.isEmpty else { return }
                self.lastTranscript = text
                self.continuation.record(revision: revision, inserted: insertion)
                let learning = self.vocabulary.learningEnabled && self.lang == "en"
                self.observeInsertion(insertion, frontPid: pid, learning: learning, site: live.startSite)
            }
            return
        }
        if practice == nil && dictationFocus?.check() != true {
            setState(idleState)
            setTitle(idleTitle)
            return
        }
        let lang = self.lang
        let envScore = Float(ProcessInfo.processInfo.environment["TINYDICTATE_CONTEXT_SCORE"] ?? "") ?? 0
        // The focused window's title biases recognition toward its names (via AX when available).
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let contextTitle = practice == nil && CaretSpacing.canRead ? CaretSpacing.focusedWindowTitle(pid: frontPid) : nil
        let contextText = practice == nil && CaretSpacing.canRead ? CaretSpacing.textBeforeCaret(pid: frontPid) : nil
        let learning = vocabulary.learningEnabled && lang == "en"
        let terms = vocabulary.hints(for: lang, context: [contextTitle, contextText].compactMap { $0 }.joined(separator: " "))
        let revisionAtRelease = inputRevision
        let model = recordingModel
        let recognition = Task.detached(priority: .userInitiated) {
            let started = ProcessInfo.processInfo.systemUptime
            let result = await model.recognize(samples, language: lang, terms: terms) {
                transcriber.transcribe(samples, lang: lang, contextTitle: contextTitle,
                                       contextText: contextText, contextScore: envScore, vocabulary: terms) ?? ""
            }
            let text = result.text
            let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            Log.write("recognition route=\(result.used.rawValue) characters=\(text.count) decodeMs=\(ms)")
            return text
        }
        Task { @MainActor [weak self] in
            let text = await recognition.value
            guard let self = self else { return }
            defer {
                self.setState(self.idleState)
                self.setTitle(self.idleTitle)
            }
            if let practice {
                self.continuation.clear()
                practice(text)
                return
            }
            if !text.isEmpty {
                self.lastTranscript = text
                // Do not paste into a different app or caret.
                guard self.inputRevision == revisionAtRelease,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPid else {
                    self.continuation.clear()
                    return
                }
                // Back-to-back dictations join as one sentence; otherwise one
                // leading space if the caret asks for it.
                let revision = self.inputRevision
                var insertion = text
                if let joined = self.continuation.join(revision: revision, next: text) {
                    insertion = joined
                } else if CaretSpacing.canRead,
                          let previous = CaretSpacing.charBeforeCaret(pid: frontPid),
                          SmartSpacing.needsLeadingSpace(previous: previous, text: text) {
                    insertion = " " + text
                }
                let observe = learning && self.vocabulary.learningEnabled && insertion.utf16.count <= 1000
                let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
                let standalone = observe && bundle == "com.google.antigravity" && self.configuredAgents.contains(.antigravity)
                let terminal = observe && !standalone && TerminalEdit.supported(bundle)
                let site = observe && !terminal && !standalone ? PasteSite.current(frontPid) : nil
                guard self.dictationFocus?.check() == true else { return }
                if Paster.paste(insertion) {
                    self.continuation.record(revision: revision, inserted: insertion)
                    self.observeInsertion(insertion, frontPid: frontPid, learning: learning, site: site)
                } else {
                    // No keystroke permission: keep the transcript on the clipboard.
                    Paster.copy(text)
                    self.continuation.clear()
                    if !self.warnedAboutPaste {
                        self.warnedAboutPaste = true
                        self.showPermissionInstructions()
                    }
                }
            }
        }
    }

    private func startHudDriver() {
        stopHudDriver()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self = self, self.state == .recording else { return }
            self.hud.update(mode: .recording, level: CGFloat(self.recorder.level))
        }
        RunLoop.main.add(timer, forMode: .common)
        hudTimer = timer
    }

    private func stopHudDriver() {
        hudTimer?.invalidate()
        hudTimer = nil
    }

    private func cancel() {
        guard state == .recording else { return }
        practiceReceiver = nil
        _ = recorder.stop(cancelled: true)
        live?.cancel()
        live = nil
        stopHudDriver()
        sounds.play("cancel")
        setState(idleState)
        setTitle(idleTitle)
    }

    private func noteUserInput() {
        inputRevision &+= 1
        dictationFocus?.invalidate()
        live?.abort()
        watch.input()
    }

    private func makeAlert() -> NSAlert {
        let dialog = NSAlert()
        // Menu-bar apps can get a generic icon from AppKit's default alert.
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: url), icon.isValid {
            dialog.icon = icon
        }
        return dialog
    }

    private func alert(_ message: String) {
        let a = makeAlert()
        a.messageText = "Tiny Dictate"
        a.informativeText = message
        a.runModal()
    }
}

// MARK: - Headless self-test: --selftest <f32le-file> [--lang en]

private func runSelfTest(path: String, lang: String) {
    let dir = URL(fileURLWithPath: CommandLine.arguments[0])
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/models")
    var beam: UInt32 = 16
    if let i = CommandLine.arguments.firstIndex(of: "--beam"), i + 1 < args.count,
       let b = UInt32(args[i + 1]) { beam = b }
    let t = Transcriber(modelPath: dir.appendingPathComponent("model.tzf").path,
                        vadPath: dir.appendingPathComponent("silero_vad.onnx").path,
                        paraPath: dir.appendingPathComponent("tinypar.tpar").path,
                        threads: 4, beam: beam)
    fputs("languages: \(t.languages)\n", stderr)
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
        fputs("cannot read \(path)\n", stderr)
        exit(2)
    }
    let samples = data.withUnsafeBytes { raw -> [Float] in
        Array(raw.bindMemory(to: Float.self))
    }
    fputs("samples: \(samples.count) (\(Double(samples.count) / 16000.0) s)\n", stderr)
    let start = Date()
    let text = t.transcribe(samples, lang: lang) ?? ""
    fputs(String(format: "took %.2f s\n", Date().timeIntervalSince(start)), stderr)
    print(text)
}

let args = CommandLine.arguments
if args.dropFirst() == ["--preflight-shortcut"] {
    exit(Permissions.granted ? 0 : 1)
}
if args.count >= 2 && (args[1] == "--configure-codex" || args[1] == "--configure-agents") {
    let integrations = AgentIntegrations()
    let ids = args[1] == "--configure-codex" ? ["codex"] : Array(args.dropFirst(2))
    for id in ids {
        guard let agent = CodingAgent(rawValue: id) else { exit(2) }
        do {
            try integrations.set(agent, enabled: true)
            guard integrations.configured(agent) else { exit(1) }
            print("Configured \(agent.name)")
        } catch { fputs("Could not configure \(agent.name): \(error)\n", stderr); exit(1) }
    }
    exit(0)
}
if args.count >= 2 && (args[1] == "--codex-hook" || args[1] == "--agent-hook") {
    let id = args[1] == "--codex-hook" ? "codex" : (args.count == 3 ? args[2] : "")
    if let agent = CodingAgent(rawValue: id) {
        let path = PromptHook.path(for: agent)
        if FileManager.default.fileExists(atPath: path) {
            var data = Data()
            while data.count <= 65536, let part = try? FileHandle.standardInput.read(upToCount: 65537 - data.count), !part.isEmpty {
                data.append(part)
            }
            PromptHook.send(data, path: path, event: agent.event)
        }
    }
    exit(0)
}
if args.count >= 2 && args[1] == "--bench" {
    runBench(args)
}
if args.count >= 2 && args[1] == "--jointest" {
    var c = Continuation()
    c.record(revision: 0, inserted: "Hello world")
    print(c.join(revision: 0, next: "how are you") ?? "<nil>")
    print(c.join(revision: 1, next: "how are you") ?? "<nil>")
    c.record(revision: 0, inserted: "Hello world.")
    print(c.join(revision: 0, next: "how are you") ?? "<nil>")
    c.record(revision: 0, inserted: "This is")
    print(c.join(revision: 0, next: "And that is it") ?? "<nil>")
    c.record(revision: 0, inserted: "Check this:")
    print(c.join(revision: 0, next: "and that") ?? "<nil>")
    c.record(revision: 0, inserted: "Done.")
    print(c.join(revision: 0, next: "PR is ready") ?? "<nil>")
    c.record(revision: 0, inserted: "See")
    print(c.join(revision: 0, next: ", then continue") ?? "<nil>")
    c.record(revision: 0, inserted: "hello")
    print(c.join(revision: 0, next: " world") ?? "<nil>")
    exit(0)
}
if args.count >= 3 && args[1] == "--selftest" {
    var lang = "en"
    if let i = args.firstIndex(of: "--lang"), i + 1 < args.count { lang = args[i + 1] }
    runSelfTest(path: args[2], lang: lang)
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
