import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import Carbon.HIToolbox

extension Recorder {
    var bufferDir: URL { FileManager.default.temporaryDirectory.appendingPathComponent("ClipRecBuffer") }
    func resetBuffer() {
        io.sync {
            segments = []; header = Data()
            try? FileManager.default.removeItem(at: bufferDir)
            try? FileManager.default.createDirectory(at: bufferDir, withIntermediateDirectories: true)
        }
    }
    func assetWriter(_ w: AVAssetWriter, didOutputSegmentData data: Data, segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
        let seconds = segmentReport?.trackReports.first(where: { $0.mediaType == .video })?.duration.seconds ?? 1
        io.async { [self] in
            if segmentType == .initialization { header = data; return }
            let url = bufferDir.appendingPathComponent(UUID().uuidString)
            guard (try? data.write(to: url)) != nil else { return }
            segments.append((url, seconds))
            var total = segments.reduce(0) { $0 + $1.seconds }
            while let first = segments.first, total - first.seconds > 305 {
                try? FileManager.default.removeItem(at: first.url)
                total -= first.seconds
                segments.removeFirst()
            }
        }
    }
    @MainActor func toggleReplay() {
        guard !busy, !recording || isReplay else { status = "Stop recording first."; return }
        busy = true
        Task { @MainActor in
            if isReplay { await stop() } else { await start(replay: true) }
            busy = false
        }
    }
    @MainActor func clip(_ length: Double) {
        guard isReplay else { status = "Turn on replay first."; NSSound.beep(); return }
        status = "Saving clip…"
        let out = folder
        io.asyncAfter(deadline: .now() + 1.1) { [weak self] in
            guard let self else { return }
            // Capture the init segment and fragment list after pending writer callbacks
            // have had time to arrive. The serial queue prevents concurrent mutation.
            let initData = self.header
            let availableSegments = self.segments
            var picked: [URL] = []
            var total = 0.0
            for segment in availableSegments.reversed() where total < length {
                picked.insert(segment.url, at: 0)
                total += segment.seconds
            }
            let raw = FileManager.default.temporaryDirectory.appendingPathComponent("\\(UUID().uuidString).mp4")
            guard !initData.isEmpty, !picked.isEmpty,
                  FileManager.default.createFile(atPath: raw.path, contents: initData),
                  let handle = try? FileHandle(forWritingTo: raw) else {
                Task { @MainActor in self.status = "Replay buffer is still warming up. Try again in a moment." }
                return
            }
            do {
                try handle.seekToEnd()
                for url in picked { try handle.write(contentsOf: Data(contentsOf: url)) }
                try handle.close()
            } catch {
                try? FileManager.default.removeItem(at: raw)
                Task { @MainActor in self.status = "Clip failed: \\(error.localizedDescription)" }
                return
            }
            Task { @MainActor in await self.finishClip(raw, into: out, seconds: Int(length)) }
        }
    }
    @MainActor func finishClip(_ raw: URL, into dir: URL, seconds: Int) async {
        defer { try? FileManager.default.removeItem(at: raw) }
        do {
            let asset = AVURLAsset(url: raw)
            let tracks = try await asset.load(.tracks)
            var ranges: [CMTimeRange] = []
            for t in tracks { ranges.append(try await t.load(.timeRange)) }
            guard let base = ranges.map({ $0.start }).min() else { status = "Clip was empty."; return }
            let mix = AVMutableComposition()
            for (t, r) in zip(tracks, ranges) {
                let n = mix.addMutableTrack(withMediaType: t.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)
                try n?.insertTimeRange(r, of: t, at: r.start - base)
            }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard let x = AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetPassthrough) else { status = "Can't export."; return }
            let out = dir.appendingPathComponent("Clip_\(Int(Date().timeIntervalSince1970))_last\(seconds)s.mp4")
            x.outputURL = out
            x.outputFileType = .mp4
            await x.export()
            status = x.status == .completed ? "Saved \(out.lastPathComponent)" : "Clip failed: \(x.error?.localizedDescription ?? "unknown")"
            if x.status == .completed { NSSound(named: "Glass")?.play() }
            loadClips()
        } catch { status = "Clip failed: \(error.localizedDescription)" }
    }
}

