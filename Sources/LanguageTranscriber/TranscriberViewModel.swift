import Foundation
import SwiftUI
import Combine
import NaturalLanguage

/// The realtime sockets a session runs. Each reconnects independently.
enum StreamKind: String {
    case english, other, transcription
    var label: String {
        switch self {
        case .english:       return "English stream"
        case .other:         return "translation stream"
        case .transcription: return "language detection"
        }
    }
}

enum AudioSource: String, CaseIterable, Identifiable {
    case microphone = "Microphone"
    case systemAudio = "System Audio (video calls)"
    case both = "Microphone + System Audio"
    var id: String { rawValue }
    var shortLabel: String {
        switch self {
        case .microphone:  return "Mic"
        case .systemAudio: return "System"
        case .both:        return "Both"
        }
    }
    var symbolName: String {
        switch self {
        case .microphone:  return "mic.fill"
        case .systemAudio: return "speaker.wave.2.fill"
        case .both:        return "mic.and.signal.meter.fill"
        }
    }
    var usesMic: Bool {
        switch self {
        case .microphone, .both: return true
        case .systemAudio:       return false
        }
    }
    var usesScreen: Bool {
        switch self {
        case .systemAudio, .both: return true
        case .microphone:         return false
        }
    }
}

// MARK: - High-churn stores (split off the view model)
//
// The fix for sustained high CPU during live transcription: split the monolith into
// separate ObservableObjects. With a Combine ObservableObject, ANY @Published mutation
// fires objectWillChange and invalidates EVERY view that injects that object — regardless
// of which property the view's body reads (per-property observation only exists with the
// macOS-14 @Observable macro, which this app cannot use). So high-churn state living on the
// same object that ContentView observes forced ContentView.body (and its toolbar Pickers)
// to re-render on every translation delta / 4 Hz tick / pair flush.
//
// We move the HIGH-CHURN published state into dedicated @MainActor ObservableObjects, each
// observed ONLY by its leaf view. TranscriberViewModel OWNS them as plain `let` properties
// (NOT @Published) — reading a plain `let` does NOT subscribe the reader to that store's
// objectWillChange. TranscriberViewModel keeps ONLY low-churn control state @Published.
//
// INVARIANT: after this split, ContentView's objectWillChange subscription (to the VM) fires
// ONLY on low-churn control changes. A translation delta fires objectWillChange on `liveText`
// only → re-renders ONLY LivePaneView. A 4 Hz diagnostics tick fires on `diagnostics` only →
// re-renders ONLY StatusBarView. A pair flush fires on `transcript` only → re-renders ONLY
// HistoryContainerView (then `.equatable()` gates the list). ContentView.body and the toolbar
// Pickers do NOT re-render during a steady-state session.

/// High-churn live caption text. Observed ONLY by `LivePaneView`. Updated IMMEDIATELY per
/// translation delta (no throttling) so the live transcript has zero added latency.
@MainActor
final class LiveTextStore: ObservableObject {
    @Published var english = ""
    @Published var other = ""
    /// Language the current utterance was spoken in, so the live pane can bold that side.
    @Published var original: OriginalLanguage = .unknown
}

/// Diagnostic mirrors updated at ~4 Hz by the VM's diagnostics timer. Observed ONLY by
/// `StatusBarView`.
@MainActor
final class DiagnosticsStore: ObservableObject {
    @Published var audioBytesSent: Int64 = 0
    @Published var lastAudioAt: Date?
    @Published var englishDeltasReceived: Int = 0
    @Published var otherDeltasReceived: Int = 0
    @Published var eventCounts: [String: Int] = [:]
    @Published var transcriptionStatus: String = "off"
    @Published var transcriptionEventCounts: [String: Int] = [:]
    @Published var transcriptionCharsReceived: Int = 0
}

/// Finalized utterance pairs. Observed ONLY by `HistoryContainerView`.
@MainActor
final class TranscriptStore: ObservableObject {
    /// Single ordered list of finalized utterance pairs. Each pair carries both translations
    /// of the same audio segment so the EN and OTHER columns are always row-aligned.
    @Published var pairs: [UtterancePair] = []
}

@MainActor
final class TranscriberViewModel: ObservableObject {
    // MARK: - High-churn stores (owned as plain `let`s — NOT @Published)
    //
    // Reading these from ContentView does NOT subscribe ContentView to their changes; the
    // leaf views take them as @ObservedObject so each store's mutations re-render only that
    // leaf view.
    let liveText = LiveTextStore()
    let diagnostics = DiagnosticsStore()
    let transcript = TranscriptStore()

    // MARK: - Published state (LOW-CHURN control state ONLY)

    @Published var statusText: String = "Idle"
    @Published var statusIsError: Bool = false
    @Published var isRunning: Bool = false
    @Published var selectedSource: AudioSource = .both
    @Published var configLoaded: Bool = false
    @Published var configIssue: String?
    @Published var apiKeySource: AppConfig.APIKeySource = .none

