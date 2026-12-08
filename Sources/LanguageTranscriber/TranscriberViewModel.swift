import Foundation
import SwiftUI
import Combine
import NaturalLanguage

/// The realtime sockets a session runs. Each reconnects independently. The English stream
/// also carries the source-language transcript (see `makeTranslationClient`).
enum StreamKind: String {
    case english, other
    var label: String {
        switch self {
        case .english: return "English stream"
        case .other:   return "translation stream"
        }
    }
}

/// State of the source-language transcript, which rides on the English socket.
enum SourceTranscriptStatus: String {
    case off, connecting, connected, reconnecting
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
    @Published var transcriptionStatus: SourceTranscriptStatus = .off
    @Published var transcriptionCharsReceived: Int = 0
}

/// Finalized utterance pairs. Observed ONLY by `HistoryContainerView`.
@MainActor
final class TranscriptStore: ObservableObject {
    /// Single ordered list of finalized utterance pairs. Each pair carries both translations
    /// of the same audio segment so the EN and OTHER columns are always row-aligned.
    @Published private(set) var pairs: [UtterancePair] = []
    /// Bumped on every change, so the equatable history list compares one number instead
    /// of the whole array. Only the methods below mutate `pairs`, so it can't be missed.
    @Published private(set) var revision = 0

    func append(_ pair: UtterancePair) {
        pairs.append(pair)
        revision += 1
    }

    /// Change one row in place. Returns false if the row is gone (cleared).
    @discardableResult
    func update(id: String, _ change: (inout UtterancePair) -> Void) -> Bool {
        guard let i = pairs.firstIndex(where: { $0.id == id }) else { return false }
        change(&pairs[i])
        revision += 1
        return true
    }

    func removeAll() {
        pairs = []
        revision += 1
    }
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

    /// The non-English column. Changing it while running switches the live session (see
    /// `switchSessionLanguage`).
    @Published var selectedOtherLanguage: String = Defaults.otherLanguage {
        didSet {
            if !isApplyingEffectiveSettings { SettingsStore.otherLanguage = selectedOtherLanguage }
            if isRunning, selectedOtherLanguage != sessionOtherLanguage {
                switchSessionLanguage(to: selectedOtherLanguage)
            }
        }
    }

    /// Set when the source transcript keeps coming back in a language that is neither
    /// English nor the selected one. Drives the "Sounds like Spanish. Switch?" banner.
    @Published var languageSuggestion: Language?
    let availableLanguages: [Language] = Languages.common

    // MARK: - User-editable settings (persisted to UserDefaults)
    //
    // Effective-value precedence is resolved once in `loadConfig()`: UserDefaults override
    // (if the user has set one) → config.json (AppConfig) → hardcoded default. After that,
    // every change here writes straight back to UserDefaults via `didSet`.
    //
    // The two timing values are read LIVE in `scheduleFlush()`, so edits apply without
    // restarting a session. `detectSourceLanguage` and `transcriptionModel` are read at
    // `start()`, so they apply on the next Start.

    /// While true, didSet observers skip writing to UserDefaults. Set during the initial
    /// `applyEffectiveSettings()` so resolving the effective value (which may come from
    /// config.json) doesn't accidentally persist it as a user override.
    private var isApplyingEffectiveSettings = false

    @Published var segmentSilenceMs: Int = Defaults.segmentSilenceMs {
        didSet { if !isApplyingEffectiveSettings { SettingsStore.segmentSilenceMs = segmentSilenceMs } }
    }
    @Published var sentenceFlushMs: Int = Defaults.sentenceFlushMs {
        didSet { if !isApplyingEffectiveSettings { SettingsStore.sentenceFlushMs = sentenceFlushMs } }
    }
    @Published var detectSourceLanguage: Bool = true {
        didSet { if !isApplyingEffectiveSettings { SettingsStore.detectSourceLanguage = detectSourceLanguage } }
    }
    @Published var transcriptionModel: String = Defaults.transcriptionModel {
        didSet { if !isApplyingEffectiveSettings { SettingsStore.transcriptionModel = transcriptionModel } }
    }

