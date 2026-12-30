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
    /// Serial queue owning every tinyasr call: streaming pushes, session finish/free
    /// and the full-context final pass all run here, one at a time.
    private let recognitionQueue = DispatchQueue(label: "com.caliperdynamics.tinydictate.recognition",
                                                 qos: .userInitiated)
    // Streaming session state, touched only on recognitionQueue.
    private var liveSession: LiveSession?
    private var liveToken: UInt64 = 0
    private var lastPosted: LiveUpdate?
    private var liveTokenCounter: UInt64 = 0   // main thread only

    private var state: State = .idle
    private var hotkeyActive = false
    private var lang: String = "en"
    private var lastTranscript: String?
    private var languageMenu: NSMenu!
    private var microphoneMenu: NSMenu!
    private var toggleItem: NSMenuItem!
    private var permissionItem: NSMenuItem!
    private var lastItem: NSMenuItem!
    private var indicatorItems: [NSMenuItem] = []
    private var liveModeItems: [NSMenuItem] = []
    private var liveLinesItems: [NSMenuItem] = []
    private var pendingItems: [NSMenuItem] = []

    private enum State { case idle, recording, transcribing, needsPermission, noModel }

    /// Context captured around the caret for recognition and paste safety.
    private struct DictationContext {
        let title: String?
        let text: String?
        let terms: [String]
        let score: Float
        let frontPid: pid_t
        let learning: Bool
    }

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
        let dir = modelDir
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let threads = Self.performanceCores()
            let envBeam = UInt32(ProcessInfo.processInfo.environment["TINYDICTATE_BEAM"] ?? "")
            let t = Transcriber(modelPath: dir.appendingPathComponent("model.tzf").path,
                                vadPath: dir.appendingPathComponent("silero_vad.onnx").path,
                                paraPath: dir.appendingPathComponent("tinypar.tpar").path,
                                threads: threads, beam: envBeam ?? 16)
            let langs = t.languages
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                Log.write("model loaded langs=\(langs)")
                guard !langs.isEmpty else {
                    self.state = .noModel
                    self.setTitle("T?")
                    return
                }
                self.transcriber = t
                if UserDefaults.standard.string(forKey: "lang") == nil {
                    self.lang = langs.contains("en") ? "en" : langs[0]
                } else {
                    self.lang = UserDefaults.standard.string(forKey: "lang")!
                }
                if !langs.contains(self.lang) { self.lang = langs.contains("en") ? "en" : langs[0] }
                Log.write("learning enabled=\(self.vocabulary.learningEnabled) axRead=\(CaretSpacing.canRead) language=\(self.lang) terms=\(self.vocabulary.entries.count)")
                self.populateLanguages(langs)
                self.startHotkey()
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
        // Scripted preview so the text layout can be tried without a microphone
        // or permission (it only shows when Live Transcript is on).
        let words = "Live dictation shows words as you speak right under the notch".split(separator: " ").map(String.init)
        var tick = 0
        let textTimer = Timer(timeInterval: 0.4, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let committed = min(words.count, tick * 2)
            let pending = min(words.count, committed + 2)
            self.hud.setPreview(committed: words[..<committed].joined(separator: " "),
                                pending: words[committed..<pending].joined(separator: " "))
            tick += 1
            if pending >= words.count { timer.invalidate() }
        }
        RunLoop.main.add(textTimer, forMode: .common)
        // Give the "Speak…" prompt a moment on screen before the scripted words.
        textTimer.fireDate = Date().addingTimeInterval(1.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
            timer.invalidate()
            textTimer.invalidate()
            sounds.play("stop")
            self.hud.setPreview(committed: words.joined(separator: " "), pending: "")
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

        languageMenu = NSMenu()
        microphoneMenu = NSMenu()
        settingsMenu.addItem(withTitle: "Language", action: nil, keyEquivalent: "").submenu = languageMenu
        settingsMenu.addItem(withTitle: "Microphone", action: nil, keyEquivalent: "").submenu = microphoneMenu
        settingsMenu.addItem(.separator())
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

        let indicatorItem = menu.addItem(withTitle: "Recording Indicator", action: nil, keyEquivalent: "")
        indicatorItem.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
        indicatorItem.toolTip = "Where the recording animation appears. Notch styles fall back to Capsule on displays without a camera notch."
        let indicatorMenu = NSMenu(title: "Recording Indicator")
        for choice in HUDChoice.allCases {
            let item = NSMenuItem(title: choice.title, action: #selector(selectIndicator(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.rawValue
            if choice.needsNotch {
                item.toolTip = "Shown on displays with a camera notch; Capsule is used elsewhere."
            }
            indicatorMenu.addItem(item)
            indicatorItems.append(item)
        }
        indicatorItem.submenu = indicatorMenu

        let liveItem = menu.addItem(withTitle: "Live Transcript", action: nil, keyEquivalent: "")
        liveItem.image = NSImage(systemSymbolName: "captions.bubble", accessibilityDescription: nil)
        liveItem.toolTip = "Show recognised words while you speak. Changes take effect from the next dictation."
        let liveMenu = NSMenu(title: "Live Transcript")
        for mode in LiveTranscriptMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(selectLiveMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.toolTip = mode.toolTip
            liveMenu.addItem(item)
            liveModeItems.append(item)
        }
        liveMenu.addItem(.separator())
        let linesItem = NSMenuItem(title: "Preview Lines", action: nil, keyEquivalent: "")
        let linesMenu = NSMenu(title: "Preview Lines")
        for n in 1...4 {
            let item = NSMenuItem(title: n == 1 ? "1 line" : "\(n) lines",
                                  action: #selector(selectLiveLines(_:)), keyEquivalent: "")
            item.target = self
            item.tag = n
            linesMenu.addItem(item)
            liveLinesItems.append(item)
        }
        linesItem.submenu = linesMenu
        liveMenu.addItem(linesItem)
        let pendingItem = NSMenuItem(title: "Pending Words", action: nil, keyEquivalent: "")
        let pendingMenu = NSMenu(title: "Pending Words")
        for dimmed in [true, false] {
            let item = NSMenuItem(title: dimmed ? "Dimmed" : "Hidden",
                                  action: #selector(selectPendingWords(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = dimmed
            item.toolTip = dimmed ? "Show in-flight words dimmed until they are final." : "Show only finalised words."
            pendingMenu.addItem(item)
            pendingItems.append(item)
        }
        pendingItem.submenu = pendingMenu
        liveMenu.addItem(pendingItem)
        liveItem.submenu = liveMenu

        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Quit Tiny Dictate", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        quit.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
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
        languageMenu.autoenablesItems = false
        for item in languageMenu.items { item.isEnabled = state != .recording && state != .transcribing }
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
        toggleItem.isEnabled = (transcriber != nil) && (state == .idle || state == .recording || state == .needsPermission)
        lastItem.isEnabled = lastTranscript != nil
        toggleItem.image = NSImage(systemSymbolName: state == .recording ? "stop.fill" : "mic", accessibilityDescription: nil)
        let granted = Permissions.granted
        permissionItem.isHidden = granted
        permissionItem.toolTip = "Open System Settings → Privacy & Security → \(Permissions.listName)"
        let settings = HUDSettings.shared
        for item in indicatorItems {
            item.state = (item.representedObject as? String == settings.indicator.rawValue) ? .on : .off
        }
        for item in liveModeItems {
            item.state = (item.representedObject as? String == settings.liveTranscript.rawValue) ? .on : .off
        }
        for item in liveLinesItems {
            item.state = item.tag == settings.liveLines ? .on : .off
            item.isEnabled = settings.liveTranscript != .off
        }
        for item in pendingItems {
            let dimmed = item.representedObject as? Bool ?? true
            item.state = dimmed == settings.pendingWordsDimmed ? .on : .off
            item.isEnabled = settings.liveTranscript != .off
        }
    }

    @objc private func selectIndicator(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let choice = HUDChoice(rawValue: raw) else { return }
        HUDSettings.shared.indicator = choice
        Log.write("recording indicator=\(choice.rawValue)")
        hud.reloadPreferences()
        updateMenuState()
    }

    @objc private func selectLiveMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = LiveTranscriptMode(rawValue: raw) else { return }
        HUDSettings.shared.liveTranscript = mode
        Log.write("live transcript=\(mode.rawValue)")
        hud.reloadPreferences()
        updateMenuState()
    }

    @objc private func selectLiveLines(_ sender: NSMenuItem) {
        HUDSettings.shared.liveLines = sender.tag
        hud.reloadPreferences()
        updateMenuState()
    }

    @objc private func selectPendingWords(_ sender: NSMenuItem) {
        HUDSettings.shared.pendingWordsDimmed = sender.representedObject as? Bool ?? true
        hud.reloadPreferences()
        updateMenuState()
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
        state = newState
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

    private func populateLanguages(_ langs: [String]) {
        languageMenu.removeAllItems()
        for code in langs {
            let item = NSMenuItem(title: Locale.current.localizedString(forLanguageCode: code) ?? code, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = code
            item.state = (code == lang) ? .on : .off
            languageMenu.addItem(item)
        }
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String else { return }
        guard state != .recording && state != .transcribing else { return }
        lang = code
        UserDefaults.standard.set(code, forKey: "lang")
        for item in languageMenu.items { item.state = (item.representedObject as? String == code) ? .on : .off }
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
        guard (state == .idle || state == .needsPermission), transcriber != nil else {
            Log.write("startDictation ignored state=\(state)")
            return
        }
        watch.reset()
        recordingModel = SpeechModel.selected(for: lang)
        practiceReceiver = setup?.practiceReceiver()
        Log.write("startDictation state=\(state)")
        setState(.recording)
        setTitle("●")
        Recorder.ensureMicPermission { [weak self] granted in
            guard let self = self else { return }
            Log.write("mic permission granted=\(granted)")
            if !granted {
                self.sounds.play("error")
                self.setState(self.idleState)
                self.setTitle(self.idleTitle)
                self.alert("Microphone access is needed. Allow Tiny Dictate in System Settings › Privacy & Security › Microphone.")
                return
            }
            let mode = HUDSettings.shared.liveTranscript
            let token = self.nextToken()
            if mode != .off {
                let context = self.captureContext(lang: self.lang,
                                                  allowContext: self.practiceReceiver == nil)
                self.startLiveSession(token: token, lang: self.lang, context: context)
            } else {
                self.recorder.onChunk = nil
            }
            do {
                try self.recorder.start()
                Log.write("recorder started live=\(mode.rawValue)")
                self.sounds.play("start")
                self.hud.clearPreview()
                self.startHudDriver()
                self.hud.update(mode: .recording, level: CGFloat(self.recorder.level))
            } catch {
                self.recorder.onChunk = nil
                if mode != .off { self.stopLiveSession() }
                Log.write("recorder start failed: \(error)")
                self.sounds.play("error")
                self.setState(self.idleState)
                self.setTitle(self.idleTitle)
                self.alert("Could not start recording: \(error.localizedDescription)")
            }
        }
    }

    private func nextToken() -> UInt64 {
        liveTokenCounter &+= 1
        return liveTokenCounter
    }

    /// The focused window's title, the text before the caret and the personal
    /// vocabulary bias recognition toward their names (via AX when available).
    private func captureContext(lang: String, allowContext: Bool = true) -> DictationContext {
        let score = Float(ProcessInfo.processInfo.environment["TINYDICTATE_CONTEXT_SCORE"] ?? "") ?? 0
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let title = allowContext && CaretSpacing.canRead ? CaretSpacing.focusedWindowTitle(pid: frontPid) : nil
        let text = allowContext && CaretSpacing.canRead ? CaretSpacing.textBeforeCaret(pid: frontPid) : nil
        let learning = vocabulary.learningEnabled && lang == "en"
        let terms = vocabulary.hints(for: lang, context: [title, text].compactMap { $0 }.joined(separator: " "))
        return DictationContext(title: title, text: text, terms: terms, score: score,
                                frontPid: frontPid, learning: learning)
    }

    /// Creates the streaming session on the recognition queue and routes
    /// microphone chunks to it. The session is created before the recorder
    /// starts, so every chunk push is ordered behind it on the queue.
    private func startLiveSession(token: UInt64, lang: String, context: DictationContext) {
        guard let transcriber else { return }
        recognitionQueue.async { [weak self] in
            guard let self else { return }
            self.liveSession?.cancel()
            self.liveSession = nil
            self.lastPosted = nil
            self.liveToken = token
            let session = transcriber.makeLiveSession(lang: lang, beam: 4, lowCPU: false)
            if let session {
                session.setContext(title: context.title, text: context.text,
                                   vocabulary: context.terms, score: context.score)
            } else {
                Log.write("live session unavailable; preview disabled")
            }
            self.liveSession = session
        }
        recorder.onChunk = { [weak self] chunk in
            self?.enqueueLiveChunk(chunk, token: token)
        }
    }

    /// Audio thread: hands each converted 16 kHz chunk to the streaming session.
    private func enqueueLiveChunk(_ chunk: [Float], token: UInt64) {
        recognitionQueue.async { [weak self] in
            guard let self, self.liveToken == token, let session = self.liveSession else { return }
            self.postPreview(session.push(chunk))
        }
    }

    /// recognitionQueue: forwards changed previews to the HUD on the main thread.
    private func postPreview(_ update: LiveUpdate) {
        guard update != lastPosted else { return }
        lastPosted = update
        DispatchQueue.main.async { [weak self] in
            self?.hud.setPreview(committed: update.committed, pending: update.pending,
                                 separator: update.separator)
        }
    }

    /// recognitionQueue: drops the current session without producing final text.
    private func discardLiveSession() {
        liveToken = 0
        liveSession?.cancel()
        liveSession = nil
        lastPosted = nil
    }

    /// Main thread: asks the recognition queue to drop any active streaming session.
    private func stopLiveSession() {
        recognitionQueue.async { [weak self] in self?.discardLiveSession() }
    }

    private func finishDictation() {
        guard state == .recording else { return }
        let practice = practiceReceiver
        practiceReceiver = nil
        let samples = recorder.stop()
        let mode = HUDSettings.shared.liveTranscript
        Log.write("finishDictation samples=\(samples.count) (\(Double(samples.count) / 16000.0) s) live=\(mode.rawValue)")
        stopHudDriver()
        sounds.play("stop")
        setState(.transcribing)
        setTitle("…")
        hud.update(mode: .transcribing, level: 0)
        // Drop taps shorter than ~0.1 s of audio.
        guard samples.count > 1600, let transcriber = transcriber else {
            Log.write("dictation too short or no model; dropped")
            stopLiveSession()
            hud.update(mode: .hidden, level: 0)
            setState(idleState)
            setTitle(idleTitle)
            return
        }
        let lang = self.lang
        // The focused window's title biases recognition toward its names (via AX when available);
        // setup practice bypasses window/document context.
        let context = captureContext(lang: lang, allowContext: practice == nil)
        let revisionAtRelease = inputRevision
        let model = recordingModel
        let queue = recognitionQueue
        let recognition: Task<String, Never>
        if model == .apple {
            // Streaming preview always runs on TinyASR; the selected Apple Speech
            // model produces the final text. Drop the preview session first.
            stopLiveSession()
            recognition = Task.detached(priority: .userInitiated) {
                let started = ProcessInfo.processInfo.systemUptime
                let result = await model.recognize(samples, language: lang, terms: context.terms) {
                    // Fallback to the bundled decoder on the same serial queue as
                    // all other tinyasr work.
                    queue.sync {
                        transcriber.transcribe(samples, lang: lang, contextTitle: context.title,
                                               contextText: context.text, contextScore: context.score,
                                               vocabulary: context.terms) ?? ""
                    }
                }
                let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                Log.write("recognition route=\(result.used.rawValue) live=\(mode.rawValue) characters=\(result.text.count) decodeMs=\(ms)")
                return result.text
            }
        } else {
            // All tinyasr work runs on the recognition queue. Chunks from the audio
            // tap were queued on this same serial queue before this block, so the
            // session has already seen every captured sample.
            recognition = Task.detached(priority: .userInitiated) {
                await withCheckedContinuation { continuation in
                    queue.async { [weak self] in
                        let started = ProcessInfo.processInfo.systemUptime
                        var text: String?
                        var route = "tiny"
                        if let self {
                            self.liveToken = 0
                            let session = self.liveSession
                            self.liveSession = nil
                            self.lastPosted = nil
                            if mode == .live, let session {
                                // Live final: the streaming session's finish pass is the pasted text.
                                let final = session.finish()
                                self.postPreview(final)
                                if !final.committed.isEmpty {
                                    text = final.committed
                                    route = "live"
                                }
                            } else {
                                // Off and hybrid: the session was preview-only.
                                session?.cancel()
                            }
                        }
                        if text == nil {
                            text = transcriber.transcribe(samples, lang: lang, contextTitle: context.title,
                                                          contextText: context.text, contextScore: context.score,
                                                          vocabulary: context.terms) ?? ""
                        }
                        let result = text ?? ""
                        let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                        Log.write("recognition route=\(route) live=\(mode.rawValue) characters=\(result.count) decodeMs=\(ms)")
                        continuation.resume(returning: result)
                    }
                }
            }
        }
        Task { @MainActor [weak self] in
            let result = await recognition.value
            guard let self = self else { return }
            defer {
                self.hud.update(mode: .hidden, level: 0)
                self.setState(self.idleState)
                self.setTitle(self.idleTitle)
            }
            if let practice {
                self.continuation.clear()
                practice(result)
                return
            }
            if !result.isEmpty {
                self.lastTranscript = result
                let frontPid = context.frontPid
                let learning = context.learning
                // Do not paste into a different app or caret.
                guard self.inputRevision == revisionAtRelease,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPid else {
                    self.continuation.clear()
                    return
                }
                // Back-to-back dictations join as one sentence; otherwise one
                // leading space if the caret asks for it.
                let revision = self.inputRevision
                var insertion = result
                if let joined = self.continuation.join(revision: revision, next: result) {
                    insertion = joined
                } else if CaretSpacing.canRead,
                          let previous = CaretSpacing.charBeforeCaret(pid: frontPid),
                          SmartSpacing.needsLeadingSpace(previous: previous, text: result) {
                    insertion = " " + result
                }
                let observe = learning && self.vocabulary.learningEnabled && insertion.utf16.count <= 1000
                let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
                let standalone = observe && bundle == "com.google.antigravity" && self.configuredAgents.contains(.antigravity)
                let terminal = observe && !standalone && TerminalEdit.supported(bundle)
                let site = observe && !terminal && !standalone ? PasteSite.current(frontPid) : nil
                if Paster.paste(insertion) {
                    self.continuation.record(revision: revision, inserted: insertion)
                    if standalone && !PasteSite.secureField(frontPid) {
                        self.watch.pastedInAgent(insertion, pid: frontPid, agent: .antigravity, vocabulary: self.vocabulary)
                    } else if terminal {
                        if TerminalEdit.enabled && !PasteSite.secureField(frontPid) {
                            self.watch.pastedInTerminal(insertion, pid: frontPid, agents: self.configuredAgents.filter { $0 != .antigravity })
                        } else { self.watch.reset("Terminal observation unavailable") }
                    } else if learning && self.vocabulary.learningEnabled && site == nil {
                        self.watch.reset(insertion.utf16.count > 1000 ? "Dictation too long" : "Cannot verify this field or selection")
                    }
                    if let site {
                        self.watch.pasted(insertion: insertion,
                                          vocabulary: self.vocabulary, read: site.read)
                    }
                } else {
                    // No keystroke permission: keep the transcript on the clipboard.
                    Paster.copy(result)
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
        _ = recorder.stop()
        stopHudDriver()
        stopLiveSession()
        sounds.play("cancel")
        hud.update(mode: .hidden, level: 0)
        setState(idleState)
        setTitle(idleTitle)
    }

    private func noteUserInput() {
        inputRevision &+= 1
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

// MARK: - Headless live-session test: --livetest <f32le> [--lang en] [--chunk-ms 100] [--beam 4] [--pace] [--compare]

private func runLiveTest(_ args: [String]) {
    var path: String?
    var lang = "en"
    var chunkMs = 100
    var beam: UInt32 = 4
    var pace = false
    var compare = false
    var i = 1
    while i < args.count {
        switch args[i] {
        case "--livetest":
            if i + 1 < args.count { path = args[i + 1]; i += 1 }
        case "--lang":
            if i + 1 < args.count { lang = args[i + 1]; i += 1 }
        case "--chunk-ms":
            if i + 1 < args.count, let value = Int(args[i + 1]) { chunkMs = max(1, value); i += 1 }
        case "--beam":
            if i + 1 < args.count, let value = UInt32(args[i + 1]) { beam = value; i += 1 }
        case "--pace":
            pace = true
        case "--compare":
            compare = true
        default:
            break
        }
        i += 1
    }
    guard let path else {
        fputs("usage: --livetest <file.f32le> [--lang en] [--chunk-ms 100] [--beam 4] [--pace] [--compare]\n", stderr)
        exit(2)
    }
    let dir = URL(fileURLWithPath: CommandLine.arguments[0])
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/models")
    let transcriber = Transcriber(modelPath: dir.appendingPathComponent("model.tzf").path,
                                  vadPath: dir.appendingPathComponent("silero_vad.onnx").path,
                                  paraPath: dir.appendingPathComponent("tinypar.tpar").path,
                                  threads: 4, beam: 16)
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
        fputs("cannot read \(path)\n", stderr)
        exit(2)
    }
    let samples = data.withUnsafeBytes { raw -> [Float] in
        Array(raw.bindMemory(to: Float.self))
    }
    guard let session = transcriber.makeLiveSession(lang: lang, beam: beam) else {
        fputs("live session unavailable for \(lang) (available: \(transcriber.languages))\n", stderr)
        exit(1)
    }
    let step = max(1, chunkMs * 16)
    let started = Date()
    var last: LiveUpdate?
    var offset = 0
    var previews = 0
    while offset < samples.count {
        let end = min(samples.count, offset + step)
        let update = session.push(Array(samples[offset..<end]))
        if update != last {
            last = update
            previews += 1
            let tail = update.pending.isEmpty ? "" : " | \(update.pending)"
            fputs(String(format: "preview %.2fs: ", Double(end) / 16000) + update.committed + tail + "\n", stderr)
        }
        offset = end
        if pace { usleep(useconds_t(Double(step) / 16000.0 * 1_000_000)) }
    }
    let final = session.finish()
    let seconds = Date().timeIntervalSince(started)
    if final != last { fputs("preview final: " + final.committed + "\n", stderr) }
    let audioSeconds = Double(samples.count) / 16000
    fputs(String(format: "live: %.2f s for %.2f s audio (%.1fx realtime), %d preview updates, %d samples\n",
                 seconds, audioSeconds, audioSeconds / max(seconds, 0.001), previews, samples.count), stderr)
    if compare {
        let fullStart = Date()
        let full = transcriber.transcribe(samples, lang: lang) ?? ""
        fputs(String(format: "full: %.2f s\nfull text: %@\n", Date().timeIntervalSince(fullStart), full), stderr)
    }
    print(final.committed)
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
if args.count >= 2 && args[1] == "--livetest" {
    runLiveTest(args)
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
