//
//  MacTubeApp.swift
//  MacTube 2
//
//  Forked from MacTube by Kevin Dion (2022-02-23).
//

import SwiftUI

enum Pref {
    static let showShorts = "showShorts"
    static let showAI = "showAI"
    static let blockedChannels = "blockedChannels"
    static let theme = "theme"
    static let webInspector = "webInspector"
}

/// Light / dark for the app and YouTube. System follows macOS; the others pin it.
enum Theme: String, CaseIterable {
    case system, light, dark

    var label: String { rawValue.capitalized }

    /// Drives SwiftUI's color scheme (app chrome, backgrounds).
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    /// Drives the web view, which is what YouTube reads as prefers-color-scheme.
    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// Channels the user blocked, one per line: "@handle" or "channel/uc…", lowercased as the page script compares them.
enum Blocklist {
    static func load() -> [String] { parse(UserDefaults.standard.string(forKey: Pref.blockedChannels) ?? "") }

    static func parse(_ stored: String) -> [String] { stored.split(separator: "\n").map(String.init) }

    static func save(_ channels: [String]) {
        var seen = Set<String>()
        let clean = channels.map(normalize).filter { !$0.isEmpty && seen.insert($0).inserted }
        UserDefaults.standard.set(clean.joined(separator: "\n"), forKey: Pref.blockedChannels)
    }

    static func add(_ channel: String) { save(load() + [channel]) }

    /// Accepts what people paste: "Name", "@Name", "youtube.com/@Name/videos", "…/channel/UC…".
    static func normalize(_ input: String) -> String {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        s = (s.removingPercentEncoding ?? s).lowercased()
        if let r = s.range(of: "youtube.com/") { s = String(s[r.upperBound...]) }
        let parts = s.split(whereSeparator: { "/?#".contains($0) }).map(String.init)
        guard let first = parts.first else { return "" }
        if first == "channel" { return parts.count > 1 ? "channel/" + parts[1] : "" }
        return first.hasPrefix("@") ? first : "@" + first
    }
}

/// Mirrors the page settings to a file in Application Support. The app's preferences live in a domain
/// keyed by bundle ID (and a sandboxed build uses a different place), so a change to either wipes them.
/// The file is not tied to either, and fills the preferences back in when they are empty.
enum SettingsBackup {
    static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacTube 2", isDirectory: true)
        return dir.appendingPathComponent("settings.json")
    }

    static func save(_ json: String) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(json.utf8).write(to: url, options: .atomic)
    }

    static func restoreIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Pref.blockedChannels) == nil,
              let data = try? Data(contentsOf: url),
              let s = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let v = s["showShorts"] as? Bool { defaults.set(v, forKey: Pref.showShorts) }
        if let v = s["showAI"] as? Bool { defaults.set(v, forKey: Pref.showAI) }
        if let v = s["blocked"] as? [String] { defaults.set(v.joined(separator: "\n"), forKey: Pref.blockedChannels) }
    }
}

extension Notification.Name {
    static let forgetAIChannels = Notification.Name("forgetAIChannels")
    static let showWebInspector = Notification.Name("showWebInspector")
}

let homeURL = URL(string: "https://www.youtube.com")!

/// Value that opens a window. Unique per request so SwiftUI never reuses an existing window.
struct TabRequest: Codable, Hashable {
    var id = UUID()
    var url: URL
}

@main
struct MacTubeApp: App {
    @AppStorage(Pref.showShorts) private var showShorts = true
    @AppStorage(Pref.showAI) private var showAI = true
    @AppStorage(Pref.webInspector) private var webInspector = false

    init() { SettingsBackup.restoreIfNeeded() }

    var body: some Scene {
        WindowGroup(for: TabRequest.self) { $request in
            ContentView(url: request?.url ?? homeURL)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Updater.shared.check(manual: true) }
            }
            CommandGroup(after: .newItem) {
                NewTabButton()
            }
            CommandGroup(after: .toolbar) {
                if webInspector {
                    Button("Show Web Inspector") {
                        NotificationCenter.default.post(name: .showWebInspector, object: NSApp.keyWindow)
                    }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                }
            }
            CommandMenu("Filters") {
                Toggle("Show Shorts", isOn: $showShorts)
                    .keyboardShortcut("1", modifiers: [.command, .shift])
                Toggle("Show AI Videos", isOn: $showAI)
                    .keyboardShortcut("2", modifiers: [.command, .shift])
                Divider()
                Button("Forget Learned AI Channels") {
                    NotificationCenter.default.post(name: .forgetAIChannels, object: nil)
                }
            }
        }

        Settings {
            SettingsView()
        }
    }
}