    /// Available transcription models for the Settings picker (label, value).
    static let transcriptionModelOptions: [(label: String, value: String)] = [
        ("gpt-realtime-whisper", "gpt-realtime-whisper"),
        ("gpt-4o-transcribe", "gpt-4o-transcribe"),
        ("gpt-4o-mini-transcribe", "gpt-4o-mini-transcribe"),
        ("whisper-1", "whisper-1")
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
    // Live transcript text (`liveText`) is deliberately NOT coalesced: it updates
    // immediately per delta so there is zero added latency.
    private var rawEnglishDeltasReceived: Int = 0
    private var rawOtherDeltasReceived: Int = 0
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

    /// Source-language transcript for the current row, as timestamped deltas. It comes from
    /// the English socket's input transcription, so it shares a clock with the translations:
    /// it trails speech by ~0.3-0.5 s, ahead of the translations (~1.5-2 s). The timestamps
    /// let `flushLive` hand the next utterance's opening words, which can arrive before this
    /// row is saved, to the next row.
    private struct SourceChunk { let at: Date; let text: String }
    private var liveSource: [SourceChunk] = []
    private var liveTranscription: String { liveSource.map(\.text).joined() }
    /// Raw translation text for the current row, as received. What the live pane shows
    /// (`liveText`) is derived from these plus the source transcript in `updateLiveDisplay()`.
    private var liveEnglishOut = ""
    private var liveOtherOut = ""
    /// Mismatch detection (see `trackLanguageMismatch`): the third language seen in recent
    /// rows, how many rows in a row it has won, and languages the user dismissed this session.
    private var mismatchCode: String?
    private var mismatchCount = 0
    private var dismissedSuggestions: Set<String> = []

    private var mic: MicrophoneCapture?
    private var sysAudio: SystemAudioCapture?
    private var mixer: AudioMixer?

    /// Fans captured audio out to the live sockets from the capture threads. Also owns the
    /// bytes-sent / last-audio counters, so audio callbacks never touch main-actor state.
    private let audioRouter = AudioRouter()
    private var recorder: SessionRecorder?

    // Per-stream reconnect state (see "Session wiring").
    private var generation: [StreamKind: Int] = [:]
    private var reconnectAttempts: [StreamKind: Int] = [:]
    private var reconnectWork: [StreamKind: DispatchWorkItem] = [:]
    private var connectedAt: [StreamKind: Date] = [:]
    private static let maxReconnectAttempts = 6

    /// The non-English language for the running session: set at Start, changed by a
    /// mid-session switch.
    private var sessionOtherLanguage = Defaults.otherLanguage
    /// The last mid-session switch. Translations trail speech by ~2 s, so a row that
    /// started before the switch (or within the grace window after it) is still in the old
    /// language and keeps the old label.
    private var languageSwitch: (from: String, at: Date)?
    private static let languageSwitchGraceSec = 2.0
    /// Source-transcript settings, fixed at Start so a reconnect mid-session uses the same
    /// ones even if Settings changed.
    private var sessionTranscribe = true
    private var sessionTranscriptionModel = Defaults.transcriptionModel

    private var flushWork: DispatchWorkItem?
    /// Fires `transcriptionResetQuietSec` after the last source delta (see handleSourceDelta).
    private var transcriptionResetWork: DispatchWorkItem?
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

    // MARK: - Learning mode (word highlights)

    /// Color matching key words in both columns. Each finished row costs one small
    /// chat-model request while this is on.
    @Published var highlightWords: Bool = SettingsStore.highlightWords {
        didSet {
            guard highlightWords != oldValue else { return }
            SettingsStore.highlightWords = highlightWords
            if highlightWords {
                backfillHighlights()
            } else {
                // Drop what hasn't been sent, so switching back on asks for those rows again.
                for item in highlightQueue { highlightRequested.remove(item.pair.id) }
                highlightQueue.removeAll()
            }
        }
    }
    private var highlighter: WordHighlighter?
    /// Rows already requested, so a backfill never asks twice for the same row.
    private var highlightRequested: Set<String> = []
    /// Rows waiting for a request slot, oldest first, with how many times each was tried.
    private var highlightQueue: [(pair: UtterancePair, attempt: Int)] = []
    private var highlightsInFlight = 0
    /// Rows older than this many back are not backfilled when the mode is switched on.
    private static let highlightBackfillRows = 40
    /// Concurrent requests. Switching the mode on mid-call queues up to 40 rows; firing them
    /// all at once trips the API's rate limit.
    private static let maxHighlightsInFlight = 3
    /// A rate-limited or failed request is retried this many times, after this delay.
    private static let highlightRetries = 1
    private static let highlightRetryDelaySec = 2.0

    private func requestHighlights(for pair: UtterancePair) {
        guard highlightWords, highlighter != nil,
              hasWords(pair.english), hasWords(pair.other),
              pair.highlights.isEmpty,
              highlightRequested.insert(pair.id).inserted else { return }
        highlightQueue.append((pair, 0))
        pumpHighlights()
    }

    private func pumpHighlights() {
        while highlightWords, let highlighter,
              highlightsInFlight < Self.maxHighlightsInFlight, !highlightQueue.isEmpty {
            let (pair, attempt) = highlightQueue.removeFirst()
            highlightsInFlight += 1
            let languageName = Languages.find(pair.otherLanguage).displayName
            Task { [weak self] in
                let result: Result<[WordPair], Error>
                do {
                    result = .success(try await highlighter.align(
                        english: pair.english, other: pair.other, otherLanguageName: languageName))
                } catch {
                    result = .failure(error)
                }
                await MainActor.run { self?.finishHighlight(pair, attempt: attempt, result: result) }
            }
        }
    }

    private func finishHighlight(_ pair: UtterancePair, attempt: Int, result: Result<[WordPair], Error>) {
        highlightsInFlight -= 1
        defer { pumpHighlights() }
        switch result {
        case .success(let words):
            guard !words.isEmpty else { return }
            if transcript.update(id: pair.id, { $0.highlights = words }) {
                archive.save(transcript.pairs)
            }
        case .failure(let error):
            NSLog("[LanguageTranscriber] highlight failed: %{public}@", "\(error)")
            recorder?.log(stream: "app", kind: "highlight_error", text: "\(error)")
            guard attempt < Self.highlightRetries, WordHighlighter.isRetryable(error) else {
                highlightRequested.remove(pair.id)   // a later backfill may try again
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.highlightRetryDelaySec) { [weak self] in
                guard let self, self.highlightRequested.contains(pair.id) else { return }
                self.highlightQueue.append((pair, attempt + 1))
                self.pumpHighlights()
            }
        }
    }

    private func backfillHighlights() {
        for pair in transcript.pairs.suffix(Self.highlightBackfillRows) {
            requestHighlights(for: pair)
        }
    }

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
            highlighter = WordHighlighter(apiKey: cfg.apiKey, model: SettingsStore.highlightModel)
            configLoaded = true
            configIssue = nil
            apiKeySource = source
            applyEffectiveSettings(config: cfg)

        case .notFound(let searched, let parseErrors):
            config = nil
            highlighter = nil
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
                                 SettingsStore.segmentSilenceMs ?? config?.resolvedSegmentSilenceMs ?? Defaults.segmentSilenceMs)
        sentenceFlushMs    = SettingsStore.sentenceFlushMs    ?? config?.resolvedSentenceFlushMs    ?? Defaults.sentenceFlushMs
        detectSourceLanguage = SettingsStore.detectSourceLanguage ?? config?.resolvedDetectSourceLanguage ?? true
        transcriptionModel = SettingsStore.transcriptionModel ?? config?.resolvedTranscriptionModel ?? Defaults.transcriptionModel
        // Last dropdown pick wins over config.json's otherLanguage, so the app reopens on it.
        let configLanguage = config?.otherLanguage.flatMap { $0.isEmpty ? nil : $0 }
        selectedOtherLanguage = SettingsStore.otherLanguage ?? configLanguage ?? Defaults.otherLanguage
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
        rawTranscriptionCharsReceived = 0
        diagnostics.audioBytesSent = 0
        diagnostics.lastAudioAt = nil
        diagnostics.englishDeltasReceived = 0
        diagnostics.otherDeltasReceived = 0
        diagnostics.transcriptionCharsReceived = 0
        startDiagnosticsTimer()

