import AppKit
import SwiftUI
import ScreenCaptureKit
import CoreGraphics
import AVFoundation
import UniformTypeIdentifiers
import Carbon.HIToolbox

struct Clip: Identifiable { let url: URL; let info: String; var id: URL { url } }

final class Recorder: NSObject, ObservableObject, SCStreamOutput, SCStreamDelegate, AVAssetWriterDelegate {
    @Published var isReplay = false
    let io = DispatchQueue(label: "buffer")
    var header = Data()
    var segments: [(url: URL, seconds: Double)] = []
    static let shared = Recorder()
    @Published var recording = false
    @Published var busy = false
    @Published var started: Date?
    @Published var status = "Ready. Press ⌥⌘R in game."
    @Published var clips: [Clip] = []
    var stream: SCStream?
    var writer: AVAssetWriter?
    var video: AVAssetWriterInput?
    var audio: AVAssetWriterInput?
    var sessionStarted = false
    var activity: NSObjectProtocol?
    let queue = DispatchQueue(label: "capture", qos: .userInitiated)

    var folder: URL {
        if let p = UserDefaults.standard.string(forKey: "folder"), !p.isEmpty { return URL(fileURLWithPath: p) }
        return FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("GameClips")
    }

    @MainActor func toggle() {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            if recording { await stop() } else { await start() }
            busy = false
        }
    }

    @MainActor func start(replay: Bool = false) async {
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            status = "Allow Screen Recording in System Settings, then quit and reopen."
            return
        }
        let d = UserDefaults.standard
        var height = d.object(forKey: "height") as? Int ?? 1080
        var width = height * 16 / 9
        if height == 0, let m = CGDisplayCopyDisplayMode(CGMainDisplayID()) {
            width = m.pixelWidth; height = m.pixelHeight
        }
        let fps = d.object(forKey: "fps") as? Int ?? 60
        let mbps = d.object(forKey: "mbps") as? Double ?? 16
        let hevc = d.object(forKey: "hevc") as? Bool ?? true
        let sound = d.object(forKey: "sound") as? Bool ?? true
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                status = "No display found."; return
            }
            let me = content.applications.filter { $0.processID == getpid() }
            let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: content.windows.filter { Int($0.windowID) == Overlay.shared.windowNumber })
            let c = SCStreamConfiguration()
            c.width = width
            c.height = height
            c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
            c.queueDepth = 4
            if #available(macOS 14.0, *) { c.captureResolution = .best }
            c.showsCursor = d.object(forKey: "cursor") as? Bool ?? true
            c.capturesAudio = sound
            c.excludesCurrentProcessAudio = true
            c.sampleRate = 48000
            c.channelCount = 2

            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let url = folder.appendingPathComponent("Clip_\(f.string(from: Date()))_\(height)p\(fps).mp4")
            let w: AVAssetWriter
            if replay {
                resetBuffer()
                w = AVAssetWriter(contentType: .mpeg4Movie)
                w.outputFileTypeProfile = .mpeg4AppleHLS
                w.preferredOutputSegmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
                w.delegate = self
            } else {
                w = try AVAssetWriter(outputURL: url, fileType: .mp4)
                w.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
            }
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: Int(mbps * 1_000_000),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: replay ? fps : fps * 2,
                AVVideoAllowFrameReorderingKey: false]
            if !hevc { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
            let settings: [String: Any] = [
                AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
                AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: compression,
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]]
            guard w.canApply(outputSettings: settings, forMediaType: .video) else {
                status = "This Mac can't encode those settings. Lower them."; return
            }
            let v = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            v.expectsMediaDataInRealTime = true
            w.add(v)
            var a: AVAssetWriterInput?
            if sound {
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
                    AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 160_000])
                input.expectsMediaDataInRealTime = true
                w.add(input)
                a = input
            }
            guard replay || w.startWriting() else { status = w.error?.localizedDescription ?? "Can't write file."; return }
            queue.sync { writer = w; video = v; audio = a; sessionStarted = false }
            isReplay = replay

            let s = SCStream(filter: filter, configuration: c, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            if sound { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
            stream = s
            try await s.startCapture()
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Recording")
            recording = true
            started = Date()
            status = replay ? "Replay on. Use your clip keys." : "Recording…"
            NSSound(named: "Pop")?.play()
        } catch {
            queue.sync { if writer?.status == .writing { writer?.cancelWriting() }; writer = nil }
            stream = nil
            status = "Error: \(error.localizedDescription)"
        }
    }

    @MainActor func stop() async {
        try? await stream?.stopCapture()
        stream = nil
        let (w, v, a, got) = queue.sync { () -> (AVAssetWriter?, AVAssetWriterInput?, AVAssetWriterInput?, Bool) in
            let r = (writer, video, audio, sessionStarted)
            writer = nil
            return r
        }
        if let w = w {
            if got {
                v?.markAsFinished()
                a?.markAsFinished()
                await w.finishWriting()
                status = w.status == .completed ? (isReplay ? "Replay off." : "Saved \(w.outputURL.lastPathComponent)") : "Save failed: \(w.error?.localizedDescription ?? "unknown")"
            } else {
                if w.status == .writing { w.cancelWriting() }
                status = "No frames captured."
            }
        }
        if isReplay { resetBuffer(); isReplay = false; status = "Replay off." }
        if let act = activity { ProcessInfo.processInfo.endActivity(act); activity = nil }
        recording = false
        started = nil
        NSSound(named: "Glass")?.play()
        loadClips()
    }

    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let w = writer, b.isValid, w.status == .writing || (isReplay && !sessionStarted && w.status == .unknown) else { return }
        if type == .screen {
            guard let list = CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = list.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
            if !sessionStarted {
                if isReplay {
                    w.initialSegmentStartTime = b.presentationTimeStamp
                    guard w.startWriting() else { return }
                }
                w.startSession(atSourceTime: b.presentationTimeStamp)
                sessionStarted = true
            }
            if video?.isReadyForMoreMediaData == true { video?.append(b) }
        } else if type == .audio, sessionStarted, audio?.isReadyForMoreMediaData == true {
            audio?.append(b)
        }
    }

    func stream(_ s: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            if recording && !busy { await stop(); status = "Capture stopped: \(error.localizedDescription)" }
        }
    }

    func loadClips() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        clips = urls.filter { $0.pathExtension == "mp4" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .map { u in
                let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return Clip(url: u, info: ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
            }
    }
}

