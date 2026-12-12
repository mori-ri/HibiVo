import AppKit
import Network
import OSLog

/// Composition root: builds every service once and wires them together.
@MainActor
public final class AppEnvironment {
    public let state = AppState()
    public let settings: SettingsStore
    public let hotkey: HotkeyMonitor
    public let secrets: any SecretStore
    public let transcriptionProviders: [any TranscriptionProvider] =
        (AppleSpeechProvider.isSupported ? [AppleSpeechProvider()] : []) + [SonioxProvider(), GeminiLiveProvider()]
    /// The providers that can transcribe a meeting, each with its after-meeting transcriber if it has one.
    public let meetingTranscribers: [MeetingTranscriber] =
        (AppleSpeechProvider.isSupported ? [MeetingTranscriber(provider: AppleSpeechProvider())] : []) + [
            MeetingTranscriber(provider: SonioxProvider(), fileTranscriber: SonioxFileTranscriber())
        ]
    public let vocabulary = VocabularyStore()
    public let history = HistoryStore()
    public let usage = UsageStore()
    public let meetings: MeetingArchive
    public let updates: UpdateChecker
    private let inserter = TextInsertionService()
    private let learner: CorrectionLearner
    private let contextBuilder: DictationContextBuilder
    let dictation: DictationController
    public let meeting: MeetingController
    private let hud: HUDController
    public let meetingNotes: MeetingNotesPanelController
    private var permissionPollTask: Task<Void, Never>?
    /// trigger+M pressed while a dictation was still being processed.
    private var pendingMeetingStart: Task<Void, Never>?
    private var sleepObservers: [NSObjectProtocol] = []
    private let network = NWPathMonitor()
    private var wasOnline: Bool?
    private let log = Logger(subsystem: "io.github.mori-ri.hibivo", category: "app")

    public init(secrets: any SecretStore = KeychainService()) {
        self.secrets = secrets
        settings = SettingsStore()
        hotkey = HotkeyMonitor(trigger: settings.hotkey)
        let settings = settings
        settings.keepClaudeCodeMinutesForExistingUsers {
            ClaudeCodeMinutesWriter.locate(configuredPath: "") != nil
        }
        settings.keepSonioxForExistingUsers { secrets.secret(for: SonioxProvider().id)?.isEmpty == false }
        updates = UpdateChecker(
            currentVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            isEnabled: { settings.checksForUpdates })
        let meetingTranscribers = meetingTranscribers
        let vocabulary = vocabulary
        let meetings = MeetingArchive { [settings.meetingsDirectory, MeetingController.defaultDirectory] }
        self.meetings = meetings
        let learner = CorrectionLearner(vocabulary: vocabulary, state: state)
        self.learner = learner
        contextBuilder = DictationContextBuilder(
            settings: settings, secrets: secrets, transcriptionProviders: transcriptionProviders,
            vocabulary: { vocabulary.activeEntries })
        dictation = DictationController(
            state: state,
            audio: AudioCaptureService(),
            contextBuilder: contextBuilder,
            activeApp: ActiveApplicationService(),
            inserter: inserter,
            correctionWatcher: CorrectionWatcher(
                isEnabled: { settings.learnsFromCorrections },
                onFinish: { learner.learn(inserted: $0, edited: $1) }),
            history: history,
            historyEnabled: { settings.historyEnabled },
            usage: usage,
            microphoneUID: { settings.microphoneUID },
            ducker: SystemVolumeDucker(),
            duckingEnabled: { settings.duckOutputWhileRecording })
        meeting = MeetingController(
            state: state,
            audio: AudioCaptureService(),
            systemAudio: SystemAudioCaptureService.isSupported ? SystemAudioCaptureService() : nil,
            settings: settings,
            secrets: secrets,
            transcriber: {
                meetingTranscribers.first { $0.provider.id == settings.meetingTranscriptionProviderID }
                    ?? meetingTranscribers[0]
            },
            transcribers: { meetingTranscribers },
            minutesWriter: {
                let instructions = settings.meetingMinutesInstructions ?? ""
                guard let kind = settings.meetingMinutesEngine.providerKind else {
                    return ClaudeCodeMinutesWriter.locate(configuredPath: settings.claudeCodePath).map {
                        ClaudeCodeMinutesWriter(executable: $0, instructions: instructions)
                    }
                }
                guard !settings.resolvedMeetingMinutesModel.isEmpty else { return nil }
                return kind.makeProvider(settings: settings, secrets: secrets, limits: .minutes)
                    .map { ProviderMinutesWriter(provider: $0, instructions: instructions) }
            },
            vocabulary: { vocabulary.activeEntries },
            usage: usage,
            saveDirectory: { settings.meetingsDirectory },
            onSaved: {
                meetings.refresh()
                NSWorkspace.shared.activateFileViewerSelecting([$0])
            })
        let dictation = dictation
        let meeting = meeting
        let state = state
        let meetingNotes = MeetingNotesPanelController(state: state, meetings: meetings)
        self.meetingNotes = meetingNotes
        hud = HUDController(
            state: state, settings: settings,
            onClick: {
                if state.phase == .idle, !state.learnedVocabulary.isEmpty {
                    learner.undoShown()
                } else {
                    dictation.toggleCleanup()
                }
            },
            onHover: { learner.setHovering($0) },
            onStopMeeting: { meeting.stop() },
            onToggleMeetingNotes: { meetingNotes.toggle() })

        hotkey.onAction = { [weak self] action, occurredAt in
            self?.handleHotkey(action, at: occurredAt)
        }
        observeRecording()
    }

