import AVFoundation
import FluidAudio
import MediaPlayer
import Observation
import SwiftUI
#if SWIFT_PACKAGE
import ReedCore
#endif

/// Reads saved articles and book chapters aloud with Kokoro, synthesized on device.
///
/// Each passage is synthesized once, a sentence at a time so the one being heard can be followed, cached as
/// a small audio file beside the article, and queued for gapless playback as soon as it's ready. Synthesis runs ahead of playback to the end of the article,
/// so replaying or skipping back never waits.
@MainActor @Observable
final class Narrator {
    private(set) var readableID: UUID?
    private(set) var title = ""
    /// What's being read is from, such as its website or book.
    private(set) var source = ""
    /// The book, when a chapter is being read, whose title alone may say little, like "III".
    private(set) var book: String?
    private(set) var passageCount = 0
    /// The passage being heard, or waited for.
    private(set) var current = 0
    /// The sentence being heard, within the current passage.
    private(set) var sentence = 0
    /// The last passage queued on the player.
    private(set) var scheduled = -1
    private(set) var playback = Playback.idle
    private(set) var synthesis = Synthesis.stopped(finishing: nil)
    private(set) var voiceLoadingMessage: String?

    enum Playback: Equatable {
        /// Nothing is being read.
        case idle
        case playing
        /// `since` is when it was paused, nil if it's yet to play. `queued` is whether the player still holds what comes next,
        /// so it can carry straight on; otherwise resuming starts the passage afresh. `interrupted` is whether another app's
        /// audio paused it, so it may carry on once that ends.
        case paused(since: Date?, queued: Bool, interrupted: Bool = false)
        /// Couldn't start, such as while the audio session is held elsewhere. Resuming starts the passage afresh.
        case failed(String)

        /// Still paused, but with nothing queued, as once the player is flushed.
        mutating func unqueue() {
            if case .paused(let since, _, let interrupted) = self { self = .paused(since: since, queued: false, interrupted: interrupted) }
        }
    }

    enum Synthesis {
        /// `finishing` is a stopped task still finishing its sentence, which the next one waits for so the two never make the same passage.
        case stopped(finishing: Task<Void, Never>?)
        case running(Task<Void, Never>)
        /// Passages already made keep playing.
        case failed(String)
    }

    var isPlaying: Bool { playback == .playing }

    /// Why playback couldn't start, or why synthesis stopped.
    var errorMessage: String? {
        if case .failed(let message) = playback { return message }
        if case .failed(let message) = synthesis { return message }
        return nil
    }
    /// Playback speed. Speech is stretched without changing pitch, so cached passages are reused at any speed.
    var rate: Float = UserDefaults.standard.object(forKey: "narrationRate") as? Float ?? 1 {
        didSet {
            UserDefaults.standard.set(rate, forKey: "narrationRate")
            timePitch.rate = rate
            updateNowPlaying()
        }
    }
    static let rates: [Float] = [0.8, 1, 1.2, 1.4, 1.6, 1.8, 2, 2.2, 2.4, 2.6, 2.8, 3]
    /// The Kokoro voice reading. Each voice keeps its own cached audio, so switching back is instant.
    var voice: String = UserDefaults.standard.string(forKey: "narrationVoice").flatMap { Voice($0) }?.id
        ?? KokoroAneConstants.defaultVoice {
        didSet {
            guard voice != oldValue else { return }
            UserDefaults.standard.set(voice, forKey: "narrationVoice")
            voicesChanged()
        }
    }

    /// Nil follows the narrator, including when the narrator changes.
    var quoteVoice: String? = UserDefaults.standard.string(forKey: "narrationQuoteVoice").flatMap { Voice($0) }?.id {
        didSet {
            guard quoteVoice != oldValue else { return }
            UserDefaults.standard.set(quoteVoice, forKey: "narrationQuoteVoice")
            voicesChanged()
        }
    }

    var distinctQuoteVoice: String? { quoteVoice == voice ? nil : quoteVoice }

    private func voicesChanged() {
        stopPreview()
        previewError = nil
        guard item != nil else { return }
        let oldDirectory = directory, oldKeys = keys
        selectAudio()
        guard oldDirectory != directory || oldKeys != keys else { return }
        durations = [:]
        sentenceStarts = [:]
        measure()
        heard = 0
        if isPlaying {
            start(at: current, sentence: sentence)
        } else {
            // The old voices' queued audio goes, and the new audio is queued on resuming.
            flush()
            cancelSynthesis()
            playback.unqueue()
            pendingSentence = sentence
        }
    }

