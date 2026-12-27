import AVFoundation
import Speech

/// Lowercased words without punctuation or accents.
func spokenWords(_ s: String) -> [String] {
    s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
        .replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
        .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
}
/// True when the phrase was said as whole words, however they were split:
/// "clipvc" matches "clip VC", but "cat" doesn't match "concatenate".
func heard(_ phrase: String, in text: String) -> Bool {
    let want = spokenWords(phrase).joined(), words = spokenWords(text)
    guard !want.isEmpty else { return false }
    for i in words.indices {
        var run = ""
        for w in words[i...] {
            run += w
            if run == want { return true }
            if run.count >= want.count { break }
        }
    }
    return false
}

/// Listens for one phrase with Apple's speech recognition, on this Mac only.
final class KeywordSpotter {
    private let phrase: String, recognizer: SFSpeechRecognizer
    private let onText: (String) -> Void, onMatch: () -> Void
    private let queue = DispatchQueue(label: "clipvc.keyword", qos: .userInitiated)
    private let format = AVAudioFormat(standardFormatWithSampleRate: kRate, channels: 1)!
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0, frames = 0, quiet = 0, failures = 0
    private var stopped = false, matching = false, confirming = false
    private var lastMatch = Date.distantPast
    /// The last 1.5 s, replayed into each new session so a phrase isn't cut in half.
    private var recent: [AVAudioPCMBuffer] = [], recentFrames = 0

    /// A recogniser that works without sending audio to Apple.
    static func localRecognizer() -> SFSpeechRecognizer? {
        let ids = [Locale.current.identifier] + Locale.preferredLanguages + ["en-US"]
        return ids.lazy.compactMap { SFSpeechRecognizer(locale: Locale(identifier: $0)) }.first { $0.supportsOnDeviceRecognition }
    }

    init?(phrase: String, onText: @escaping (String) -> Void, onMatch: @escaping () -> Void) {
        guard let r = Self.localRecognizer() else { return nil }
        self.phrase = phrase; recognizer = r; self.onText = onText; self.onMatch = onMatch
        let q = OperationQueue(); q.underlyingQueue = queue; r.queue = q
        queue.async { self.begin() }
    }

    func append(_ samples: UnsafePointer<Float>, _ count: Int) {
        guard count > 0, let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return }
        b.frameLength = AVAudioFrameCount(count)
        b.floatChannelData![0].update(from: samples, count: count)
        queue.async { self.take(b, count) }
    }
    func stop() { queue.async { self.stopped = true; self.end() } }

    private func take(_ b: AVAudioPCMBuffer, _ n: Int) {
        guard !stopped else { return }
        recent.append(b); recentFrames += n
        while let f = recent.first, recentFrames - Int(f.frameLength) > Int(kRate * 1.5) {
            recentFrames -= Int(f.frameLength); recent.removeFirst()
        }
        request?.append(b)
        frames += n
        let p = b.floatChannelData![0]
        quiet = (0..<n).contains { abs(p[$0]) > 0.02 } ? 0 : quiet + n
        // Start afresh now and then so sessions stay short, ideally in a pause.
        let s = Double(frames) / kRate
        if request != nil, !confirming, (s > 40 && Double(quiet) / kRate > 0.5) || s > 55 { begin() }
    }
    /// First guesses are often corrected a moment later, so only a phrase that
    /// is still there after half a second counts.
    private func confirm(_ mine: Int) {
        confirming = true
        queue.asyncAfter(deadline: .now() + 0.5) {
            guard mine == self.generation, !self.stopped else { return }
            guard self.matching else {
                self.confirming = false
                if self.task?.state != .running { self.begin() }
                return
            }
            if Date().timeIntervalSince(self.lastMatch) > 2 { self.lastMatch = Date(); self.onMatch() }
            self.recent = []; self.recentFrames = 0   // don't hear the same words twice
            self.begin()
        }
    }
    private func end() { generation += 1; task?.cancel(); task = nil; request?.endAudio(); request = nil }

    private func begin() {
        end()
        guard !stopped else { return }
        let r = SFSpeechAudioBufferRecognitionRequest(), mine = generation
        r.requiresOnDeviceRecognition = true
        r.shouldReportPartialResults = true
        r.contextualStrings = [phrase]
        request = r; frames = 0; matching = false; confirming = false
        recent.forEach { r.append($0) }
        task = recognizer.recognitionTask(with: r) { [weak self] result, error in
            guard let self, mine == self.generation else { return }
            if let t = result?.bestTranscription.formattedString, !t.isEmpty {
                self.failures = 0
                self.onText(t)
                if result!.transcriptions.contains(where: { heard(self.phrase, in: $0.formattedString) }) {
                    self.matching = true
                    if !self.confirming { self.confirm(mine) }
                } else { self.matching = false }
            }
            if error != nil || result?.isFinal == true {
                if self.confirming { return }   // confirm() starts the next session
                self.end()
                self.failures = error == nil ? 0 : self.failures + 1
                let again = self.generation
                self.queue.asyncAfter(deadline: .now() + min(5, 0.2 * Double(self.failures))) {
                    if again == self.generation { self.begin() }
                }
            }
        }
    }
}