        let lang = selectedOtherLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        sessionOtherLanguage = lang.isEmpty ? Defaults.otherLanguage : lang
        languageSwitch = nil
        sessionTranscribe = detectSourceLanguage
        sessionTranscriptionModel = transcriptionModel
        diagnostics.transcriptionStatus = sessionTranscribe ? .connecting : .off
        cancelAllReconnects()
        resetMismatch()
        dismissedSuggestions = []

        sessionSource = selectedSource
        speakerMeter.reset()
        recorder = SessionRecorder()
        audioRouter.setRecorder(recorder)
        recorder?.log(stream: "app", kind: "start",
                      text: "source=\(selectedSource.rawValue) other=\(sessionOtherLanguage) mic=\(micPermission) screen=\(screenPermission)")

        isRunning = true
        setStatus("Connecting…", isError: false)

        // Two translation sessions. The English one also returns the source transcript.
        attach(.english, config: config)
        attach(.other, config: config)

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
        englishClient?.disconnect(); englishClient = nil
        otherClient?.disconnect();   otherClient = nil
        languageSuggestion = nil
        transcriptionResetWork?.cancel(); transcriptionResetWork = nil
        audioRouter.setRecorder(nil)
        let rec = recorder
        recorder = nil
        // Let the sockets' final flush land in the log first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { rec?.close() }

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
        // After Stop the sockets keep their generation so their final deltas still land
        // (see "Session wiring"). Once the user clears, those leftovers would start the new
        // transcript with a fragment, so cut them off.
        if !isRunning {
            generation[.english, default: 0] += 1
            generation[.other, default: 0] += 1
        }
        transcript.removeAll()
        refreshHasPairs()
        highlightQueue.removeAll()
        languageSwitch = nil
        resetLiveRow()
        flushWork?.cancel(); flushWork = nil
        lastFlushAt = nil
        liveStartedAt = nil
        liveLastDeltaAt = nil
        archive.startNewFile()
        highlightRequested.removeAll()
    }

    /// Called as the app quits: save the row in progress and finish the last autosave.
    func prepareForQuit() {
        if isRunning { stop() }
        flushWork?.cancel(); flushWork = nil
        flushLive()
        archive.flushPendingWrites()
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
        // Never orphan a live socket: an unclosed client keeps its server session open.
        switch kind {
        case .english: englishClient?.disconnect(); englishClient = nil
        case .other:   otherClient?.disconnect();   otherClient = nil
        }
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
        case .english: englishClient?.disconnect(); englishClient = nil
        case .other:   otherClient?.disconnect();   otherClient = nil
        }
    }

    /// A stream dropped while running. Reconnect it alone with exponential backoff; the
    /// other streams and audio capture keep going. Too many consecutive failures stops the
    /// session.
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
            stop()
            setStatus("Connection lost (\(kind.label)): \(reason)", isError: true)
            return
        }

        let delay = min(pow(2.0, Double(attempt - 1)), 16.0)   // 1, 2, 4, 8, 16, 16 s
        NSLog("[LanguageTranscriber] %{public}@ stream dropped (%{public}@); reconnect %d in %.0fs",
              kind.label, reason, attempt, delay)
        setStatus("Reconnecting \(kind.label)… (\(reason))", isError: true)
        if kind == .english, sessionTranscribe { diagnostics.transcriptionStatus = .reconnecting }
        // Cancelling the work item can't stop a Task it already queued, so the Task checks
        // the generation too: Stop then Start re-attaches (bumping it), which makes this
        // reconnect stale instead of opening a second socket.
        let scheduledGen = generation[kind, default: 0]
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(kind, scheduledGen) else { return }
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
        let isEnglish = (kind == .english)
        // The source transcript rides on the English socket: same audio, same clock as the
        // translations, so it lines up with the rows. (A separate transcription socket
        // arrived in late VAD chunks that missed their rows.)
        let transcribe = isEnglish && sessionTranscribe
        let c = RealtimeClient(apiKey: config.apiKey,
                               model: config.resolvedModel,
                               targetLanguage: target,
                               inputTranscriptionModel: transcribe ? sessionTranscriptionModel : nil)
        c.recorder = recorder
        c.recorderTag = isEnglish ? "en" : "other"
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
        if transcribe {
            c.onSourceDelta = { [weak self] delta in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrent(kind, gen) else { return }
                    self.rawTranscriptionCharsReceived &+= delta.count
                    self.handleSourceDelta(delta)
                }
            }
        }
        c.onError = { [weak self] err in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.isCurrent(kind, gen) else { return }
                self.setStatus(err, isError: true)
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
            if kind == .english {
                diagnostics.transcriptionStatus = sessionTranscribe ? .connected : .off
            }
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
        // liveText updates IMMEDIATELY, with no coalescing,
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

    /// Source text that arrives later than this before the row's last translation delta
    /// belongs to the next utterance. The row's own source trails its speech by ~0.4 s, while
    /// its last translated words trail it by ~1 s, so its own source is always earlier.
    private static let sourceCarryoverSec: TimeInterval = 0.3

    /// If source text arrives with no translation at all (both streams silent), save it as a
    /// row on its own after this long. Translations normally arrive within ~2 s and take over.
    private static let sourceOnlyFlushMs = 3500

    private func flushLive() {
        let enOut = liveEnglishOut.trimmingCharacters(in: .whitespacesAndNewlines)
        let otherOut = liveOtherOut.trimmingCharacters(in: .whitespacesAndNewlines)
        let (ownSource, carry) = splitSource(cutoff: liveLastDeltaAt?.addingTimeInterval(-Self.sourceCarryoverSec))
        let source = trimSource(ownSource)
        let startedAt = liveStartedAt ?? liveSource.first?.at ?? Date()
        let lastDeltaAt = liveLastDeltaAt ?? startedAt
        liveStartedAt = nil
        liveLastDeltaAt = nil
        defer {
            resetLiveRow(keepingSource: carry)
            if !carry.isEmpty { scheduleSourceOnlyFlush() }
        }
        guard hasWords(enOut) || hasWords(otherOut) || hasWords(source) else { return }
        // Before any early return below: a third-language row can come out with empty cells.
        trackLanguageMismatch(source)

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

        let rowLanguage: String
        if let sw = languageSwitch, startedAt < sw.at.addingTimeInterval(Self.languageSwitchGraceSec) {
            rowLanguage = sw.from
        } else {
            rowLanguage = sessionOtherLanguage
            languageSwitch = nil
        }
        let pair = UtterancePair(
            id: UUID().uuidString,
            english: en,
            other: other,
            originalLanguage: original,
            startedAt: startedAt,
            otherLanguage: rowLanguage,
            speaker: speakerLabel(firstDeltaAt: startedAt, lastDeltaAt: lastDeltaAt),
            source: source
        )
        transcript.append(pair)
        requestHighlights(for: pair)
        refreshHasPairs()
        archive.save(transcript.pairs)
        lastFlushAt = Date()
        recorder?.log(stream: "app", kind: "row",
                      text: "[\(original.rawValue)] EN=\(en) | OTHER=\(other) | SRC=\(source)")
    }

    /// Split the live source into this row's text and the chunks that belong to the next
    /// row (arrived after `cutoff`). Punctuation that opens the carried text (". How are")
    /// closes this row's sentence, so it stays here.
    private func splitSource(cutoff: Date?) -> (own: String, carry: [SourceChunk]) {
        guard let cutoff, let i = liveSource.firstIndex(where: { $0.at > cutoff }) else {
            return (liveTranscription, [])
        }
        var own = liveSource[..<i].map(\.text).joined()
        var carry = Array(liveSource[i...])
        let head = carry[0].text
        let lead = head.prefix { $0.isPunctuation || $0.isWhitespace }
        own += lead
        carry[0] = SourceChunk(at: carry[0].at, text: String(head.dropFirst(lead.count)))
        if !carry.contains(where: { hasWords($0.text) }) { return (own + carry.map(\.text).joined(), []) }
        return (own, carry)
    }

    /// Trim whitespace plus the stray terminator the transcript sometimes opens a row with
    /// (". How are you"). Opening ¿ / ¡ are part of the sentence and stay.
    private func trimSource(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(t.drop { ".,;:!?…".contains($0) || $0.isWhitespace })
    }

    private func resetLiveRow(keepingSource carry: [SourceChunk] = []) {
        liveEnglishOut = ""
        liveOtherOut = ""
        liveSource = carry
        updateLiveDisplay()
    }

    private func scheduleSourceOnlyFlush() {
        flushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in self?.flushLive() }
        }
        flushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Self.sourceOnlyFlushMs), execute: work)
    }

    // MARK: - Spoken-language text
    //
    // The translation model returns nothing, or only part of it, when the speaker already
    // uses the target language (English speech on the English stream, for example). So the
    // spoken-language cell comes from the source transcript (input transcription on the English stream) whenever the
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
    /// The source transcript decides when it's long enough to classify: it comes from the
    /// same socket as the translations, so it matches the row. Without it, fall back to which
    /// stream did the translating: the stream for the spoken language returns nothing or an
    /// echo, the other a full translation, so the clearly longer side is usually the
    /// translation. That guess fails when one stream echoes and the other stays silent
    /// (both sides then look like "one side has text"), which is why it's only the fallback.
    private func resolveOriginal(englishOut: String, otherOut: String, source: String) -> OriginalLanguage {
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let fromSource = classifySourceLanguage(s)
        if fromSource != .unknown { return fromSource }
        let enLen = Double(letterCount(englishOut))
        // Scale scripts that pack more meaning per character, so a full translation in
        // either direction comes out about the same length.
        let otherLen = Double(letterCount(otherOut)) * scriptDensity(sessionOtherLanguage)
        let skew = 2.5
        let minLen = 8.0
        if enLen >= minLen, enLen >= skew * otherLen { return .other }
        if otherLen >= minLen, otherLen >= skew * enLen { return .english }
        return .unknown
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
        let source = trimSource(liveTranscription)
        let original = resolveOriginal(englishOut: liveEnglishOut, otherOut: liveOtherOut, source: source)
        let (en, other) = cells(englishOut: liveEnglishOut, otherOut: liveOtherOut,
                                source: source, original: original)
        // Only assign on change: an unchanged @Published assignment still re-renders.
        if liveText.english != en { liveText.english = en }
        if liveText.other != other { liveText.other = other }
        if liveText.original != original { liveText.original = original }
    }

    /// Source-transcript delta from the English socket. Shown in the live pane right away.
    /// It doesn't move the row's flush timer: rows are timed by the translations, which lag
    /// the source. If no translation is live, a fallback timer saves the source on its own.
    private func handleSourceDelta(_ text: String) {
        scheduleTranscriptionReset()
        guard isPlausibleSource(text) else {
            recorder?.log(stream: "app", kind: "dropped-source", text: text)
            return
        }
        liveSource.append(SourceChunk(at: Date(), text: text))
        if liveEnglishOut.isEmpty, liveOtherOut.isEmpty {
            scheduleSourceOnlyFlush()
        }
        updateLiveDisplay()
    }

    /// The input transcription locks onto the first language it hears and then drops the
    /// other one entirely (replays: English speech after Spanish produced no transcript at
    /// all). Re-arming it clears the lock. Do it once per pause, this long after the last
    /// source text: often enough that a switch of language loses at most ~1 s, and never
    /// mid-sentence, which garbles the sentence. When the other language starts and is being
    /// dropped, no source text arrives, so the reset fires and lets it through.
    private static let transcriptionResetQuietSec = 1.0

    private func scheduleTranscriptionReset() {
        transcriptionResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                self.englishClient?.resetInputTranscription()
                self.recorder?.log(stream: "app", kind: "transcription-reset")
            }
        }
        transcriptionResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.transcriptionResetQuietSec, execute: work)
    }

    /// Right after a reset the transcription sometimes renders noise as a word in an
    /// unrelated script (Thai, Korean during an English/Spanish call). Keep deltas whose
    /// letters are Latin (English) or in the selected language's script.
    private func isPlausibleSource(_ text: String) -> Bool {
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return true }
        let allowed = Self.scriptRanges(for: baseLanguage(sessionOtherLanguage))
        return letters.contains { s in
            s.value < 0x0250 || allowed.contains { $0.contains(s.value) }
        }
    }

    /// Unicode blocks for the non-Latin scripts the dropdown offers.
    private static func scriptRanges(for code: String) -> [ClosedRange<UInt32>] {
        switch code {
        case "ru", "uk": return [0x0400...0x04FF]
        case "el":       return [0x0370...0x03FF, 0x1F00...0x1FFF]
        case "he":       return [0x0590...0x05FF]
        case "ar":       return [0x0600...0x06FF, 0x0750...0x077F]
        case "hi":       return [0x0900...0x097F]
        case "th":       return [0x0E00...0x0E7F]
        case "ko":       return [0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF]
        case "ja":       return [0x3040...0x30FF, 0x4E00...0x9FFF, 0x3400...0x4DBF]
        case "zh":       return [0x4E00...0x9FFF, 0x3400...0x4DBF, 0x3000...0x303F]
        case "vi":       return [0x1E00...0x1EFF]
        default:         return []
        }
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
        guard text.count >= 5, let (code, p) = detectLanguage(text), p >= 0.6 else { return .unknown }
        if code == "en" { return .english }
        if code == baseLanguage(sessionOtherLanguage) { return .other }
        return .unknown
    }

    /// Dominant language of `text` as a base ISO 639-1 code, with its probability.
    /// NLLanguage codes can carry a script suffix (Chinese comes back as "zh-Hans"), so only
    /// the base language is returned.
    private func detectLanguage(_ text: String) -> (code: String, confidence: Double)? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let (lang, p) = recognizer.languageHypotheses(withMaximum: 1).first else { return nil }
        return (baseLanguage(lang.rawValue), p)
    }

    // MARK: - Language mismatch / switching
    //
    // A conversation is normally English plus one other language. When the source keeps
    // coming back in a third language (the dropdown was left on the wrong one), suggest a
    // switch. English rows are neutral, so alternating English / Spanish still counts.

    private static let mismatchMinLetters = 12
    private static let mismatchMinConfidence = 0.9
    private static let mismatchRowsNeeded = 2

    private func trackLanguageMismatch(_ source: String) {
        guard isRunning, letterCount(source) >= Self.mismatchMinLetters,
              let (code, p) = detectLanguage(source), p >= Self.mismatchMinConfidence,
              code != "en" else { return }
        if code == baseLanguage(sessionOtherLanguage) {
            resetMismatch()
            return
        }
        // Only languages the dropdown offers can be switched to.
        guard Languages.common.contains(where: { $0.code == code }),
              !dismissedSuggestions.contains(code) else { return }
        if code == mismatchCode {
            mismatchCount += 1
        } else {
            mismatchCode = code
            mismatchCount = 1
        }
        if mismatchCount >= Self.mismatchRowsNeeded, languageSuggestion?.code != code {
            languageSuggestion = Languages.find(code)
        }
    }

    private func resetMismatch() {
        mismatchCode = nil
        mismatchCount = 0
        if languageSuggestion != nil { languageSuggestion = nil }
    }

    func acceptLanguageSuggestion() {
        guard let s = languageSuggestion else { return }
        selectedOtherLanguage = s.code   // didSet switches the live session
        resetMismatch()
    }

    func dismissLanguageSuggestion() {
        if let s = languageSuggestion { dismissedSuggestions.insert(s.code) }
        resetMismatch()
    }

    /// Point the running session's non-English stream at a new language without
    /// reconnecting. The row in progress is not cut: it finishes normally and keeps the old
    /// label, since its translations (which trail speech) are still in the old language.
    private func switchSessionLanguage(to code: String) {
        guard code != sessionOtherLanguage else { return }
        languageSwitch = (from: languageSwitch?.from ?? sessionOtherLanguage, at: Date())
        sessionOtherLanguage = code
        otherClient?.setTargetLanguage(code)
        recorder?.log(stream: "app", kind: "switch", text: code)
        resetMismatch()
        setStatus("Switched to \(Languages.find(code).displayName)", isError: false)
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
        if diagnostics.transcriptionCharsReceived != rawTranscriptionCharsReceived { diagnostics.transcriptionCharsReceived = rawTranscriptionCharsReceived }
    }

    // MARK: - Status

    private func setStatus(_ text: String, isError: Bool) {
        statusText = text
        statusIsError = isError
    }
}
