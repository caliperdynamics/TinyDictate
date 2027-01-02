import AppKit
import Combine
import Sparkle
import SwiftUI
import CoreAudio
import Darwin
import Foundation

/// Menu-bar dictation app: hold Option (⌥), speak, release. Text is pasted at the cursor.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var setup: SetupWindow?
    private var practiceTarget: SetupWindow.PracticeTarget?
    private let updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
    private var statusItem: NSStatusItem!
    private var monitor: HotkeyMonitor!
    private var restartPending = false
    private lazy var recorder = Recorder { [weak self] in
        guard let self, !self.restartPending else { return }
        Log.write("Microphone hardware stalled; draining dictation before restart")
        self.restartPending = true
        if self.state == .recording { self.finishDictation() }
        else if self.state != .transcribing { self.restartAfterDrain() }
    }

    private func restartAfterDrain() {
        // Allow pending paste events and the clipboard restoration to finish.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            Permissions.restart(recovering: self.lastTranscript)
            self.restartPending = false // Relaunch failed.
        }
    }

    private let vocabulary = Vocabulary()
    private let watch = CorrectionWatch()
    private let termsMenu = NSMenu()
    private var vocabularyWindow: VocabularyWindow?
    private let modelsMenu = NSMenu()
    private var preparingApple = false
    private var recordingModel = SpeechModel.tiny
    private let settingsMenu = NSMenu()
    private let agentsMenu = NSMenu()
    private let integrations = AgentIntegrations()
    private var installedAgents: [CodingAgent]?
    private var configuredAgents: [CodingAgent] = []
    private let terminalToggle = NSMenuItem()
    private let terminalApp = NSMenuItem()
    private let hud = RecordingHUD()
    private let sounds = Sounds()
    private var hudTimer: Timer?
    private var micWatchdog: Timer?
    private var reconnecting = false
    private var transcriber: Transcriber?
    private var warnedAboutPaste = false
    private var continuation = Continuation()
    private var inputRevision = 0
    private var live: LiveDictation?
    private var preview: TranscriptPreview?
    private var dictationFocus: DictationFocus?

    private var state: State = .idle
    private var hotkeyActive = false
    private var lang: String = "en"
    private var lastTranscript: String?

    init(recoveredTranscript: String?) {
        self.lastTranscript = recoveredTranscript
        super.init()
    }

    private let preferences = ModelPreferences()
    private let languageMenu = NSMenu()
    private let appleMenu = NSMenu()
    private var termsObservation: AnyCancellable?
    private var microphoneDevices: [MicrophoneDevice] = []
    private var appleLanguages: (installed: Set<String>, supported: Set<String>)?
    private var recordingLanguage = "en"
    private var microphoneMenu: NSMenu!
    private var toggleItem: NSMenuItem!
    private var permissionItem: NSMenuItem!
    private var lastItem: NSMenuItem!

    private enum State { case idle, recording, transcribing, needsPermission, noModel }

    private var languageLibrary: LanguageLibrary?
    private var languageWindow: LanguageWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.write("launch granted=\(Permissions.granted) split=\(Permissions.isSplit) list=\(Permissions.listName)")
        watch.onStatus = { Log.write("learning status=\($0)") }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        buildMenu()
        refreshAppleLanguages()
        vocabulary.onLearned = { [weak self] in
            DispatchQueue.main.async { self?.showLearnedPulse() }
        }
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

        let resources = Bundle.main.resourceURL!
        let directory = URL.applicationSupportDirectory.appendingPathComponent("TinyDictate/LanguagePacks", isDirectory: true)
        let saved = UserDefaults.standard.string(forKey: "lang") ?? "en"
        let threads = Self.performanceCores()
        let beam = Self.beam
        Task { @MainActor [self] in
            do {
                let (store, bundled, code, model) = try await Task.detached(priority: .userInitiated) {
                    let store = try PackStore(resources: resources, directory: directory, version: tinyasr_version())
                    let base = try store.load(nil, threads: threads, beam: beam)
                    let bundled = base.languages
                    if !bundled.contains(saved), let pack = store.pack(for: saved), store.installed(pack),
                       let installed = try? store.load(pack, threads: threads, beam: beam) {
                        return (store, bundled, saved, installed)
                    }
                    let fallback = bundled.contains("en") ? "en" : bundled[0]
                    return (store, bundled, bundled.contains(saved) ? saved : fallback, base)
                }.value
                transcriber = model
                lang = code
                let library = LanguageLibrary(store: store, bundled: bundled, selected: code)
                languageLibrary = library
                library.tinyActive = preferences.active == .tiny
                library.select = { [weak self] code, done in self?.useLanguage(code, completion: done) }
                Log.write("model loaded language=\(code) learning enabled=\(vocabulary.learningEnabled)")
                startHotkey()
                if saved != code && UserDefaults.standard.string(forKey: "lang") != nil {
                    UserDefaults.standard.set(code, forKey: "lang")
                    alert("The saved language is unavailable. Using \(LanguagePack.name(code)). Open Models → TinyASR → Manage Languages to reinstall it.")
                }
            } catch {
                state = .noModel
                setTitle("T?")
                Log.write("Unable to load bundled language model: \(error)")
            }
        }
    }

    private static var beam: UInt32 {
        UInt32(ProcessInfo.processInfo.environment["TINYDICTATE_BEAM"] ?? "") ?? 16
    }

    private func runHudTest() {
        let sounds = Sounds()
        sounds.play(.start)
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let t = Date().timeIntervalSince1970
            let samples = (0..<SpectrumAnalyzer.size).map { i -> Float in
                let phase = (t + Double(i) / 16000) * 2 * Double.pi
                return Float(0.14 * sin(phase * 180) + 0.08 * sin(phase * 540) * sin(t * 5)
                             + 0.04 * sin(phase * 3200) * sin(t * 13))
            }
            self.hud.update(mode: .recording, samples: samples)
        }
        RunLoop.main.add(timer, forMode: .common)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
            timer.invalidate()
            sounds.play(.stop)
            self.hud.update(mode: .transcribing)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self.hud.update(mode: .hidden)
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
        languageMenu.autoenablesItems = false
        appleMenu.autoenablesItems = false
        for model in SpeechModel.allCases {
            let item = modelsMenu.addItem(withTitle: model.rawValue, action: nil, keyEquivalent: "")
            item.submenu = model == .tiny ? languageMenu : appleMenu
        }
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

        microphoneMenu = NSMenu()
        settingsMenu.addItem(withTitle: "Microphone", action: nil, keyEquivalent: "").submenu = microphoneMenu
        settingsMenu.addItem(withTitle: sounds.menu.title, action: nil, keyEquivalent: "").submenu = sounds.menu
        settingsMenu.addItem(.separator())
        let learning = settingsMenu.addItem(withTitle: "Learn from Corrections", action: #selector(toggleLearning(_:)), keyEquivalent: "")
        learning.target = self
        learning.state = vocabulary.learningEnabled ? .on : .off
        learning.toolTip = "Longer dictations get more editing time. Standard text fields require Accessibility."
        let terminalMenu = NSMenu()
        settingsMenu.addItem(withTitle: "Terminal & Agents", action: nil, keyEquivalent: "").submenu = terminalMenu
        terminalToggle.title = "Learn Terminal Edits"
        terminalToggle.action = #selector(toggleTerminal)
        terminalToggle.target = self
        terminalToggle.toolTip = "Track one replacement until Return. Longer dictations get more editing time."
        terminalMenu.addItem(terminalToggle)
        terminalApp.action = #selector(toggleTerminalApp(_:))
        terminalApp.target = self
        terminalApp.toolTip = "Applies to this whole app, including embedded terminals. Turn off to use standard text fields."
        terminalMenu.addItem(terminalApp)
        terminalMenu.addItem(.separator())
        terminalMenu.addItem(withTitle: "Set Up Agent Hooks", action: nil, keyEquivalent: "").submenu = agentsMenu
        settingsMenu.addItem(.separator())
        let check = settingsMenu.addItem(withTitle: "Check for Updates…",
                                         action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "")
        check.target = updater
        refreshAgents()
        updateMenuState()
        // Do structural updates outside AppKit's menu tracking run loop.
        rebuildTerms()
        termsObservation = vocabulary.$entries.dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuildTerms() }
        rebuildMicrophoneMenu()
        Microphones.observeInputs { [weak self] devices in
            RunLoop.main.schedule(options: nil) {
                guard let self, devices != self.microphoneDevices else { return }
                self.microphoneDevices = devices
                self.rebuildMicrophoneMenu()
            }
        }
        statusItem.menu = menu
    }

    // AppKit repeatedly validates submenus while tracking the pointer.
    // Keep each submenu stable until the next opening of the root menu.
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        refreshModels()
        updateMenuAvailability()
        // On split-permission systems a change only takes effect after relaunch.
        if !Permissions.isSplit { permissionItem.isHidden = Permissions.granted }
        let terminalState: NSControl.StateValue = TerminalEdit.enabled ? .on : .off
        if terminalToggle.state != terminalState { terminalToggle.state = terminalState }
        let front = NSWorkspace.shared.frontmostApplication
        if let bundle = front?.bundleIdentifier, let name = front?.localizedName, bundle != Bundle.main.bundleIdentifier {
            if terminalApp.representedObject as? String != bundle {
                terminalApp.title = "Use Terminal Mode in \(name)"
                terminalApp.representedObject = bundle
            }
            let check: NSControl.StateValue = TerminalEdit.supported(bundle) ? .on : .off
            if terminalApp.state != check { terminalApp.state = check }
            if terminalApp.isHidden { terminalApp.isHidden = false }
        } else if !terminalApp.isHidden {
            terminalApp.isHidden = true
        }
    }

    private func rebuildTerms() {
        termsMenu.removeAllItems()
        let add = termsMenu.addItem(withTitle: "Add Term…", action: #selector(addTerm), keyEquivalent: "")
        add.target = self
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        termsMenu.addItem(.separator())
        let recent = vocabulary.recent
        if !recent.isEmpty {
            termsMenu.addItem(.sectionHeader(title: "Recent Terms"))
            populateTerms(recent, in: termsMenu)
            termsMenu.addItem(.separator())
        }
        let open = termsMenu.addItem(withTitle: "Open Personal Vocabulary…", action: #selector(openVocabulary), keyEquivalent: "")
        open.target = self
        open.image = NSImage(systemSymbolName: "book", accessibilityDescription: nil)
    }

    @objc private func openVocabulary() {
        watch.reset()
        if vocabularyWindow == nil {
            vocabularyWindow = VocabularyWindow(vocabulary: vocabulary, edit: { [weak self] term in
                self?.showTermEditor(original: term)
            }, remove: { [weak self] term in
                self?.confirmDelete(term)
            })
        }
        NSApp.activate(ignoringOtherApps: true)
        vocabularyWindow?.makeKeyAndOrderFront(nil)
    }

    private func populateTerms(_ entries: [Vocabulary.Entry], in menu: NSMenu) {
        for entry in entries {
            let term = entry.term
            let item = menu.addItem(withTitle: term, action: #selector(editTerm(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = term
            item.view = RecentTermRow(term: term, observations: entry.observations, edit: { [weak self] in
                self?.showTermEditor(original: term)
            }, remove: { [weak self] in
                self?.confirmDelete(term)
            })
        }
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
        let configured = found.filter(integrations.configured)
        if installedAgents != found {
            installedAgents = found
            agentsMenu.removeAllItems()
            for agent in found {
                let item = agentsMenu.addItem(withTitle: agent.name, action: #selector(selectAgent(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = agent.rawValue
            }
            if !found.isEmpty { agentsMenu.addItem(.separator()) }
            let detect = agentsMenu.addItem(withTitle: "Detect Installed Agents…", action: #selector(detectAgents), keyEquivalent: "")
            detect.target = self
        }
        configuredAgents = configured
        for (agent, item) in zip(found, agentsMenu.items) {
            let state: NSControl.StateValue = configured.contains(agent) ? .on : .off
            guard item.state != state || item.toolTip == nil else { continue }
            item.state = state
            item.toolTip = state == .on ? "Configured locally. Click to remove." : "Click to set up."
        }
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

    private func confirmDelete(_ term: String) {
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

    private func updateMenuAvailability() {
        let enabled = languageLibrary?.switching != true && transcriber != nil &&
            (state == .idle || state == .recording || state == .needsPermission)
        if toggleItem.isEnabled != enabled { toggleItem.isEnabled = enabled }
        if lastItem.isEnabled != (lastTranscript != nil) { lastItem.isEnabled = lastTranscript != nil }
    }

    private func updateMenuState() {
        toggleItem.title = (state == .recording) ? "Stop Dictation" : "Start Dictation"
        updateMenuAvailability()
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

    private func setState(_ newState: State) {
        if newState != .recording && newState != .transcribing {
            if dictationFocus?.lost == true { continuation.clear() }
            dictationFocus?.invalidate()
            dictationFocus = nil
            practiceTarget = nil
            preview?.orderOut(nil)
            preview = nil
            stopHudDriver()
            live = nil
        }
        if restartPending && state == .transcribing && newState != .transcribing { restartAfterDrain() }
        state = newState
        sounds.setDictating(newState == .recording || newState == .transcribing)
        switch newState {
        case .recording: break // Show only once the microphone has started.
        case .transcribing:
            if let preview { preview.beginProcessing() }
            else { hud.update(mode: .transcribing) }
        default: hud.update(mode: .hidden)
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

    private var canSwitchModel: Bool {
        !preparingApple && languageLibrary?.switching != true && transcriber != nil &&
            (state == .idle || state == .needsPermission)
    }

    private func refreshAppleLanguages() {
        guard #available(macOS 26, *) else { return }
        Task { @MainActor [weak self] in
            let languages = await AppleSpeech.languages()
            RunLoop.main.schedule(options: nil) {
                guard let self, self.appleLanguages?.installed != languages.installed ||
                    self.appleLanguages?.supported != languages.supported else { return }
                self.appleLanguages = languages
                self.rebuildAppleLanguages()
            }
        }
    }

    private func refreshModels() {
        for item in modelsMenu.items {
            let tiny = item.submenu === languageMenu
            let model: SpeechModel = tiny ? .tiny : .apple
            let check: NSControl.StateValue = preferences.active == model ? .on : .off
            var enabled = canSwitchModel
            var title = model.rawValue
            if let code = tiny ? lang : preferences.appleLanguage {
                title += " · " + LanguagePack.name(code)
            }
            if !tiny {
                if #unavailable(macOS 26) {
                    title = "Apple Speech (requires macOS 26)"
                    enabled = false
                } else if preparingApple {
                    title = "Apple Speech — Preparing…"
                } else if appleLanguages == nil {
                    title = "Apple Speech — Loading…"
                    enabled = false
                }
            }
            if item.state != check { item.state = check }
            if item.isEnabled != enabled { item.isEnabled = enabled }
            if item.title != title { item.title = title }
        }
        populateLanguages()
        updateLanguageChecks(appleMenu, selected: preferences.active == .apple ? preferences.appleLanguage : nil)
    }

    private func updateLanguageChecks(_ menu: NSMenu, selected: String?) {
        for item in menu.items {
            guard let code = item.representedObject as? String else { continue }
            let check: NSControl.StateValue = code == selected ? .on : .off
            if item.state != check { item.state = check }
        }
    }

    private func rebuildAppleLanguages() {
        guard let appleLanguages else { return }
        appleMenu.removeAllItems()
        func addLanguages(_ codes: Set<String>, to menu: NSMenu) {
            let sorted = codes.sorted { LanguagePack.name($0).localizedStandardCompare(LanguagePack.name($1)) == .orderedAscending }
            for code in sorted {
                let item = menu.addItem(withTitle: LanguagePack.name(code), action: #selector(selectAppleLanguage(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = code
            }
        }
        addLanguages(appleLanguages.installed, to: appleMenu)
        let available = appleLanguages.supported.subtracting(appleLanguages.installed)
        if !available.isEmpty {
            if !appleMenu.items.isEmpty { appleMenu.addItem(.separator()) }
            let download = NSMenu()
            addLanguages(available, to: download)
            appleMenu.addItem(withTitle: "Download Language", action: nil, keyEquivalent: "").submenu = download
        }
        if appleMenu.items.isEmpty {
            appleMenu.addItem(withTitle: "Unavailable on this Mac", action: nil, keyEquivalent: "").isEnabled = false
        }
    }

    @objc private func selectAppleLanguage(_ sender: NSMenuItem) {
        guard #available(macOS 26, *), canSwitchModel, let language = sender.representedObject as? String else { return }
        preparingApple = true
        Task { @MainActor in
            defer { preparingApple = false; refreshAppleLanguages() }
            let title = LanguagePack.name(language)
            if await AppleSpeech.installed(language) == nil {
                guard let locale = await AppleSpeech.downloadable(language) else {
                    self.alert("Apple Speech is unavailable for \(title) on this Mac. Choose another language under Models or use TinyASR.")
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
            preferences.selectApple(language)
            languageLibrary?.tinyActive = false
            continuation.clear()
            watch.reset()
        }
    }

    private func populateLanguages() {
        guard let library = languageLibrary else { return }
        let codes = library.menuLanguages()
        if languageMenu.items.compactMap({ $0.representedObject as? String }) != codes || languageMenu.items.isEmpty {
            languageMenu.removeAllItems()
            for code in codes {
                let item = languageMenu.addItem(withTitle: LanguagePack.name(code), action: #selector(selectLanguage(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = code
            }
            languageMenu.addItem(.separator())
            languageMenu.addItem(withTitle: "Manage Languages…", action: #selector(manageLanguages), keyEquivalent: "").target = self
        }
        updateLanguageChecks(languageMenu, selected: library.tinyActive ? lang : nil)
    }

    @objc private func manageLanguages() {
        guard let library = languageLibrary else { return }
        library.refresh()
        if languageWindow == nil { languageWindow = LanguageWindow(library: library) }
        NSApp.activate(ignoringOtherApps: true)
        languageWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        if let code = sender.representedObject as? String { useLanguage(code) }
    }

    private func useLanguage(_ code: String, completion: (() -> Void)? = nil) {
        guard let library = languageLibrary, !library.switching, library.available.contains(code) else { return }
        guard state == .idle || state == .needsPermission, !preparingApple else {
            library.error = "Finish dictation or model setup before switching languages."
            return
        }
        library.error = nil
        library.downloaded = nil
        let store = library.store
        let target = library.isBundled(code) ? nil : store.pack(for: code)
        let current = library.isBundled(lang) ? nil : store.pack(for: lang)
        library.switching = true
        let threads = Self.performanceCores()
        let beam = Self.beam
        Task { @MainActor in
            do {
                if current?.id != target?.id {
                    let model = try await Task.detached(priority: .userInitiated) {
                        try store.load(target, threads: threads, beam: beam)
                    }.value
                    transcriber = model
                }
                continuation.clear()
                watch.reset()
                lang = code
                library.recordSelection(code)
                // Removing the last TinyASR pack must not change an active Apple session.
                if completion == nil || library.tinyActive {
                    preferences.selectTiny()
                    library.tinyActive = true
                }
                library.switching = false
                completion?()
            } catch {
                library.switching = false
                library.refresh()
                self.alert("Couldn’t switch to \(LanguagePack.name(code)). \(error.localizedDescription)")
            }
        }
    }

    private func rebuildMicrophoneMenu() {
        microphoneMenu.removeAllItems()
        let automatic = NSMenuItem(title: "Automatic", action: #selector(selectMicrophone(_:)), keyEquivalent: "")
        automatic.toolTip = "Prefer the built-in microphone when the default input is Bluetooth."
        automatic.target = self
        automatic.representedObject = 0
        let devices = microphoneDevices
        let chosen = Microphones.selectedChoice()
        automatic.state = devices.contains(where: { $0.id == chosen }) ? .off : .on
        microphoneMenu.addItem(automatic)
        microphoneMenu.addItem(.separator())
        for device in devices {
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
        for item in microphoneMenu.items where !item.isSeparatorItem {
            item.state = item === sender ? .on : .off
        }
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

    private var learnedTimer: Timer?

    private func showLearnedPulse() {
        guard state == .idle, learnedTimer == nil, let button = statusItem.button,
              let mark = menuMark, button.image === mark,
              let check = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "New term learned")
        else { return }
        check.size = mark.size
        button.image = check
        button.setAccessibilityLabel("Tiny Dictate, new term learned")
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            button.wantsLayer = true
            let pulse = CAKeyframeAnimation(keyPath: "transform.scale")
            pulse.values = [0.82, 1.12, 1.0]
            pulse.keyTimes = [0, 0.45, 1]
            pulse.duration = 0.42
            pulse.calculationMode = .cubic
            button.layer?.add(pulse, forKey: "learned")
        }
        learnedTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.learnedTimer = nil
            guard button.image === check else { return }
            button.image = mark
            button.setAccessibilityLabel("Tiny Dictate")
        }
    }

    private func setTitle(_ title: String) {
        DispatchQueue.main.async {
            guard let button = self.statusItem.button else { return }
            if let timer = self.learnedTimer {
                timer.invalidate()
                self.learnedTimer = nil
                button.layer?.removeAnimation(forKey: "learned")
            }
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
        monitor.onCancelPending = { [weak self] in self?.live?.abort() }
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
        guard !preparingApple, languageLibrary?.switching != true, !restartPending, (state == .idle || state == .needsPermission), transcriber != nil else {
            Log.write("startDictation ignored state=\(state)")
            return
        }
        watch.reset()
        recordingModel = preferences.active
        recordingLanguage = recordingModel == .apple ? (preferences.appleLanguage ?? lang) : lang
        practiceTarget = setup?.practiceTarget()
        if let practiceTarget {
            continuation.clear()
            dictationFocus = practiceTarget.focus
        } else {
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
                self.sounds.play(.error)
                self.setState(self.idleState)
                self.setTitle(self.idleTitle)
                self.alert("Microphone access is needed. Allow Tiny Dictate in System Settings › Privacy & Security › Microphone.")
                return
            }
            let live = self.makeLiveDictation()
            self.live = live
            self.recorder.start(onChunk: live?.push) { [self] error in
                if let error {
                    _ = self.recorder.stop(cancelled: true)
                    self.live = nil
                    live?.cancel()
                    Log.write("recorder start failed: \(error)")
                    self.sounds.play(.error)
                    self.setState(self.idleState)
                    self.setTitle(self.idleTitle)
                    self.alert("Could not start recording: \(error.localizedDescription)")
                    return
                }
                Log.write("recorder started live=\(live != nil)")
                self.recorder.onConfigurationChange = { [weak self] in
                    guard let self = self, self.state == .recording else { return }
                    self.reconnectMicrophone()
                }
                self.sounds.play(.start)
                self.startHudDriver()
                // startHudDriver first: it stops the previous drivers and would cancel this timer.
                self.armMicWatchdog()
                if let preview = self.preview {
                    if self.dictationFocus?.check() == true && !preview.isVisible { preview.show("") }
                } else {
                    self.hud.update(mode: .recording, samples: self.recorder.waveformSamples)
                }
            }
        }
    }

    /// Nil keeps the batch paste path.
    private func makeLiveDictation() -> LiveDictation? {
        guard recordingModel == .tiny, let transcriber = transcriber,
              let focus = dictationFocus, focus.check() else { return nil }
        let pid: pid_t
        if practiceTarget != nil {
            pid = getpid()
        } else {
            guard Permissions.granted, let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier != getpid(), !PasteSite.secureField(front.processIdentifier) else { return nil }
            pid = front.processIdentifier
        }
        let canRead = practiceTarget == nil && CaretSpacing.canRead
        let contextTitle = canRead ? CaretSpacing.focusedWindowTitle(pid: pid) : nil
        let contextText = canRead ? CaretSpacing.textBeforeCaret(pid: pid) : nil
        let caretChar = canRead ? CaretSpacing.charBeforeCaret(pid: pid) : nil
        let terms = vocabulary.hints(for: lang, context: [contextTitle, contextText].compactMap { $0 }.joined(separator: " "))
        let envScore = Float(ProcessInfo.processInfo.environment["TINYDICTATE_CONTEXT_SCORE"] ?? "") ?? 0
        let preview = TranscriptPreview(caret: practiceTarget?.caret ?? focus.caretBounds())
        let site = canRead ? PasteSite.current(pid) : nil
        let session = LiveDictation(transcriber: transcriber, lang: lang, pid: pid, revision: inputRevision,
                             continuation: continuation, caretChar: caretChar,
                             contextTitle: contextTitle, contextText: contextText, contextScore: envScore,
                             vocabulary: terms, startSite: site,
                             currentRevision: { [weak self] in self?.inputRevision ?? -1 },
                             focus: focus, show: { [weak preview] in preview?.show($0) })
        if session != nil {
            self.preview = preview
            focus.onLoss = { [weak preview] in preview?.orderOut(nil) }
        }
        return session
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
        let practice = practiceTarget
        let samples = recorder.stop()
        let live = self.live
        Log.write("finishDictation samples=\(samples.count) (\(Double(samples.count) / 16000.0) s) live=\(live != nil)")
        // Keep the waveform running through the final correction.
        if preview == nil { stopHudDriver() }
        else { micWatchdog?.invalidate() }
        if !restartPending { sounds.play(.stop) }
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
            live.finish(onTranscript: { [weak self] text in
                guard practice == nil, let self, !text.isEmpty, self.recorder.interrupted || self.restartPending else { return }
                self.lastTranscript = text
            }) { [weak self] text, _ in
                self?.completeTranscript(text, revision: revision, pid: pid, live: live)
            }
            return
        }
        let destinationLost = practice == nil && dictationFocus?.check() != true
        if destinationLost && !recorder.interrupted && !restartPending {
            setState(idleState)
            setTitle(idleTitle)
            return
        }
        let lang = recordingLanguage
        let store = languageLibrary?.store
        let bundled = languageLibrary?.isBundled(lang) == true
        let threads = Self.performanceCores()
        let beam = Self.beam
        let envScore = Float(ProcessInfo.processInfo.environment["TINYDICTATE_CONTEXT_SCORE"] ?? "") ?? 0
        // The focused window's title biases recognition toward its names (via AX when available).
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let contextTitle = !destinationLost && practice == nil && CaretSpacing.canRead ? CaretSpacing.focusedWindowTitle(pid: frontPid) : nil
        let contextText = !destinationLost && practice == nil && CaretSpacing.canRead ? CaretSpacing.textBeforeCaret(pid: frontPid) : nil
        let terms = vocabulary.hints(for: lang, context: [contextTitle, contextText].compactMap { $0 }.joined(separator: " "))
        let revisionAtRelease = inputRevision
        let model = recordingModel
        let recognition = Task.detached(priority: .userInitiated) {
            let started = ProcessInfo.processInfo.systemUptime
            let result = await model.recognize(samples, language: lang, terms: terms) {
                // Never decode an Apple recording with an unrelated TinyASR language.
                let decoder: Transcriber
                if model == .tiny || transcriber.languages.contains(lang) {
                    decoder = transcriber
                } else if let fallback = try? store?.loadFallback(for: lang, bundled: bundled, threads: threads, beam: beam) {
                    decoder = fallback
                } else {
                    return ""
                }
                return decoder.transcribe(samples, lang: lang, contextTitle: contextTitle,
                                       contextText: contextText, contextScore: envScore, vocabulary: terms) ?? ""
            }
            let text = result.text
            let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            Log.write("recognition route=\(result.used.rawValue) characters=\(text.count) decodeMs=\(ms)")
            return result
        }
        Task { @MainActor [weak self] in
            let text = await recognition.value.text
            guard let self = self else { return }
            self.completeTranscript(text, revision: revisionAtRelease, pid: frontPid, live: nil)
        }
    }

    private func endTranscription() {
        setState(idleState)
        setTitle(idleTitle)
    }

    private func completeTranscript(_ raw: String, revision: Int, pid: pid_t, live: LiveDictation?) {
        // Both live and batch practice sessions stay entirely inside setup.
        if let practiceTarget {
            practiceTarget.receive(raw)
            endTranscription()
            return
        }
        guard !raw.isEmpty else { endTranscription(); return }
        lastTranscript = raw
        guard let focus = dictationFocus, inputRevision == revision, focus.check(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            continuation.clear()
            endTranscription()
            return
        }

        func insertion(_ text: String) -> String {
            if let live { return live.insertion(for: text) }
            if let joined = continuation.join(revision: revision, next: text) { return joined }
            if CaretSpacing.canRead, let previous = CaretSpacing.charBeforeCaret(pid: pid),
               SmartSpacing.needsLeadingSpace(previous: previous, text: text) { return " " + text }
            return text
        }

        let value = insertion(raw)
        defer { endTranscription() }
        let learning = vocabulary.learningEnabled && recordingLanguage == "en"
        let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let standalone = bundle == "com.google.antigravity" && configuredAgents.contains(.antigravity)
        var site = live?.startSite
        if live == nil && learning && value.utf16.count <= 1000 && !standalone && !TerminalEdit.supported(bundle) {
            site = PasteSite.current(pid)
        }
        guard inputRevision == revision,
              (preview == nil ? focus.check() : focus.checkInsertionPoint()),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            continuation.clear()
            return
        }
        paste(raw, insertion: value, revision: revision, frontPid: pid, learning: learning, site: site)
    }

    private func paste(_ text: String, insertion: String, revision: Int, frontPid: pid_t,
                       learning: Bool, site: PasteSite?) {
        if Paster.paste(insertion) {
            continuation.record(revision: revision, inserted: insertion)
            observeInsertion(insertion, frontPid: frontPid, learning: learning, site: site)
        } else {
            // No keystroke permission: keep the transcript on the clipboard.
            Paster.copy(text)
            continuation.clear()
            if !warnedAboutPaste {
                warnedAboutPaste = true
                showPermissionInstructions()
            }
        }
    }

    private func startHudDriver() {
        stopHudDriver()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.state == .transcribing {
                if let preview = self.preview, preview.isVisible { preview.updateWaveform() }
                return
            }
            guard self.state == .recording else { return }
            if self.reconnecting && self.recorder.hasAudio {
                self.reconnecting = false
                self.setTitle("●")
                Log.write("Microphone audio resumed")
            }
            if let preview = self.preview {
                if preview.isVisible { preview.updateWaveform(samples: self.recorder.waveformSamples) }
            } else {
                self.hud.update(mode: .recording, samples: self.recorder.waveformSamples)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hudTimer = timer
    }

    private func stopHudDriver() {
        reconnecting = false
        hudTimer?.invalidate()
        hudTimer = nil
        micWatchdog?.invalidate()
        micWatchdog = nil
    }

    private func reconnectMicrophone() {
        guard state == .recording else { return }
        micWatchdog?.invalidate()
        micWatchdog = nil
        reconnecting = true
        setTitle("↻")
        Log.write("Microphone interrupted; attempting to resume dictation")
        let retrying = recorder.reconnect { [weak self] error in
            guard let self, self.state == .recording else { return }
            if let error {
                Log.write("Microphone reconnect failed: \(error)")
                self.reconnectMicrophone()
                return
            }
            self.armMicWatchdog()
        }
        if !retrying {
            Log.write("Microphone retries exhausted")
            if recorder.hasSavedAudio || recorder.hasAudio { finishDictation() }
            else { micFailed() }
        }
    }

    private func armMicWatchdog() {
        micWatchdog?.invalidate()
        let started = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, self.state == .recording else { return }
            guard self.recorder.hasAudio else {
                // Bluetooth headsets can take a few seconds to start streaming.
                guard ProcessInfo.processInfo.systemUptime - started >= 3.0 else { return }
                self.reconnectMicrophone()
                return
            }
            guard self.recorder.secondsSinceAudio > 2.0 else { return }
            self.reconnectMicrophone()
        }
        RunLoop.main.add(timer, forMode: .common)
        micWatchdog = timer
    }

    private func micFailed() {
        guard state == .recording else { return }
        _ = recorder.stop(cancelled: true)
        live?.cancel()
        live = nil
        stopHudDriver()
        sounds.play(.error)
        setState(idleState)
        setTitle(idleTitle)
        alert("The microphone delivered no audio. Check the selected microphone and try again.")
    }

    private func cancel() {
        guard state == .recording else { return }
        _ = recorder.stop(cancelled: true)
        live?.cancel()
        live = nil
        stopHudDriver()
        sounds.play(.cancel)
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

private func makeDelegate() -> AppDelegate {
    let recovered = Permissions.recoveredTranscript()
    NSApplication.shared.setActivationPolicy(.accessory)
    return AppDelegate(recoveredTranscript: recovered)
}

let delegate = makeDelegate()
NSApplication.shared.delegate = delegate
NSApplication.shared.run()