    /// Routes a hotkey action: to the meeting while one runs, otherwise to dictation.
    private func handleHotkey(_ action: HotkeyAction, at occurredAt: ContinuousClock.Instant) {
        if meeting.isActive {
            meeting.handle(action, at: occurredAt)
        } else if action == .meeting {
            // The trigger press already began a dictation; drop it and record the meeting instead.
            dictation.handle(action, at: occurredAt)
            startMeeting()
        } else {
            dictation.handle(action, at: occurredAt)
        }
    }

    /// Starts a meeting, once the previous dictation has been pasted if it is still being processed.
    /// The meeting can't start while it is (the two share the HUD's phase), and trigger+M pressed
    /// right after a dictation used to be dropped without a word.
    private func startMeeting() {
        guard state.phase == .processing else {
            meeting.start()
            return
        }
        guard pendingMeetingStart == nil else { return }
        log.info("Meeting starts once the dictation being processed is done")
        pendingMeetingStart = Task { [weak self] in
            guard let self else { return }
            await self.dictation.waitUntilIdle()
            self.pendingMeetingStart = nil
            self.meeting.start()
        }
    }

    /// Keeps Esc capture in sync with the phase, including stops the hotkey didn't cause
    /// (the recording time cap), so a stale flag never swallows the user's next Esc.
    private func observeRecording() {
        hotkey.isRecording = state.phase == .recording
        withObservationTracking {
            _ = state.phase
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeRecording() }
        }
    }

    /// Called once the app has finished launching.
    public func start() {
        Task { await requestMicrophoneIfNeeded() }
        prepareSpeechModel()
        state.hasAccessibilityPermission = Permissions.isAccessibilityTrusted
        if !state.hasAccessibilityPermission { Permissions.promptForAccessibility() }
        startHotkeyWhenTrusted()
        observeSleepAndNetwork()
        updates.start()
        meeting.resumeSavedRecordings()
    }

    /// Ends a meeting before quitting (including for a shutdown or logout), so its file is complete and
    /// an after-meeting recording is kept for the next launch. Gives up after a few seconds so quitting
    /// is never held up by the network.
    public func prepareForTermination(_ done: @escaping @MainActor () -> Void) {
        var replied = false
        let reply = {
            guard !replied else { return }
            replied = true
            done()
        }
        let meeting = meeting
        Task { @MainActor in
            await meeting.prepareForTermination()
            reply()
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            reply()
        }
    }

    /// Sleep ends a meeting, and unfinished after-meeting transcriptions are picked up again after
    /// waking and whenever the network comes back.
    private func observeSleepAndNetwork() {
        let center = NSWorkspace.shared.notificationCenter
        let meeting = meeting
        sleepObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { meeting.systemWillSleep() }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { meeting.systemDidWake() }
            },
        ]
        network.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                defer { self.wasOnline = online }
                // The first update only reports the state at launch, which `start` already covers.
                guard online, self.wasOnline == false else { return }
                self.meeting.resumeSavedRecordings()
            }
        }
        network.start(queue: DispatchQueue(label: "io.github.mori-ri.hibivo.network"))
    }

    public func applyHotkey(_ trigger: HotkeyTrigger) {
        settings.hotkey = trigger
        hotkey.trigger = trigger
    }

    /// Shows the saved meeting transcripts in Finder.
    public func openMeetingsFolder() {
        let url = settings.meetingsDirectory
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    /// Asks for a new folder for meeting transcripts and minutes. Files already saved stay where they are.
    public func chooseMeetingsFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "選択")
        panel.message = String(localized: "ミーティングの文字起こしと議事録を保存するフォルダを選んでください。")
        panel.directoryURL = settings.meetingsDirectory
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let isDefault = url.standardizedFileURL == MeetingController.defaultDirectory.standardizedFileURL
        settings.meetingsDirectoryPath = isDefault ? "" : url.path
        meetings.refresh()
    }

    public func resetMeetingsFolder() {
        settings.meetingsDirectoryPath = ""
        meetings.refresh()
    }

    // MARK: - History actions

    /// Opens a saved meeting file in the default app for Markdown.
    public func openMeetingFile(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    public func revealMeetingFile(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Pastes a previous result into whatever app is frontmost.
    /// When called from our own window, hide it first so focus returns to the previous app.
    public func pasteAgain(_ text: String) {
        Task {
            if NSApp.isActive {
                NSApp.hide(nil)
                try? await Task.sleep(for: .milliseconds(250))
            }
            if case .copiedOnly(let reason) = await inserter.insert(text, into: nil) {
                state.phase = .error(UserFacingError.copiedOnly(reason: reason).message)
                try? await Task.sleep(for: .seconds(2.5))
                state.phase = .idle
            }
        }
    }

    public func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Stores the user's fix of a record's text and returns the words it corrected that the
    /// dictionary could learn.
    public func saveCorrection(_ text: String, for record: HistoryRecord) -> [VocabularyCorrection] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let unchanged = { (other: String) in text == other.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !text.isEmpty, !unchanged(record.finalText) else { return [] }
        var updated = record
        updated.correctedText = unchanged(record.insertedText) ? nil : text
        history.update(updated)
        return CorrectionExtractor.corrections(from: record.finalText, to: text).filter(vocabulary.canLearn)
    }

    /// Whether cleanup has what it needs (a key, or a valid base URL) to run with the current settings.
    public var hasCleanupCredentials: Bool { contextBuilder.cleanup(for: nil).provider != nil }

    /// Re-runs cleanup on a record's raw transcript with the current settings and updates it in place.
    public func retryCleanup(_ record: HistoryRecord) async -> Bool {
        guard !record.rawTranscript.isEmpty else { return false }
        let cleanup = contextBuilder.cleanup(for: nil)
        let mode = record.cleanupMode == .raw ? settings.defaultCleanupMode : record.cleanupMode
        let outcome = await CleanupCoordinator(baseTimeout: .seconds(20), maxTimeout: .seconds(60)).run(
            .init(
                raw: record.rawTranscript, mode: mode,
                vocabulary: vocabulary.activeEntries.map(\.promptTerm), appName: record.appName,
                customInstructions: cleanup.customInstructions,
                language: PromptLanguage(transcriptionLanguage: settings.language)),
            provider: cleanup.provider, model: cleanup.model)
        if let tokens = outcome.usage, let provider = cleanup.provider {
            usage.record(UsageEvent(cleanup: CleanupUsage(provider, model: cleanup.model, tokens: tokens)))
        }
        guard outcome.didCleanup else { return false }
        var updated = record
        updated.cleanedTranscript = TrailingPeriod.trimmed(outcome.text)
        updated.correctedText = nil
        updated.cleanupMode = mode
        updated.errorMessage = nil
        if updated.status == .pastedRaw { updated.status = .pasted }
        history.update(updated)
        return true
    }

    /// Fetches macOS's speech model ahead of time when it is in use, so the first dictation doesn't
    /// wait for a download.
    public func prepareSpeechModel() {
        let apple = AppleSpeechProvider().id
        guard settings.transcriptionProviderID == apple || settings.meetingTranscriptionProviderID == apple
        else { return }
        let language = settings.language
        Task { await AppleSpeechProvider.prepareModel(language: language) }
    }

    private func requestMicrophoneIfNeeded() async {
        switch AudioCaptureService.permissionStatus {
        case .authorized: state.hasMicrophonePermission = true
        case .notDetermined: state.hasMicrophonePermission = await AudioCaptureService.requestPermission()
        default: state.hasMicrophonePermission = false
        }
    }

    /// The tap can only be created after Accessibility is granted, so poll until then.
    private func startHotkeyWhenTrusted() {
        if hotkey.start() {
            state.hasAccessibilityPermission = true
            return
        }
        permissionPollTask?.cancel()
        permissionPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                if Permissions.isAccessibilityTrusted, hotkey.start() {
                    state.hasAccessibilityPermission = true
                    log.info("Accessibility granted; hotkey active")
                    return
                }
            }
        }
    }
}
