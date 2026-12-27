import AppKit
import SwiftUI

func clock(_ t: Double) -> String { String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60)) }

/// Holds the button's NSView so the macOS share menu can point at it.
final class ShareAnchor: ObservableObject {
    let view = NSView()
    private var picker: NSSharingServicePicker?
    func show(_ url: URL) {
        picker = NSSharingServicePicker(items: [url])
        picker?.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }
}
struct AnchorView: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ v: NSView, context: Context) {}
}

// Plain observable objects rather than @State, which needs a macro plugin
// that only ships with full Xcode.
final class RenameState: ObservableObject {
    @Published var clip: Clip?
    @Published var name = ""
    func begin(_ c: Clip) { name = c.name; clip = c }
}
/// Shows a tick on the Copy button for a moment.
final class CopyState: ObservableObject {
    @Published var done = false
    private var reset: DispatchWorkItem?
    func flash() {
        reset?.cancel()
        withAnimation(.snappy) { done = true }
        let w = DispatchWorkItem { [weak self] in withAnimation(.snappy) { self?.done = false } }
        reset = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
    }
}
final class GrabState: ObservableObject {
    enum Part { case start, end, playhead }
    var part: Part?
}

struct ClipWindow: View {
    @ObservedObject var lib: Library
    @ObservedObject var voice: VoiceKeyword
    let hotkey: () -> String
    let saveLast: () -> Void
    @StateObject private var anchor = ShareAnchor()
    @StateObject private var rename = RenameState()
    @StateObject private var copied = CopyState()

    var body: some View {
        NavigationSplitView {
            ScrollViewReader { scroll in
            List(lib.clips, selection: $lib.selected) { c in
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.name).lineLimit(1).truncationMode(.middle)
                    Text("\(c.date.formatted(date: .abbreviated, time: .shortened)), \(clock(c.duration))")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                .padding(.vertical, 3)
                .help(c.name)
                .itemProvider { NSItemProvider(contentsOf: c.url) }
                .contextMenu {
                    Button("Copy") { lib.copy(c.url) }
                    Button("Rename…") { rename.begin(c) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([c.url]) }
                    Divider()
                    Button("Move to Trash") { lib.trash(c) }
                }
            }
            .onChange(of: lib.selected) { _, u in if let u { scroll.scrollTo(u) } }
            .onDeleteCommand { if let c = lib.clip { lib.trash(c) } }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button(action: saveLast) { Label("Save Last 30 Seconds", systemImage: "waveform").frame(maxWidth: .infinity) }
                        .help("Same as pressing \(hotkey())")
                    Button { voice.showSettings = true } label: {
                        Label(voice.enabled ? "Say “\(voice.phrase)”" : "Voice Keyword Off", systemImage: voice.enabled ? "mic" : "mic.slash")
                            .lineLimit(1).frame(maxWidth: .infinity)
                    }
                    .help("Change the phrase that saves a clip")
                    .popover(isPresented: $voice.showSettings, arrowEdge: .trailing) { KeywordSettings(voice: voice) }
                }
                    .controlSize(.large).padding(12)
                    .background(.background.secondary).overlay(alignment: .top) { Divider() }
            }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 250, max: 340)
        } detail: {
            if let c = lib.clip { detail(c) } else {
                ContentUnavailableView("No clips yet", systemImage: "waveform",
                                       description: Text("Press \(hotkey()) and the last 30 seconds of sound will show up here."))
            }
        }
        .frame(minWidth: 740, minHeight: 400)
        .alert("Rename Clip", isPresented: Binding(get: { rename.clip != nil }, set: { if !$0 { rename.clip = nil } }), presenting: rename.clip) { c in
            TextField("Name", text: $rename.name)
            Button("Rename") { lib.rename(c, to: rename.name) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Something went wrong", isPresented: Binding(get: { lib.error != nil }, set: { if !$0 { lib.error = nil } })) {
            Button("OK") {}
        } message: { Text(lib.error ?? "") }
    }

    private func detail(_ c: Clip) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(c.name).font(.title2.weight(.semibold)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer()
                Button { rename.begin(c) } label: { Image(systemName: "pencil") }
                    .help("Rename").accessibilityLabel("Rename")
                Button { lib.trash(c) } label: { Image(systemName: "trash") }
                    .help("Move to Trash").accessibilityLabel("Move to Trash")
            }
            if let s = lib.sound {
                Waveform(lib: lib, sound: s).frame(minHeight: 120, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 18) {
                Button(action: lib.togglePlay) {
                    Image(systemName: lib.playing ? "pause.fill" : "play.fill").font(.title3).frame(width: 30, height: 22)
                }
                // Off while typing, so phrases and names can contain spaces.
                .controlSize(.large).keyboardShortcut(voice.showSettings || rename.clip != nil ? nil : KeyboardShortcut(.space, modifiers: []))
                .help("Play the selected part (Space)").accessibilityLabel(lib.playing ? "Pause" : "Play")
                Text(clock(lib.playhead)).font(.title3).monospacedDigit().frame(width: 62, alignment: .leading)
                Spacer()
                edge("Start", lib.start) { lib.setStart(lib.start + $0) }
                edge("End", lib.end) { lib.setEnd(lib.end + $0) }
                Text("\(clock(max(0, lib.end - lib.start))) selected").foregroundStyle(.secondary).monospacedDigit()
            }
            HStack {
                Button("Save as New Clip", action: lib.saveCrop)
                    .buttonStyle(.borderedProminent).keyboardShortcut("s").disabled(!lib.cropped)
                    .help(lib.cropped ? "The original stays as it is" : "Drag the handles on the waveform first")
                Button("Reset", action: lib.resetCrop).disabled(!lib.cropped)
                Text(lib.notice ?? "").foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button { if let u = lib.shareable(), lib.copy(u) { copied.flash() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: copied.done ? "checkmark" : "doc.on.doc")
                            .fontWeight(copied.done ? .bold : .regular)
                            .foregroundStyle(copied.done ? AnyShapeStyle(.green) : AnyShapeStyle(.primary))
                            .contentTransition(.symbolEffect(.replace)).frame(width: 18)
                        Text(copied.done ? "Copied" : "Copy").contentTransition(.opacity)
                    }
                    .frame(width: 74)   // same width in both states, so nothing jumps
                }
                    .keyboardShortcut("c").help("Copy the MP3 so you can paste it into a chat")
                Button { if let u = lib.shareable() { anchor.show(u) } } label: {
                    Label(lib.cropped ? "Share Selection" : "Share", systemImage: "square.and.arrow.up")
                }
                .background(AnchorView(view: anchor.view))
            }
            .controlSize(.large).disabled(lib.sound == nil)
        }
        .padding(24)
    }

    private func edge(_ name: String, _ t: Double, _ move: @escaping (Double) -> Void) -> some View {
        Stepper { Text("\(name) \(clock(t))").monospacedDigit() } onIncrement: { move(0.1) } onDecrement: { move(-0.1) }
    }
}