    /// Low-churn mirror of "are there any committed pairs". ContentView.body's toolbar +
    /// column headers read THIS (for Clear/Copy disabled states) instead of `pairs` directly,
    /// so ContentView.body is NOT invalidated on every pair flush — it flips only on the
    /// empty <-> non-empty transition (stable during a session). Without this, every flush
    /// re-ran ContentView.body and rebuilt the toolbar's Pickers (expensive 20-item menu).
    /// (We deliberately do NOT mirror live text: it toggles every utterance, which would
    /// re-introduce the churn — the Clear button keys off hasPairs alone.)
    ///
    /// `pairs` now lives on `transcript` (a separate store), so `transcript.pairs.didSet`
    /// cannot reach this property. The VM instead calls `refreshHasPairs()` right after every
    /// `transcript.pairs` mutation (append in flush, reset in clearTranscript). `hasPairs`
    /// stays on the VM (low-churn, drives the toolbar) — that's intentional.
    @Published var hasPairs: Bool = false

    private func refreshHasPairs() {
        let has = !transcript.pairs.isEmpty
        if has != hasPairs { hasPairs = has }
    }

    @Published var selectedOtherLanguage: String = "pt"
    let availableLanguages: [Language] = Languages.common

    // MARK: - User-editable settings (persisted to UserDefaults)
    //
    // Effective-value precedence is resolved once in `loadConfig()`: UserDefaults override
    // (if the user has set one) → config.json (AppConfig) → hardcoded default. After that,
    // every change here writes straight back to UserDefaults via `didSet`.
    //
    // The two timing values are read LIVE in `scheduleFlush()`, so edits apply without
    // restarting a session. `detectSourceLanguage`, `transcriptionModel` and
    // `transcriptionDelay` are read at `start()`, so they apply on the next Start.

    /// While true, didSet observers skip writing to UserDefaults. Set during the initial
    /// `applyEffectiveSettings()` so resolving the effective value (which may come from
    /// config.json) doesn't accidentally persist it as a user override.
    private var isApplyingEffectiveSettings = false

    @Published var segmentSilenceMs: Int = 1500 {
        didSet { if !isApplyingEffectiveSettings { SettingsStore.segmentSilenceMs = segmentSilenceMs } }
    }
    @Published var sentenceFlushMs: Int = 700 {
        didSet { if !isApplyingEffectiveSettings { SettingsStore.sentenceFlushMs = sentenceFlushMs } }
    }
    @Published var detectSourceLanguage: Bool = true {
        didSet { if !isApplyingEffectiveSettings { SettingsStore.detectSourceLanguage = detectSourceLanguage } }
    }
    @Published var transcriptionModel: String = "gpt-realtime-whisper" {
        didSet { if !isApplyingEffectiveSettings { SettingsStore.transcriptionModel = transcriptionModel } }
    }
    @Published var transcriptionDelay: String = "low" {
        didSet { if !isApplyingEffectiveSettings { SettingsStore.transcriptionDelay = transcriptionDelay } }
    }

    /// Available transcription models for the Settings picker (label, value).
    static let transcriptionModelOptions: [(label: String, value: String)] = [
        ("gpt-realtime-whisper", "gpt-realtime-whisper"),
        ("gpt-4o-transcribe", "gpt-4o-transcribe"),
        ("gpt-4o-mini-transcribe", "gpt-4o-mini-transcribe"),
        ("whisper-1", "whisper-1")
    ]

    /// Latency/accuracy tradeoff levels for gpt-realtime-whisper (label, API value).
    /// Lower = earlier partial text, higher = more audio context and better word accuracy.
    static let transcriptionDelayOptions: [(label: String, value: String)] = [
        ("Fastest", "minimal"),
        ("Fast", "low"),
        ("Balanced", "medium"),
        ("Accurate", "high"),
        ("Most accurate", "xhigh")
    ]

    // Diagnostics
    @Published var micPermission: PermissionState = .undetermined
    @Published var screenPermission: PermissionState = .undetermined

    // High-frequency diagnostic counters. The UI reads ONLY the @Published mirrors below,
    // which a single ~4 Hz timer copies from these plain-storage accumulators. The raw
    // counters are mutated synchronously on the main actor at full audio/delta rate, but
    // they are NOT @Published, so updating them does not invalidate the SwiftUI view tree.
    // This keeps the status bar from forcing ContentView.body (and the history list) to
    // re-diff on every audio frame (~50/s) and every translation delta.
    //
    // Live transcript text (`liveEnglish` / `liveOther`) is deliberately NOT coalesced —
    // it stays @Published and updates immediately per delta so there is zero added latency.
    private var rawEnglishDeltasReceived: Int = 0
    private var rawOtherDeltasReceived: Int = 0
    private var rawEventCounts: [String: Int] = [:]
    private var rawTranscriptionEventCounts: [String: Int] = [:]
    private var rawTranscriptionCharsReceived: Int = 0

    // The @Published diagnostic mirrors the status bar binds to now live on `diagnostics`
    // (DiagnosticsStore), updated at ~4 Hz by `publishDiagnostics()`. Mutating them fires
    // objectWillChange on `diagnostics` only → re-renders ONLY StatusBarView.

    /// Copies the raw diagnostic accumulators into their @Published mirrors at ~4 Hz.
    private var diagnosticsTimer: Timer?

    // MARK: - Internal

    private var config: AppConfig?

    // Two realtime sessions: one targeting English, one targeting the selected other language.
    // Both receive the same audio stream (a mixer-merged stream in Both mode).
    private var englishClient: RealtimeClient?
    private var otherClient: RealtimeClient?