struct RecordTab: View {
    @ObservedObject var r = Recorder.shared
    var body: some View {
        VStack(spacing: 18) {
            if let s = r.started { Text(s, style: .timer).font(.system(size: 44, weight: .bold).monospacedDigit()) }
            else { Text("0:00").font(.system(size: 44, weight: .bold)).foregroundStyle(.secondary) }
            Button { r.toggle() } label: {
                Label(r.recording ? "Stop" : "Record", systemImage: r.recording ? "stop.fill" : "record.circle")
                    .font(.title2).frame(width: 180, height: 34)
            }
            .buttonStyle(.borderedProminent).tint(.red).disabled(r.busy)
            Text(r.status).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding()
    }
}

struct SettingsTab: View {
    @ObservedObject var r = Recorder.shared
    @AppStorage("height") var height = 1080
    @AppStorage("fps") var fps = 60
    @AppStorage("mbps") var mbps = 16.0
    @AppStorage("hevc") var hevc = true
    @AppStorage("sound") var sound = true
    @AppStorage("cursor") var cursor = true
    @AppStorage("folder") var folder = ""
    var body: some View {
        Form {
            Picker("Resolution", selection: $height) {
                Text("Native (sharpest)").tag(0); Text("1080p").tag(1080); Text("2K (1440p)").tag(1440); Text("4K (2160p)").tag(2160)
            }
            Picker("Frame rate", selection: $fps) { Text("30").tag(30); Text("60").tag(60); Text("120").tag(120) }
            Slider(value: $mbps, in: 8...50, step: 2) { Text("Bitrate \(Int(mbps)) Mbps") }
            Text("About \(Int(mbps * 7.5)) MB per minute").font(.caption)
            Picker("Codec", selection: $hevc) { Text("HEVC (best)").tag(true); Text("H.264 (compatible)").tag(false) }
            Toggle("Record game audio", isOn: $sound)
            Toggle("Show cursor", isOn: $cursor)
            HStack {
                Text(r.folder.path).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Change Folder") {
                    let p = NSOpenPanel()
                    p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
                    if p.runModal() == .OK, let u = p.url { folder = u.path; r.loadClips() }
                }
            }
        }.padding().disabled(r.recording)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        Overlay.shared.create()
        Hotkeys.shared.setup()
    }
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard Recorder.shared.recording else { return .terminateNow }
        Task { @MainActor in
            await Recorder.shared.stop()
            app.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main struct ClipRecApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @ObservedObject var r = Recorder.shared
    var body: some Scene {
        WindowGroup("ClipRec") {
            MainView()
        }
        MenuBarExtra("ClipRec", systemImage: r.recording ? "record.circle.fill" : "record.circle") {
            Button(r.recording ? "Stop Recording" : "Start Recording") { r.toggle() }
                .disabled(r.busy)
            Divider()
            Button(r.isReplay ? "Turn Replay Off" : "Turn Replay On") { r.toggleReplay() }
                .disabled(r.busy || (r.recording && !r.isReplay))
            Menu("Save last clip") {
                Button("10 seconds") { r.clip(10) }.disabled(!r.isReplay)
                Button("30 seconds") { r.clip(30) }.disabled(!r.isReplay)
                Button("2 minutes") { r.clip(120) }.disabled(!r.isReplay)
                Button("4 minutes") { r.clip(240) }.disabled(!r.isReplay)
                Button("5 minutes") { r.clip(300) }.disabled(!r.isReplay)
            }
            Divider()
            Button("Open Clips Folder") { NSWorkspace.shared.open(r.folder) }
            Button("Open ClipRec") { NSApp.activate(ignoringOtherApps: true) }
            Divider()
            Button("Quit ClipRec") { NSApp.terminate(nil) }
        }
    }
}
