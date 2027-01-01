// Claude Remote Control Launcher — keeps `claude rc` running in a background pty for every checked project folder.
import SwiftUI
import AppKit
import Darwin
import ServiceManagement

/// Demo mode (for screenshots/videos): RCL_DEMO_ROOT=<folder> simulates sessions, spawns nothing.
enum Demo {
    static let root = ProcessInfo.processInfo.environment["RCL_DEMO_ROOT"]
    static var on: Bool { root != nil }
    static let trustFolders: Set<String> = ["acme-api"]
}

// MARK: - Process utilities

enum ProcTools {
    /// Current working directory of a process.
    static func cwd(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    /// Running `claude rc` / `claude remote-control` processes (and wrappers) whose cwd is folder.
    static func rcPids(in folder: String) -> [pid_t] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", "claude (rc|remote-control)( |$)"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [] }
        p.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let me = getpid()
        let target = (folder as NSString).standardizingPath
        return text.split(separator: "\n").compactMap { pid_t($0) }.filter { pid in
            pid != me && cwd(of: pid).map { ($0 as NSString).standardizingPath == target } == true
        }
    }

    /// SIGTERM, then SIGKILL whatever is still alive after 1.5s.
    static func kill(_ pids: [pid_t]) {
        guard !pids.isEmpty else { return }
        pids.forEach { Darwin.kill($0, SIGTERM) }
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline, pids.contains(where: { Darwin.kill($0, 0) == 0 }) { usleep(100_000) }
        pids.filter { Darwin.kill($0, 0) == 0 }.forEach { Darwin.kill($0, SIGKILL) }
    }
}

// MARK: - Permission mode for new sessions

enum PermissionMode: String, CaseIterable, Identifiable {
    case bypass = "bypassPermissions", auto, acceptEdits, plan, manual = "default"

    static let key = "permissionMode"
    /// Mode for folders without their own setting.
    static let fallback = PermissionMode.bypass

    var id: String { rawValue }
    var label: String {
        switch self {
        case .bypass: return "Allow all"
        case .auto: return "Auto"
        case .acceptEdits: return "Accept edits"
        case .plan: return "Plan"
        case .manual: return "Manual"
        }
    }
}

// MARK: - Folder trust prompt

/// The "Trust this folder?" question `claude rc` is waiting on, if any.
enum TrustPrompt: Equatable {
    /// Older Claude Code: "Trust this folder? [y/N]".
    case yesNo
    /// Claude Code 2.1.358: "No, cancel" / "Yes, I trust this folder" menu, with "No" preselected.
    case menu(onYes: Bool)

    /// Reads terminal output with ANSI codes removed. Words may be glued together (gaps are cursor moves), so spaces are ignored.
    init?(_ output: String) {
        let text = output.filter { !$0.isWhitespace }
        guard let question = text.range(of: "Trustthisfolder?", options: [.backwards, .caseInsensitive]) else {
            if text.suffix(250).contains("[y/N]") { self = .yesNo; return }
            return nil
        }
        let answer = text[question.upperBound...]
        if answer.contains("Yes,Itrustthisfolder"), answer.contains("entertoconfirm") {
            let cursor = answer.range(of: "❯", options: .backwards)
            self = .menu(onYes: cursor.map { answer[$0.upperBound...].hasPrefix("Yes,Itrustthisfolder") } ?? false)
        } else if answer.hasPrefix("[y/N]"), answer.count < 10 {
            self = .yesNo
        } else {
            return nil
        }
    }
}

// MARK: - Runner (one claude rc per project)

final class Runner: ObservableObject {
    enum State: Equatable { case stopped, starting, running, restarting(Int) }

    let folder: String
    @Published private(set) var state: State = .stopped
    @Published private(set) var sessionURL: URL?
    @Published private(set) var lastLine: String = ""
    @Published private(set) var needsTrust = false
    /// Permission mode the running process was started with.
    @Published private(set) var activeMode: PermissionMode?

    private var process: Process?
    private var stdinPipe: Pipe?
    private var wanted = false
    private var failures = 0
    private var buffer = ""
    /// The user clicked Trust & Start; the "Yes" answer is being picked in the prompt.
    private var approving = false
    /// Latest terminal output, in memory only: nothing is logged to disk.
    private var recent = ""