    // Optional third session — transcription-only with auto language detection. Its output is
    // never shown directly; we only use it to figure out which side of the pair the speaker
    // actually used, then tag the pair so the UI can highlight that cell.
    private var transcriptionClient: TranscriptionClient?
    private var liveTranscription: String = ""
    /// Raw translation text for the current row, as received. What the live pane shows
    /// (`liveText`) is derived from these plus the source transcript in `updateLiveDisplay()`.
    private var liveEnglishOut = ""
    private var liveOtherOut = ""
    /// Transcript deltas received since the last "completed" event. The completed event
    /// repeats the deltas' text, so it is only used when no deltas arrived for that chunk.
    private var transcriptDeltasSinceFinal = 0

    private var mic: MicrophoneCapture?
    private var sysAudio: SystemAudioCapture?
    private var mixer: AudioMixer?

    /// Fans captured audio out to the live sockets from the capture threads. Also owns the
    /// bytes-sent / last-audio counters, so audio callbacks never touch main-actor state.
    private let audioRouter = AudioRouter()

    // Per-stream reconnect state (see "Session wiring").
    private var generation: [StreamKind: Int] = [:]
    private var reconnectAttempts: [StreamKind: Int] = [:]
    private var reconnectWork: [StreamKind: DispatchWorkItem] = [:]
    private var connectedAt: [StreamKind: Date] = [:]
    private static let maxReconnectAttempts = 6

    /// The non-English language for the running session, fixed at Start.
    private var sessionOtherLanguage = "pt"

    private var flushWork: DispatchWorkItem?
    private var lastFlushAt: Date?

    /// When the current live row's first and latest text arrived. Used for the row's
    /// timestamp and to pick the audio window for the "You / Them" label.
    private var liveStartedAt: Date?
    private var liveLastDeltaAt: Date?

    /// Audio source of the running (or last) session. Speaker labels need "Both".
    private var sessionSource: AudioSource = .both
    private let speakerMeter = SpeakerActivityMeter()

    /// Markdown autosave of the transcript (see TranscriptArchive).
    let archive = TranscriptArchive()

    private var permissionPollTimer: Timer?

