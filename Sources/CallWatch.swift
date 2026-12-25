import CoreAudio
import Foundation

/// Decides whether Discord is in a voice call. A call starts when Discord opens
/// a microphone, and lasts until it has used no audio for a few seconds, so
/// muting or switching channels doesn't end it.
struct CallWatch {
    /// With checks every half second this stops 5 s after leaving, give or take 0.25.
    static let grace = 4.75
    private(set) var inCall = false
    private var quietSince: Double?

    /// Returns true when the answer changed.
    mutating func update(input: Bool, output: Bool, now: Double) -> Bool {
        let was = inCall
        if input { inCall = true }
        if input || output { quietSince = nil }
        else if inCall {
            let since = quietSince ?? now
            quietSince = since
            if now - since >= Self.grace { inCall = false; quietSince = nil }
        }
        return inCall != was
    }
}

/// Audio use across all of Discord's processes (stable, PTB and Canary).
func discordAudio() -> (input: Bool, output: Bool) {
    var a = address(kAudioHardwarePropertyProcessObjectList), size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(systemObject, &a, 0, nil, &size) == noErr, size > 0 else { return (false, false) }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    guard AudioObjectGetPropertyData(systemObject, &a, 0, nil, &size, &ids) == noErr else { return (false, false) }
    let mine = ids.prefix(Int(size) / 4).filter { text($0, kAudioProcessPropertyBundleID)?.hasPrefix("com.hnc.Discord") == true }
    return (mine.contains { property($0, kAudioProcessPropertyIsRunningInput, UInt32(0)) == 1 },
            mine.contains { property($0, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1 })
}