    private func selectAudio() {
        guard let item, let library, let version else { return }
        directory = library.storage.audioDirectory(item.location, version: version, voice: voice)
        let quote = distinctQuoteVoice
        keys = readings.map { $0.audioKey(quoteVoice: quote) }
    }

    /// The voice whose sample is being prepared or played.
    private(set) var previewVoice: String?
    private(set) var isPreviewPlaying = false
    private(set) var previewError: String?

    /// Playback has reached a passage that isn't synthesized yet.
    var isWaiting: Bool {
        switch (playback, synthesis) {
        case (.idle, _), (.failed, _), (_, .failed): false
        default: scheduled < current
        }
    }

    @ObservationIgnored private var passages: [String] = []
    @ObservationIgnored private var readings: [ArticleSpeech.Reading] = []
    /// Names each passage's audio by what it says, so audio made before the passages were split differently isn't reused.
    @ObservationIgnored private var keys: [String] = []
    @ObservationIgnored private var item: (any Readable)?
    /// The saved version of `item` being read.
    @ObservationIgnored private var version: String?
    @ObservationIgnored private var library: Library?
    @ObservationIgnored private var directory: URL?
    @ObservationIgnored private var kokoro: KokoroAneManager?
    @ObservationIgnored private var loadingKokoro: Task<KokoroAneManager, any Error>?
    /// Reads the speech of what `play` was last asked to read, so asking for something else, or stopping, drops it.
    @ObservationIgnored private var opening: Task<Void, Never>?
    /// Reads the next passage's audio to queue it.
    @ObservationIgnored private var loader: Task<Void, Never>?
    /// More passages may be ready to queue once the loader finishes.
    @ObservationIgnored private var needsScheduling = false
    @ObservationIgnored let engine = AVAudioEngine()
    @ObservationIgnored private let player = AVAudioPlayerNode()
    @ObservationIgnored private let timePitch = AVAudioUnitTimePitch()
    /// Kokoro speaks well below the level music is mastered to, so narration is raised and its peaks held under clipping.
    @ObservationIgnored private let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    /// Bumped whenever the player is flushed, so callbacks from discarded buffers are ignored.
    @ObservationIgnored private var epoch = 0
    /// Where each queued passage starts on the player's timeline, which restarts whenever the player is flushed.
    @ObservationIgnored private var startFrames: [Int: AVAudioFramePosition] = [:]
    @ObservationIgnored private var nextFrame: AVAudioFramePosition = 0
    /// How far into the current passage playback began, after seeking.
    @ObservationIgnored private var startOffset: AVAudioFramePosition = 0
    /// The sentence of the current passage to start from, once its audio is made and where the sentence begins is known.
    @ObservationIgnored private var pendingSentence: Int?
    /// How far into the current passage was last heard. The player's clock is lost when the engine stops.
    @ObservationIgnored private var heard: Double = 0
    /// Stops narration once it's been paused long enough that it's unlikely to be picked up again soon.
    @ObservationIgnored private var idleStop: Task<Void, Never>?
    /// Lengths of synthesized passages, in seconds.
    @ObservationIgnored private var durations: [Int: Double] = [:]
    /// Estimated lengths of every passage, from its words, until it's synthesized.
    @ObservationIgnored private var estimates: [Double] = []
    /// When each sentence of a synthesized passage begins, in seconds into it.
    @ObservationIgnored private var sentenceStarts: [Int: [Double]] = [:]
    /// Keeps `sentence` in step with playback.
    @ObservationIgnored private var tracker: Task<Void, Never>?
    @ObservationIgnored var artwork: MPMediaItemArtwork?
    @ObservationIgnored private var previewPlayer: AVAudioPlayer?
    @ObservationIgnored private var previewTask: Task<Void, Never>?

    private static let sample = "This is how articles will sound when Reed reads them aloud."
    private static let lookahead = 3
    /// The shorter beat between sentences of a passage.
    private static let sentenceSilence = [Float](repeating: 0, count: Int(0.15 * PassageAudio.sampleRate))
    /// Kokoro reads at roughly this pace, to estimate passages not synthesized yet.
    private static let wordsPerSecond = 2.8
    /// "Previous" restarts the passage rather than going back once it's this far in.
    private static let restartThreshold = 3.0
    /// Resuming after a pause this long starts the sentence again.
    private static let sentenceRewindPause: TimeInterval = 20
    /// Resuming after a pause this long starts the passage again.
    private static let passageRewindPause: TimeInterval = 180
    /// Narration paused this long is stopped, letting go of the audio session and the model.
    private static let idleStopPause: TimeInterval = 300
    /// Decibels narration is raised by before the limiter.
    private static let gain: AudioUnitParameterValue = 10
    #if os(iOS)
    /// iOS aborts apps that use the GPU in the background, so synthesis stays on the Neural Engine and CPU,
    /// letting it continue while the phone is locked.
    private static let computeUnits = KokoroAneComputeUnits.aneTailCpu
    #else
    private static let computeUnits = KokoroAneComputeUnits.default
    #endif