    init(folder: String) {
        self.folder = folder
        // Versions before 1.3.1 kept an ever-growing log file per folder; remove it.
        if !Demo.on {
            try? FileManager.default.removeItem(at: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/RCLauncher/\(name).log"))
        }
    }

    var name: String { (folder as NSString).lastPathComponent }

    /// Writes the recent output to one temporary file (overwritten each time) and opens it.
    func showOutput() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rclauncher-output.txt")
        let text = Self.stripANSI(Self.spaced(recent))
        guard (try? Data(text.utf8).write(to: url)) != nil else { return }
        NSWorkspace.shared.open(url)
    }

    func start() {
        wanted = true
        if Demo.on { demoStart(); return }
        guard process == nil else { return }
        state = .starting
        DispatchQueue.global().async { [self] in
            // Kill any rc already running in this folder, then start fresh.
            ProcTools.kill(ProcTools.rcPids(in: folder))
            DispatchQueue.main.async { self.spawn() }
        }
    }

    func stop() {
        wanted = false
        if Demo.on { state = .stopped; sessionURL = nil; needsTrust = false; return }
        let p = process
        process = nil
        state = .stopped
        sessionURL = nil
        clearPrompt()
        DispatchQueue.global().async { [folder] in
            if let p, p.isRunning { ProcTools.kill([p.processIdentifier]) }
            ProcTools.kill(ProcTools.rcPids(in: folder))
        }
    }

    /// Synchronous cleanup on app quit.
    func stopNow() {
        wanted = false
        if Demo.on { return }
        if let p = process, p.isRunning { ProcTools.kill([p.processIdentifier]) }
        ProcTools.kill(ProcTools.rcPids(in: folder))
        process = nil
    }

    /// User-approved answer to the folder trust prompt. Called only from the Trust & Start button.
    func approveTrust() {
        if Demo.on {
            needsTrust = false; lastLine = "Connecting to claude.ai…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.demoConnect() }
            return
        }
        guard needsTrust, !approving, let prompt = TrustPrompt(buffer) else { return }
        needsTrust = false
        switch prompt {
        case .yesNo: send("y\r")
        case .menu(onYes: true): send("\r")
        case .menu(onYes: false):
            // "No, cancel" is preselected: move down, then consume() confirms once the cursor is on Yes.
            approving = true
            send("\u{1B}[B")
            let asked = process
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.approving, self.process === asked else { return }
                self.approving = false
                self.needsTrust = TrustPrompt(self.buffer) != nil
            }
        }
    }

    private func send(_ keys: String) { stdinPipe?.fileHandleForWriting.write(Data(keys.utf8)) }

    private func clearPrompt() { buffer = ""; needsTrust = false; approving = false }

    private func demoStart() {
        state = .starting
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
            guard wanted else { return }
            state = .running
            lastLine = "Connecting to claude.ai…"
            if Demo.trustFolders.contains(name) { needsTrust = true }
            else { DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.demoConnect() } }
        }
    }

    private func demoConnect() {
        guard wanted else { return }
        let id = String((0..<22).map { _ in "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789".randomElement()! })
        sessionURL = URL(string: "https://claude.ai/code?environment=env_01\(id)")
    }

    func restart() {
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.start() }
    }

    private func spawn() {
        guard wanted, process == nil else { return }
        let mode = Manager.shared.mode(for: folder)
        let p = Process()
        // `script` gives claude a pty so its interactive UI works; a login shell provides PATH.
        p.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        p.arguments = ["-q", "/dev/null", "/bin/zsh", "-lc", "stty cols 200 rows 50; exec claude rc --spawn=same-dir --permission-mode \(mode.rawValue)"]
        p.currentDirectoryURL = URL(fileURLWithPath: folder)
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        p.environment = env
        let input = Pipe(), output = Pipe()
        p.standardInput = input   // kept open (avoids EOF); written only to answer the trust prompt
        p.standardOutput = output
        p.standardError = output
        stdinPipe = input
        clearPrompt()

        remember("\n===== start \(Date()) =====\n")
        output.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            let text = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async { self?.consume(text) }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.exited(proc) }
        }
        do {
            try p.run()
            process = p
            activeMode = mode
            state = .running
        } catch {
            remember("spawn failed: \(error)\n")
            scheduleRestart()
        }
    }

    private func exited(_ proc: Process) {
        guard proc === process else { return }
        process = nil
        sessionURL = nil
        clearPrompt()
        remember("\n===== exited status \(proc.terminationStatus) \(Date()) =====\n")
        if wanted { scheduleRestart() } else { state = .stopped }
    }

    private func scheduleRestart() {
        failures += 1
        let delay = min(60, 3 * failures)
        state = .restarting(delay)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in
            guard let self, self.wanted, self.process == nil else { return }
            self.spawn()
        }
    }

    private func consume(_ text: String) {
        remember(text)
        let clean = Self.stripANSI(text)
        buffer = String((buffer + clean).suffix(20_000))
        if let url = Self.lastURL(in: buffer) {
            if sessionURL != url { failures = 0 }
            sessionURL = url
        }
        let prompt = sessionURL == nil ? TrustPrompt(buffer) : nil
        if approving, prompt == .menu(onYes: true) { approving = false; send("\r"); return }
        needsTrust = prompt != nil && !approving
        if let line = Self.stripANSI(Self.spaced(text)).split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .last(where: { !$0.isEmpty }) {
            lastLine = String(line.prefix(120))
        }
    }

    private func remember(_ s: String) { recent = String((recent + s).suffix(20_000)) }

    /// Claude Code draws gaps between words as cursor moves; turn those into spaces so status text is readable.
    static func spaced(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1B}\\[[0-9]*[GC]", with: " ", options: .regularExpression)
    }

    static func stripANSI(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]|\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)|\u{1B}[()][A-Z0-9]|\u{1B}[=>]",
                               with: "", options: .regularExpression)
    }

    static func lastURL(in s: String) -> URL? {
        guard let re = try? NSRegularExpression(pattern: "https://claude\\.ai/code[^\\s\"'<>]*") else { return nil }
        let ns = s as NSString
        guard let m = re.matches(in: s, range: NSRange(location: 0, length: ns.length)).last else { return nil }
        return URL(string: ns.substring(with: m.range))
    }
}