struct Bind: Codable, Equatable { var code: UInt32; var mods: UInt32; var name: String }

final class Hotkeys: ObservableObject {
    static let shared = Hotkeys()
    let titles = ["Start / stop recording", "Clip last 5 minutes", "Clip last 4 minutes", "Clip last 2 minutes",
                  "Clip last 30 seconds", "Clip last 10 seconds", "Replay on / off", "Overlay on / off"]
    let lengths: [Double] = [300, 240, 120, 30, 10]
    @Published var binds: [Bind] = []
    @Published var listening: Int?
    @Published var note = ""
    var refs: [EventHotKeyRef?] = []
    var monitor: Any?

    func setup() {
        let m = UInt32(cmdKey | optionKey)
        let keys: [(UInt32, String)] = [(15,"R"),(18,"1"),(19,"2"),(20,"3"),(21,"4"),(23,"5"),(11,"B"),(31,"O")]
        binds = keys.map { Bind(code: $0.0, mods: m, name: "⌥⌘" + $0.1) }
        if let d = UserDefaults.standard.data(forKey: "binds"),
           let saved = try? JSONDecoder().decode([Bind].self, from: d), saved.count == binds.count { binds = saved }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let i = Int(id.id)
            Task { @MainActor in Hotkeys.shared.run(i) }
            return noErr
        }, 1, &spec, nil, nil)
        register()
    }
    @MainActor func run(_ i: Int) {
        let r = Recorder.shared
        switch i {
        case 0: r.toggle()
        case 1...5: r.clip(lengths[i - 1])
        case 6: r.toggleReplay()
        default: Overlay.shared.on.toggle()
        }
    }
    func unregister() { refs.forEach { if let r = $0 { UnregisterEventHotKey(r) } }; refs = [] }
    func register() {
        unregister()
        for (i, b) in binds.enumerated() {
            var ref: EventHotKeyRef?
            if RegisterEventHotKey(b.code, b.mods, EventHotKeyID(signature: 0x434C5052, id: UInt32(i)),
                                   GetApplicationEventTarget(), 0, &ref) != noErr { note = "\(b.name) is taken by another app." }
            refs.append(ref)
        }
    }
    func listen(_ i: Int) {
        stopListening()
        unregister()
        listening = i
        note = "Press a shortcut with ⌘, ⌥ or ⌃. Esc cancels."
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self = self else { return e }
            if e.keyCode == 53 { self.note = ""; self.stopListening(); return nil }
            var mods = 0, text = ""
            if e.modifierFlags.contains(.control) { mods |= controlKey; text += "⌃" }
            if e.modifierFlags.contains(.option) { mods |= optionKey; text += "⌥" }
            if e.modifierFlags.contains(.shift) { mods |= shiftKey; text += "⇧" }
            if e.modifierFlags.contains(.command) { mods |= cmdKey; text += "⌘" }
            guard mods & (controlKey | optionKey | cmdKey) != 0 else { return nil }
            let b = Bind(code: UInt32(e.keyCode), mods: UInt32(mods), name: text + (e.charactersIgnoringModifiers ?? "?").uppercased())
            if self.binds.enumerated().contains(where: { $0.offset != i && $0.element.code == b.code && $0.element.mods == b.mods }) {
                self.note = "Already used. Try another."; return nil
            }
            self.binds[i] = b
            UserDefaults.standard.set(try? JSONEncoder().encode(self.binds), forKey: "binds")
            self.note = ""
            self.stopListening()
            return nil
        }
    }
    func stopListening() {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil; listening = nil; register() }
    }
}