struct Waveform: View {
    @ObservedObject var lib: Library
    let sound: Sound
    @StateObject private var grab = GrabState()
    private let inset: CGFloat = 12   // room for the handles at the very ends

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width - inset * 2), h = geo.size.height, total = sound.duration
            let x = { (t: Double) in inset + CGFloat(t / total) * w }
            Canvas { ctx, _ in
                let n = sound.peaks.count, step = w / CGFloat(n)
                // Merge bins so bars stay at least 4 pt apart.
                let group = max(1, Int((4 / step).rounded(.up)))
                for b in stride(from: 0, to: n, by: group) {
                    let peak = CGFloat(sound.peaks[b..<min(n, b + group)].max() ?? 0)
                    let bar = max(2, peak * (h - 28)), bx = inset + CGFloat(b) * step
                    let t = Double(b) / Double(n) * total
                    let inside = t >= lib.start && t < lib.end
                    ctx.fill(Path(roundedRect: CGRect(x: bx, y: (h - bar) / 2, width: max(1.5, step * CGFloat(group) - 1.5), height: bar), cornerRadius: 1),
                             with: .color(inside ? .accentColor : .secondary.opacity(0.35)))
                }
            }
            .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.4)))
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    Rectangle().stroke(Color.accentColor, lineWidth: 2)
                        .frame(width: max(0, x(lib.end) - x(lib.start)), height: h).offset(x: x(lib.start))
                    handle("chevron.compact.left", h).offset(x: x(lib.start) - inset)
                    handle("chevron.compact.right", h).offset(x: x(lib.end))
                    Rectangle().fill(.primary).frame(width: 2, height: h).offset(x: x(lib.playhead) - 1)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if grab.part == nil {
                        let ds = abs(g.startLocation.x - (x(lib.start) - inset / 2)), de = abs(g.startLocation.x - (x(lib.end) + inset / 2))
                        grab.part = min(ds, de) > 14 ? .playhead : (ds < de ? .start : .end)
                    }
                    let t = Double((g.location.x - inset) / w) * total
                    switch grab.part! {
                    case .start: lib.setStart(t)
                    case .end: lib.setEnd(t)
                    case .playhead: lib.seek(t)
                    }
                }
                .onEnded { _ in grab.part = nil })
        }
        .accessibilityElement()
        .accessibilityLabel("Waveform. Use the Start and End steppers to crop.")
    }
    private func handle(_ icon: String, _ h: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 4).fill(Color.accentColor).frame(width: inset, height: h)
            .overlay(Image(systemName: icon).foregroundStyle(.white).font(.system(size: 16, weight: .bold)))
            .pointerStyle(.frameResize(position: .leading))
    }
}

struct KeywordSettings: View {
    @ObservedObject var voice: VoiceKeyword

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle("Save a clip when I say:", isOn: Binding(get: { voice.enabled }, set: voice.setEnabled))
                .toggleStyle(.switch).font(.headline)
            HStack {
                TextField("clip that", text: $voice.draft).textFieldStyle(.roundedBorder).onSubmit(voice.saveDraft)
                Button("Save", action: voice.saveDraft).disabled(!voice.canSave)
            }
            Text("Two or three everyday words work best. A short, common word may save clips by accident.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(alignment: .firstTextBaseline) {
                Button(voice.testing ? "Stop" : "Try It") { voice.testing ? voice.stopTest() : voice.startTest() }
                    .disabled(!VoiceKeyword.usable(voice.draft))
                result.font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if let p = voice.problem {
                Label(p, systemImage: "exclamationmark.triangle").font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Text("Your speech is recognised on this Mac and isn't sent anywhere.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(18).frame(width: 330)
        .onDisappear { voice.saveDraft(); voice.draft = voice.phrase; voice.stopTest() }
    }
    @ViewBuilder private var result: some View {
        if voice.testPassed { Label("Heard it", systemImage: "checkmark").foregroundStyle(.green) }
        else if voice.testing {
            Text(voice.testText.isEmpty ? "Say “\(voice.phrase)” now" : "I heard: \(String(voice.testText.suffix(60)))").foregroundStyle(.secondary)
        } else { Text("Check that it hears you. No clip is saved.").foregroundStyle(.secondary) }
    }
}
