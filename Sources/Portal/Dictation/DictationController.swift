import AppKit
import ApplicationServices
import Combine
import os

/// Dictation in every app (ported from Toasty): hold Right Option, speak, release, and the
/// text is pasted where you were typing. Double-tap Right Option to keep listening hands-free;
/// press it again to finish. Esc or ⌘. cancels. Never presses Return.
///
/// One capture at a time; several transcriptions may be in flight, and their text is inserted
/// in the order you spoke. Text goes into the app that was in front when you pressed; if
/// another app is in front by the time it's ready, it's copied instead of pasted.
@MainActor
final class DictationController: ObservableObject {
    static let shared = DictationController()
    nonisolated private static let log = Logger(subsystem: "com.martyvasquez.portal", category: "dictation")

    enum Phase: Equatable {
        case idle, listening, transcribing
        /// Fetching the speech model (0…1).
        case preparing(Double)
        /// A short message, then idle.
        case notice(String, failed: Bool)
    }

    enum ModelState: Equatable {
        case missing, installing(Double), installed
        case failed(String)
    }

    /// What the on-screen indicator shows.
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var locked = false
    /// The last few microphone levels (0…1), newest last, for the waveform.
    @Published private(set) var levels = [Float](repeating: 0, count: DictationController.levelCount)
    @Published private(set) var model: ModelState = SpeechModels.installed ? .installed : .missing

    static let levelCount = 28

    /// The last successful dictation (memory only).
    private(set) var lastDictation: String?

    private var settings: SettingsStore?
    private var machine = TriggerStateMachine()
    private var monitor: TriggerMonitor?
    private var hud: DictationHUD?
    private var capture: Capture?
    private var nextJob = 0
    private var nextToInsert = 0
    private var finished: [Int: Job] = [:]
    private var pending = 0
    private var levelTimer: Timer?
    private var phaseWork: DispatchWorkItem?
    private var transcribingSince: TimeInterval?
    private var stoppedAt: TimeInterval?
    private var enabled = false
    private var cancellables = Set<AnyCancellable>()

    private struct Capture {
        let id: Int
        /// The app in front at the press: where the text goes.
        let app: NSRunningApplication?
        /// The front terminal's project and the names found in it, gathered while you speak.
        let context: Task<(folder: String?, found: [ContextVocabulary.Found]), Never>
        let press: TimeInterval
    }

    private struct Job {
        var app: NSRunningApplication?
        var text: String?
        var failure: String?
        var vocabulary = Vocabulary.Effective()
    }

    private init() {}

    var isBusy: Bool { phase != .idle }

