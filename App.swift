import SwiftUI
import UniformTypeIdentifiers
import Darwin

struct Transfer: Identifiable, Codable, Sendable {
    var id = UUID()
    var name: String
    var source: String
    var paused: Bool
    var savePath: String? = nil
    var uploadedBytes: Int64? = nil
}
struct Preferences: Codable, Sendable {
    var folder: String
    var seedRatio = 0.0
    var downloadKiB = 0
    var uploadKiB = 0
    var removeCompleted = false
}
struct Snapshot: Sendable {
    var name = ""
    var progress = 0.0
    var down = 0
    var up = 0
    var peers = 0
    var state = "Starting"
    var error = ""
    var uploaded: Int64 = 0
    var size: Int64 = 0
    var moveState = ""
    var moveError = ""
    var moveToken = ""
}
func hex(_ s: String) -> String { s.utf8.map { String(format: "%02x", $0) }.joined() }
func unhex(_ s: String) -> String {
    let chars = Array(s.utf8)
    guard chars.count % 2 == 0 else { return "" }
    var bytes = [UInt8]()
    for i in stride(from: 0, to: chars.count, by: 2) {
        guard let b = UInt8(String(decoding: chars[i...i+1], as: UTF8.self), radix: 16) else { return "" }
        bytes.append(b)
    }
    return String(decoding: bytes, as: UTF8.self)
}
final class Engine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Drift.engine", qos: .utility)
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var buffer = Data()
    private var known = [UUID: Bool]()
    private var limitsKey = ""
    private func start() throws {
        if process?.isRunning == true { return }
        process = nil; input = nil; output = nil; buffer = Data(); known.removeAll(); limitsKey = ""
        guard let executable = Bundle.main.url(forAuxiliaryExecutable: "DriftEngine") else {
            throw NSError(domain: "Drift", code: 1, userInfo: [NSLocalizedDescriptionKey: "Engine executable is missing."])
        }
        let p = Process(), stdin = Pipe(), stdout = Pipe()
        p.executableURL = executable
        p.standardInput = stdin; p.standardOutput = stdout
        p.standardError = FileHandle.nullDevice
        try p.run()
        process = p
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
    }
    private func request(_ fields: [String]) throws -> [String] {
        guard let input, let output else { throw NSError(domain: "Drift", code: 2) }
        try input.write(contentsOf: Data((fields.joined(separator: "\t") + "\n").utf8))
        while !buffer.contains(10) {
            let chunk = output.availableData
            guard !chunk.isEmpty else {
                throw NSError(domain: "Drift", code: 3, userInfo: [NSLocalizedDescriptionKey: "Engine stopped unexpectedly."])
            }
            buffer.append(chunk)
        }
        let end = buffer.firstIndex(of: 10)!
        let line = String(decoding: buffer[..<end], as: UTF8.self)
        buffer.removeSubrange(...end)
        let parts = line.components(separatedBy: "\t")
        if parts.first == "ERR" {
            throw NSError(domain: "Drift", code: 4, userInfo: [NSLocalizedDescriptionKey: parts.count > 1 ? unhex(parts[1]) : "Transfer failed."])
        }
        return parts
    }
    func refresh(_ items: [Transfer], preferences: Preferences, completion: @escaping @Sendable ([UUID: Snapshot], String?) -> Void) {
        queue.async {
            var result = [UUID: Snapshot]()
            do {
                try self.start()
                let key = "\(preferences.downloadKiB):\(preferences.uploadKiB)"
                if self.limitsKey != key {
                    _ = try self.request(["SETTINGS", "global", String(preferences.downloadKiB * 1024), String(preferences.uploadKiB * 1024)])
                    self.limitsKey = key
                }
                let ids = Set(items.map(\.id))
                for id in Array(self.known.keys) where !ids.contains(id) {
                    _ = try self.request(["REMOVE", id.uuidString]); self.known.removeValue(forKey: id)
                }
                for item in items {
                    let id = item.id.uuidString
                    do {
                        if self.known[item.id] == nil {
                            var source = item.source
                            if source.hasPrefix("file://"), let url = URL(string: source) { source = url.path }
                            _ = try self.request(["ADD", id, hex(source), hex(item.savePath ?? preferences.folder), item.paused ? "1" : "0"])
                            self.known[item.id] = item.paused
                        } else if self.known[item.id] != item.paused {
                            _ = try self.request([item.paused ? "PAUSE" : "RESUME", id])
                            self.known[item.id] = item.paused
                        }
                        let r = try self.request(["STATUS", id])
                        guard r.count >= 8, r[0] == "STATUS" else { continue }
                        result[item.id] = Snapshot(name: unhex(r[1]), progress: Double(r[2]) ?? 0,
                            down: Int(r[3]) ?? 0, up: Int(r[4]) ?? 0, peers: Int(r[5]) ?? 0,
                            state: unhex(r[6]), error: unhex(r[7]),
                            uploaded: r.count > 8 ? (Int64(r[8]) ?? 0) : 0,
                            size: r.count > 9 ? (Int64(r[9]) ?? 0) : 0,
                            moveState: r.count > 10 ? unhex(r[10]) : "",
                            moveError: r.count > 11 ? unhex(r[11]) : "",
                            moveToken: r.count > 12 ? r[12] : "")
                    } catch {
                        result[item.id] = Snapshot(state: "Error", error: error.localizedDescription)
                    }
                }
                completion(result, nil)
            } catch {
                completion(result, error.localizedDescription)
            }
        }
    }
    func move(_ id: UUID, to path: String, token: UUID, completion: @escaping @Sendable (String?) -> Void) {
        queue.async {
            do {
                try self.start()
                guard self.known[id] != nil else {
                    throw NSError(domain: "Drift", code: 5, userInfo: [NSLocalizedDescriptionKey: "The transfer is not loaded in the engine."])
                }
                _ = try self.request(["MOVE", id.uuidString, hex(path), token.uuidString])
                completion(nil)
            } catch { completion(error.localizedDescription) }
        }
    }
    func action(_ command: String, id: UUID, completion: @escaping @Sendable (String?, String?) -> Void) {
        queue.async {
            do {
                try self.start()
                if self.known[id] == nil {
                    if command == "REMOVE" { completion(nil, nil); return }
                    throw NSError(domain: "Drift", code: 5, userInfo: [NSLocalizedDescriptionKey: "The transfer is not loaded in the engine."])
                }
                let reply = try self.request([command, id.uuidString])
                if command == "REMOVE" || command == "DELETE" { self.known.removeValue(forKey: id) }
                let value = reply.count > 1 ? unhex(reply[1]) : nil
                completion(reply.first == "VALUE" ? value : nil, reply.first == "WARN" ? value : nil)
            } catch { completion(nil, error.localizedDescription) }
        }
    }
    deinit { try? input?.close(); process?.terminate() }
}
func speedText(_ bytes: Int) -> String {
    let value = max(0, bytes)
    if value < 1000 { return "\(value) B/s" }
    if value < 1_000_000 { return String(format: "%.1f KB/s", Double(value) / 1000) }
    if value < 1_000_000_000 { return String(format: "%.1f MB/s", Double(value) / 1_000_000) }
    return String(format: "%.1f GB/s", Double(value) / 1_000_000_000)
}
@MainActor final class DockSpeedMonitor {
    static let shared = DockSpeedMonitor()
    let base: NSImage = {
        if let url = Bundle.main.url(forResource: "DriftIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) { return image }
        return NSImage(size: NSSize(width: 512, height: 512))
    }()
    private var last = ""
    func update(down: Int, up: Int) {
        guard down > 0 else {
            if !last.isEmpty { NSApp.applicationIconImage = nil; last = "" }
            return
        }
        let labels = up > 0 ? ["↓ " + speedText(down), "↑ " + speedText(up)] : ["↓ " + speedText(down)]
        let key = labels.joined(separator: "|")
        guard key != last else { return }
        last = key
        let icon = NSImage(size: NSSize(width: 512, height: 512))
        icon.lockFocus()
        base.draw(in: NSRect(x: 0, y: 0, width: 512, height: 512), from: .zero, operation: .sourceOver, fraction: 1)
        for (index, label) in labels.enumerated() {
            let badge: NSRect
            if labels.count == 1 {
                badge = NSRect(x: 15, y: 30, width: 482, height: 126)
            } else {
                badge = NSRect(x: 15, y: index == 0 ? 132 : 18, width: 482, height: 108)
            }
            let shape = NSBezierPath(roundedRect: badge, xRadius: badge.height / 2, yRadius: badge.height / 2)
            NSColor.white.setFill()
            shape.fill()
            NSColor(calibratedWhite: 0.08, alpha: 0.25).setStroke()
            shape.lineWidth = 2
            shape.stroke()
            var fontSize: CGFloat = labels.count == 1 ? 90 : 78
            var attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold),
                .foregroundColor: NSColor(calibratedWhite: 0.05, alpha: 1)
            ]
            let text = label as NSString
            while text.size(withAttributes: attributes).width > 448 && fontSize > 36 {
                fontSize -= 1
                attributes[.font] = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)
            }
            let size = text.size(withAttributes: attributes)
            let colored = NSMutableAttributedString(string: label, attributes: attributes)
            colored.addAttribute(.foregroundColor, value: index == 0
                ? NSColor(calibratedRed: 0.0, green: 0.48, blue: 0.18, alpha: 1)
                : NSColor(calibratedRed: 0.78, green: 0.08, blue: 0.12, alpha: 1), range: NSRange(location: 0, length: 1))
            colored.draw(at: NSPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2))
        }
        icon.unlockFocus()
        NSApp.applicationIconImage = icon
    }
}
@MainActor final class Store: ObservableObject {
    @Published var items: [Transfer] = []
    @Published var snapshots: [UUID: Snapshot] = [:]
    @Published var engineError: String?
    @Published var actionError: String?
    @Published private(set) var moving = [UUID: String]() {
        didSet { MoveActivity.count = moving.count }
    }
    private var moveTokens = [UUID: UUID]()
    private var startedMoves = Set<UUID>()
    private var removing = Set<UUID>()
    @Published var preferences: Preferences
    var folder: String { preferences.folder }
    var speeds: (down: Int, up: Int) {
        items.filter { !$0.paused }.reduce(into: (down: 0, up: 0)) { total, item in
            if let snapshot = snapshots[item.id] {
                total.down += max(0, snapshot.down)
                total.up += max(0, snapshot.up)
            }
        }
    }
    private var lastUploads = [UUID: Int64]()
    private let engine = Engine()
    private var busy = false
    private var timer: Timer?
    private let key = "DriftQueue"
    init() {
        let defaultFolder = UserDefaults.standard.string(forKey: "DriftFolder") ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].appendingPathComponent("Drift").path
        let savedPreferences = UserDefaults.standard.data(forKey: "DriftPreferences").flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) }
        preferences = savedPreferences ?? Preferences(folder: defaultFolder)
        if let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode([Transfer].self, from: data) {
            items = saved.map { item in
                var copy = item
                if copy.savePath == nil { copy.savePath = defaultFolder }
                return copy
            }
        }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        signal(SIGPIPE, SIG_IGN)
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }
    func refresh() {
        guard !busy else { return }
        busy = true
        engine.refresh(items.filter { !removing.contains($0.id) }, preferences: preferences) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                self.snapshots = result; self.engineError = error; self.busy = false
                self.finishMoves(result)
                self.applyCompletionRules(result)
                let speeds = self.speeds
                DockSpeedMonitor.shared.update(down: speeds.down, up: speeds.up)
            }
        }
    }
    private func applyCompletionRules(_ result: [UUID: Snapshot]) {
        var changed = false
        var pausedByRule = false
        var completed = [UUID]()
        for i in items.indices {
            let id = items[i].id
            guard !removing.contains(id), moving[id] == nil, let snapshot = result[id] else { continue }
            let previous = lastUploads[id] ?? 0
            let delta = snapshot.uploaded >= previous ? snapshot.uploaded - previous : snapshot.uploaded
            lastUploads[id] = snapshot.uploaded
            if delta > 0 {
                items[i].uploadedBytes = (items[i].uploadedBytes ?? 0) + delta
                changed = true
            }
            guard !items[i].paused, snapshot.state == "Seeding" || snapshot.state == "Finished" else { continue }
            if preferences.removeCompleted {
                completed.append(id)
            } else if preferences.seedRatio > 0, snapshot.size > 0,
                      Double(items[i].uploadedBytes ?? 0) / Double(snapshot.size) >= preferences.seedRatio {
                items[i].paused = true
                changed = true
                pausedByRule = true
            }
        }
        if changed { persistQueue() }
        for id in completed { action("REMOVE", id) }
        if pausedByRule { refresh() }
    }
    private func persistQueue() {
        if let data = try? JSONEncoder().encode(items) { UserDefaults.standard.set(data, forKey: key) }
    }
    func updatePreferences(_ draft: Preferences) {
        preferences = draft
        if let data = try? JSONEncoder().encode(draft) { UserDefaults.standard.set(data, forKey: "DriftPreferences") }
        try? FileManager.default.createDirectory(atPath: draft.folder, withIntermediateDirectories: true)
        refresh()
    }
    func save() {
        if let data = try? JSONEncoder().encode(items) { UserDefaults.standard.set(data, forKey: key) }
        refresh()
    }
    func add(_ source: String, name: String) {
        guard !items.contains(where: { $0.source == source }) else { return }
        items.append(Transfer(name: name, source: source, paused: false, savePath: folder)); save()
    }
    @discardableResult func addMagnet(_ source: String) -> Bool {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: source), components.scheme?.lowercased() == "magnet",
              let xt = components.queryItems?.first(where: { $0.name == "xt" })?.value,
              xt.lowercased().hasPrefix("urn:btih:") || xt.lowercased().hasPrefix("urn:btmh:") else { return false }
        add(source, name: components.queryItems?.first(where: { $0.name == "dn" })?.value ?? "Magnet transfer")
        return true
    }
    func importFile(_ url: URL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Drift/Torrents")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let copy = dir.appendingPathComponent(UUID().uuidString).appendingPathExtension("torrent")
        try FileManager.default.copyItem(at: url, to: copy)
        add(copy.path, name: url.deletingPathExtension().lastPathComponent)
    }
    func toggle(_ id: UUID) {
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].paused.toggle(); save() }
    }
    var finishedItems: [Transfer] {
        items.filter { item in
            guard moving[item.id] == nil, !removing.contains(item.id), let snapshot = snapshots[item.id] else { return false }
            guard snapshot.error.isEmpty else { return false }
            return snapshot.state == "Seeding" || snapshot.state == "Finished"
                || (snapshot.state == "Paused" && snapshot.progress >= 1)
        }
    }
    func action(_ command: String, _ id: UUID) {
        let deleting = command == "REMOVE" || command == "DELETE"
        if deleting && (removing.contains(id) || moving[id] != nil) { return }
        if deleting { removing.insert(id) }
        engine.action(command, id: id) { [weak self] value, error in
            Task { @MainActor in
                guard let self else { return }
                if deleting {
                    self.removing.remove(id)
                    if error == nil || error?.hasPrefix("Torrent removed") == true || error?.hasPrefix("Files could not") == true {
                        self.items.removeAll { $0.id == id }; self.lastUploads.removeValue(forKey: id); self.save()
                    }
                }
                if command == "COPY", let value {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                }
                if let error { self.actionError = error }
            }
        }
    }
    func chooseLocation(_ item: Transfer) {
        guard moving[item.id] == nil, !removing.contains(item.id) else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Move"
        panel.message = "Choose the download folder for this torrent."
        panel.directoryURL = URL(fileURLWithPath: item.savePath ?? folder, isDirectory: true)
        guard panel.runModal() == .OK, let destination = panel.url?.standardizedFileURL.path else { return }
        let current = URL(fileURLWithPath: item.savePath ?? folder, isDirectory: true).standardizedFileURL.path
        guard destination != current else { return }
        let token = UUID()
        moveTokens[item.id] = token
        moving[item.id] = destination
        engine.move(item.id, to: destination, token: token) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.moving.removeValue(forKey: item.id)
                    self.moveTokens.removeValue(forKey: item.id)
                    self.actionError = error
                } else {
                    self.startedMoves.insert(item.id)
                    self.refresh()
                }
            }
        }
    }
    private func finishMoves(_ result: [UUID: Snapshot]) {
        var changed = false
        for id in Array(startedMoves) {
            guard let snapshot = result[id], let destination = moving[id],
                  snapshot.moveToken == moveTokens[id]?.uuidString else { continue }
            if snapshot.moveState == "Moved" {
                if let index = items.firstIndex(where: { $0.id == id }) {
                    items[index].savePath = destination
                    changed = true
                }
            } else if snapshot.moveState == "Failed" {
                actionError = "Could not move the torrent: " + snapshot.moveError
            } else { continue }
            startedMoves.remove(id)
            moveTokens.removeValue(forKey: id)
            moving.removeValue(forKey: id)
        }
        if changed { persistQueue() }
    }
    func openFolder(_ item: Transfer) {
        let root = URL(fileURLWithPath: item.savePath ?? folder, isDirectory: true)
        let name = snapshots[item.id]?.name ?? item.name
        let candidate = root.appendingPathComponent(name)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) {
            if isDirectory.boolValue { NSWorkspace.shared.open(candidate) }
            else { NSWorkspace.shared.activateFileViewerSelecting([candidate]) }
        } else { NSWorkspace.shared.open(root) }
    }
}
struct SettingsView: View {
    @ObservedObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Preferences
    @State private var isDefaultHandler = false
    @State private var handlerMessage = ""
    @State private var changingHandler = false
    private func updateHandlerStatus() {
        guard let example = URL(string: "magnet:?xt=urn:btih:1234567890123456789012345678901234567890"),
              let handler = NSWorkspace.shared.urlForApplication(toOpen: example) else {
            isDefaultHandler = false; return
        }
        isDefaultHandler = handler.resolvingSymlinksInPath().standardizedFileURL == Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
    }
    private func setDefaultHandler() {
        changingHandler = true
        handlerMessage = ""
        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: "magnet") { error in
            Task { @MainActor in
                changingHandler = false
                handlerMessage = error?.localizedDescription ?? "Default magnet handler updated."
                updateHandlerStatus()
            }
        }
    }
    init(store: Store) {
        self.store = store
        _draft = State(initialValue: store.preferences)
    }
    private var valid: Bool {
        !draft.folder.isEmpty && draft.seedRatio.isFinite && (0...1000).contains(draft.seedRatio)
        && (0...2_000_000).contains(draft.downloadKiB) && (0...2_000_000).contains(draft.uploadKiB)
    }
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: draft.folder, isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url { draft.folder = url.path }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Settings", systemImage: "gearshape").font(.title2.bold())
            GroupBox("Download location") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(draft.folder).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Choose…", action: chooseFolder)
                    }
                    Text("Applies to new torrents. Existing torrents keep their location.")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(8)
            }
            GroupBox("Transfer limits") {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Seed ratio limit")
                        Spacer()
                        TextField("Unlimited", value: $draft.seedRatio, format: .number.precision(.fractionLength(0...2)))
                            .frame(width: 90).multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("Download speed")
                        Spacer()
                        TextField("Unlimited", value: $draft.downloadKiB, format: .number.grouping(.never))
                            .frame(width: 90).multilineTextAlignment(.trailing)
                        Text("KiB/s").foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Upload speed")
                        Spacer()
                        TextField("Unlimited", value: $draft.uploadKiB, format: .number.grouping(.never))
                            .frame(width: 90).multilineTextAlignment(.trailing)
                        Text("KiB/s").foregroundStyle(.secondary)
                    }
                    Text("Use 0 for unlimited. A seed ratio of 1.0 pauses seeding after uploading the torrent’s size.")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(8)
            }
            Toggle("Remove torrents when download completes", isOn: $draft.removeCompleted)
            GroupBox("Magnet links") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(isDefaultHandler ? "Drift Torrent is the default handler" : "Open magnet links from browsers")
                        Spacer()
                        Button(isDefaultHandler ? "Default" : "Make Default", action: setDefaultHandler)
                            .disabled(isDefaultHandler || changingHandler)
                    }
                    if !handlerMessage.isEmpty {
                        Text(handlerMessage).font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(8)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { store.updatePreferences(draft); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }.padding(24).frame(width: 470)
        .onAppear { updateHandlerStatus() }
    }
}
struct Deletion: Identifiable {
    let id = UUID()
    let items: [Transfer]
    let files: Bool
    init(item: Transfer, files: Bool) { self.items = [item]; self.files = files }
    init(items: [Transfer], files: Bool) { self.items = items; self.files = files }
}
struct Content: View {
    @ObservedObject var store: Store
    @State var magnet = ""
    @State var showMagnet = false
    @State var importing = false
    @State var error = ""
    @State var filter = "All"
    @State var deletion: Deletion?
    @State var details: Transfer?
    @State var showSettings = false
    @State var showClean = false
    @State var selection = Set<UUID>()
    @State var selectionAnchor: UUID?
    var visible: [Transfer] {
        store.items.filter { filter == "All" || (filter == "Paused" ? $0.paused : !$0.paused) }
    }
    func rate(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) + "/s" }
    private func select(_ item: Transfer) {
        let modifiers = NSEvent.modifierFlags
        if modifiers.contains(.shift), let anchor = selectionAnchor,
           let a = visible.firstIndex(where: { $0.id == anchor }),
           let b = visible.firstIndex(where: { $0.id == item.id }) {
            selection = Set(visible[min(a, b)...max(a, b)].map(\.id))
        } else if modifiers.contains(.command) {
            if selection.contains(item.id) { selection.remove(item.id) } else { selection.insert(item.id) }
            selectionAnchor = item.id
        } else {
            selection = [item.id]
            selectionAnchor = item.id
        }
    }
    @ViewBuilder func transferMenu(_ item: Transfer) -> some View {
        let targets = selection.contains(item.id) ? store.items.filter { selection.contains($0.id) } : [item]
        Button("Select All") {
            selection = Set(visible.map(\.id))
            selectionAnchor = visible.first?.id
        }
        Divider()
        if targets.count > 1 {
            Button("Pause Selected", systemImage: "pause.fill") {
                for target in targets where !target.paused { store.toggle(target.id) }
            }
            Button("Resume Selected", systemImage: "play.fill") {
                for target in targets where target.paused { store.toggle(target.id) }
            }
            Divider()
            Button("Delete \(targets.count) Torrents", role: .destructive) {
                deletion = Deletion(items: targets, files: false)
            }.disabled(targets.contains { store.moving[$0.id] != nil })
            Button("Delete \(targets.count) Torrents with Files…", role: .destructive) {
                deletion = Deletion(items: targets, files: true)
            }.disabled(targets.contains { store.moving[$0.id] != nil })
        } else {
        Button("Pause", systemImage: "pause.fill") { if !item.paused { store.toggle(item.id) } }.disabled(item.paused)
        Button("Open Folder", systemImage: "folder") { store.openFolder(item) }
        Button("Change Download Location…", systemImage: "folder.badge.gearshape") { store.chooseLocation(item) }
            .disabled(store.moving[item.id] != nil)
        Button("Resume", systemImage: "play.fill") { if item.paused { store.toggle(item.id) } }.disabled(!item.paused)
        Divider()
        Button("Recheck Files", systemImage: "arrow.clockwise") { store.action("RECHECK", item.id) }
        Button("Copy Magnet Link", systemImage: "link") { store.action("COPY", item.id) }
        Button("Properties", systemImage: "info.circle") { details = item }
        Divider()
        Button("Delete", role: .destructive) { deletion = Deletion(item: item, files: false) }
            .disabled(store.moving[item.id] != nil)
        Button("Delete with Files…", role: .destructive) { deletion = Deletion(item: item, files: true) }
            .disabled(store.moving[item.id] != nil)
        }
    }
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 10) {
                    Image(nsImage: DockSpeedMonitor.shared.base).resizable().frame(width: 28, height: 28)
                    Text("Drift Torrent").font(.system(size: 19, weight: .bold))
                }.padding(.bottom, 24)
                Text("LIBRARY").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                ForEach(["All", "Active", "Paused"], id: \.self) { f in
                    Button { filter = f } label: {
                        HStack {
                            Image(systemName: f == "All" ? "tray" : f == "Active" ? "arrow.down.circle" : "pause.circle")
                            Text(f); Spacer()
                        }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
                        .background(filter == f ? Color.teal.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                Spacer()
                Button("Show downloads") { NSWorkspace.shared.open(URL(fileURLWithPath: store.folder)) }
                    .buttonStyle(.link).font(.caption)
                Button { showSettings = true } label: {
                    HStack { Image(systemName: "gearshape"); Text("Settings"); Spacer() }
                        .padding(9).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }.padding(18).frame(width: 185).background(.thinMaterial)
            Divider()
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(filter == "All" ? "Transfers" : filter).font(.system(size: 29, weight: .bold))
                        Text(selection.isEmpty ? "\(visible.count) items" : "\(selection.count) selected")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .help("Click to select, Command-click to select multiple, or Shift-click to select a range.")
                    }
                    Spacer()
                    Menu {
                        Button("Open torrent file…") { importing = true }
                        Button("Add magnet link…") { magnet = ""; showMagnet = true }
                    } label: { Label("Add", systemImage: "plus") }.fixedSize()
                    Button { showClean = true } label: { Label("Clean", systemImage: "brush") }
                        .disabled(store.finishedItems.isEmpty)
                }
                Divider()
                if let error = store.engineError { Text(error).foregroundStyle(.red) }
                if visible.isEmpty {
                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.down.to.line.compact").font(.system(size: 38)).foregroundStyle(.teal)
                        Text("No transfers here").font(.title3.weight(.semibold))
                        Text("Add a torrent file or magnet link.").foregroundStyle(.secondary)
                        Button("Add magnet link") { magnet = ""; showMagnet = true }.buttonStyle(.borderedProminent).tint(.teal)
                    }.frame(maxWidth: .infinity)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(visible) { item in
                                let s = store.snapshots[item.id] ?? Snapshot()
                                VStack(alignment: .leading, spacing: 9) {
                                    HStack {
                                        Image(systemName: "doc").foregroundStyle(.teal)
                                        Text(s.name.isEmpty ? item.name : s.name).font(.headline).lineLimit(1)
                                        Spacer()
                                        Button { store.toggle(item.id) } label: { Image(systemName: item.paused ? "play.fill" : "pause.fill") }
                                        Menu {
                                            transferMenu(item)
                                        } label: { Image(systemName: "ellipsis") }
                                        .menuStyle(.borderlessButton).fixedSize()
                                    }.buttonStyle(.borderless)
                                    ProgressView(value: min(1, max(0, s.progress))).tint(.teal)
                                    HStack {
                                        Text("\(store.moving[item.id] != nil ? "Moving files" : item.paused ? "Paused" : s.state) · \(Int(s.progress * 100))%")
                                        Spacer()
                                        Text("↓ \(rate(s.down))   ↑ \(rate(s.up))   · \(s.peers) peers")
                                    }.font(.caption).foregroundStyle(.secondary)
                                    if !s.error.isEmpty { Text(s.error).font(.caption).foregroundStyle(.red) }
                                }.padding(14).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                                .overlay {
                                    if selection.contains(item.id) {
                                        RoundedRectangle(cornerRadius: 12)
                                            .fill(Color.accentColor.opacity(0.12))
                                            .overlay {
                                                RoundedRectangle(cornerRadius: 12).stroke(Color.accentColor, lineWidth: 2)
                                            }.allowsHitTesting(false)
                                    }
                                }
                                .contentShape(Rectangle())
                                .onTapGesture { select(item) }
                                .contextMenu { transferMenu(item) }
                            }
                        }
                    }
                }
                Divider()
                HStack(spacing: 12) {
                    Spacer()
                    HStack(spacing: 4) {
                        Text("↓").foregroundStyle(.green)
                        Text(speedText(store.speeds.down))
                    }.accessibilityLabel("Download speed \(speedText(store.speeds.down))")
                    HStack(spacing: 4) {
                        Text("↑").foregroundStyle(.red)
                        Text(speedText(store.speeds.up))
                    }.accessibilityLabel("Upload speed \(speedText(store.speeds.up))")
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 680, minHeight: 440)
        .onOpenURL { url in
            if url.scheme?.lowercased() == "magnet", !store.addMagnet(url.absoluteString) {
                error = "This magnet link does not contain a valid torrent identifier."
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "torrent") ?? .data]) { result in
            do { try store.importFile(result.get()) } catch { self.error = error.localizedDescription }
        }
        .sheet(isPresented: $showMagnet) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Add magnet link").font(.title2.bold())
                TextField("magnet:?xt=…", text: $magnet).textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("Cancel") { showMagnet = false }
                    Button("Add") {
                        guard store.addMagnet(magnet) else {
                            error = "Enter a valid magnet link."; return
                        }
                        showMagnet = false
                    }.buttonStyle(.borderedProminent)
                }
            }.padding(24).frame(width: 420)
        }
        .onChange(of: store.items.map(\.id)) { _, ids in
            selection.formIntersection(Set(ids))
        }
        .onChange(of: filter) { _, _ in selection.removeAll(); selectionAnchor = nil }
        .alert("Clean finished torrents?", isPresented: $showClean) {
            Button("OK", role: .destructive) {
                for item in store.finishedItems { store.action("REMOVE", item.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes finished torrents from the list. Downloaded files will stay on disk.")
        }
        .confirmationDialog(deletion?.files == true ? "Delete torrents and downloaded files?" : "Delete torrents?", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }), titleVisibility: .visible, presenting: deletion) { value in
            Button(value.files ? "Delete with Files" : "Delete", role: .destructive) {
                for item in value.items { store.action(value.files ? "DELETE" : "REMOVE", item.id) }
                selection.subtract(value.items.map(\.id))
                deletion = nil
            }
            Button("Cancel", role: .cancel) { deletion = nil }
        } message: { value in
            Text(value.files ? "This removes the torrent and its downloaded files from disk." : "Downloaded files will stay on disk.")
        }
        .sheet(isPresented: $showSettings) { SettingsView(store: store) }
        .sheet(item: $details) { item in
            let s = store.snapshots[item.id] ?? Snapshot()
            VStack(alignment: .leading, spacing: 14) {
                Text("Properties").font(.title2.bold())
                Text(s.name.isEmpty ? item.name : s.name).font(.headline)
                LabeledContent("Status", value: item.paused ? "Paused" : s.state)
                LabeledContent("Progress", value: "\(Int(s.progress * 100))%")
                LabeledContent("Peers", value: "\(s.peers)")
                LabeledContent("Download", value: rate(s.down))
                LabeledContent("Upload", value: rate(s.up))
                LabeledContent("Folder", value: item.savePath ?? store.folder)
                HStack { Spacer(); Button("Done") { details = nil }.keyboardShortcut(.defaultAction) }
            }.padding(24).frame(width: 440)
        }
        .onChange(of: store.actionError) { _, value in
            if let value { error = value; store.actionError = nil }
        }
        .alert("Drift Torrent", isPresented: Binding(get: { !error.isEmpty }, set: { if !$0 { error = "" } })) {
            Button("OK") { error = "" }
        } message: { Text(error) }
    }
}
@MainActor enum MoveActivity {
    static var count = 0
}
@MainActor final class DriftAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard MoveActivity.count > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Files are still moving"
        alert.informativeText = "Wait for the move to finish before quitting Drift Torrent."
        alert.addButton(withTitle: "OK")
        alert.runModal()
        return .terminateCancel
    }
}
@main struct DriftApp: App {
    @NSApplicationDelegateAdaptor(DriftAppDelegate.self) private var appDelegate
    @StateObject private var store = Store()
    var body: some Scene { Window("Drift Torrent", id: "main") { Content(store: store) }.defaultSize(width: 850, height: 540) }
}
