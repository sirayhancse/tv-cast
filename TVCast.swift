import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Helpers

let home = NSHomeDirectory()
let tvcastPath = home + "/.local/bin/tvcast"
let videoExts: Set<String> = ["mkv", "mp4", "m4v", "mov", "webm", "avi"]

func runProcess(_ exe: String, _ args: [String], env extra: [String: String] = [:]) async -> (Int32, String) {
    await withCheckedContinuation { cont in
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:\(home)/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            for (k, v) in extra { env[k] = v }
            p.environment = env
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            p.standardInput = FileHandle.nullDevice
            do { try p.run() } catch {
                cont.resume(returning: (-1, error.localizedDescription)); return
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            cont.resume(returning: (p.terminationStatus, String(decoding: data, as: UTF8.self)))
        }
    }
}

func hms(_ s: Double) -> String {
    let t = max(0, Int(s))
    return String(format: "%02d:%02d:%02d", t / 3600, t % 3600 / 60, t % 60)
}

func pretty(_ s: Double) -> String {
    let t = max(0, Int(s))
    return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t % 3600 / 60, t % 60)
                     : String(format: "%d:%02d", t / 60, t % 60)
}

func seconds(_ s: String) -> Double {
    s.split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
}

/// Local view state without the @State macro (the macro plugin is missing from Command Line Tools).
final class Local<T>: ObservableObject {
    @Published var v: T
    init(_ v: T) { self.v = v }
}

struct Video: Identifiable, Hashable {
    let url: URL
    let size: Int64
    let date: Date
    var id: String { url.path }
    var name: String { url.deletingPathExtension().lastPathComponent }
}

struct Device: Identifiable, Hashable {
    let ip: String
    let name: String
    let model: String
    var id: String { ip }
}

struct PendingCast: Identifiable {
    let id = UUID()
    let url: URL
    let resumeAt: Double
}

// MARK: - Live connection to the TV (tvd.py helper keeps one connection open)

let pythonPath = home + "/.local/share/pipx/venvs/catt/bin/python"

final class TVLink {
    private var proc: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var ip = ""
    var onEvent: (([String: Any]) -> Void)?

    func start(ip: String) {
        stop()
        self.ip = ip
        guard let helper = Bundle.main.path(forResource: "tvd", ofType: "py") else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: pythonPath)
        p.arguments = ["-I", "-u", helper, ip]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { h.readabilityHandler = nil; return }
            self?.consume(d)
        }
        p.terminationHandler = { [weak self] dead in
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                guard let self, self.proc === dead else { return }
                self.start(ip: self.ip)   // helper died unexpectedly: restart it
            }
        }
        do { try p.run() } catch { return }
        proc = p
        input = inPipe.fileHandleForWriting
    }

    func stop() {
        let p = proc
        proc = nil
        try? input?.close()
        input = nil
        p?.terminate()
    }

    func send(_ cmd: [String: Any]) {
        guard let input, var d = try? JSONSerialization.data(withJSONObject: cmd) else { return }
        d.append(0x0A)
        try? input.write(contentsOf: d)
    }

    private func consume(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<nl])
            buffer.removeSubrange(buffer.startIndex...nl)
            if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                DispatchQueue.main.async { self.onEvent?(obj) }
            }
        }
    }
}

func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }

// MARK: - Player model

@MainActor
final class Player: ObservableObject {
    static let shared = Player()

    @Published var ip: String = UserDefaults.standard.string(forKey: "tvIP") ?? ""
    @Published var tvName = UserDefaults.standard.string(forKey: "tvName") ?? "TV"
    @Published var online = false
    @Published var title: String?
    @Published var state = "IDLE"
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var volume: Double = 10
    @Published var muted = false
    @Published var subsOn = true
    @Published var busy: String?
    @Published var error: String?
    @Published var keepAwake = false
    @Published var videos: [Video] = []
    @Published var pending: PendingCast?
    @Published var autoFind: Bool = UserDefaults.standard.string(forKey: "tvMode") != "manual"
    @Published var searching = false
    @Published var devices: [Device] = []
    @Published var showPicker = false
    @Published var startVolume: Int = UserDefaults.standard.object(forKey: "startVolume") as? Int ?? 10

