import CoreAudio
import Foundation

/// How one Discord process is using audio.
struct AudioUse { let id: AudioObjectID, input: Bool, output: Bool }

/// Decides whether Discord is in a voice call. A call starts when a Discord
/// process opens a microphone, and lasts until that same process has used no
/// audio for a few seconds, so muting or switching channels doesn't end it.
/// Discord's other processes are ignored: they play videos and GIFs, and can
/// hold the speakers open for hours after a call.
struct CallWatch {
    /// With checks every half second this stops 5 s after leaving, give or take 0.25.
    static let grace = 4.75
    private(set) var inCall = false
    private var callers: Set<AudioObjectID> = []
    private var quietSince: Double?

    /// Returns true when the answer changed.
    mutating func update(_ uses: [AudioUse], now: Double) -> Bool {
        let was = inCall
        for u in uses where u.input { callers.insert(u.id); inCall = true }
        guard inCall else { return false }
        if uses.contains(where: { callers.contains($0.id) && ($0.input || $0.output) }) { quietSince = nil }
        else {
            let since = quietSince ?? now
            quietSince = since
            if now - since >= Self.grace { inCall = false; quietSince = nil; callers = [] }
        }
        return inCall != was
    }
}

/// Audio use of each Discord process (stable, PTB and Canary).
func discordAudio() -> [AudioUse] {
    var a = address(kAudioHardwarePropertyProcessObjectList), size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(systemObject, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    guard AudioObjectGetPropertyData(systemObject, &a, 0, nil, &size, &ids) == noErr else { return [] }
    return ids.prefix(Int(size) / 4)
        .filter { text($0, kAudioProcessPropertyBundleID)?.hasPrefix("com.hnc.Discord") == true }
        .map { AudioUse(id: $0, input: property($0, kAudioProcessPropertyIsRunningInput, UInt32(0)) == 1,
                        output: property($0, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1) }
}
