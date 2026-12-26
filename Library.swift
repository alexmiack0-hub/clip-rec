import SwiftUI
import AVKit

struct MainView: View {
    @StateObject var nav = Nav()
    @ObservedObject var r = Recorder.shared
    var body: some View {
        NavigationSplitView {
            List(selection: $nav.page) {
                Section("Library") {
                    Label("All Clips", systemImage: "film.stack").tag("clips")
                    Label("Edited Clips", systemImage: "scissors").tag("edited")
                    Label("Highlights", systemImage: "star").tag("highlights")
                }
                Section("Capture") {
                    Label("Record", systemImage: "record.circle").tag("record")
                }
                Section("App") {
                    Label("Settings", systemImage: "gearshape").tag("settings")
                    Label("More", systemImage: "ellipsis.circle").tag("more")
                }
            }
            .navigationSplitViewColumnWidth(170)
            .safeAreaInset(edge: .bottom) {
                Button { r.toggle() } label: {
                    Label(r.recording ? "Stop" : "Record", systemImage: r.recording ? "stop.fill" : "record.circle")
                        .frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).tint(.red).controlSize(.large).disabled(r.busy).padding(10)
            }
        } detail: {
            switch nav.page {
            case "record": RecordTab()
            case "settings":
                TabView {
                    SettingsTab().tabItem { Label("Video", systemImage: "video") }
                    KeysTab().tabItem { Label("Clipping & Keys", systemImage: "keyboard") }
                }.padding()
            case "more":
                MoreTab()
            default:
                if let u = nav.open { EditorView(url: u, close: { nav.open = nil }).id(u) }
                else { Gallery(open: { nav.open = $0 }, section: nav.page ?? "clips") }
            }
        }
        .frame(minWidth: 900, minHeight: 600).preferredColorScheme(.dark)
    }
}

final class Nav: ObservableObject {
    @Published var page: String? = "clips"
    @Published var open: URL?
}

final class Thumb: ObservableObject {
    @Published var image: NSImage?
    @MainActor func load(_ url: URL) async {
        let g = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        g.maximumSize = CGSize(width: 480, height: 270)
        if let cg = try? await g.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image {
            image = NSImage(cgImage: cg, size: .zero)
        }
    }
}

struct Card: View {
    let clip: Clip
    @StateObject var thumb = Thumb()
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                Color.black
                if let i = thumb.image { Image(nsImage: i).resizable().scaledToFit() }
                Image(systemName: "play.circle.fill").font(.largeTitle).opacity(0.8)
            }.aspectRatio(16/9, contentMode: .fit).cornerRadius(10)
            Text(clip.url.deletingPathExtension().lastPathComponent).lineLimit(1)
            Text(clip.info).font(.caption).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .task { await thumb.load(clip.url) }
    }
}

struct Gallery: View {
    @ObservedObject var r = Recorder.shared
    let open: (URL) -> Void
    var section: String = "clips"
    var visibleClips: [Clip] {
        switch section {
        case "edited": return r.clips.filter { $0.url.deletingPathExtension().lastPathComponent.contains("_edit") }
        case "highlights": return r.clips.filter { $0.url.lastPathComponent.localizedCaseInsensitiveContains("highlight") }
        default: return r.clips
        }
    }
    var heading: String {
        switch section {
        case "edited": return "Edited Clips"
        case "highlights": return "Highlights"
        default: return "All Clips"
        }
    }
    var body: some View {
        ScrollView {
            if visibleClips.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: section == "highlights" ? "star" : "film.stack")
                        .font(.system(size: 34)).foregroundStyle(.secondary)
                    Text(section == "highlights" ? "No highlights yet" : (section == "edited" ? "No edited clips yet" : "No clips yet"))
                        .font(.title3.weight(.semibold))
                    Text(section == "edited" ? "Export an edited clip to see it here." : "Record or save a replay clip to get started.")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 220)
                .padding(40)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 16)], spacing: 20) {
                ForEach(visibleClips) { c in Button { open(c.url) } label: { Card(clip: c) }.buttonStyle(.plain) }
            }.padding(20)
        }
        .navigationTitle(heading)
        .toolbar {
            Button("Refresh") { r.loadClips() }
            Button("Open Folder") { NSWorkspace.shared.open(r.folder) }
        }
        .onAppear { r.loadClips() }
    }
}