    var quitConfirmed = false
    private let link = TVLink()
    private var offlineSince: Date?
    private var lastScan = Date.distantPast
    private var holdUntil = Date.distantPast
    private var volumeHoldUntil = Date.distantPast
    private var draggingVolume = false
    private var lastVolumeSend = Date.distantPast
    private var resume: [String: Double] = UserDefaults.standard.dictionary(forKey: "resume") as? [String: Double] ?? [:]
    private var lastSave = Date.distantPast

    var isPlaying: Bool { state == "PLAYING" || state == "BUFFERING" }
    var active: Bool { title != nil }

    init() {
        loadVideos()
        link.onEvent = { [weak self] e in MainActor.assumeIsolated { self?.handle(e) } }
        Task { await connect() }
        Task { await refreshKeepAwake() }
    }

    @discardableResult
    func tv(_ args: [String]) async -> (Int32, String) {
        await runProcess("/bin/zsh", [tvcastPath] + args, env: ["TV_IP": ip])
    }

    // Events pushed by the TV (play/pause/volume changes from the remote show up here instantly)
    private func handle(_ e: [String: Any]) {
        switch e["type"] as? String {
        case "status":
            if !online { UserDefaults.standard.set(ip, forKey: "tvIP") }
            online = true
            offlineSince = nil
            if let n = e["name"] as? String, n != tvName {
                tvName = n
                UserDefaults.standard.set(n, forKey: "tvName")
            }
            let t = e["title"] as? String
            let st = e["state"] as? String ?? "IDLE"
            let pos = num(e["position"]) ?? 0, dur = num(e["duration"]) ?? 0
            if Date() > holdUntil {
                title = t
                state = t == nil ? "IDLE" : st
                position = pos
                duration = dur
                if t != nil { subsOn = (e["subs"] as? Bool) ?? subsOn }
            }
            if !draggingVolume, Date() > volumeHoldUntil, let v = num(e["volume"]) {
                volume = v
                muted = (e["muted"] as? Bool) ?? false
            }
            if let t, pos > 0 {
                if dur > 0 && dur - pos < 120 { resume[t] = nil } else { resume[t] = pos }
                if Date().timeIntervalSince(lastSave) > 10 {
                    UserDefaults.standard.set(resume, forKey: "resume")
                    lastSave = Date()
                }
            }
        case "offline":
            online = false
            if offlineSince == nil { offlineSince = Date() }
            if autoFind, !searching, let s = offlineSince, Date().timeIntervalSince(s) > 8,
               Date().timeIntervalSince(lastScan) > 30 {
                Task { await findTV() }
            }
        case "error":
            if let m = e["msg"] as? String, busy == nil {
                error = m
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                    if self?.error == m { self?.error = nil }
                }
            }
        default: break
        }
    }

    func resumePoint(_ v: Video) -> Double? {
        guard let r = resume[v.name], r > 60 else { return nil }
        return r
    }

    func requestCast(_ url: URL) {
        if let r = resume[url.deletingPathExtension().lastPathComponent], r > 60 {
            pending = PendingCast(url: url, resumeAt: r)
        } else {
            Task { await cast(url, from: 0) }
        }
    }

    func cast(_ url: URL, from start: Double) async {
        busy = "Sending to \(tvName)…"
        error = nil
        let (code, out) = await tv([url.path, start > 0 ? hms(start) : ""])
        busy = nil
        if code != 0 {
            let lines = out.split(separator: "\n").suffix(4).joined(separator: "\n")
            error = lines.isEmpty ? "The TV didn't respond." : lines
        } else {
            subsOn = out.contains("Subtitles: on")
            holdUntil = .distantPast
            // start every video at a comfortable volume
            volume = Double(startVolume)
            volumeHoldUntil = Date().addingTimeInterval(2)
            link.send(["cmd": "volume", "level": startVolume])
        }
        loadVideos()
        link.send(["cmd": "refresh"])
    }

    private func hold() { holdUntil = Date().addingTimeInterval(1.5) }

    func togglePlay() {
        let cmd = isPlaying ? "pause" : "play"
        state = isPlaying ? "PAUSED" : "PLAYING"
        hold()
        link.send(["cmd": cmd])
    }

    func skip(_ d: Double) { seek(position + d) }

    func seek(_ to: Double) {
        guard active else { return }
        position = min(max(0, to), max(duration - 1, 0))
        hold()
        link.send(["cmd": "seek", "to": position])
    }

    /// Called continuously while the volume slider moves: sends at most ~8 updates a second.
    func volumeChanged(_ v: Double) {
        volume = v.rounded()
        if Date().timeIntervalSince(lastVolumeSend) > 0.12 {
            lastVolumeSend = Date()
            link.send(["cmd": "volume", "level": Int(volume)])
        }
    }

    func volumeEditing(_ editing: Bool) {
        draggingVolume = editing
        if !editing {
            volumeHoldUntil = Date().addingTimeInterval(1.5)
            link.send(["cmd": "volume", "level": Int(volume)])
        }
    }

    func nudgeVolume(_ d: Double) {
        volume = min(100, max(0, volume + d))
        volumeHoldUntil = Date().addingTimeInterval(1.5)
        link.send(["cmd": "volume", "level": Int(volume)])
    }

    func setStartVolume(_ v: Int) {
        startVolume = v
        UserDefaults.standard.set(v, forKey: "startVolume")
    }

    func toggleMute() {
        muted.toggle()
        volumeHoldUntil = Date().addingTimeInterval(1.5)
        link.send(["cmd": "mute", "on": muted])
    }

    func toggleSubs() {
        subsOn.toggle()
        hold()
        link.send(["cmd": "subs", "on": subsOn])
    }

    func stop() {
        title = nil; state = "IDLE"; hold()
        link.send(["cmd": "stop"])
        Task { await tv(["stopserver"]) }
    }

    /// Stops the TV and the Mac's file server right away (used when quitting).
    func stopNow() {
        link.send(["cmd": "stop"])
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [tvcastPath, "stopserver"]
        try? p.run()
        p.waitUntilExit()
        title = nil
    }

    /// Asked when the window is closed or the app quits while a video is on the TV.
    func confirmClose(quitting: Bool) -> Bool {
        guard active, !quitConfirmed else { return true }
        let a = NSAlert()
        a.messageText = "Stop streaming to \(tvName)?"
        a.informativeText = "“\(title ?? "")” is playing on the TV.\n\nStop it, or keep it playing in the background (control it from the TV icon in the menu bar)."
        a.addButton(withTitle: "Stop Streaming & Quit")
        a.addButton(withTitle: quitting ? "Quit, Keep Playing" : "Keep Playing in Background")
        a.addButton(withTitle: "Cancel")
        a.icon = NSApp.applicationIconImage
        switch a.runModal() {
        case .alertFirstButtonReturn:
            stopNow()
            quitConfirmed = true
            if !quitting { DispatchQueue.main.async { NSApp.terminate(nil) } }
            return true
        case .alertSecondButtonReturn:
            if quitting { quitConfirmed = true }
            return true
        default:
            return false
        }
    }

    /// Use a specific TV. manual = the user typed the address (turns off auto-find).
    func use(ip new: String, name: String? = nil, manual: Bool) {
        let v = new.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty else { return }
        ip = v
        if let name { tvName = name }
        UserDefaults.standard.set(v, forKey: "tvIP")
        if manual { setAutoFind(false) }
        online = false
        offlineSince = nil
        link.start(ip: v)
    }

    func setAutoFind(_ on: Bool) {
        autoFind = on
        UserDefaults.standard.set(on ? "auto" : "manual", forKey: "tvMode")
        if on { Task { await findTV() } }
    }

    /// On launch: try the last TV first (fast); if it's gone and auto-find is on, search the network.
    func connect() async {
        if !ip.isEmpty {
            link.start(ip: ip)
            if await fetchName() { return }
        }
        // no saved TV yet, or it's gone: search the network
        if autoFind || ip.isEmpty { await findTV() }
    }

    /// Search the Wi-Fi for Chromecast TVs and pick one (prefers the TV used last time).
    func findTV() async {
        guard !searching else { return }
        searching = true
        lastScan = Date()
        let list = await scan()
        searching = false
        devices = list
        guard !list.isEmpty else {
            // nothing found: try again in 30s while auto-find is on
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                guard let self, self.autoFind, !self.online else { return }
                Task { await self.findTV() }
            }
            return
        }
        let lastName = UserDefaults.standard.string(forKey: "tvName")
        let pick = list.first { $0.ip == ip } ?? list.first { $0.name == lastName } ?? list[0]
        if pick.ip != ip || !online { use(ip: pick.ip, name: pick.name, manual: false) }
    }

    func scan() async -> [Device] {
        let (_, out) = await runProcess(home + "/.local/bin/catt", ["scan"])
        return out.split(separator: "\n").compactMap { line in
            let parts = line.components(separatedBy: " - ")
            guard parts.count >= 2, parts[0].split(separator: ".").count == 4 else { return nil }
            let name = parts.count > 2 ? parts[1..<(parts.count - 1)].joined(separator: " - ") : parts[1]
            return Device(ip: parts[0].trimmingCharacters(in: .whitespaces), name: name, model: parts.count > 2 ? parts.last! : "")
        }
    }

    @discardableResult
    func fetchName() async -> Bool {
        let (code, xml) = await runProcess("/usr/bin/curl", ["-s", "-m", "4", "http://\(ip):8008/ssdp/device-desc.xml"])
        guard code == 0,
              let r1 = xml.range(of: "<friendlyName>"),
              let r2 = xml.range(of: "</friendlyName>", range: r1.upperBound..<xml.endIndex)
        else { return false }
        tvName = String(xml[r1.upperBound..<r2.lowerBound])
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
        UserDefaults.standard.set(tvName, forKey: "tvName")
        UserDefaults.standard.set(ip, forKey: "tvIP")
        return true
    }

    func loadVideos() {
        let fm = FileManager.default
        var found: [Video] = []
        for dir in ["Downloads", "Movies", "Desktop"] {
            let base = URL(fileURLWithPath: home).appendingPathComponent(dir)
            guard let items = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) else { continue }
            for u in items where videoExts.contains(u.pathExtension.lowercased()) {
                let rv = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                found.append(Video(url: u, size: Int64(rv?.fileSize ?? 0), date: rv?.contentModificationDate ?? .distantPast))
            }
        }
        videos = Array(found.sorted { $0.date > $1.date }.prefix(50))
    }

    // Keep the Mac awake with the lid closed / screen locked (pmset disablesleep)
    func refreshKeepAwake() async {
        let (_, out) = await runProcess("/usr/bin/pmset", ["-g"])
        keepAwake = out.split(separator: "\n").contains { $0.contains("SleepDisabled") && $0.trimmingCharacters(in: .whitespaces).hasSuffix("1") }
    }

    func setKeepAwake(_ on: Bool) {
        let src = "do shell script \"/usr/bin/pmset -a disablesleep \(on ? 1 : 0)\" with administrator privileges with prompt \"TV Cast wants to \(on ? "keep your Mac awake when the lid is closed" : "let your Mac sleep normally again").\""
        var err: NSDictionary?
        NSAppleScript(source: src)?.executeAndReturnError(&err)
        Task { await refreshKeepAwake() }
    }
}