    init() {
        engine.attach(player)
        engine.attach(timePitch)
        engine.attach(limiter)
        engine.connect(player, to: timePitch, format: PassageAudio.format)
        engine.connect(timePitch, to: limiter, format: PassageAudio.format)
        AudioUnitSetParameter(limiter.audioUnit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, Self.gain, 0)
        timePitch.rate = rate
        observeAudioChanges()
        installRemoteCommands()
    }

    /// Reads `item` from `passage` and its `sentence`, or from where it was last left off.
    func play(_ item: any Readable, from passage: Int? = nil, sentence: Int = 0, in library: Library) {
        opening?.cancel()
        opening = nil
        if item.id == readableID {
            if let passage, passage != current || sentence != self.sentence {
                start(at: min(max(passage, 0), passageCount - 1), sentence: sentence)
            } else {
                resume()
            }
            return
        }
        open(item, from: passage, sentence: sentence, in: library)
    }

    func playNextArticle(in library: Library) {
        opening?.cancel()
        open(nil, from: nil, sentence: 0, in: library)
    }

    /// A nil request follows the queue. Leave the article in place until it opens, so stopping or
    /// changing the order while the text loads can't lose an article or start one just removed.
    private func open(_ requested: (any Readable)?, from passage: Int?, sentence: Int, in library: Library) {
        opening = Task {
            defer { if !Task.isCancelled { opening = nil } }
            while !Task.isCancelled, let item = requested ?? library.listeningQueue.first {
                let version = item.contentVersion
                let speech = await library.speech(for: item)
                guard !Task.isCancelled else { return }
                if requested == nil, library.listeningQueue.first !== item { continue }
                let artwork = Self.artwork(from: await library.leadImage(for: item))
                guard !Task.isCancelled else { return }
                if requested == nil, library.listeningQueue.first !== item { continue }
                if version != item.contentVersion { continue }
                guard let version, let speech, !speech.passages.isEmpty else {
                    library.errorMessage = ReedError.damagedArticle.localizedDescription
                    if requested == nil, let article = item as? Article {
                        library.removeFromListeningQueue(article)
                        continue
                    }
                    break
                }
                if let article = item as? Article { library.removeFromListeningQueue(article) }
                load(item, speech: speech, version: version, artwork: artwork, in: library)
                let resumed = item.narrationPassage.map { ArticleNotes.passage(near: $0, anchor: item.narrationAnchor, in: passages) }
                start(at: min(max(passage ?? resumed ?? 0, 0), passages.count - 1), sentence: passage == nil ? 0 : sentence)
                return
            }
            if !Task.isCancelled && !isPlaying { stop() }
        }
    }

    /// Takes up `item` in place of whatever was being read, ready to start.
    private func load(_ item: any Readable, speech: Speech, version: String, artwork: MPMediaItemArtwork?, in library: Library) {
        reset()
        self.item = item
        self.library = library
        self.version = version
        readableID = item.id
        title = item.title
        source = item.source
        book = item is BookChapter ? item.source : nil
        passages = speech.passages
        readings = speech.readings
        selectAudio()
        estimates = passages.map { Double($0.split(whereSeparator: \.isWhitespace).count) / Self.wordsPerSecond + PassageAudio.pause }
        passageCount = passages.count
        self.artwork = artwork
        playback = .paused(since: nil, queued: false)
        measure()
    }

    /// The version of what's being read last saved, which narration follows once it's refreshed.
    var savedVersion: String? { item?.contentVersion }

    /// Carries on in a newly saved version of what's being read, from the passage that reads the same, or the nearest,
    /// since a refresh can add, drop or reword passages.
    func followNewVersion() {
        guard let item, let library, let version = item.contentVersion, version != self.version, opening == nil,
              passages.indices.contains(current) else { return }
        let reached = current, anchor = ArticleNotes.anchor(for: passages[current])
        opening = Task {
            let speech = await library.speech(for: item)
            let artwork = Self.artwork(from: await library.leadImage(for: item))
            guard !Task.isCancelled, item.contentVersion == version, let speech, !speech.passages.isEmpty else { return }
            opening = nil
            let passage = ArticleNotes.passage(near: reached, anchor: anchor, in: speech.passages)
            let was = playback
            load(item, speech: speech, version: version, artwork: artwork, in: library)
            if was == .playing {
                start(at: passage)
            } else {
                if case .paused(let since, _, let interrupted) = was { playback = .paused(since: since, queued: false, interrupted: interrupted) }
                current = passage
                heard = 0
                rememberPosition()
                updateNowPlaying()
            }
        }
    }