final class Overlay: ObservableObject {
    static let shared = Overlay()
    @Published var on = UserDefaults.standard.bool(forKey: "overlay") { didSet { UserDefaults.standard.set(on, forKey: "overlay"); apply() } }
    @Published var right = UserDefaults.standard.bool(forKey: "overlayRight") { didSet { UserDefaults.standard.set(right, forKey: "overlayRight"); place() } }
    @Published var down: Set<Int> = []
    var panel: NSPanel?
    var timer: Timer?
    var windowNumber: Int { panel?.windowNumber ?? -1 }
    let codes: [CGKeyCode] = [18,19,20,21,12,13,14,15,0,1,2,3,56,59,49]

    func create() {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 235),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false; p.backgroundColor = .clear; p.ignoresMouseEvents = true
        p.level = .screenSaver; p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = NSHostingView(rootView: OverlayView())
        panel = p
        place()
        p.orderFrontRegardless()
        apply()
    }
    func place() {
        guard let f = NSScreen.screens.first?.frame else { return }
        panel?.setFrameOrigin(NSPoint(x: right ? f.maxX - 340 : f.minX + 20, y: f.minY + 20))
    }
    func apply() {
        timer?.invalidate(); timer = nil; down = []
        guard on else { return }
        if !CGPreflightListenEventAccess() { CGRequestListenEventAccess() }
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            var now = Set(self.codes.filter { CGEventSource.keyState(.combinedSessionState, key: $0) }.map { Int($0) })
            for (i, b) in [CGMouseButton.left, .center, .right].enumerated()
            where CGEventSource.buttonState(.combinedSessionState, button: b) { now.insert(1000 + i) }
            if now != self.down { self.down = now }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}

struct OverlayView: View {
    @ObservedObject var o = Overlay.shared
    func key(_ label: String, _ code: Int, _ width: CGFloat = 40) -> some View {
        Text(label)
            .font(.system(size: 12, weight: .heavy, design: .rounded))
            .foregroundColor(o.down.contains(code) ? Color.black : Color.white.opacity(0.96))
            .frame(width: width, height: 34)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(o.down.contains(code) ? Color(red: 1.0, green: 0.58, blue: 0.16) : Color(red: 0.10, green: 0.11, blue: 0.14).opacity(0.92))
            )
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.white.opacity(o.down.contains(code) ? 0.0 : 0.16), lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 3, y: 2)
    }
    var body: some View {
        if o.on {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("KEYBOARD & MOUSE").font(.system(size: 9, weight: .bold, design: .rounded))
                        .tracking(1.2).foregroundColor(.white.opacity(0.65))
                    Spacer()
                    Circle().fill(Color.green).frame(width: 5, height: 5)
                }
                HStack(spacing: 4) { key("1",18); key("2",19); key("3",20); key("4",21) }
                HStack(spacing: 4) { key("Q",12); key("W",13); key("E",14); key("R",15) }
                HStack(spacing: 4) { key("A",0); key("S",1); key("D",2); key("F",3) }
                HStack(spacing: 4) { key("SHIFT",56,62); key("CTRL",59,50); key("SPACE",49,110) }
                HStack(spacing: 4) { key("LMB",1000,62); key("MMB",1001,50); key("RMB",1002,62) }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.68)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.14), lineWidth: 1))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
    }
}

struct KeysTab: View {
    @ObservedObject var k = Hotkeys.shared
    @ObservedObject var o = Overlay.shared
    @ObservedObject var r = Recorder.shared
    var body: some View {
        Form {
            Button(r.isReplay ? "Turn Replay Off" : "Turn Replay On") { r.toggleReplay() }.disabled(r.busy)
            Text(r.status).font(.caption)
            Toggle("Keyboard & mouse overlay", isOn: $o.on)
            Toggle("Overlay on the right", isOn: $o.right)
            ForEach(k.binds.indices, id: \.self) { i in
                HStack {
                    Text(k.titles[i])
                    Spacer()
                    if (1...5).contains(i) { Button("Clip now") { r.clip(k.lengths[i - 1]) }.disabled(!r.isReplay) }
                    Button(k.listening == i ? "Press keys…" : k.binds[i].name) { k.listen(i) }.frame(width: 110)
                }
            }
            Text(k.note).font(.caption).foregroundStyle(.orange)
        }.padding().onDisappear { k.stopListening() }
    }
}