// MARK: - Window close guard (asks before closing while a video is on the TV)

final class CloseGuard: NSObject, NSWindowDelegate {
    static let shared = CloseGuard()
    weak var original: NSWindowDelegate?

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (original?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        (original?.responds(to: aSelector) ?? false) ? original : nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        MainActor.assumeIsolated { Player.shared.confirmClose(quitting: false) }
    }
}

struct WindowAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { install(v) }
        return v
    }
    func updateNSView(_ v: NSView, context: Context) { DispatchQueue.main.async { install(v) } }
    private func install(_ v: NSView) {
        guard let w = v.window, !(w.delegate is CloseGuard) else { return }
        CloseGuard.shared.original = w.delegate
        w.delegate = CloseGuard.shared
    }
}

// MARK: - Styling

let accent = LinearGradient(colors: [Color(red: 0.38, green: 0.40, blue: 1.0), Color(red: 0.70, green: 0.30, blue: 0.98)], startPoint: .topLeading, endPoint: .bottomTrailing)

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 18).fill(Color.white.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.08)))
    }
}

struct RoundButton: ButtonStyle {
    var size: CGFloat = 40
    var prominent = false
    func makeBody(configuration: Configuration) -> some View {
        RoundButtonBody(configuration: configuration, size: size, prominent: prominent)
    }
}

