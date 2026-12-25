import AppKit
import AVFoundation

struct Clip: Identifiable, Hashable {
    let url: URL, date: Date, duration: Double
    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }
}

func freeURL(in folder: URL, base: String) -> URL {
    var url = folder.appendingPathComponent(base + ".mp3"), n = 2
    while FileManager.default.fileExists(atPath: url.path) {
        url = folder.appendingPathComponent("\(base) (\(n)).mp3"); n += 1
    }
    return url
}

/// Decoded audio of one clip.
struct Sound {
    let left: [Float], right: [Float], rate: Double, peaks: [Float]
    var duration: Double { Double(left.count) / rate }

    init(url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        let fmt = file.processingFormat
        guard file.length > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(file.length))
        else { throw AudioError("Reading the clip", -1) }
        try file.read(into: buf)
        let n = Int(buf.frameLength), d = buf.floatChannelData!
        guard n > 0 else { throw AudioError("Reading the clip", -1) }
        left = Array(UnsafeBufferPointer(start: d[0], count: n))
        right = fmt.channelCount > 1 ? Array(UnsafeBufferPointer(start: d[1], count: n)) : left
        rate = fmt.sampleRate
        let bins = 400
        var p = [Float](repeating: 0, count: bins)
        for i in 0..<n { let b = i * bins / n; p[b] = max(p[b], abs(left[i]), abs(right[i])) }
        peaks = p
    }

    /// MP3 of [start, end) seconds, with 3 ms fades so the cuts don't click.
    func mp3(from start: Double, to end: Double) throws -> Data {
        let a = max(0, Int(start * rate)), b = min(left.count, Int(end * rate))
        guard b > a else { throw AudioError("Cropping an empty selection", -1) }
        var l = Array(left[a..<b]), r = Array(right[a..<b])
        let fade = min(Int(rate * 0.003), l.count / 2)
        for i in 0..<fade {
            let g = Float(i) / Float(fade), j = l.count - 1 - i
            if a > 0 { l[i] *= g; r[i] *= g }
            if b < left.count { l[j] *= g; r[j] *= g }
        }
        return try encodeMP3(left: l, right: r, rate: rate)
    }
}

final class Library: ObservableObject {
    let folder: URL
    @Published var clips: [Clip] = []
    @Published var selected: URL? { didSet { if selected != oldValue { load() } } }
    @Published var sound: Sound?
    @Published var start = 0.0
    @Published var end = 0.0
    @Published var playhead = 0.0
    @Published var playing = false
    @Published var error: String?
    @Published var notice: String?
    static let shortest = 0.2

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var watcher: DispatchSourceFileSystemObject?
    private var durations: [String: Double] = [:]

    init(folder: URL) {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(folder.path, O_EVTONLY)
        if fd >= 0 {
            let w = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
            w.setEventHandler { [weak self] in self?.refresh() }
            w.setCancelHandler { close(fd) }
            w.resume(); watcher = w
        }
        refresh()
    }

    var clip: Clip? { clips.first { $0.url == selected } }
    var cropped: Bool { guard let s = sound else { return false }; return start > 0.001 || end < s.duration - 0.001 }

    func refresh() {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
        clips = urls.filter { $0.pathExtension.lowercased() == "mp3" }.compactMap { u in
            // Same spelling as the URLs we build ourselves, so selection matches.
            let u = folder.appendingPathComponent(u.lastPathComponent)
            guard let v = try? u.resourceValues(forKeys: keys), let date = v.contentModificationDate else { return nil }
            let key = "\(u.lastPathComponent)|\(date.timeIntervalSince1970)|\(v.fileSize ?? 0)"
            if durations[key] == nil, let f = try? AVAudioFile(forReading: u) {
                durations[key] = Double(f.length) / f.processingFormat.sampleRate
            }
            return Clip(url: u, date: date, duration: durations[key] ?? 0)
        }.sorted { $0.date > $1.date }
        if clip == nil { selected = clips.first?.url }
    }