/// Checks GitHub for a newer release and exposes it for the in-window banner.
/// Release builds carry the CI run number as their build number (CFBundleVersion);
/// local builds are 0 and only check when asked.
final class Updater: ObservableObject {
    static let shared = Updater()

    struct Release: Equatable {
        let build: Int
        let version: String?
        let url: URL
    }

    @Published var available: Release?
    let currentBuild = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    private let api = URL(string: "https://api.github.com/repos/depo23/MacTube2/releases/latest")!
    private let feed = URL(string: "https://github.com/depo23/MacTube2/releases.atom")!
    private var timer: Timer?

    private init() {
        guard currentBuild > 0 else { return }
        check()
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in self?.check() }
    }

    func check(manual: Bool = false) {
        fetch(api) { [weak self] data in
            guard let self else { return }
            let release = data.flatMap(Updater.parse)
            if let release, release.build > self.currentBuild {
                DispatchQueue.main.async { self.available = release }
                return
            }
            if release != nil {
                if manual { DispatchQueue.main.async { self.showUpToDate() } }
                return
            }
            self.fetch(self.feed) { data in
                let rel = data.flatMap(Updater.parseAtom)
                DispatchQueue.main.async {
                    if let rel, rel.build > self.currentBuild {
                        self.available = rel
                    } else if manual {
                        let alert = NSAlert()
                        alert.messageText = rel == nil ? "Couldn't check for updates" : "MacTube 2 is up to date"
                        alert.informativeText = rel == nil ? "Check your connection and try again." : "You have the latest version (\(self.currentVersion))."
                        alert.runModal()
                    }
                }
            }
        }
    }

    private func fetch(_ url: URL, done: @escaping (Data?) -> Void) {
        var req = URLRequest(url: url)
        req.setValue("MacTube2/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json, application/atom+xml, */*", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            done((200...299).contains(status) ? data : nil)
        }.resume()
    }

    private func showUpToDate() {
        let alert = NSAlert()
        alert.messageText = "MacTube 2 is up to date"
        alert.informativeText = "You have the latest version (\(currentVersion))."
        alert.runModal()
    }

    /// Releases are compared by CI build number ("Build 12" in the notes, always increasing);
    /// the version ("v2.3" tag) is only for display.
    /// the link prefers the DMG itself, falling back to the release page.
    private static func parse(_ data: Data) -> Release? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let page = (json["html_url"] as? String).flatMap(URL.init(string:)) else { return nil }
        let text = ["tag_name", "name", "body"].compactMap { json[$0] as? String }.joined(separator: " ")
        guard let match = text.range(of: #"[Bb]uild[- ](\d+)"#, options: .regularExpression),
              let build = Int(text[match].filter(\.isNumber)) else { return nil }
        let dmg = (json["assets"] as? [[String: Any]])?
            .first { ($0["name"] as? String)?.hasSuffix(".dmg") == true }?["browser_download_url"] as? String
        let tag = json["tag_name"] as? String ?? ""
        let version = tag.range(of: #"^v\d+(\.\d+)+$"#, options: .regularExpression).map { _ in String(tag.dropFirst()) }
        return Release(build: build, version: version, url: dmg.flatMap(URL.init(string:)) ?? page)
    }

    /// Fallback when GitHub API is rate-limited/unavailable: parse releases Atom feed.
    private static func parseAtom(_ data: Data) -> Release? {
        guard let xml = String(data: data, encoding: .utf8),
              let entryStart = xml.range(of: "<entry>") else { return nil }
        let chunk = String(xml[entryStart.lowerBound...]).components(separatedBy: "</entry>").first ?? ""
        guard let linkRange = chunk.range(of: #"href="([^"]+/releases/tag/[^"]+)""#, options: .regularExpression) else { return nil }
        let link = String(chunk[linkRange]).replacingOccurrences(of: #"^href=""#, with: "", options: .regularExpression).dropLast()
        guard let page = URL(string: String(link)) else { return nil }
        let text = chunk
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
        guard let bRange = text.range(of: #"[Bb]uild[- ](\d+)"#, options: .regularExpression) else { return nil }
        let build = Int(text[bRange].filter(\.isNumber)) ?? 0
        guard build > 0 else { return nil }
        let tag = page.lastPathComponent
        let version = tag.range(of: #"^v\d+(\.\d+)+$"#, options: .regularExpression).map { _ in String(tag.dropFirst()) }
        let dmg = URL(string: "https://github.com/depo23/MacTube2/releases/download/\(tag)/MacTube2.dmg") ?? page
        return Release(build: build, version: version, url: dmg)
    }
}

struct UpdateBanner: View {
    @ObservedObject var updater = Updater.shared

    var body: some View {
        if let release = updater.available {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundColor(.accentColor)
                Text("MacTube 2 \(release.version ?? "build \(release.build)") is available.")
                Spacer()
                Button("Download") { NSWorkspace.shared.open(release.url) }
                    .buttonStyle(.borderedProminent)
                Button("Later") { updater.available = nil }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }
}

struct NewTabButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("New Tab") {
            TabHost.pending = NSApp.keyWindow
            openWindow(value: TabRequest(url: homeURL))
        }
        .keyboardShortcut("t")
    }
}

/// Native window tabs: a window opened as a tab is attached to the window that requested it.
enum TabHost {
    static weak var pending: NSWindow?
}

struct WindowTabbing: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { TabbingView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class TabbingView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window = window else { return }
            window.tabbingMode = .preferred
            guard let host = TabHost.pending, host !== window else { return }
            TabHost.pending = nil
            if host.tabbedWindows?.contains(window) != true {
                host.addTabbedWindow(window, ordered: .above)
            }
            window.makeKeyAndOrderFront(nil)
        }
    }
}

struct SettingsView: View {
    @AppStorage(Pref.showShorts) private var showShorts = true
    @AppStorage(Pref.showAI) private var showAI = true
    @AppStorage(Pref.theme) private var theme = Theme.system
    @AppStorage(Pref.webInspector) private var webInspector = false

    var body: some View {
        Form {
            Picker("Theme", selection: $theme) {
                ForEach(Theme.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Toggle("Show Shorts", isOn: $showShorts)
            Toggle("Show AI videos", isOn: $showAI)
            Toggle("Web Inspector", isOn: $webInspector)
            Text("Lets Safari's Develop menu inspect MacTube 2's pages (Develop → your Mac → MacTube 2). For debugging; off by default.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("AI videos are detected by YouTube's AI disclosure label. Channels caught once are also hidden from feeds.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Forget Learned AI Channels") {
                NotificationCenter.default.post(name: .forgetAIChannels, object: nil)
            }
            Divider()
            BlockedChannelsEditor()
        }
        .padding(20)
        .frame(width: 380)
    }
}

struct BlockedChannelsEditor: View {
    @AppStorage(Pref.blockedChannels) private var stored = ""
    @State private var newChannel = ""

    private var channels: [String] { Blocklist.parse(stored) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Blocked channels")
            List {
                ForEach(channels, id: \.self) { channel in
                    BlockedChannelRow(channel: channel,
                                      rename: { edited in Blocklist.save(channels.map { $0 == channel ? edited : $0 }) },
                                      remove: { Blocklist.save(channels.filter { $0 != channel }) })
                }
            }
            .frame(height: 150)
            .overlay {
                if channels.isEmpty {
                    Text("No blocked channels").foregroundColor(.secondary)
                }
            }
            HStack {
                TextField("@handle or channel link", text: $newChannel)
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(Blocklist.normalize(newChannel).isEmpty)
            }
            Text("Use the Block button under any video, or add channels here. Their videos are hidden from feeds and search, and won't play unless you choose to watch anyway.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func add() {
        guard !Blocklist.normalize(newChannel).isEmpty else { return }
        Blocklist.add(newChannel)
        newChannel = ""
    }
}

/// One editable entry: edit the text and press Return to change it, or clear it to remove it.
struct BlockedChannelRow: View {
    @State private var draft: String
    let channel: String
    let rename: (String) -> Void
    let remove: () -> Void

    init(channel: String, rename: @escaping (String) -> Void, remove: @escaping () -> Void) {
        self.channel = channel
        self.rename = rename
        self.remove = remove
        _draft = State(initialValue: channel)
    }

    var body: some View {
        HStack {
            TextField("Channel", text: $draft)
                .textFieldStyle(.plain)
                .onSubmit { rename(draft) }
            Button(action: remove) {
                Image(systemName: "minus.circle.fill")
            }
            .buttonStyle(.borderless)
            .help("Unblock \(channel)")
        }
    }
}