// MARK: - Manager (settings + folder list)

final class Manager: ObservableObject {
    static let shared = Manager()

    @Published var root: String
    @Published private(set) var folders: [String] = []
    @Published private(set) var checked: Set<String>
    @Published var defaultMode: PermissionMode {
        didSet { defaults.set(defaultMode.rawValue, forKey: PermissionMode.key) }
    }
    /// Per-folder overrides (folder path -> mode); folders not listed use defaultMode.
    @Published private(set) var folderModes: [String: PermissionMode]
    private(set) var runners: [String: Runner] = [:]
    private let defaults = Demo.on ? UserDefaults(suiteName: "rclauncher.demo")! : UserDefaults.standard

    /// Root shown in the UI, with the home folder abbreviated.
    var displayRoot: String { Demo.on ? "~/Projects" : (root as NSString).abbreviatingWithTildeInPath }

    private init() {
        let defaultRoot = Demo.root ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Projects").path
        // v2: default root is ~/Projects (replaces the stored value once).
        if !Demo.on, defaults.integer(forKey: "rootVersion") < 2 {
            defaults.set(defaultRoot, forKey: "root"); defaults.set(2, forKey: "rootVersion")
        }
        root = defaults.string(forKey: "root") ?? defaultRoot
        checked = Set(defaults.stringArray(forKey: "checked") ?? [])
        defaultMode = defaults.string(forKey: PermissionMode.key).flatMap(PermissionMode.init) ?? .fallback
        folderModes = (defaults.dictionary(forKey: "folderModes") as? [String: String] ?? [:])
            .compactMapValues(PermissionMode.init)
        refresh()
        if !Demo.on, defaults.stringArray(forKey: "checked") == nil {
            // First-run default: the 6 most recently modified projects in pilots (last 7 days).
            let pilots = (root as NSString).appendingPathComponent("pilots")
            checked = Set(Self.recent(in: pilots, limit: 6, days: 7))
            save()
        }
    }

    func runner(_ folder: String) -> Runner {
        if let r = runners[folder] { return r }
        let r = Runner(folder: folder)
        runners[folder] = r
        return r
    }

    private var childCache: [String: [String]] = [:]