    func start(settings: SettingsStore) {
        guard self.settings == nil else { return }
        self.settings = settings
        hud = DictationHUD(controller: self)
        monitor = TriggerMonitor { [weak self] event, _ in self?.handle(event) ?? false }
        Vocabulary.preload()

        settings.$values
            .map { ($0.dictationEnabled, $0.dictationTones) }
            .removeDuplicates { $0 == $1 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled, tones in
                DictationConfig.playTones = tones
                self?.setEnabled(enabled)
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self, let capture = self.capture,
                      app?.processIdentifier != capture.app?.processIdentifier else { return }
                _ = self.handle(.resignActive(ProcessInfo.processInfo.systemUptime))
            }
        }
    }

    private func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        if on {
            monitor?.start()
            MicCapture.shared.enable()
            if SpeechModels.installed {
                SpeechEngine.shared.preload()
            } else if SpeechModels.toastyFolder != nil {
                installModel()   // a copy of Toasty's: instant, no download
            }
        } else {
            if machine.isRecording { _ = handle(.escape(ProcessInfo.processInfo.systemUptime)) }
            machine = TriggerStateMachine()
            monitor?.stop()
            MicCapture.shared.disable()
        }
    }

    /// The menu's Start/Finish Dictation: a hands-free dictation, or finishing one.
    func toggleHandsFree() {
        _ = handle(.button(ProcessInfo.processInfo.systemUptime))
    }

    var isRecording: Bool { machine.isRecording }

    // MARK: Trigger

    /// Returns true to swallow the event (only a cancelling Escape).
    @discardableResult
    func handle(_ event: TriggerStateMachine.Event) -> Bool {
        switch event {
        case .triggerDown, .button:
            // Off, or in an app where Right Option is left alone: not ours (a press that
            // finishes a running dictation still counts).
            if !machine.isRecording, !allowedInFrontApp { return false }
        default: break
        }
        guard let action = machine.handle(event) else {
            locked = machine.isLocked
            return false
        }
        locked = machine.isLocked
        switch action {
        case .start(let press): begin(press: press)
        case .finish(let release): finish(release: release)
        case .discard: drop(reason: "chord")
        case .cancel: drop(reason: "cancelled")
        }
        return action == .cancel
    }

    private var allowedInFrontApp: Bool {
        guard enabled, let settings else { return false }
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return true }
        return !settings.values.dictationOffBundleIDs.contains(id)
    }

    private func begin(press: TimeInterval) {
        guard SpeechModels.installed else {
            machine = TriggerStateMachine()
            locked = false
            installModel()
            return
        }
        switch MicCapture.permission {
        case .authorized: break
        case .notDetermined where MicCapture.previouslyGranted:
            break  // the microphone re-asks silently as it opens
        case .notDetermined:
            // First dictation: ask (the prompt takes this press).
            machine = TriggerStateMachine()
            locked = false
            Task { _ = await MicCapture.requestPermission() }
            return
        default:
            machine = TriggerStateMachine()
            locked = false
            notice("Microphone access is off in System Settings › Privacy & Security.", failed: true)
            return
        }
        nextJob += 1
        let app = NSWorkspace.shared.frontmostApplication
        // A terminal says which folder it's in; that project's names help recognition.
        let folder = Task { @MainActor () -> String? in
            FolderContext.current(frontApp: app?.bundleIdentifier).map { PortalFile.projectRoot(for: $0).path }
        }
        let context = Task.detached(priority: .userInitiated) { () -> (folder: String?, found: [ContextVocabulary.Found]) in
            let folder = await folder.value
            var input = ContextVocabulary.Input(folder: folder)
            if let folder {
                _ = RepoPaths.index(folder: folder)   // cached for a minute, ready for the text
                input.changed = ContextVocabulary.changedFiles(in: folder)
            }
            return (folder, ContextVocabulary.gather(input))
        }
        capture = Capture(id: nextJob, app: app, context: context, press: press)
        MicCapture.shared.begin(press: press)
        setPhase(.listening)
        startLevelMeter()
        DictationTones.scheduleStart()
        announce("Listening")
    }

    private func finish(release: TimeInterval) {
        guard let capture else { return }
        // A short tap (a double-tap's first tap) is decided here, from event
        // times, so it never races the next press for the microphone.
        if TriggerStateMachine.under(release - capture.press, DictationConfig.minimumHold) {
            return drop(reason: "short tap")
        }
        self.capture = nil
        stopLevelMeter()
        pending += 1
        setPhase(.transcribing)
        Task {
            let (folder, found) = await capture.context.value
            let repo = Task.detached { folder.map { RepoPaths.index(folder: $0) } }
            var vocabulary = Vocabulary.effective(projectFolder: folder, context: found)
            let outcome = await MicCapture.shared.finish(release: release)
            vocabulary.repo = await repo.value
            // The stop tone plays once the tail is captured, so the
            // microphone never hears it as speech; a short tap is silent.
            switch outcome {
            case .clip:
                DictationTones.play(.stop)
                stoppedAt = ProcessInfo.processInfo.systemUptime
                announce("Transcribing")
            case .tooShort, .none: DictationTones.retractStart()
            case .failed: break
            }
            var job = await Self.transcribe(outcome, vocabulary: vocabulary)
            job.app = capture.app
            complete(capture.id, job)
        }
    }

    private func drop(reason: String) {
        guard let capture else { return }
        Self.log.info("dictation dropped (\(reason, privacy: .public))")
        self.capture = nil
        finished[capture.id] = Job()
        MicCapture.shared.cancel()
        DictationTones.retractStart()
        stopLevelMeter()
        flush()
        settlePhase()
    }

    // MARK: Jobs

    /// Gates → engine. A silent or too-short capture yields no text and no failure.
    nonisolated private static func transcribe(_ outcome: MicCapture.Outcome, vocabulary: Vocabulary.Effective) async -> Job {
        switch outcome {
        case .none, .tooShort:
            return Job()
        case .failed(let failure):
            return Job(failure: failure.description)
        case .clip(let clip):
            let gate = await CaptureClip.gate(clip) { await SpeechEngine.shared.containsSpeech($0) }
            switch gate {
            case .keep: break
            case .digitalSilence:
                MicCapture.shared.reopenSilentStream()
                return Job()
            case .silent, .noSpeech:
                log.info("dictation discarded: \(gate.description, privacy: .public)")
                return Job()
            }
            return await transcribe(clip.samples, vocabulary: vocabulary)
        }
    }

    nonisolated private static func transcribe(_ samples: [Float], vocabulary: Vocabulary.Effective) async -> Job {
        do {
            let result = try await SpeechEngine.shared.transcribe(samples, vocabulary: vocabulary.engine)
            return Job(text: result.text, vocabulary: vocabulary)
        } catch {
            return Job(failure: String(describing: error))
        }
    }

    private func complete(_ id: Int, _ job: Job) {
        pending -= 1
        finished[id] = job
        flush()
        settlePhase(failure: job.failure)
    }

    /// Inserts finished jobs strictly in the order they were made (a
    /// dropped capture leaves an empty result, so nothing waits on it).
    private func flush() {
        while let job = finished.removeValue(forKey: nextToInsert + 1) {
            nextToInsert += 1
            guard let raw = job.text, !raw.isEmpty else { continue }
            insert(raw, job)
        }
    }

    private func insert(_ raw: String, _ job: Job) {
        let processed = TextPipeline.process(raw, vocabulary: job.vocabulary)
        guard !processed.isEmpty else { return }
        let front = NSWorkspace.shared.frontmostApplication
        let sameApp = job.app == nil || front?.processIdentifier == job.app?.processIdentifier
        // Joined to what's before the caret, when the app says (a space where one belongs,
        // a capital after a full stop); otherwise as the engine wrote it.
        let before = sameApp ? Self.textBeforeCaret() : nil
        let text = before.map { TextPipeline.forComposer(processed, before: $0) } ?? processed
        guard !text.isEmpty else { return }
        lastDictation = text
        Self.write(text)
        if sameApp {
            Paster.sendPaste()
        } else {
            notice("Copied — you switched apps", failed: false)
        }
        if let stoppedAt, ProcessInfo.processInfo.systemUptime - stoppedAt >= DictationConfig.doneToneAfter {
            DictationTones.play(.done)
        }
    }

    /// On the clipboard, marked so clipboard history shows it as dictated.
    private static func write(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        pb.setData(Data(), forType: .dictation)
    }

    /// Up to 200 characters before the caret in the focused text field, from Accessibility;
    /// nil when the app doesn't say (terminals, some web views).
    static func textBeforeCaret() -> String? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.25)
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() else { return nil }
        var selected = CFRange()
        guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &selected) else { return nil }
        if selected.location <= 0 { return "" }
        var wanted = CFRange(location: max(0, selected.location - 200), length: min(200, selected.location))
        if let rangeValue = AXValueCreate(.cfRange, &wanted) {
            var out: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                          rangeValue, &out) == .success, let string = out as? String {
                return string
            }
        }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
              let string = value as? String else { return nil }
        let ns = string as NSString
        let end = min(selected.location, ns.length)
        return ns.substring(with: NSRange(location: max(0, end - 200), length: min(200, end)))
    }

    // MARK: Speech model

    /// Copies or downloads the speech model, once.
    func installModel() {
        if case .installing = model { return }
        model = .installing(0)
        setPhase(.preparing(0))
        Task {
            do {
                try await SpeechModels.install { fraction in
                    Task { @MainActor in self.installProgressed(fraction) }
                }
                model = .installed
                SpeechEngine.shared.preload()
                notice("Dictation is ready — hold Right Option", failed: false)
            } catch {
                Self.log.error("speech model install failed: \(String(describing: error), privacy: .public)")
                model = .failed(String(describing: error))
                notice(String(describing: error), failed: true)
            }
        }
    }

    private func installProgressed(_ fraction: Double) {
        guard case .installing = model else { return }
        model = .installing(fraction)
        if case .preparing = phase { phase = .preparing(fraction) }
    }

    func removeModel() {
        if case .installing = model { return }
        SpeechModels.remove()
        model = .missing
    }

    // MARK: Indicator

    /// VoiceOver hears state changes.
    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    private func setPhase(_ new: Phase) {
        phaseWork?.cancel(); phaseWork = nil
        if new == .transcribing, phase != .transcribing { transcribingSince = ProcessInfo.processInfo.systemUptime }
        phase = new
    }

    /// After a job ends: listening wins, then transcribing, then a brief
    /// failure, then idle (transcribing stays up at least 200 ms).
    private func settlePhase(failure: String? = nil) {
        if capture != nil { return setPhase(.listening) }
        if pending > 0 { return setPhase(.transcribing) }
        if let failure {
            Self.log.error("dictation failed: \(failure, privacy: .public)")
            DictationTones.play(.error)
            announce("Dictation failed")
            return notice(failure, failed: true)
        }
        if case .notice = phase { return }
        let shown = transcribingSince.map { ProcessInfo.processInfo.systemUptime - $0 } ?? .infinity
        let wait = phase == .transcribing ? max(0, DictationConfig.transcribingMinimumVisible - shown) : 0
        later(wait) { [weak self] in self?.phase = .idle }
    }

    private func notice(_ message: String, failed: Bool) {
        setPhase(.notice(message, failed: failed))
        later(failed ? 3 : 1.8) { [weak self] in
            guard let self else { return }
            phase = capture != nil ? .listening : pending > 0 ? .transcribing : .idle
        }
    }

    private func later(_ delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
        phaseWork?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { body() } }
        phaseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func startLevelMeter() {
        levelTimer?.invalidate()
        levels = [Float](repeating: 0, count: Self.levelCount)
        levelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.levels.removeFirst()
                self.levels.append(MicCapture.shared.level)
            }
        }
    }

    private func stopLevelMeter() {
        levelTimer?.invalidate(); levelTimer = nil
    }

    // MARK: Testing

    /// Shows an indicator state without the microphone (screenshots and tests).
    func debugShow(_ phase: Phase, levels: [Float]? = nil, locked: Bool = false) {
        self.phase = phase
        self.locked = locked
        if let levels { self.levels = levels }
    }

    /// Runs a recording through dictation as if it were spoken just now, and pastes the text
    /// into the front app (`com.martyvasquez.portal.show` with "dictate-file:/path.wav").
    func dictateFile(_ path: String) {
        guard SpeechModels.installed else { return installModel() }
        nextJob += 1
        let id = nextJob
        let app = NSWorkspace.shared.frontmostApplication
        pending += 1
        setPhase(.transcribing)
        Task {
            var job: Job
            do {
                let samples = try CaptureClip.read(URL(fileURLWithPath: path))
                job = await Self.transcribe(samples, vocabulary: Vocabulary.effective(projectFolder: nil))
            } catch {
                job = Job(failure: String(describing: error))
            }
            job.app = app
            Self.log.info("file dictation: \(job.text ?? job.failure ?? "", privacy: .public)")
            complete(id, job)
        }
    }
}