/// The voice keyword's settings and state, shared by the app and the window.
final class VoiceKeyword: ObservableObject {
    static let standard = "clip that"
    private let store = UserDefaults.standard
    @Published private(set) var phrase: String
    @Published private(set) var enabled: Bool
    @Published var draft = ""
    @Published var showSettings = false
    @Published private(set) var testing = false
    @Published private(set) var testText = ""
    @Published private(set) var testPassed = false
    @Published private(set) var problem: String?
    /// Set by the app: save a clip, and re-check whether the mic should run.
    var onKeyword: () -> Void = {}, onChange: () -> Void = {}

    private var spotter: KeywordSpotter?
    private var running: String?
    private let lock = NSLock()
    private var testEnd: DispatchWorkItem?

    init() {
        phrase = store.string(forKey: "keyword") ?? Self.standard
        enabled = store.object(forKey: "keywordOn") as? Bool ?? true
        draft = phrase
    }

    static func usable(_ s: String) -> Bool { spokenWords(s).joined().count >= 3 }
    var canSave: Bool { Self.usable(draft) && draft.trimmingCharacters(in: .whitespaces) != phrase }

    func saveDraft() {
        guard canSave else { return }
        phrase = draft.trimmingCharacters(in: .whitespaces); draft = phrase
        store.set(phrase, forKey: "keyword"); testPassed = false; testText = ""; onChange()
    }
    func setEnabled(_ on: Bool) {
        enabled = on; store.set(on, forKey: "keywordOn")
        if on { ask() } else { stopTest() }
        onChange()
    }
    func ask() {
        guard SFSpeechRecognizer.authorizationStatus() == .notDetermined else { return }
        SFSpeechRecognizer.requestAuthorization { _ in DispatchQueue.main.async { self.onChange() } }
    }

    func startTest() {
        saveDraft(); testing = true; testPassed = false; testText = ""
        ask(); onChange()
        testEnd?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.stopTest() }
        testEnd = w; DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: w)
    }
    func stopTest() {
        testEnd?.cancel()
        guard testing else { return }
        testing = false; onChange()
    }

    /// Runs the spotter exactly when it's wanted and the mic is on. Main thread.
    func sync(micRunning: Bool, micOn: Bool) {
        let status = SFSpeechRecognizer.authorizationStatus()
        var why: String?
        if !micOn { why = "Turn on the microphone in the menu bar to use this." }
        else if status == .denied || status == .restricted { why = "Allow clipvc under Speech Recognition in System Settings > Privacy & Security." }
        let want = micRunning && (enabled || testing) && status == .authorized ? phrase : nil
        if want != running {
            var new: KeywordSpotter?
            if let want {
                new = KeywordSpotter(phrase: want, onText: { [weak self] t in
                    DispatchQueue.main.async { if self?.testing == true { self?.testText = t } }
                }, onMatch: { [weak self] in DispatchQueue.main.async { self?.matched() } })
            }
            lock.lock(); let old = spotter; spotter = new; lock.unlock()
            old?.stop()
            running = new == nil ? nil : want
            if new != nil { NSLog("voice keyword: listening") }
        }
        if want != nil, running == nil { why = "This Mac can't recognise speech offline yet. Turning on Dictation in System Settings > Keyboard downloads what it needs." }
        if problem != why { problem = why }
    }
    /// Called with 48 kHz mic audio, from the audio queue.
    func hear(_ p: UnsafePointer<Float>, _ n: Int) { lock.lock(); let s = spotter; lock.unlock(); s?.append(p, n) }

    private func matched() {
        if testing { testPassed = true; stopTest() } else if enabled { NSLog("voice keyword: heard"); onKeyword() }
    }
}