    /// Expandable subfolders. Projects themselves (git repo / package) are not expanded.
    func children(of folder: String) -> [String] {
        if let c = childCache[folder] { return c }
        let fm = FileManager.default
        let isProject = [".git", "package.json", "Package.swift"].contains {
            fm.fileExists(atPath: (folder as NSString).appendingPathComponent($0))
        }
        let c = isProject ? [] : Self.subfolders(of: folder)
            .filter { !$0.hasSuffix("/node_modules") }
            .sorted { Self.mtime($0) > Self.mtime($1) }
        childCache[folder] = c
        return c
    }

    /// Checked folders outside the current root.
    var outsideChecked: [String] { checked.filter { !$0.hasPrefix(root + "/") }.sorted() }

    func refresh() {
        childCache = [:]
        objectWillChange.send()
        folders = Self.subfolders(of: root)
            .sorted { Self.mtime($0) > Self.mtime($1) }
    }

    func mode(for folder: String) -> PermissionMode { folderModes[folder] ?? defaultMode }

    /// nil = follow the default.
    func setMode(_ mode: PermissionMode?, for folder: String) {
        folderModes[folder] = mode
        defaults.set(folderModes.mapValues(\.rawValue), forKey: "folderModes")
    }

    func startAll() { checked.sorted().forEach { runner($0).start() } }

    func setChecked(_ folder: String, _ on: Bool) {
        if on { checked.insert(folder); runner(folder).start() }
        else { checked.remove(folder); runner(folder).stop() }
        save()
    }

    func chooseRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: root)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        root = url.path
        defaults.set(root, forKey: "root")
        refresh()
    }

    func shutdown() { runners.values.forEach { $0.stopNow() } }

    private func save() { defaults.set(Array(checked).sorted(), forKey: "checked") }

    static func subfolders(of root: String) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        return names.compactMap { n in
            guard !n.hasPrefix("."), !n.hasPrefix("_"), !n.hasSuffix(".worktrees") else { return nil }
            let path = (root as NSString).appendingPathComponent(n)
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue ? path : nil
        }
    }

    static func mtime(_ path: String) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? .distantPast
    }

    static func recent(in root: String, limit: Int, days: Double) -> [String] {
        let cutoff = Date().addingTimeInterval(-days * 86_400)
        return subfolders(of: root).filter { mtime($0) > cutoff && !$0.hasSuffix("/rclauncher") }
            .sorted { mtime($0) > mtime($1) }.prefix(limit).map { $0 }
    }
}

// MARK: - UI

struct RowView: View {
    let folder: String
    @ObservedObject var runner: Runner
    @ObservedObject var manager = Manager.shared