struct MoreTab: View {
    @ObservedObject var r = Recorder.shared
    @AppStorage("launchAtLoginInfoSeen") var loginInfoSeen = false
    var body: some View {
        Form {
            Section("Quick actions") {
                Button("Open clips folder") { NSWorkspace.shared.open(r.folder) }
                Button("Refresh clip library") { r.loadClips() }
                Button("Show ClipRec in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                }
            }
            Section("Storage") {
                LabeledContent("Save location", value: r.folder.path)
                LabeledContent("Saved clips", value: "\\(r.clips.count)")
            }
            Section("About") {
                LabeledContent("ClipRec", value: "Game capture & replay")
                Text("Use Settings for recording quality, keyboard shortcuts, and overlay controls.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
        .navigationTitle("More")
        .onAppear { r.loadClips() }
    }
}

final class Editor: ObservableObject {
    let url: URL
    let player: AVPlayer
    @Published var duration = 0.0
    @Published var start = 0.0
    @Published var end = 0.0
    @Published var speed = 1.0
    @Published var mute = false
    @Published var message = ""
    @Published var exporting = false
    init(url: URL) { self.url = url; player = AVPlayer(url: url) }
    var now: Double { min(max(player.currentTime().seconds, 0), duration) }
    func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 60000) }
    func seek(_ s: Double) { player.seek(to: time(s), toleranceBefore: .zero, toleranceAfter: .zero) }

    @MainActor func load() async {
        if let d = try? await AVURLAsset(url: url).load(.duration) { duration = d.seconds; end = d.seconds }
    }
    func preview() {
        seek(start)
        player.currentItem?.forwardPlaybackEndTime = time(end)
        player.isMuted = mute
        player.playImmediately(atRate: Float(speed))
    }
    @MainActor func export() async {
        guard end - start > 0.2 else { message = "Selection is too short."; return }
        exporting = true
        defer { exporting = false }
        do {
            let asset = AVURLAsset(url: url)
            let mix = AVMutableComposition()
            let range = CMTimeRange(start: time(start), end: time(end))
            for t in try await asset.load(.tracks) {
                if t.mediaType == .audio && mute { continue }
                let n = mix.addMutableTrack(withMediaType: t.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)
                let r = range.intersection(try await t.load(.timeRange))
                try n?.insertTimeRange(r, of: t, at: r.start - range.start)
            }
            if speed != 1 {
                mix.scaleTimeRange(CMTimeRange(start: .zero, duration: mix.duration),
                                   toDuration: time(mix.duration.seconds / speed))
            }
            let preset = speed == 1 ? AVAssetExportPresetPassthrough : AVAssetExportPresetHEVCHighestQuality
            guard let x = AVAssetExportSession(asset: mix, presetName: preset) else { message = "Can't export."; return }
            let out = url.deletingLastPathComponent().appendingPathComponent(
                url.deletingPathExtension().lastPathComponent + "_edit\(Int(Date().timeIntervalSince1970)).mp4")
            x.outputURL = out
            x.outputFileType = .mp4
            await x.export()
            message = x.status == .completed ? "Saved \(out.lastPathComponent)" : "Failed: \(x.error?.localizedDescription ?? "unknown")"
            Recorder.shared.loadClips()
        } catch { message = error.localizedDescription }
    }
}

struct PlayerBox: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = .floating
        v.showsFullScreenToggleButton = true
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {}
}

struct EditorView: View {
    @StateObject var e: Editor
    let close: () -> Void
    init(url: URL, close: @escaping () -> Void) {
        _e = StateObject(wrappedValue: Editor(url: url))
        self.close = close
    }
    var body: some View {
        VStack(spacing: 12) {
            PlayerBox(player: e.player).cornerRadius(10)
            trim("Start", $e.start) { e.start = min(e.now, e.end) }
            trim("End", $e.end) { e.end = max(e.now, e.start) }
            HStack {
                Picker("Speed", selection: $e.speed) {
                    Text("0.5×").tag(0.5); Text("1×").tag(1.0); Text("2×").tag(2.0)
                }.pickerStyle(.segmented).frame(width: 200)
                Toggle("Mute", isOn: $e.mute)
                Spacer()
                Button("Preview") { e.preview() }
                Button(e.exporting ? "Exporting…" : "Export Clip") { Task { await e.export() } }
                    .buttonStyle(.borderedProminent).disabled(e.exporting || e.duration == 0)
            }
            Text(e.message).font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .navigationTitle(e.url.lastPathComponent)
        .toolbar {
            Button("Back") { close() }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([e.url]) }
            Button("Trash") {
                try? FileManager.default.trashItem(at: e.url, resultingItemURL: nil)
                close()
            }
        }
        .task { await e.load() }
        .onDisappear { e.player.pause() }
    }
    func trim(_ name: String, _ value: Binding<Double>, set: @escaping () -> Void) -> some View {
        HStack {
            Text(name).frame(width: 40, alignment: .leading)
            Slider(value: Binding(get: { value.wrappedValue }, set: { v in
                value.wrappedValue = name == "Start" ? min(v, e.end) : max(v, e.start)
                e.player.pause()
                e.player.currentItem?.forwardPlaybackEndTime = .invalid
                e.seek(value.wrappedValue)
            }), in: 0...max(e.duration, 0.1))
            Text(String(format: "%.1fs", value.wrappedValue)).monospacedDigit().frame(width: 60)
            Button("Use Playhead", action: set)
        }
    }
}