    func pause() {
        guard isPlaying else { return }
        noteHeard()
        player.pause()
        // A running engine counts as playing, so the lock screen would keep offering Pause.
        engine.pause()
        playback = .paused(since: .now, queued: true)
        stopTracking()
        // Synthesis carries on from where it's resumed, so the Neural Engine rests while nothing is heard.
        pauseSynthesis()
        idleStop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleStopPause))
            guard !Task.isCancelled, let self else { return }
            stop()
            kokoro = nil
            loadingKokoro = nil
        }
        updateNowPlaying()
    }

    func resume() {
        let pausedAt: Date?, queued: Bool
        switch playback {
        case .idle, .playing: return
        case .paused(let since, let isQueued, _): (pausedAt, queued) = (since, isQueued)
        case .failed: (pausedAt, queued) = (nil, false)
        }
        let pausedFor = pausedAt.map { Date.now.timeIntervalSince($0) } ?? 0
        if pausedFor >= Self.passageRewindPause {
            start(at: current)
        } else if !queued, let pendingSentence {
            start(at: current, sentence: pendingSentence)
        } else if pausedFor >= Self.sentenceRewindPause {
            start(at: current, offset: starts(of: current)[sentenceIndex(at: heard)])
        } else if queued, restartEngine() {
            idleStop?.cancel()
            idleStop = nil
            playback = .playing
            player.play()
            track()
            updateNowPlaying()
        } else {
            start(at: current, offset: heard)
        }
        if case .running = synthesis {} else { generate(from: current) }
    }

    func togglePlayback() { isPlaying ? pause() : resume() }

    func skip(by offset: Int) {
        guard readableID != nil else { return }
        start(at: min(max(current + offset, 0), passageCount - 1))
    }

    /// Back to the start of the passage, or to the one before if it has only just begun.
    func previous() {
        guard readableID != nil else { return }
        if position > Self.restartThreshold || current == 0 { start(at: current) } else { skip(by: -1) }
    }

    /// Jumps to a point in the whole article, as when scrubbing on the lock screen.
    func seek(to time: Double) {
        guard readableID != nil else { return }
        var remaining = max(time, 0)
        for index in 0..<passageCount {
            let length = duration(of: index)
            if remaining < length || index == passageCount - 1 {
                start(at: index, offset: min(remaining, length))
                return
            }
            remaining -= length
        }
    }

    /// Tries again whatever failed: starting playback, or synthesis.
    func retry() {
        if case .failed = playback { resume() } else { retrySynthesis() }
    }

    /// Picks synthesis up again after it failed, from the passage being heard.
    func retrySynthesis() {
        guard readableID != nil, case .failed = synthesis else { return }
        generate(from: current)
    }

    /// Another app's audio took over, flushing what was queued. Narration that was playing may carry on once that ends.
    func interrupt() {
        // Narration sitting paused when another app's audio takes over has been left for now.
        guard isPlaying else { return stop() }
        pause()
        if case .paused(let since, _, _) = playback { playback = .paused(since: since, queued: false, interrupted: true) }
    }

    func interruptionEnded(shouldResume: Bool) {
        guard case .paused(let since, let queued, interrupted: true) = playback else { return }
        if shouldResume { resume() } else { playback = .paused(since: since, queued: queued) }
    }

    /// The engine stopped itself, as when the output device changes, and what was queued went with it.
    func engineStopped() {
        guard readableID != nil else { return }
        if isPlaying { start(at: current, offset: heard) } else { playback.unqueue() }
    }

    func stop() {
        opening?.cancel()
        opening = nil
        reset()
        engine.stop()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        updateNowPlaying()
    }

    /// Lets go of what's being read, leaving the engine and audio session as they are for whatever's read next.
    private func reset() {
        flush()
        cancelSynthesis()
        idleStop?.cancel()
        idleStop = nil
        stopTracking()
        readableID = nil
        passages = []
        readings = []
        keys = []
        passageCount = 0
        current = 0
        sentence = 0
        pendingSentence = nil
        scheduled = -1
        playback = .idle
        directory = nil
        item = nil
        version = nil
        library = nil
        artwork = nil
        durations = [:]
        estimates = []
        sentenceStarts = [:]
        startFrames = [:]
    }

    /// Preview both voices together, pausing narration. Keep each combination in the cache.
    func preview() {
        let voice = voice, quote = distinctQuoteVoice
        stopPreview()
        pause()
        previewVoice = voice
        previewError = nil
        previewTask = Task { [weak self] in
            do {
                let directory = URL.cachesDirectory.appendingPathComponent("VoiceSamples", isDirectory: true)
                let name = quote.map { "\(voice)-\($0)" } ?? voice
                let url = directory.appendingPathComponent("\(name).m4a")
                if !FileManager.default.fileExists(atPath: url.path) {
                    guard let kokoro = try await self?.loadKokoro() else { return }
                    var samples = try await Self.synthesize(Self.sample, voice: voice, with: kokoro)
                    if let quote {
                        try Task.checkCancellation()
                        samples += Self.sentenceSilence
                        samples += try await Self.synthesize("And this is how quotations will sound.", voice: quote, with: kokoro)
                    }
                    try Task.checkCancellation()
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try await PassageAudio.write(samples, to: url)
                }
                try Task.checkCancellation()
                guard let self else { return }
                try activateSession()
                let player = try AVAudioPlayer(contentsOf: url)
                previewPlayer = player
                player.play()
                isPreviewPlaying = true
                try await Task.sleep(for: .seconds(player.duration))
                stopPreview()
            } catch where !Task.isCancelled {
                self?.stopPreview()
                self?.previewError = "Couldn't play a sample: \(error.localizedDescription)"
            } catch {}
        }
    }

    func stopPreview() {
        previewTask?.cancel()
        previewTask = nil
        #if os(iOS)
        // Other apps' audio the sample paused may carry on, unless narration holds the session.
        if previewPlayer != nil, readableID == nil {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
        previewPlayer?.stop()
        previewPlayer = nil
        previewVoice = nil
        isPreviewPlaying = false
    }

    func start(at index: Int, offset: Double = 0, sentence: Int = 0) {
        flush()
        current = index
        scheduled = index - 1
        startFrames = [:]
        nextFrame = 0
        var offset = offset
        pendingSentence = nil
        if sentence > 0 {
            // Otherwise the sentence is found once the passage is queued and its times are read.
            if let starts = sentenceStarts[index], starts.count > 1 { offset = starts[min(sentence, starts.count - 1)] } else { pendingSentence = sentence }
        }
        startOffset = AVAudioFramePosition(offset * PassageAudio.sampleRate)
        heard = offset
        idleStop?.cancel()
        idleStop = nil
        self.sentence = pendingSentence ?? sentenceIndex(at: offset)
        rememberPosition()
        noteListened()
        do {
            try activateSession()
            connectEngine()
            if !engine.isRunning { try engine.start() }
        } catch {
            playback = .failed(error.localizedDescription)
            stopTracking()
            updateNowPlaying()
            return
        }
        player.play()
        playback = .playing
        track()
        scheduleReady()
        generate(from: index)
        updateNowPlaying()
    }

    /// Drops everything queued, along with the tail of it still inside the effects, which would otherwise be heard
    /// before whatever plays next.
    private func flush() {
        epoch += 1
        player.stop()
        timePitch.reset()
        limiter.reset()
    }

    private func activateSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio)
        try session.setActive(true)
        #endif
    }

    /// Brings back the engine paused with narration, keeping what's queued on the player.
    private func restartEngine() -> Bool {
        do {
            try activateSession()
            if !engine.isRunning { try engine.start() }
            return true
        } catch {
            return false
        }
    }

    /// Connected to the output only once narration starts, since bringing up the engine's output pauses other apps' audio.
    private func connectEngine() {
        guard engine.outputConnectionPoints(for: limiter, outputBus: 0).isEmpty else { return }
        engine.connect(limiter, to: engine.mainMixerNode, format: PassageAudio.format)
    }

    /// Queues synthesized passages until the player holds a few ahead of the one being heard.
    /// Each is read from its file away from the main thread, one at a time, in order.
    private func scheduleReady() {
        guard loader == nil else { needsScheduling = true; return }
        needsScheduling = false
        guard let directory, scheduled + 1 < passageCount, scheduled + 1 < current + Self.lookahead else { return }
        let index = scheduled + 1, epoch = epoch, key = keys[index]
        loader = Task { [weak self] in
            let buffer = await PassageAudio.buffer(at: PassageAudio.audioURL(key, in: directory))
            let starts = await PassageAudio.sentenceStarts(at: PassageAudio.sentencesURL(key, in: directory))
            guard let self else { return }
            loader = nil
            if epoch != self.epoch || index != scheduled + 1 {
                needsScheduling = true
            } else if let buffer {
                if let starts, starts.count == readings[index].sentences.count { sentenceStarts[index] = starts }
                enqueue(buffer, at: index)
                needsScheduling = true
            }
            if needsScheduling { scheduleReady() }
        }
    }

    private func enqueue(_ buffer: AVAudioPCMBuffer, at index: Int) {
        var buffer = buffer
        scheduled = index
        durations[index] = Double(buffer.frameLength) / PassageAudio.sampleRate
        if index == current, let pending = pendingSentence {
            pendingSentence = nil
            let starts = starts(of: index)
            heard = starts[min(pending, starts.count - 1)]
            startOffset = AVAudioFramePosition(heard * PassageAudio.sampleRate)
        }
        let epoch = epoch
        var skipped: AVAudioFramePosition = 0
        if index == current, startOffset > 0, let rest = PassageAudio.slice(buffer, from: AVAudioFrameCount(startOffset)) {
            buffer = rest
            skipped = startOffset
        }
        // The passage being waited for plays as soon as it's queued, wherever the player's clock has got to.
        let begins = index == current ? max(nextFrame, playerFrame ?? 0) : nextFrame
        startFrames[index] = begins - skipped
        nextFrame = begins + AVAudioFramePosition(buffer.frameLength)
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.finished(index, epoch: epoch) }
        }
        if index == current { updateNowPlaying() }
    }

    private var playerFrame: AVAudioFramePosition? {
        guard let nodeTime = player.lastRenderTime, let time = player.playerTime(forNodeTime: nodeTime) else { return nil }
        return time.sampleTime
    }

    var elapsedInPassage: Double {
        guard let begins = startFrames[current], let now = playerFrame else { return Double(startOffset) / PassageAudio.sampleRate }
        return max(0, Double(now - begins) / PassageAudio.sampleRate)
    }

    /// How far into the current passage playback has got, kept while paused, when the player's clock may be gone.
    var position: Double { isPlaying ? elapsedInPassage : heard }

    /// Seconds of narration left at the current speed.
    var remaining: Double {
        guard passageCount > 0 else { return 0 }
        let left = max(duration(of: current) - position, 0) + (current + 1..<passageCount).reduce(0) { $0 + duration(of: $1) }
        return left / Double(rate)
    }

    /// Exact once a passage is synthesized and measured, estimated from its words until then.
    func duration(of index: Int) -> Double {
        durations[index] ?? estimates[index]
    }

    /// Measures the passages already synthesized, away from the main thread.
    private func measure() {
        guard let directory else { return }
        let keys = keys
        let urls = keys.map { PassageAudio.audioURL($0, in: directory) }
        Task { [weak self] in
            let lengths = await PassageAudio.lengths(of: urls)
            guard let self, self.directory == directory, self.keys == keys else { return }
            durations.merge(lengths) { known, _ in known }
            updateNowPlaying()
        }
    }

    /// The sentence of the current passage playing `time` seconds into it.
    private func sentenceIndex(at time: Double) -> Int {
        starts(of: current).lastIndex { $0 <= time } ?? 0
    }

    /// As read from beside the passage's audio when it was queued, or estimated from sentence lengths for audio made
    /// before they were kept. Called as playback is followed, so it never touches the disk itself.
    private func starts(of index: Int) -> [Double] {
        if let known = sentenceStarts[index] { return known }
        let parts = readings.indices.contains(index) ? readings[index].sentences : []
        guard parts.count > 1, durations[index] != nil else { return [0] }
        let lengths = parts.map { Double($0.count) }
        let spoken = max(duration(of: index) - PassageAudio.pause, 0)
        var starts: [Double] = [], total = 0.0
        for length in lengths {
            starts.append(total * spoken / lengths.reduce(0, +))
            total += length
        }
        // Kept once queued, when the times saved with the audio, if any, have been read in its place.
        if index <= scheduled { sentenceStarts[index] = starts }
        return starts
    }

    private func track() {
        guard tracker == nil else { return }
        tracker = Task { [weak self] in
            while !Task.isCancelled {
                if let self {
                    noteHeard()
                    let reached = sentenceIndex(at: elapsedInPassage)
                    if reached != sentence, pendingSentence == nil { sentence = reached }
                } else { return }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func noteHeard() {
        if playerFrame != nil { heard = elapsedInPassage }
    }

    /// Counts the passage just heard as listened to, by its share of the words, and moves the progress past it,
    /// which the reader only updates while it's on screen.
    private func creditListening(through index: Int) {
        guard let item, let library else { return }
        let words = passages.map { Double($0.split(whereSeparator: \.isWhitespace).count) }
        let total = words.reduce(0, +)
        guard total > 0 else { return }
        let through = words[...index].reduce(0, +) / total
        library.creditListening(item, through: through, share: words[index] / total)
        library.updateProgress(item, value: through, listening: true)
    }

    /// Keeps the audio of what's being read from being pruned as unheard.
    private func noteListened() {
        guard let item, let library else { return }
        library.storage.noteListened(item.location)
    }

    private func stopTracking() {
        tracker?.cancel()
        tracker = nil
    }

    private func finished(_ index: Int, epoch: Int) {
        guard epoch == self.epoch, index == current else { return }
        creditListening(through: index)
        noteListened()
        guard current + 1 < passageCount else {
            guard let item, let library else { stop(); return }
            item.narrationPassage = nil
            item.narrationAnchor = nil
            library.updateProgress(item, value: 1, listening: true)
            // Keep the session active across articles and chapters, even while the phone is locked.
            playback = .paused(since: nil, queued: false)
            stopTracking()
            if item is Article, !library.listeningQueue.isEmpty {
                updateNowPlaying()
                playNextArticle(in: library)
            } else if let next = library.next(after: item) {
                updateNowPlaying()
                play(next, from: 0, in: library)
            } else {
                stop()
            }
            return
        }
        current += 1
        sentence = 0
        pendingSentence = nil
        startOffset = 0
        rememberPosition()
        scheduleReady()
        updateNowPlaying()
    }

    /// Kept on what's being read, so listening resumes there next time, even after relaunching.
    private func rememberPosition() {
        guard let item, let library else { return }
        item.narrationPassage = current
        item.narrationAnchor = ArticleNotes.anchor(for: passages[current])
        library.save()
    }

    /// Stops making audio, leaving the task stopped to finish its sentence before synthesis starts again.
    private func pauseSynthesis() {
        guard case .running(let task) = synthesis else { return }
        task.cancel()
        synthesis = .stopped(finishing: task)
    }

    /// Stops making audio that's no longer wanted, such as for something else or in another voice, and forgets any failure.
    private func cancelSynthesis() {
        if case .running(let task) = synthesis { task.cancel() }
        synthesis = .stopped(finishing: nil)
    }

    private func generate(from start: Int) {
        // The one it replaces finishes the sentence it's on first, so the two never make the same passage.
        pauseSynthesis()
        guard let directory else { return }
        let replaced: Task<Void, Never>? = if case .stopped(let finishing) = synthesis { finishing } else { nil }
        let readings = readings, keys = keys, voice = voice, quote = distinctQuoteVoice
        synthesis = .running(Task { [weak self] in
            await replaced?.value
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for index in start..<readings.count {
                    let url = PassageAudio.audioURL(keys[index], in: directory)
                    guard !FileManager.default.fileExists(atPath: url.path) else { continue }
                    guard let kokoro = try await self?.loadKokoro() else { return }
                    var samples: [Float] = [], starts: [Double] = []
                    let reading = readings[index]
                    for number in reading.sentences.indices {
                        if number > 0 { samples += Self.sentenceSilence }
                        starts.append(Double(samples.count) / PassageAudio.sampleRate)
                        let runs = reading.runs(at: number, usingQuoteVoice: quote != nil)
                        for (part, run) in runs.enumerated() {
                            try Task.checkCancellation()
                            let speaker = run.quoted ? (quote ?? voice) : voice
                            let audio = try await Self.synthesize(ArticleSpeech.spoken(run.text), voice: speaker, with: kokoro)
                            samples += PassageAudio.trimmed(audio, leading: part > 0, trailing: part + 1 < runs.count)
                        }
                    }
                    try Task.checkCancellation()
                    // Written first, so a passage's audio is never there without its sentence times.
                    try JSONEncoder().encode(starts).write(to: PassageAudio.sentencesURL(keys[index], in: directory), options: .atomic)
                    let length = try await PassageAudio.write(samples, to: url)
                    // A pause during the write still needs the finished audio queued on resume.
                    if let self, self.directory == directory, self.keys == keys {
                        durations[index] = length
                        updateNowPlaying()
                        scheduleReady()
                    }
                }
                if !Task.isCancelled { self?.synthesis = .stopped(finishing: nil) }
            } catch where !Task.isCancelled {
                self?.synthesis = .failed("Couldn't synthesize the next part: \(error.localizedDescription)")
            } catch {}
        })
    }

    /// Kokoro's Core ML chain crashes in libBNNS on iOS 26 when given exactly 46 phonemes, whatever they are,
    /// so those get a leading space, one more token that doesn't change how the sentence sounds.
    private static let crashingPhonemeCount = 46

    /// The Neural Engine fails on some sentences, by how long their speech comes out rather than what it says,
    /// so one that fails is tried again a touch slower or faster, too slight to hear.
    private static let speeds: [Float] = [1, 0.98, 1.02, 0.96, 1.04]

    private static func synthesize(_ text: String, voice: String, with kokoro: KokoroAneManager) async throws -> [Float] {
        var phonemes = try await kokoro.phonemes(for: text)
        let length = KokoroAneVocab.phonemeLength(phonemes)
        if length == crashingPhonemeCount { phonemes = " " + phonemes }
        for speed in speeds.dropLast() {
            do {
                return try await synthesize(text: text, phonemes: phonemes, length: length, speed: speed, voice: voice, with: kokoro)
            } catch KokoroAneError.predictionFailed {
                try Task.checkCancellation()
            }
        }
        return try await synthesize(text: text, phonemes: phonemes, length: length, speed: speeds.last!, voice: voice, with: kokoro)
    }

    private static func synthesize(text: String, phonemes: String, length: Int, speed: Float, voice: String,
                                   with kokoro: KokoroAneManager) async throws -> [Float] {
        // Longer sentences are split into chunks, which only synthesizing from the text does.
        guard length <= KokoroAneConstants.maxPhonemeLength else {
            return try await kokoro.synthesizeDetailed(text: text, voice: voice, speed: speed).samples
        }
        return try await kokoro.synthesizeFromPhonemesDetailed(phonemes, voice: voice, speed: speed).samples
    }

    private typealias VoiceDownload = (step: String, percent: Int)

    /// The manager's initialize() checks these same caches but doesn't expose download progress.
    @concurrent private static func ensureVoiceModels(_ updates: AsyncStream<VoiceDownload>.Continuation) async throws {
        defer { updates.finish() }
        func report(_ step: String) -> ProgressHandler {
            { progress in
                // A cache hit can report a completed download with zero files.
                guard case .downloading(_, let total) = progress.phase, total > 0 else { return }
                // FluidAudio reserves the second half of each repository's progress for compilation.
                let fraction = min(1, max(0, progress.fractionCompleted * 2))
                updates.yield((step, Int(fraction * 100)))
            }
        }
        try await KokoroAneResourceDownloader.ensureModels(progressHandler: report("Downloading voice model…"))
        try await KokoroAneResourceDownloader.ensureG2PAssets(progressHandler: report("Downloading pronunciations…"))
    }

    private func loadKokoro() async throws -> KokoroAneManager {
        if let kokoro { return kokoro }
        if let loadingKokoro { return try await loadingKokoro.value }
        let loading = Task {
            voiceLoadingMessage = "Loading voice…"
            defer { voiceLoadingMessage = nil }
            let (downloads, updates) = AsyncStream<VoiceDownload>.makeStream(bufferingPolicy: .bufferingNewest(1))
            async let assets: Void = Self.ensureVoiceModels(updates)
            var last: VoiceDownload?
            for await download in downloads {
                if let last, last.step == download.step, last.percent >= download.percent { continue }
                last = download
                voiceLoadingMessage = "\(download.step) \(download.percent)%"
            }
            try await assets
            voiceLoadingMessage = "Loading voice…"
            let manager = KokoroAneManager(computeUnits: Self.computeUnits)
            try await manager.initialize()
            await manager.setEnglishCustomLexicon(ArticleSpeech.pronunciations)
            return manager
        }
        loadingKokoro = loading
        do {
            let manager = try await loading.value
            kokoro = manager
            return manager
        } catch {
            loadingKokoro = nil
            throw error
        }
    }

}

extension Narrator {
    /// A Kokoro English voice. Its pack is a small download the first time it reads.
    struct Voice: Identifiable, Hashable {
        enum Accent: String, CaseIterable { case american = "American", british = "British" }

        let id: String
        let accent: Accent
        let isFeminine: Bool

        /// Only American and British voices: the others speak English with their own language's accent.
        init?(_ id: String) {
            let prefix = id.prefix(3)
            guard KokoroAneConstants.englishVoices.contains(id), id.count > 3, ["af_", "am_", "bf_", "bm_"].contains(prefix) else { return nil }
            self.id = id
            accent = prefix.first == "a" ? .american : .british
            isFeminine = prefix.dropFirst().first == "f"
        }

        var name: String { id.dropFirst(3).capitalized }

        static let all = KokoroAneConstants.englishVoices.compactMap(Voice.init)
    }
}