    var body: some View {
        HStack(spacing: 8) {
            Toggle("", isOn: Binding(get: { manager.checked.contains(folder) },
                                     set: { manager.setChecked(folder, $0) }))
                .labelsHidden()
            Circle().fill(color).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(runner.name).font(.system(size: 13, weight: .medium))
                if manager.checked.contains(folder) {
                    Text(statusText).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if runner.needsTrust {
                Button("Trust & Start") { runner.approveTrust() }.controlSize(.small)
                    .help("Approve Claude Code trusting this folder (answers Yes to its prompt)")
            }
            if let url = runner.sessionURL {
                Button("Open") { if !Demo.on { NSWorkspace.shared.open(url) } }.controlSize(.small)
            }
            if manager.checked.contains(folder) {
                if let active = runner.activeMode, runner.state == .running, active != manager.mode(for: folder) {
                    Button("Restart to apply") { runner.restart() }.controlSize(.small)
                        .help("Running in \(active.label) mode. Restarting interrupts this folder's sessions.")
                }
                Picker("", selection: Binding(get: { manager.folderModes[folder] },
                                              set: { manager.setMode($0, for: folder) })) {
                    Text("Default (\(manager.defaultMode.label))").tag(PermissionMode?.none)
                    Divider()
                    ForEach(PermissionMode.allCases) { Text($0.label).tag(PermissionMode?.some($0)) }
                }
                .labelsHidden().controlSize(.small).fixedSize()
                .help("Permission mode for new sessions in this folder")
                Button { runner.restart() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Restart")
                Button { runner.showOutput() } label: { Image(systemName: "doc.text") }
                    .buttonStyle(.borderless).help("Recent output")
            }
        }
        .padding(.vertical, 2)
    }

    private var color: Color {
        switch runner.state {
        case .running: return runner.needsTrust ? .red : (runner.sessionURL == nil ? .yellow : .green)
        case .starting, .restarting: return .orange
        case .stopped: return .gray.opacity(0.4)
        }
    }

    private var statusText: String {
        switch runner.state {
        case .stopped: return "Stopped"
        case .starting: return "Starting…"
        case .restarting(let s): return "Exited — restarting in \(s)s"
        case .running: if runner.needsTrust { return "Folder trust approval needed" }
            return runner.sessionURL?.absoluteString ?? (runner.lastLine.isEmpty ? "Running" : runner.lastLine)
        }
    }
}

struct TreeRow: View {
    let folder: String
    let depth: Int
    var expandable = true
    @ObservedObject var manager = Manager.shared
    @State private var expanded: Bool

    init(folder: String, depth: Int, expandable: Bool = true) {
        self.folder = folder; self.depth = depth; self.expandable = expandable
        // Folders containing a checked folder start expanded.
        _expanded = State(initialValue: Manager.shared.checked.contains { $0.hasPrefix(folder + "/") })
    }

    var body: some View {
        let kids = expandable ? manager.children(of: folder) : []
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                if kids.isEmpty {
                    Color.clear.frame(width: 14)
                } else {
                    Button { expanded.toggle() } label: {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold)).frame(width: 14)
                    }.buttonStyle(.borderless)
                }
                RowView(folder: folder, runner: manager.runner(folder))
            }
            .padding(.leading, CGFloat(depth) * 18)
            .padding(.vertical, 2)
            if expanded {
                ForEach(kids, id: \.self) { TreeRow(folder: $0, depth: depth + 1) }
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject var manager = Manager.shared
    @State private var loginItem = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "folder")
                Text(manager.displayRoot).font(.system(size: 12)).lineLimit(1).truncationMode(.head)
                Spacer()
                Button("Change…") { manager.chooseRoot() }
                Button { manager.refresh() } label: { Image(systemName: "arrow.clockwise") }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !manager.outsideChecked.isEmpty {
                        Text("Checked folders outside root").font(.system(size: 11)).foregroundStyle(.secondary).padding(.vertical, 4)
                        ForEach(manager.outsideChecked, id: \.self) { f in
                            TreeRow(folder: f, depth: 0, expandable: false)
                        }
                        Divider().padding(.vertical, 4)
                    }
                    ForEach(manager.folders, id: \.self) { f in TreeRow(folder: f, depth: 0) }
                }
                .padding(.horizontal, 6)
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            HStack {
                Text("\(manager.checked.count) folder\(manager.checked.count == 1 ? "" : "s") running").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Picker("Default permissions", selection: $manager.defaultMode) {
                    ForEach(PermissionMode.allCases) { Text($0.label).tag($0) }
                }
                .font(.system(size: 11)).controlSize(.small).fixedSize()
                .help("Permission mode for folders set to Default. Applies to a folder the next time it restarts.")
                Toggle("Launch at login", isOn: $loginItem)
                    .toggleStyle(.checkbox).font(.system(size: 11))
                    .onChange(of: loginItem) { _, on in
                        guard !Demo.on else { return }
                        UserDefaults.standard.set(on, forKey: "launchAtLogin")
                        do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
                        catch { loginItem = SMAppService.mainApp.status == .enabled }
                    }
            }
        }
        .padding(12)
        .frame(minWidth: 640, minHeight: 420)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        // Re-register the login item if the app was moved/renamed since it was turned on.
        // Launch at login is on by default; the window's checkbox turns it off.
        let wantLogin = UserDefaults.standard.object(forKey: "launchAtLogin") as? Bool ?? true
        if !Demo.on, wantLogin, SMAppService.mainApp.status != .enabled {
            try? SMAppService.mainApp.register()
            UserDefaults.standard.set(true, forKey: "launchAtLogin")
        }
        Manager.shared.startAll()
    }
    func applicationWillTerminate(_ n: Notification) { Manager.shared.shutdown() }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
}

@main
struct RCLauncherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Claude Remote Control Launcher", id: "main") { ContentView() }
            .defaultSize(width: 720, height: 560)
        MenuBarExtra("RC", systemImage: "antenna.radiowaves.left.and.right") {
            Button("Open Window") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
            Divider()
            Button("Quit (stops all rc)") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
    }
}