    private func load() {
        stop(); player = nil; sound = nil; notice = nil; playhead = 0
        guard let url = selected else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Sound(url: url) }
            DispatchQueue.main.async {
                guard self.selected == url else { return }
                switch result {
                case .success(let s): self.sound = s; self.resetCrop()
                case .failure(let e): self.error = "Couldn't open this clip: \(e.localizedDescription)"
                }
            }
        }
    }

    func selectLatest() { selected = clips.first?.url }

    // MARK: crop range

    func resetCrop() { start = 0; end = sound?.duration ?? 0; playhead = 0 }
    func setStart(_ t: Double) { start = min(max(0, t), max(0, end - Self.shortest)); notice = nil; if !playing { playhead = start } }
    func setEnd(_ t: Double) {
        end = max(min(sound?.duration ?? 0, t), min(sound?.duration ?? 0, start + Self.shortest)); notice = nil
        if playhead > end { seek(start) }
    }
    func seek(_ t: Double) { playhead = min(max(start, t), end); if playing { player?.currentTime = playhead } }

    // MARK: playback of the selected part

    func togglePlay() { playing ? stop() : play() }
    func play() {
        guard let url = selected, sound != nil else { return }
        if player == nil { player = try? AVAudioPlayer(contentsOf: url) }
        guard let player else { error = "Couldn't play this clip."; return }
        if playhead < start || playhead > end - 0.05 { playhead = start }
        player.currentTime = playhead
        guard player.play() else { error = "Couldn't play this clip."; return }
        playing = true
        let t = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in
            guard let self, let p = self.player else { return }
            if !p.isPlaying || p.currentTime >= self.end { self.stop(); self.playhead = self.start }
            else { self.playhead = p.currentTime }
        }
        RunLoop.main.add(t, forMode: .common); timer = t
    }
    func stop() { timer?.invalidate(); timer = nil; player?.pause(); playing = false }

    // MARK: files

    func saveCrop() {
        guard let clip, let sound else { return }
        do {
            let url = freeURL(in: folder, base: clip.name + " cropped")
            try sound.mp3(from: start, to: end).write(to: url, options: .atomic)
            refresh(); selected = url
            notice = "Saved as a new clip"
        } catch { self.error = "Couldn't save the crop: \(error)" }
    }

    /// The file to share: the clip itself, or a temporary MP3 of the selected part.
    func shareable() -> URL? {
        guard let clip, let sound else { return nil }
        guard cropped else { return clip.url }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clipvc/\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(clip.name + " cropped.mp3")
            try sound.mp3(from: start, to: end).write(to: url)
            return url
        } catch { self.error = "Couldn't prepare the clip: \(error)"; return nil }
    }
    @discardableResult
    func copy(_ url: URL) -> Bool {
        NSPasteboard.general.clearContents()
        let ok = NSPasteboard.general.writeObjects([url as NSURL])
        if !ok { error = "Couldn't copy the clip." }
        return ok
    }
    func rename(_ c: Clip, to raw: String) {
        let name = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        guard !name.isEmpty, !name.hasPrefix("."), name != c.name else { return }
        let to = folder.appendingPathComponent(name + ".mp3")
        do {
            try FileManager.default.moveItem(at: c.url, to: to)
            let was = selected == c.url
            if was { selected = to }
            refresh()
        } catch { self.error = "Couldn't rename: \(error.localizedDescription)" }
    }
    func trash(_ c: Clip) {
        let i = clips.firstIndex(of: c) ?? 0
        do {
            if selected == c.url { stop() }
            try FileManager.default.trashItem(at: c.url, resultingItemURL: nil)
            if selected == c.url {
                let rest = clips.filter { $0 != c }
                selected = rest.isEmpty ? nil : rest[min(i, rest.count - 1)].url
            }
            refresh()
        } catch { self.error = "Couldn't move it to the Trash: \(error.localizedDescription)" }
    }
}