struct RoundButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let size: CGFloat
    let prominent: Bool
    @StateObject private var h = Local(false)
    var hover: Bool { h.v }
    var body: some View {
        configuration.label
            .font(.system(size: size * (prominent ? 0.42 : 0.45), weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                Circle().fill(prominent ? AnyShapeStyle(accent) : AnyShapeStyle(Color.white.opacity(hover ? 0.14 : 0.07)))
            )
            .shadow(color: prominent ? Color.purple.opacity(0.5) : .clear, radius: 12, y: 4)
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .onHover { h.v = $0 }
            .contentShape(Circle())
    }
}

// MARK: - Main window

struct ContentView: View {
    @EnvironmentObject var p: Player
    @StateObject private var dropTargetS = Local(false)
    var dropTarget: Bool { dropTargetS.v }

    var body: some View {
        VStack(spacing: 14) {
            header
            NowPlaying()
            keepAwakeCard
            Library()
        }
        .padding(18)
        .padding(.top, 10)
        .frame(minWidth: 430, idealWidth: 470, minHeight: 720, idealHeight: 820)
        .background(
            LinearGradient(colors: [Color(red: 0.06, green: 0.05, blue: 0.13), Color(red: 0.11, green: 0.08, blue: 0.22), Color(red: 0.08, green: 0.08, blue: 0.16)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        )
        .overlay {
            if dropTarget {
                RoundedRectangle(cornerRadius: 22).stroke(accent, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .padding(8)
                    .overlay(Label("Drop to cast", systemImage: "tv.badge.wifi").font(.title2.bold()))
                    .background(Color.black.opacity(0.4))
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let u = urls.first(where: { videoExts.contains($0.pathExtension.lowercased()) }) else { return false }
            p.requestCast(u)
            return true
        } isTargeted: { dropTargetS.v = $0 }
        .confirmationDialog("Continue watching?", isPresented: Binding(get: { p.pending != nil }, set: { if !$0 { p.pending = nil } }), presenting: p.pending) { pc in
            Button("Resume from \(pretty(pc.resumeAt))") { Task { await p.cast(pc.url, from: pc.resumeAt) } }
            Button("Start from the beginning") { Task { await p.cast(pc.url, from: 0) } }
            Button("Cancel", role: .cancel) {}
        } message: { pc in
            Text(pc.url.deletingPathExtension().lastPathComponent)
        }
        .sheet(isPresented: $p.showPicker) { DevicePicker().environmentObject(p) }
        .background(WindowAccessor())
        .background {
            // keyboard: ↑ / ↓ change the TV volume
            Group {
                Button("") { p.nudgeVolume(2) }.keyboardShortcut(.upArrow, modifiers: [])
                Button("") { p.nudgeVolume(-2) }.keyboardShortcut(.downArrow, modifiers: [])
            }
            .opacity(0)
        }
        .preferredColorScheme(.dark)
    }

    var header: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11).fill(accent).frame(width: 42, height: 42)
                Image(systemName: "tv.fill").font(.system(size: 19, weight: .semibold)).foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(p.tvName).font(.system(size: 17, weight: .bold))
                    Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    if p.searching {
                        ProgressView().controlSize(.mini)
                        Text("Searching for TVs…").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Circle().fill(p.online ? Color.green : Color.red).frame(width: 7, height: 7)
                            .shadow(color: p.online ? .green : .red, radius: 3)
                        Text(p.online ? "Connected · \(p.ip)\(p.autoFind ? "" : " (manual)")" : "No TV found · tap to search")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { p.showPicker = true; Task { await p.findTV() } }
            .help("Choose a TV")
            Spacer()
            Menu {
                Button("Choose TV…") { p.showPicker = true; Task { await p.findTV() } }
                Button("Search again") { Task { await p.findTV() } }
                Divider()
                Picker("Volume when a video starts", selection: Binding(get: { p.startVolume }, set: { p.setStartVolume($0) })) {
                    ForEach([5, 10, 15, 20, 25, 30], id: \.self) { Text("\($0)").tag($0) }
                }
                Button("Refresh videos") { p.loadVideos() }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    var keepAwakeCard: some View {
        Card {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(p.keepAwake ? Color.green.opacity(0.2) : Color.white.opacity(0.07)).frame(width: 38, height: 38)
                    Image(systemName: p.keepAwake ? "lock.shield.fill" : "moon.zzz.fill")
                        .foregroundStyle(p.keepAwake ? .green : .secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Keep playing when locked or lid closed").font(.system(size: 13, weight: .semibold))
                    Text(p.keepAwake ? "On: your Mac won't sleep. Turn off when done to save battery."
                                     : "Off: closing the lid puts the Mac to sleep and stops the video.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Toggle("", isOn: Binding(get: { p.keepAwake }, set: { p.setKeepAwake($0) }))
                    .toggleStyle(.switch).labelsHidden()
            }
        }
    }
}

struct NowPlaying: View {
    @EnvironmentObject var p: Player
    @StateObject private var scrubbingS = Local(false)
    @StateObject private var scrubS = Local(0.0)
    var scrubbing: Bool { scrubbingS.v }
    var scrub: Double { scrubS.v }

    var body: some View {
        Card {
            VStack(spacing: 14) {
                artwork
                if let e = p.error {
                    Text(e).font(.caption).foregroundStyle(.red).lineLimit(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                VStack(spacing: 4) {
                    Slider(value: Binding(get: { scrubbing ? scrub : p.position }, set: { scrubS.v = $0 }),
                           in: 0...max(p.duration, 1)) { editing in
                        if editing { scrubS.v = p.position; scrubbingS.v = true }
                        else { scrubbingS.v = false; p.seek(scrubS.v) }
                    }
                    .tint(Color(red: 0.6, green: 0.45, blue: 1))
                    .controlSize(.small)
                    HStack {
                        Text(pretty(scrubbing ? scrub : p.position))
                        Spacer()
                        Text(p.duration > 0 ? "-" + pretty(p.duration - (scrubbing ? scrub : p.position)) : "--:--")
                    }
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
                .disabled(!p.active)

                HStack(spacing: 14) {
                    Button { p.skip(-30) } label: { Image(systemName: "gobackward.30") }.buttonStyle(RoundButton())
                    Button { p.skip(-10) } label: { Image(systemName: "gobackward.10") }.buttonStyle(RoundButton())
                        .keyboardShortcut(.leftArrow, modifiers: [])
                    Button { p.togglePlay() } label: {
                        Image(systemName: p.isPlaying ? "pause.fill" : "play.fill").offset(x: p.isPlaying ? 0 : 2)
                    }
                    .buttonStyle(RoundButton(size: 62, prominent: true))
                    .keyboardShortcut(.space, modifiers: [])
                    Button { p.skip(10) } label: { Image(systemName: "goforward.10") }.buttonStyle(RoundButton())
                        .keyboardShortcut(.rightArrow, modifiers: [])
                    Button { p.skip(30) } label: { Image(systemName: "goforward.30") }.buttonStyle(RoundButton())
                }
                .disabled(!p.active)
                .opacity(p.active ? 1 : 0.45)

                HStack(spacing: 10) {
                    Button { p.toggleMute() } label: {
                        Image(systemName: p.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    }
                    .buttonStyle(RoundButton(size: 32))
                    Slider(value: Binding(get: { p.volume }, set: { p.volumeChanged($0) }), in: 0...100) { editing in
                        p.volumeEditing(editing)
                    }
                    .tint(.white.opacity(0.8)).controlSize(.small)
                    Text("\(Int(p.volume))").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 26)
                    Divider().frame(height: 22)
                    Button { p.toggleSubs() } label: {
                        Image(systemName: p.subsOn ? "captions.bubble.fill" : "captions.bubble")
                    }
                    .buttonStyle(RoundButton(size: 32))
                    .help(p.subsOn ? "Hide subtitles" : "Show subtitles")
                    .disabled(!p.active)
                    Button { p.stop() } label: { Image(systemName: "stop.fill") }
                        .buttonStyle(RoundButton(size: 32))
                        .help("Stop casting")
                        .disabled(!p.active)
                }
            }
        }
    }

    var artwork: some View {
        ZStack(alignment: .topTrailing) {
            RoundedRectangle(cornerRadius: 14)
                .fill(LinearGradient(colors: [Color(red: 0.20, green: 0.18, blue: 0.45), Color(red: 0.42, green: 0.20, blue: 0.55), Color(red: 0.12, green: 0.10, blue: 0.25)], startPoint: .topLeading, endPoint: .bottomTrailing))
            VStack(spacing: 10) {
                if let b = p.busy {
                    ProgressView().controlSize(.large)
                    Text(b).font(.headline)
                } else {
                    Image(systemName: p.active ? "film.stack.fill" : "tv")
                        .font(.system(size: 38)).foregroundStyle(.white.opacity(0.85))
                    Text(p.title ?? "Nothing playing")
                        .font(.system(size: 15, weight: .semibold)).multilineTextAlignment(.center)
                        .lineLimit(3).padding(.horizontal, 16)
                    if !p.active {
                        Text("Pick a video below or drop one here").font(.caption).foregroundStyle(.white.opacity(0.6))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if p.active {
                Text(p.state.capitalized)
                    .font(.caption2.bold())
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(p.isPlaying ? Color.green.opacity(0.25) : Color.orange.opacity(0.25)))
                    .foregroundStyle(p.isPlaying ? .green : .orange)
                    .padding(10)
            }
        }
        .frame(height: 160)
    }
}

struct Library: View {
    @EnvironmentObject var p: Player

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Videos").font(.system(size: 15, weight: .bold))
                    Spacer()
                    Button { p.loadVideos() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).help("Refresh")
                    Button { openFile() } label: { Label("Open…", systemImage: "folder") }
                        .buttonStyle(.borderless)
                }
                if p.videos.isEmpty {
                    Text("No videos found in Downloads, Movies or Desktop.").font(.caption).foregroundStyle(.secondary)
                        .padding(.vertical, 20).frame(maxWidth: .infinity)
                }
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(p.videos) { v in Row(v: v) }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    func openFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie] + (UTType(filenameExtension: "mkv").map { [$0] } ?? [])
        panel.directoryURL = URL(fileURLWithPath: home + "/Downloads")
        if panel.runModal() == .OK, let u = panel.url { p.requestCast(u) }
    }
}

struct Row: View {
    @EnvironmentObject var p: Player
    let v: Video
    @StateObject private var h = Local(false)
    var hover: Bool { h.v }

    var playingThis: Bool { p.title == v.name }

    var body: some View {
        Button { p.requestCast(v.url) } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(playingThis ? AnyShapeStyle(accent) : AnyShapeStyle(Color.white.opacity(0.08)))
                        .frame(width: 38, height: 38)
                    Image(systemName: playingThis ? "waveform" : "film").foregroundStyle(.white)
                        .symbolEffect(.variableColor.iterative, isActive: playingThis && p.isPlaying)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(v.name).font(.system(size: 12.5, weight: .medium)).lineLimit(2).multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        Text(ByteCountFormatter.string(fromByteCount: v.size, countStyle: .file))
                        Text("·")
                        Text(v.date, format: .dateTime.day().month(.abbreviated))
                        if playingThis {
                            Text("Now playing").foregroundStyle(.green)
                        } else if let r = p.resumePoint(v) {
                            Text("Resume \(pretty(r))").foregroundStyle(Color(red: 0.7, green: 0.6, blue: 1))
                        }
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "play.circle.fill").font(.title2)
                    .foregroundStyle(Color(red: 0.6, green: 0.5, blue: 1))
                    .opacity(hover ? 1 : 0)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(hover ? 0.07 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h.v = $0 }
        .disabled(p.busy != nil)
    }
}

struct DevicePicker: View {
    @EnvironmentObject var p: Player
    @Environment(\.dismiss) var dismiss
    @StateObject private var manual = Local("")

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Choose a TV").font(.title3.bold())
                Spacer()
                if p.searching { ProgressView().controlSize(.small) }
                Button { Task { await p.findTV() } } label: { Label("Search", systemImage: "arrow.clockwise") }
                    .disabled(p.searching)
            }
            Toggle("Find my TV automatically", isOn: Binding(get: { p.autoFind }, set: { p.setAutoFind($0) }))
                .toggleStyle(.switch)
            Text("TVs on your Wi-Fi").font(.caption.bold()).foregroundStyle(.secondary)
            VStack(spacing: 6) {
                if p.devices.isEmpty {
                    Text(p.searching ? "Searching… (takes about 6 seconds)" : "No TVs found. Make sure the TV is on and on the same Wi-Fi.")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 60)
                }
                ForEach(p.devices) { d in
                    Button {
                        p.use(ip: d.ip, name: d.name, manual: false)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 8).fill(accent).frame(width: 34, height: 34)
                                Image(systemName: "tv.fill").foregroundStyle(.white)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(d.name).font(.body.weight(.semibold))
                                Text("\(d.model.isEmpty ? "Chromecast" : d.model) · \(d.ip)").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if d.ip == p.ip { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            Divider()
            Text("Or enter the address yourself").font(.caption.bold()).foregroundStyle(.secondary)
            HStack {
                TextField("e.g. 192.168.1.50", text: $manual.v)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { useManual() }
                Button("Use", action: useManual).disabled(manual.v.isEmpty)
            }
            Text("Typing an address turns off automatic search.").font(.caption2).foregroundStyle(.secondary)
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20)
        .frame(width: 400)
        .preferredColorScheme(.dark)
        .onAppear { manual.v = p.autoFind ? "" : p.ip }
    }

    func useManual() {
        p.use(ip: manual.v, manual: true)
        dismiss()
    }
}

// MARK: - Menu bar mini player

struct MiniPlayer: View {
    @EnvironmentObject var p: Player
    @Environment(\.openWindow) var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "tv.fill").foregroundStyle(accent)
                Text(p.tvName).font(.headline)
                Spacer()
                Circle().fill(p.online ? Color.green : Color.red).frame(width: 7, height: 7)
            }
            Text(p.title ?? "Nothing playing").font(.callout).lineLimit(2).foregroundStyle(p.active ? .primary : .secondary)
            if p.active {
                ProgressView(value: p.position, total: max(p.duration, 1)).tint(.purple)
                HStack {
                    Text(pretty(p.position)); Spacer(); Text(pretty(p.duration))
                }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Spacer()
                    Button { p.skip(-30) } label: { Image(systemName: "gobackward.30") }.buttonStyle(RoundButton(size: 34))
                    Button { p.togglePlay() } label: { Image(systemName: p.isPlaying ? "pause.fill" : "play.fill") }
                        .buttonStyle(RoundButton(size: 46, prominent: true))
                    Button { p.skip(30) } label: { Image(systemName: "goforward.30") }.buttonStyle(RoundButton(size: 34))
                    Button { p.stop() } label: { Image(systemName: "stop.fill") }.buttonStyle(RoundButton(size: 34))
                    Spacer()
                }
                HStack {
                    Image(systemName: "speaker.fill").font(.caption)
                    Slider(value: Binding(get: { p.volume }, set: { p.volumeChanged($0) }), in: 0...100) { e in
                        p.volumeEditing(e)
                    }.controlSize(.mini)
                    Image(systemName: "speaker.wave.3.fill").font(.caption)
                }
            }
            Divider()
            Toggle("Keep playing when lid closed", isOn: Binding(get: { p.keepAwake }, set: { p.setKeepAwake($0) }))
                .toggleStyle(.switch).controlSize(.small)
            HStack {
                Button("Open TV Cast") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 290)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { Player.shared.confirmClose(quitting: true) } ? .terminateNow : .terminateCancel
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            if let u = urls.first(where: { videoExts.contains($0.pathExtension.lowercased()) }) {
                Player.shared.requestCast(u)
            }
        }
    }
}

@main
struct TVCastApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var player = Player.shared

    var body: some Scene {
        Window("TV Cast", id: "main") {
            ContentView().environmentObject(player)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 470, height: 820)

        MenuBarExtra {
            MiniPlayer().environmentObject(player)
        } label: {
            Image(systemName: player.isPlaying ? "tv.inset.filled" : "tv")
        }
        .menuBarExtraStyle(.window)
    }
}
