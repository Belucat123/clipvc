import AppKit
import Carbon.HIToolbox

struct Combo {
    var key: UInt32, mods: UInt32, label: String
    static let standard = Combo(key: UInt32(kVK_ANSI_C), mods: UInt32(controlKey | optionKey), label: "⌃⌥C")

    static func load() -> Combo {
        let d = UserDefaults.standard
        guard let l = d.string(forKey: "hotkeyLabel") else { return standard }
        return Combo(key: UInt32(d.integer(forKey: "hotkeyKey")), mods: UInt32(d.integer(forKey: "hotkeyMods")), label: l)
    }
    func save() {
        let d = UserDefaults.standard
        d.set(Int(key), forKey: "hotkeyKey"); d.set(Int(mods), forKey: "hotkeyMods"); d.set(label, forKey: "hotkeyLabel")
    }
    /// Needs ⌘, ⌥ or ⌃, unless it is a function key.
    init?(event e: NSEvent) {
        let names: [Int: String] = [
            kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫",
            kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
            kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13",
            kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19"]
        let f = e.modifierFlags, code = Int(e.keyCode)
        let name = names[code] ?? (e.charactersIgnoringModifiers ?? "").uppercased()
        guard !name.isEmpty else { return nil }
        let isF = name.count > 1 && name.hasPrefix("F")
        guard isF || !f.intersection([.command, .option, .control]).isEmpty else { return nil }
        var m = 0, s = ""
        if f.contains(.control) { m |= controlKey; s += "⌃" }
        if f.contains(.option) { m |= optionKey; s += "⌥" }
        if f.contains(.shift) { m |= shiftKey; s += "⇧" }
        if f.contains(.command) { m |= cmdKey; s += "⌘" }
        key = UInt32(code); mods = UInt32(m); label = s + name
    }
    init(key: UInt32, mods: UInt32, label: String) { self.key = key; self.mods = mods; self.label = label }
}

/// System-wide hotkey. Carbon's API needs no Accessibility permission.
final class HotKey {
    static var action: () -> Void = {}
    private var ref: EventHotKeyRef?
    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in HotKey.action(); return noErr }, 1, &spec, nil, nil)
    }
    func register(_ c: Combo) -> Bool {
        unregister()
        return RegisterEventHotKey(c.key, c.mods, EventHotKeyID(signature: 0x53434C50, id: 1),
                                   GetApplicationEventTarget(), 0, &ref) == noErr
    }
    func unregister() { if let r = ref { UnregisterEventHotKey(r); ref = nil } }
}