    init() {
        loadConfig()
        refreshPermissions()
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshPermissions() }
        }
    }

    func refreshPermissions() {
        // Only assign when changed — @Published fires objectWillChange on every assignment
        // even if the value is identical, which would re-run ContentView.body every 2s for
        // no reason.
        let mic = Permissions.microphone()
        if mic != micPermission { micPermission = mic }
        let screen = Permissions.screenRecording()
        if screen != screenPermission { screenPermission = screen }
    }

    // MARK: - Config

    func loadConfig() {
        switch AppConfig.load() {
        case .loaded(let cfg, let source):
            config = cfg
            configLoaded = true
            configIssue = nil
            apiKeySource = source
            let initialCode = (cfg.otherLanguage?.isEmpty == false) ? cfg.otherLanguage! : "pt"
            selectedOtherLanguage = initialCode
            applyEffectiveSettings(config: cfg)

        case .notFound(let searched, let parseErrors):
            configLoaded = false
            apiKeySource = .none
            applyEffectiveSettings(config: nil)
            var msg = "No OpenAI API key found.\n\n"
            msg += "Easiest fix: open Settings (⌘ ,) and paste your API key.\n"
            msg += "Alternatives: set OPENAI_API_KEY env var, or create config.json with {\"apiKey\": \"sk-…\"} at one of:\n"
            for p in searched { msg += "  • \(p)\n" }
            if !parseErrors.isEmpty {
                msg += "\nFiles that exist but failed to parse:\n"
                for (path, err) in parseErrors {
                    msg += "  • \(path)\n    \(err)\n"
                }
            }
            configIssue = msg
        }
    }

    /// Resolve the effective value of each editable setting with precedence:
    /// UserDefaults override (if set) → config.json (AppConfig) → hardcoded default.
    /// Runs with `isApplyingEffectiveSettings` set so this resolution is not itself
    /// written back to UserDefaults.
    private func applyEffectiveSettings(config: AppConfig?) {
        isApplyingEffectiveSettings = true
        defer { isApplyingEffectiveSettings = false }

        segmentSilenceMs   = max(Self.minMidSentenceWaitMs,
                                 SettingsStore.segmentSilenceMs ?? config?.resolvedSegmentSilenceMs ?? 1500)
        sentenceFlushMs    = SettingsStore.sentenceFlushMs    ?? config?.resolvedSentenceFlushMs    ?? 700
        detectSourceLanguage = SettingsStore.detectSourceLanguage ?? config?.resolvedDetectSourceLanguage ?? true
        transcriptionModel = SettingsStore.transcriptionModel ?? config?.resolvedTranscriptionModel ?? "gpt-realtime-whisper"
        transcriptionDelay = SettingsStore.transcriptionDelay ?? config?.resolvedTranscriptionDelay ?? "low"
    }

    // MARK: - Lifecycle

    func start() {
        guard let config else {
            setStatus(configIssue ?? "Missing config", isError: true)
            return
        }
        guard !isRunning else { return }

        refreshPermissions()

        // Keep the existing history: Start resumes the transcript, only Clear wipes it.
        // Commit anything still sitting in the live pane from the previous session first.
        flushWork?.cancel(); flushWork = nil
        flushLive()
        resetLiveRow()
        liveStartedAt = nil
        liveLastDeltaAt = nil

        // Reset both the raw accumulators and their published mirrors so a fresh session
        // starts from zero in the status bar.
        audioRouter.removeAll()
        audioRouter.resetCounters()
        rawEnglishDeltasReceived = 0
        rawOtherDeltasReceived = 0
        rawEventCounts = [:]
        rawTranscriptionEventCounts = [:]
        rawTranscriptionCharsReceived = 0
        diagnostics.audioBytesSent = 0
        diagnostics.lastAudioAt = nil
        diagnostics.englishDeltasReceived = 0
        diagnostics.otherDeltasReceived = 0
        diagnostics.eventCounts = [:]
        diagnostics.transcriptionEventCounts = [:]
        diagnostics.transcriptionCharsReceived = 0
        diagnostics.transcriptionStatus = "off"
        startDiagnosticsTimer()

        let lang = selectedOtherLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        sessionOtherLanguage = lang.isEmpty ? "pt" : lang
        cancelAllReconnects()

        sessionSource = selectedSource
        speakerMeter.reset()

        isRunning = true
        setStatus("Connecting…", isError: false)

        // Two translation sessions, plus the optional source-language transcription
        // session whose only job is to tell us which language the speaker actually used.
        attach(.english, config: config)
        attach(.other, config: config)
        if detectSourceLanguage {
            attach(.transcription, config: config)
        }

        switch selectedSource {
        case .microphone:
            startMicrophone(mixer: nil)
        case .systemAudio:
            startSystemAudio(mixer: nil)
        case .both:
            let m = AudioMixer()
            m.meter = speakerMeter
            m.onMixedPCM16 = { [router = audioRouter] data in router.send(data) }
            m.start()
            self.mixer = m
            startMicrophone(mixer: m)
            startSystemAudio(mixer: m)
        }
    }

    func stop() {
        // Flip isRunning first so the disconnect events below are not mistaken for drops
        // and do not trigger reconnects.
        let wasRunning = isRunning
        isRunning = false
        cancelAllReconnects()

        mic?.stop()
        mic = nil
        if let s = sysAudio {
            Task { await s.stop() }
        }
        sysAudio = nil
        mixer?.stop()
        mixer = nil

        // Detach from the audio path BEFORE tearing the sockets down (AudioRouter contract).
        audioRouter.removeAll()
        englishClient?.disconnect();       englishClient = nil
        otherClient?.disconnect();         otherClient = nil
        transcriptionClient?.disconnect(); transcriptionClient = nil

        // The translation sockets get ~0.4 s to flush their last deltas after
        // `session.close`, and their generation stays current so those deltas still land.
        // Commit the live pane once they have had the chance to arrive.
        if wasRunning {
            flushWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in self?.flushLive() }
            }
            flushWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(600), execute: work)
        } else {
            flushLive()
        }

        // Final flush of the diagnostic accumulators so the status bar reflects the true
        // totals after the last audio frame, then stop the coalescing timer.
        publishDiagnostics()
        stopDiagnosticsTimer()

        setStatus("Stopped", isError: false)
    }

    func clearTranscript() {
        transcript.pairs = []
        refreshHasPairs()
        resetLiveRow()
        transcriptDeltasSinceFinal = 0
        flushWork?.cancel(); flushWork = nil
        lastFlushAt = nil
        liveStartedAt = nil
        liveLastDeltaAt = nil
        archive.startNewFile()
    }

    // MARK: - Session wiring
    //
    // Each stream has a generation number. Every callback captures the generation it was
    // created under and is dropped if that is no longer current. Retiring a stream (on a
    // drop, before reconnecting) bumps its generation, so the dead socket's trailing
    // .failed / .disconnected / delta events cannot touch state or trigger a second
    // reconnect. `stop()` deliberately does NOT bump generations, so the final deltas a
    // translation socket flushes after `session.close` still reach the live pane.

    private func isCurrent(_ kind: StreamKind, _ gen: Int) -> Bool {
        generation[kind, default: 0] == gen
    }

    private func attach(_ kind: StreamKind, config: AppConfig) {
        generation[kind, default: 0] += 1
        let gen = generation[kind, default: 0]
        let sink: AudioSink
        switch kind {
        case .english:
            let c = makeTranslationClient(config: config, kind: kind, target: "en", gen: gen)
            englishClient = c
            c.connect()
            sink = c
        case .other:
            let c = makeTranslationClient(config: config, kind: kind, target: sessionOtherLanguage, gen: gen)
            otherClient = c
            c.connect()
            sink = c
        case .transcription:
            let c = makeTranscriptionClient(config: config, gen: gen)
            transcriptionClient = c
            c.connect()
            sink = c
        }
        // Only after the socket exists (AudioRouter contract).
        audioRouter.setSink(sink, for: kind.rawValue)
    }

    /// Retire a stream's current client: bump its generation, unplug it from the audio
    /// path, and close it.
    private func retire(_ kind: StreamKind) {
        generation[kind, default: 0] += 1
        audioRouter.setSink(nil, for: kind.rawValue)
        connectedAt[kind] = nil
        switch kind {
        case .english:       englishClient?.disconnect();       englishClient = nil
        case .other:         otherClient?.disconnect();         otherClient = nil
        case .transcription: transcriptionClient?.disconnect(); transcriptionClient = nil
        }
    }

    /// A stream dropped while running. Reconnect it alone with exponential backoff; the
    /// other streams and audio capture keep going. Too many consecutive failures on a
    /// translation stream stops the session; on the transcription stream it just turns
    /// source-language highlighting off.
    private func handleDrop(_ kind: StreamKind, reason: String) {
        guard isRunning, reconnectWork[kind] == nil else { return }

        // A connection that stayed up a while (e.g. the server's session time limit) is a
        // fresh incident, not part of a failure streak.
        if let up = connectedAt[kind], Date().timeIntervalSince(up) > 30 {
            reconnectAttempts[kind] = 0
        }
        retire(kind)

        let attempt = reconnectAttempts[kind, default: 0] + 1
        reconnectAttempts[kind] = attempt
        guard attempt <= Self.maxReconnectAttempts else {
            if kind == .transcription {
                diagnostics.transcriptionStatus = "failed: \(reason)"
                return
            }
            stop()
            setStatus("Connection lost (\(kind.label)): \(reason)", isError: true)
            return
        }

        let delay = min(pow(2.0, Double(attempt - 1)), 16.0)   // 1, 2, 4, 8, 16, 16 s
        NSLog("[LanguageTranscriber] %{public}@ stream dropped (%{public}@); reconnect %d in %.0fs",
              kind.label, reason, attempt, delay)
        if kind == .transcription {
            diagnostics.transcriptionStatus = "reconnecting"
        } else {
            setStatus("Reconnecting \(kind.label)… (\(reason))", isError: true)
        }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reconnectWork[kind] = nil
                guard self.isRunning, let config = self.config else { return }
                self.attach(kind, config: config)
            }
        }
        reconnectWork[kind] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelAllReconnects() {
        for (_, w) in reconnectWork { w.cancel() }
        reconnectWork = [:]
        reconnectAttempts = [:]
        connectedAt = [:]
    }

    private func makeTranslationClient(config: AppConfig, kind: StreamKind,
                                       target: String, gen: Int) -> RealtimeClient {
        let c = RealtimeClient(apiKey: config.apiKey,
                               model: config.resolvedModel,
                               targetLanguage: target)
        let isEnglish = (kind == .english)
        c.onState = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(kind, gen) else { return }
                self.handleTranslationState(state, kind: kind)
            }
        }
        c.onTargetDelta = { [weak self] delta in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(kind, gen) else { return }
                self.handleTargetDelta(delta, isEnglish: isEnglish)
            }
        }
        c.onError = { [weak self] err in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.isCurrent(kind, gen) else { return }
                self.setStatus(err, isError: true)
            }
        }
        if isEnglish {
            c.onAnyEvent = { [weak self] type in
                Task { @MainActor [weak self] in self?.rawEventCounts[type, default: 0] += 1 }
            }
        }
        return c
    }

    private func handleTranslationState(_ state: RealtimeClient.ConnectionState, kind: StreamKind) {
        guard isRunning else { return }
        switch state {
        case .connecting:
            break
        case .connected:
            connectedAt[kind] = Date()
            // "Listening" once every translation stream is up and none is mid-reconnect.
            let up = [StreamKind.english, .other].allSatisfy {
                connectedAt[$0] != nil && reconnectWork[$0] == nil
            }
            if up { setStatus("Listening", isError: false) }
        case .disconnected:
            // We only disconnect on purpose after isRunning is false (or after retiring,
            // which bumps the generation), so a disconnect here came from the server.
            handleDrop(kind, reason: "closed by server")
        case .failed(let msg):
            handleDrop(kind, reason: msg)
        }
    }

    private func makeTranscriptionClient(config: AppConfig, gen: Int) -> TranscriptionClient {
        let kind = StreamKind.transcription
        let tc = TranscriptionClient(apiKey: config.apiKey,
                                     model: transcriptionModel,
                                     delay: transcriptionDelay)
        tc.onState = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(kind, gen) else { return }
                switch state {
                case .connecting:
                    self.diagnostics.transcriptionStatus = "connecting"
                case .connected:
                    self.connectedAt[kind] = Date()
                    self.diagnostics.transcriptionStatus = "connected"
                case .disconnected:
                    if self.isRunning {
                        self.handleDrop(kind, reason: "closed by server")
                    } else {
                        self.diagnostics.transcriptionStatus = "off"
                    }
                case .failed(let m):
                    if self.isRunning {
                        self.handleDrop(kind, reason: m)
                    } else {
                        self.diagnostics.transcriptionStatus = "failed: \(m)"
                    }
                }
            }
        }
        tc.onPartialTranscript = { [weak self] delta in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(kind, gen) else { return }
                self.rawTranscriptionCharsReceived &+= delta.count
                self.transcriptDeltasSinceFinal += 1
                self.handleTranscriptText(delta)
            }
        }
        tc.onFinalTranscript = { [weak self] text in
            Task { @MainActor [weak self] in
                // Accumulator gets the final text too (covers the case where deltas
                // dropped and the completed event is the first time we see anything).
                guard let self, self.isCurrent(kind, gen) else { return }
                if self.transcriptDeltasSinceFinal == 0 {
                    self.rawTranscriptionCharsReceived &+= text.count
                    self.handleTranscriptText(" " + text)
                }
                self.transcriptDeltasSinceFinal = 0
            }
        }
        tc.onError = { [weak self] err in
            // %{public}@ keeps the message readable in `log show`; the default %@
            // gets redacted as <private> on macOS.
            NSLog("[LanguageTranscriber] transcription error: %{public}@", err)
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.isCurrent(kind, gen) else { return }
                self.setStatus("Transcription: \(err)", isError: true)
            }
        }
        tc.onAnyEvent = { [weak self] type in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(kind, gen) else { return }
                self.rawTranscriptionEventCounts[type, default: 0] += 1
            }
        }
        return tc
    }

    // MARK: - Audio capture
    //
    // Capture callbacks run on audio / ScreenCaptureKit / mixer threads. They talk only to
    // the mixer (captured directly) or the lock-protected AudioRouter, never to view-model
    // state, which is main-actor only.

    private func startMicrophone(mixer: AudioMixer?) {
        let m = MicrophoneCapture()
        if let mixer {
            m.onAudio = { [weak mixer] data in mixer?.feedMic(data) }
        } else {
            m.onAudio = { [router = audioRouter] data in router.send(data) }
        }
        m.onError = { [weak self] err in
            Task { @MainActor [weak self] in self?.setStatus(err, isError: true) }
        }
        m.start()
        self.mic = m
    }

    private func startSystemAudio(mixer: AudioMixer?) {
        let s = SystemAudioCapture()
        if let mixer {
            s.onAudio = { [weak mixer] data in mixer?.feedSystem(data) }
        } else {
            s.onAudio = { [router = audioRouter] data in router.send(data) }
        }
        s.onError = { [weak self] err in
            Task { @MainActor [weak self] in self?.setStatus(err, isError: true) }
        }
        self.sysAudio = s
        Task { await s.start() }
    }

    // MARK: - Delta handling

    private func handleTargetDelta(_ delta: String, isEnglish: Bool) {
        let now = Date()
        if liveStartedAt == nil { liveStartedAt = now }
        liveLastDeltaAt = now
        // liveEnglish / liveOther are @Published and update IMMEDIATELY — no coalescing,
        // so the live transcript has zero added latency. Only the delta COUNTERS (status
        // bar diagnostics) are accumulated into plain storage and published at ~4 Hz.
        if isEnglish {
            rawEnglishDeltasReceived += 1
            liveEnglishOut += delta
        } else {
            rawOtherDeltasReceived += 1
            liveOtherOut += delta
        }
        updateLiveDisplay()
        scheduleFlush()
    }

    /// Lowest allowed wait when the text stops mid-sentence. The translation model routinely
    /// pauses 0.6-0.8 s inside a sentence, so anything shorter cuts sentences in half.
    static let minMidSentenceWaitMs = 1500

    private func scheduleFlush() {
        flushWork?.cancel()
        // Sentence-aware debounce. A row is saved after the short "sentence break" wait only
        // when BOTH columns have text and BOTH end on sentence punctuation. Otherwise (one
        // side still empty because its stream lags, or either side stopped mid-sentence) we
        // wait the longer "mid-sentence" window, so a row is never cut mid-sentence by a
        // normal pause in one stream.
        let en = liveText.english
        let other = liveText.other
        let atSentenceEnd = !en.isEmpty && !other.isEmpty && endsSentence(en) && endsSentence(other)
        // Read the live, UserDefaults-aware settings so timing edits apply without restarting.
        let ms = atSentenceEnd
            ? sentenceFlushMs
            : max(segmentSilenceMs, Self.minMidSentenceWaitMs)
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in self?.flushLive() }
        }
        flushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: work)
    }

    /// True when the trimmed text ends on a sentence terminator. Covers Latin (. ! ? …),
    /// CJK (。！？), and Devanagari (।) so it works across the supported languages.
    private func endsSentence(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last else {
            return false
        }
        return ".!?…。！？।".contains(last)
    }

    private func flushLive() {
        let enOut = liveEnglishOut.trimmingCharacters(in: .whitespacesAndNewlines)
        let otherOut = liveOtherOut.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = liveTranscription.trimmingCharacters(in: .whitespacesAndNewlines)
        let startedAt = liveStartedAt ?? Date()
        let lastDeltaAt = liveLastDeltaAt ?? startedAt
        liveStartedAt = nil
        liveLastDeltaAt = nil
        defer { resetLiveRow() }
        guard hasWords(enOut) || hasWords(otherOut) else { return }

        let original = resolveOriginal(englishOut: enOut, otherOut: otherOut, source: source)
        var (en, other) = cells(englishOut: enOut, otherOut: otherOut, source: source, original: original)
        // A cell that is only punctuation (a stray "." from a stream) counts as empty.
        if !hasWords(en) { en = "" }
        if !hasWords(other) { other = "" }
        guard !en.isEmpty || !other.isEmpty else { return }

        // Light dedup: drop near-identical paragraphs landing within ~6 s. Catches the
        // common case of speaker bleed (Both mode without headphones) producing two
        // transcripts of the same utterance.
        if isDuplicateOfRecent(en: en, other: other) { return }

        transcript.pairs.append(UtterancePair(
            id: UUID().uuidString,
            english: en,
            other: other,
            originalLanguage: original,
            startedAt: startedAt,
            otherLanguage: sessionOtherLanguage,
            speaker: speakerLabel(firstDeltaAt: startedAt, lastDeltaAt: lastDeltaAt),
            source: source
        ))
        refreshHasPairs()
        archive.save(transcript.pairs)
        lastFlushAt = Date()
    }

    private func resetLiveRow() {
        liveEnglishOut = ""
        liveOtherOut = ""
        liveTranscription = ""
        updateLiveDisplay()
    }

    // MARK: - Spoken-language text
    //
    // The translation model returns nothing, or only part of it, when the speaker already
    // uses the target language (English speech on the English stream, for example). So the
    // spoken-language cell comes from the source transcript (the third stream) whenever the
    // translation stream's own pass-through is missing or clearly shorter.

    private func cells(englishOut: String, otherOut: String, source: String,
                       original: OriginalLanguage) -> (english: String, other: String) {
        switch original {
        case .english: return (spokenText(passthrough: englishOut, source: source), otherOut)
        case .other:   return (englishOut, spokenText(passthrough: otherOut, source: source))
        case .unknown: return (englishOut, otherOut)
        }
    }

    /// Which language was spoken in this row.
    ///
    /// First check which stream did the translating. It lines up with the row exactly,
    /// unlike the transcript, which arrives in ~2 s chunks. The stream for the language being
    /// spoken returns nothing or a partial echo, while the other stream returns a full
    /// translation, so when one side is clearly longer, the OTHER language was spoken.
    /// When the two are similar (full echo, or a third language), fall back to detecting
    /// the language of the transcript.
    private func resolveOriginal(englishOut: String, otherOut: String, source: String) -> OriginalLanguage {
        let enLen = Double(letterCount(englishOut))
        // Scale scripts that pack more meaning per character, so a full translation in
        // either direction comes out about the same length.
        let otherLen = Double(letterCount(otherOut)) * scriptDensity(sessionOtherLanguage)
        let skew = 2.5
        let minLen = 8.0
        if enLen >= minLen, enLen >= skew * otherLen { return .other }
        if otherLen >= minLen, otherLen >= skew * enLen { return .english }
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? .unknown : classifySourceLanguage(s)
    }

    private func scriptDensity(_ code: String) -> Double {
        switch baseLanguage(code) {
        case "zh", "ja": return 3.0
        case "ko":       return 2.0
        default:         return 1.0
        }
    }

    private func letterCount(_ text: String) -> Int {
        text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
    }

    private func hasWords(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    private func spokenText(passthrough: String, source: String) -> String {
        let p = passthrough.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return p }
        // Characters, not words, so it also works for scripts without spaces (zh, ja, th).
        let pLen = p.filter { !$0.isWhitespace }.count
        let sLen = s.filter { !$0.isWhitespace }.count
        return Double(pLen) < 0.6 * Double(sLen) ? s : p
    }

    /// Recompute what the live pane shows from the raw buffers and the transcript.
    private func updateLiveDisplay() {
        let source = liveTranscription.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = resolveOriginal(englishOut: liveEnglishOut, otherOut: liveOtherOut, source: source)
        let (en, other) = cells(englishOut: liveEnglishOut, otherOut: liveOtherOut,
                                source: source, original: original)
        // Only assign on change: an unchanged @Published assignment still re-renders.
        if liveText.english != en { liveText.english = en }
        if liveText.other != other { liveText.other = other }
        if liveText.original != original { liveText.original = original }
    }

    /// Route source-transcript text. Transcription arrives in ~2 s chunks, so the tail of
    /// an utterance can land just after its row was saved; text arriving within 1.2 s of a
    /// save, before anything new has started, goes to that saved row instead of starting
    /// the next one.
    private func handleTranscriptText(_ text: String) {
        if liveEnglishOut.isEmpty, liveOtherOut.isEmpty, liveTranscription.isEmpty,
           let last = lastFlushAt, Date().timeIntervalSince(last) < 1.2,
           let index = transcript.pairs.indices.last {
            let old = transcript.pairs[index]
            let oldSource = old.source.trimmingCharacters(in: .whitespacesAndNewlines)
            let newSource = (old.source + text).trimmingCharacters(in: .whitespacesAndNewlines)
            var english = old.english
            var other = old.other
            // Extend the spoken cell only if it was filled from the transcript.
            switch old.originalLanguage {
            case .english where old.english == oldSource: english = newSource
            case .other where old.other == oldSource:     other = newSource
            default: break
            }
            // New id: the history list detects changes by the last row's id.
            transcript.pairs[index] = UtterancePair(
                id: UUID().uuidString, english: english, other: other,
                originalLanguage: old.originalLanguage, startedAt: old.startedAt,
                otherLanguage: old.otherLanguage, speaker: old.speaker, source: newSource)
            archive.save(transcript.pairs)
            return
        }
        liveTranscription += text
        updateLiveDisplay()
    }

    /// "You" / "Them" for a row, from mic vs. system-audio activity. Only in Both mode.
    /// Translated text trails the speech that produced it: the first words show up about
    /// 1.5-2.5 s after speaking starts and the last about 1 s after it stops, so the audio
    /// window is shifted back by those amounts.
    private func speakerLabel(firstDeltaAt: Date, lastDeltaAt: Date) -> SpeakerLabel? {
        guard sessionSource == .both else { return nil }
        let from = firstDeltaAt.addingTimeInterval(-2.5)
        let to = max(lastDeltaAt.addingTimeInterval(-0.8), firstDeltaAt.addingTimeInterval(-1.5))
        return speakerMeter.attribution(from: from, to: to)
    }

    // MARK: - Export

    /// Markdown for the saved rows (the live row is committed on Stop).
    func markdownForExport() -> String {
        TranscriptMarkdown.render(transcript.pairs)
    }

    var suggestedExportFileName: String {
        TranscriptMarkdown.suggestedFileName(for: transcript.pairs)
    }

    /// Detect the dominant language of the source-language transcript via Apple's
    /// `NLLanguageRecognizer`. Map English → `.english`, the picked other language → `.other`,
    /// anything else (including empty/too-short transcripts) → `.unknown`.
    private func classifySourceLanguage(_ text: String) -> OriginalLanguage {
        guard text.count >= 5 else { return .unknown }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let lang = recognizer.dominantLanguage else { return .unknown }
        // NLLanguage codes can carry a script suffix (Chinese comes back as "zh-Hans" /
        // "zh-Hant"), so compare only the base language against the picked ISO 639-1 code.
        let code = baseLanguage(lang.rawValue)
        if code == "en" { return .english }
        if code == baseLanguage(sessionOtherLanguage) { return .other }
        return .unknown
    }

    private func baseLanguage(_ code: String) -> String {
        String(code.split(separator: "-").first ?? Substring(code)).lowercased()
    }

    private func isDuplicateOfRecent(en: String, other: String) -> Bool {
        guard let lastFlushAt, Date().timeIntervalSince(lastFlushAt) < 6.0 else { return false }
        // Only dedup substantial utterances. Short ones ("Yes.", "Okay", "Right") are
        // legitimately repeated in real conversation, and with sentence-aware flushing
        // producing shorter paragraphs, deduping them would silently eat real speech.
        // Echo bleed (the case this guards against) is almost always full sentences.
        let enWords = normalizeForCompare(en).count
        let otherWords = normalizeForCompare(other).count
        guard enWords >= 4 || otherWords >= 4 else { return false }
        for p in transcript.pairs.suffix(3) {
            if enWords >= 4 && jaccardSimilarity(en, p.english) >= 0.82 { return true }
            if otherWords >= 4 && jaccardSimilarity(other, p.other) >= 0.82 { return true }
        }
        return false
    }

    private func jaccardSimilarity(_ a: String, _ b: String) -> Double {
        let setA = normalizeForCompare(a)
        let setB = normalizeForCompare(b)
        guard !setA.isEmpty, !setB.isEmpty else { return 0 }
        let intersection = setA.intersection(setB).count
        let union = setA.union(setB).count
        return Double(intersection) / Double(union)
    }

    private func normalizeForCompare(_ text: String) -> Set<String> {
        let lower = text.lowercased()
        let scalars = lower.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == " "
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
        return Set(cleaned.split(separator: " ", omittingEmptySubsequences: true).map(String.init))
    }

    // MARK: - Diagnostics coalescing

    /// Start the ~4 Hz timer that flushes raw diagnostic counters into their @Published
    /// mirrors. Idempotent: tears down any existing timer first.
    private func startDiagnosticsTimer() {
        diagnosticsTimer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.publishDiagnostics() }
        }
        diagnosticsTimer = t
    }

    private func stopDiagnosticsTimer() {
        diagnosticsTimer?.invalidate()
        diagnosticsTimer = nil
    }

    /// Copy raw accumulators into the @Published mirrors, but only assign properties whose
    /// value actually changed — an unchanged @Published assignment still fires objectWillChange,
    /// so guarding keeps the UI from invalidating when nothing moved.
    private func publishDiagnostics() {
        let audio = audioRouter.snapshot()
        if diagnostics.audioBytesSent != audio.bytesSent { diagnostics.audioBytesSent = audio.bytesSent }
        if diagnostics.lastAudioAt != audio.lastAudioAt { diagnostics.lastAudioAt = audio.lastAudioAt }
        if diagnostics.englishDeltasReceived != rawEnglishDeltasReceived { diagnostics.englishDeltasReceived = rawEnglishDeltasReceived }
        if diagnostics.otherDeltasReceived != rawOtherDeltasReceived { diagnostics.otherDeltasReceived = rawOtherDeltasReceived }
        if diagnostics.eventCounts != rawEventCounts { diagnostics.eventCounts = rawEventCounts }
        if diagnostics.transcriptionEventCounts != rawTranscriptionEventCounts { diagnostics.transcriptionEventCounts = rawTranscriptionEventCounts }
        if diagnostics.transcriptionCharsReceived != rawTranscriptionCharsReceived { diagnostics.transcriptionCharsReceived = rawTranscriptionCharsReceived }
    }

    // MARK: - Status

    private func setStatus(_ text: String, isError: Bool) {
        statusText = text
        statusIsError = isError
    }
}
