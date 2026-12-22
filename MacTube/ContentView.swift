//
//  ContentView.swift
//  MacTube 2
//
//  Forked from MacTube by Kevin Dion (2022-02-23).
//

import SwiftUI
import WebKit

struct ContentView: View {
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.openWindow) private var openWindow
    @StateObject private var browser: Browser
    @AppStorage(Pref.showShorts) private var showShorts = true
    @AppStorage(Pref.showAI) private var showAI = true
    @AppStorage(Pref.blockedChannels) private var blockedChannels = ""
    @AppStorage(Pref.theme) private var theme = Theme.system
    @AppStorage(Pref.webInspector) private var webInspector = false

    static let supportURL = URL(string: "https://ko-fi.com/zenmode/tip")!

    init(url: URL) {
        _browser = StateObject(wrappedValue: Browser(url: url))
    }

    var body: some View {
        WebView(webView: browser.webView)
            .safeAreaInset(edge: .top, spacing: 0) { UpdateBanner() }
            .background(WindowTabbing())
            .navigationTitle("MacTube 2")
            .navigationSubtitle(browser.title)
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    Button { browser.webView.goBack() } label: {
                        Label("Back", systemImage: "chevron.left")
                    }
                    .help("Back")

                    Button { browser.webView.goForward() } label: {
                        Label("Forward", systemImage: "chevron.right")
                    }
                    .help("Forward")
                }

                ToolbarItem(placement: .primaryAction) {
                    Button { browser.webView.reload() } label: {
                        Label("Reload", systemImage: "arrow.clockwise")
                    }
                    .help("Reload")
                }

                ToolbarItem(placement: .primaryAction) {
                    Button { NSWorkspace.shared.open(Self.supportURL) } label: {
                        Label("Support", systemImage: "heart")
                    }
                    .help("Support MacTube 2 on Ko-fi")
                }
            }
            .background(Color(colorScheme == .dark
                ? CGColor(red: 0.097, green: 0.097, blue: 0.097, alpha: 1)
                : CGColor(red: 1, green: 1, blue: 1, alpha: 1)
            ))
            .preferredColorScheme(theme.colorScheme)
            .onChange(of: theme) { browser.setTheme($0) }
            .onChange(of: webInspector) { browser.setInspectable($0) }
            .onAppear {
                browser.openTab = { [weak b = browser] url in
                    TabHost.pending = b?.webView.window
                    openWindow(value: TabRequest(url: url))
                }
            }
            .onChange(of: showShorts) { _ in browser.apply() }
            .onChange(of: showAI) { _ in browser.apply() }
            .onChange(of: blockedChannels) { _ in browser.apply() }
            .onReceive(NotificationCenter.default.publisher(for: .forgetAIChannels)) { _ in
                browser.webView.evaluateJavaScript("window.__mt2 && window.__mt2.forgetChannels()", completionHandler: nil)
            }
            .onReceive(NotificationCenter.default.publisher(for: .showWebInspector)) { note in
                // The menu posts for the key window; only this window's page should open its inspector.
                guard let window = note.object as? NSWindow, window === browser.webView.window else { return }
                browser.showInspector()
            }
    }
}

/// Owns the web view so it survives SwiftUI re-renders (settings changes).
final class Browser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let webView = TabWebView()
    /// WKWebView's default user agent lacks the "Version/… Safari/…" part, so YouTube's live chat
    /// treats it as an outdated browser. Only live chat gets the Safari one: with it, YouTube also
    /// serves the full set of ads everywhere else.
    private static let safariUserAgent: String = {
        let safari = Bundle(path: "/Applications/Safari.app")?
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "26.0"
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(safari) Safari/605.1.15"
    }()
    @Published var title = ""
    var openTab: ((URL) -> Void)?
    @Published var canDownload = false
    private var titleObservation: NSKeyValueObservation?
    private var urlObservation: NSKeyValueObservation?

    init(url: URL) {
        super.init()
        setTheme(Theme(rawValue: UserDefaults.standard.string(forKey: Pref.theme) ?? "") ?? .system)
        apply()
        webView.configuration.userContentController.add(ScriptMessages(download: { [weak self] in self?.downloadCurrentVideo() }), name: "mt2")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        setInspectable(UserDefaults.standard.bool(forKey: Pref.webInspector))
        titleObservation = webView.observe(\.title) { [weak self] webView, _ in
            var title = webView.title ?? ""
            if title.hasSuffix(" - YouTube") { title.removeLast(" - YouTube".count) }
            DispatchQueue.main.async {
                self?.title = title
                // Window title stays "MacTube 2"; tabs show the page so they can be told apart.
                webView.window?.tab.title = title.isEmpty ? "MacTube 2" : title
            }
        }
        urlObservation = webView.observe(\.url) { [weak self] webView, _ in
            let canDownload = Self.isVideoURL(webView.url)
            DispatchQueue.main.async {
                self?.canDownload = canDownload
            }
        }
        // Load once the ad rules are in place so the first page is covered too.
        AdBlock.installRules(in: webView.configuration.userContentController) { [weak self] in
            self?.webView.load(URLRequest(url: url))
        }
    }

    /// Web content follows the view's appearance, so this switches YouTube and the live chat too.
    /// Lets Safari's Develop menu attach to the page. Applies to open pages right away.
    func setInspectable(_ enabled: Bool) {
        if #available(macOS 13.3, *) { webView.isInspectable = enabled }
        webView.configuration.preferences.setValue(enabled, forKey: "developerExtrasEnabled")
    }

    /// Opens WebKit's inspector inside MacTube 2. Uses WKWebView's private `_inspector`,
    /// so this is for the direct-download build only, not the App Store.
    func showInspector() {
        let selector = NSSelectorFromString("_inspector")
        guard webView.responds(to: selector),
              let inspector = webView.perform(selector)?.takeUnretainedValue() as? NSObject else { return }
        _ = inspector.perform(NSSelectorFromString("show"))
    }

    private static func isVideoURL(_ url: URL?) -> Bool {
        guard let url, let host = url.host?.lowercased(), host.hasSuffix("youtube.com") else { return false }
        if url.path == "/watch" {
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "v" }) == true
        }
        if url.path.hasPrefix("/shorts/") { return url.pathComponents.count > 2 }
        return false
    }

    func downloadCurrentVideo() {
        guard let url = webView.url, Self.isVideoURL(url) else { return }

        var clean = url
        if url.path == "/watch",
           let v = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "v" })?.value {
            clean = URL(string: "https://www.youtube.com/watch?v=\(v)") ?? url
        } else if url.path.hasPrefix("/shorts/"), let id = url.pathComponents.dropFirst(2).first {
            clean = URL(string: "https://www.youtube.com/watch?v=\(id)") ?? url
        }

        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
            ?? (NSHomeDirectory() + "/Downloads")
        let candidates = ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp", "/usr/bin/yt-dlp"]
        let ytdlp = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })

        guard let ytdlp else {
            NSWorkspace.shared.open(clean)
            let alert = NSAlert()
            alert.messageText = "yt-dlp not found"
            alert.informativeText = "Install yt-dlp to download videos:\n\nbrew install yt-dlp\n\nThe video URL was opened in your browser."
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return
        }

        let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })

        let task = Process()
        task.executableURL = URL(fileURLWithPath: ytdlp)
        var args = [
            "-f", "bestvideo[ext=mp4]+bestaudio[ext=m4a]/best[ext=mp4]/best",
            "--merge-output-format", "mp4",
        ]
        if let ffmpeg {
            args += ["--ffmpeg-location", URL(fileURLWithPath: ffmpeg).deletingLastPathComponent().path]
        }
        args += [
            "-o", "\(downloads)/%(title)s [%(id)s].%(ext)s",
            "--no-part",
            clean.absoluteString
        ]
        task.arguments = args
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            let alert = NSAlert()
            alert.messageText = "Download started"
            alert.informativeText = "Saving to Downloads."
            alert.addButton(withTitle: "OK")
            alert.runModal()
        } catch {
            let alert = NSAlert()
            alert.messageText = "Download failed"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    func setTheme(_ theme: Theme) {
        webView.appearance = theme.appearance
    }

    /// Re-installs the filter script with current settings (for future page loads)
    /// and pushes them into the current page.
    func apply() {
        let defaults = UserDefaults.standard
        let settings: [String: Any] = [
            "showShorts": defaults.object(forKey: Pref.showShorts) as? Bool ?? true,
            "showAI": defaults.object(forKey: Pref.showAI) as? Bool ?? true,
            "blocked": Blocklist.load(),
        ]
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: settings), as: UTF8.self)
        SettingsBackup.save(json)
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: "window.__mt2Settings=\(json);\n" + FilterScript.source,
                                              injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true))
        controller.addUserScript(WKUserScript(source: AdBlock.script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true))
        controller.addUserScript(WKUserScript(source: SidebarPlayHold.script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true))
        controller.addUserScript(WKUserScript(source: ScrollFix.script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true))
        controller.addUserScript(WKUserScript(source: PlaylistAutoplay.script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true))
        webView.evaluateJavaScript("window.__mt2 && window.__mt2.update(\(json))", completionHandler: nil)
    }

    // MARK: Links

    /// Hosts that stay inside the app (YouTube itself and Google sign-in).
    private static func isInternal(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
        let suffixes = ["youtube.com", "youtu.be", "youtube-nocookie.com", "gstatic.com", "googleusercontent.com"]
        return suffixes.contains { host == $0 || host.hasSuffix("." + $0) }
            || host.split(separator: ".").contains("google")
    }

    private static func isLiveChat(_ url: URL) -> Bool {
        (url.host?.lowercased().hasSuffix("youtube.com") ?? false) && url.path.hasPrefix("/live_chat")
    }

    /// The real destination of YouTube's "redirect?q=" links (used in descriptions and comments).
    private static func unwrapRedirect(_ url: URL) -> URL {
        guard let host = url.host, host.hasSuffix("youtube.com"), url.path == "/redirect",
              let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "q" })?.value,
              let target = URL(string: q) else { return url }
        return target
    }

    /// Routes a link: external → default browser, YouTube → new tab. Returns false if nothing was opened.
    private func route(_ url: URL, newTab: Bool) -> Bool {
        if ["about", "data", "blob", "javascript"].contains(url.scheme?.lowercased() ?? "") { return false }
        let target = Browser.unwrapRedirect(url)
        if !Browser.isInternal(target) {
            NSWorkspace.shared.open(target)
            return true
        }
        if newTab {
            openTab?(target)
            return true
        }
        return false
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.allow) }
        let isMainFrame = action.targetFrame?.isMainFrame == true
        if Browser.isLiveChat(url) {
            // The user agent can't change for a load already under way, so switch it and start over.
            if webView.customUserAgent != Browser.safariUserAgent {
                decisionHandler(.cancel)
                webView.customUserAgent = Browser.safariUserAgent
                if isMainFrame {
                    webView.load(action.request)
                } else {
                    webView.callAsyncJavaScript("for (const f of document.querySelectorAll('iframe')) if (f.src === url) f.src = url",
                                               arguments: ["url": url.absoluteString], in: nil, in: .page)
                }
                return
            }
        } else if isMainFrame {
            webView.customUserAgent = nil
        }
        // Only top-level navigations; iframes (embeds, ads, sign-in helpers) load normally.
        guard isMainFrame else { return decisionHandler(.allow) }
        let newTab = action.navigationType == .linkActivated && action.modifierFlags.contains(.command)
        decisionHandler(route(url, newTab: newTab) ? .cancel : .allow)
    }

    /// target="_blank" / window.open links.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url { _ = route(url, newTab: true) }
        return nil
    }
}

/// Messages from the page script. `{block: "@handle"}`: the Block button under a video was pressed.
final class ScriptMessages: NSObject, WKScriptMessageHandler {
    let download: () -> Void
    init(download: @escaping () -> Void) { self.download = download }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.host.hasSuffix("youtube.com"),
              let body = message.body as? [String: Any] else { return }
        if let channel = body["block"] as? String {
            Blocklist.add(channel)
            return
        }
        if body["type"] as? String == "download" {
            DispatchQueue.main.async { self.download() }
        }
    }
}

/// Unloads the page when its window or tab closes. SwiftUI can keep a closed tab's
/// view state alive, which left its video playing with no window to stop it.
final class TabWebView: WKWebView {
    private var closeObserver: NSObjectProtocol?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer = closeObserver {
            NotificationCenter.default.removeObserver(observer)
            closeObserver = nil
        }
        guard let window = window else { return }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            self?.stopLoading()
            self?.loadHTMLString("", baseURL: nil)
        }
    }

    deinit {
        if let observer = closeObserver { NotificationCenter.default.removeObserver(observer) }
    }
}

struct WebView: NSViewRepresentable {
    let webView: WKWebView
    
    func makeNSView(context: Context) -> WKWebView {
        return webView
    }
    
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

/// Clicking a video in a list starts it after a 2-second hold. YouTube's player stalls and stops
/// when it starts right after a click from the sidebar, so the first play after such a click waits.
enum SidebarPlayHold {
    static let script = #"""
(() => {
  let clickAt = 0;
  document.addEventListener('click', e => {
    if (e.target.closest && e.target.closest('a[href*="/watch"]')) clickAt = performance.now();
  }, true);
  document.addEventListener('play', e => {
    if (e.target.tagName !== 'VIDEO' || !clickAt || performance.now() - clickAt > 3000) return;
    const v = e.target;
    v.pause();
    setTimeout(() => v.play().catch(() => {}), 2000);
  }, true);
})();
"""#
}

/// Adds an Autoplay switch to the top of the playlist panel beside a watch page. It mirrors and
/// drives YouTube's own autoplay control in the player, so the state always matches what the player does.
enum PlaylistAutoplay {
    static let script = #"""
(() => {
  const ATTR = 'data-mt2-autoplay';
  const player = () => document.querySelector('.ytp-autonav-toggle-button');
  const isOn = () => player()?.getAttribute('aria-checked') === 'true';

  function sync(btn) {
    // Write only on change: the observer below also sees these writes.
    const on = String(isOn());
    const label = on === 'true' ? 'Autoplay: on' : 'Autoplay: off';
    if (btn.getAttribute('aria-checked') !== on) btn.setAttribute('aria-checked', on);
    if (btn.textContent !== label) btn.textContent = label;
  }

  function mount() {
    const panel = document.querySelector('ytd-playlist-panel-renderer');
    if (!panel || !player()) return;
    let btn = panel.querySelector(`[${ATTR}]`);
    if (btn) return sync(btn);
    btn = document.createElement('button');
    btn.setAttribute(ATTR, '');
    btn.setAttribute('role', 'switch');
    btn.style.cssText = 'margin:8px 12px;padding:4px 12px;border-radius:16px;font:500 12px system-ui;'
      + 'border:1px solid rgba(128,128,128,.45);background:transparent;color:inherit;cursor:pointer';
    btn.addEventListener('click', () => player()?.click());
    panel.prepend(btn);
    sync(btn);
  }

  // The player's switch can change on its own (end of video, settings), so re-check on every DOM change.
  new MutationObserver(mount).observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['aria-checked'] });
})();
"""#
}

/// YouTube pins pages to a saved scroll position (its own restore, run on every scroll event) and
/// cancels mouse-wheel scrolling itself, so the page and sidebar can't scroll. This drops only the
/// restore writes, and hides wheel events from YouTube so the browser scrolls natively. Matching is
/// by function name, so if YouTube renames it the restore block stops applying without breaking anything.
enum ScrollFix {
    static let script = #"""
(() => {
  const d = Object.getOwnPropertyDescriptor(Element.prototype, 'scrollTop');
  Object.defineProperty(Element.prototype, 'scrollTop', {
    configurable: true,
    get: d.get,
    set(v) {
      if (new Error().stack.includes('__restoreScrollPosition')) return;
      d.set.call(this, v);
    },
  });
  addEventListener('wheel', e => e.stopImmediatePropagation(), { capture: true, passive: true });
})();
"""#
}

/// Ad blocking in layers, so YouTube changing one thing doesn't bring every ad back:
/// network rules, ads stripped from the player's data, a skipper for any that still play,
/// and hidden ad slots in feeds and on watch pages.
enum AdBlock {
    private static var compiled: WKContentRuleList?

    /// Ad servers and YouTube's ad endpoints. WebKit's rule syntax has no "|", hence one rule each.
    private static let rules: String = {
        let hosts = ["doubleclick.net", "googlesyndication.com", "googleadservices.com", "imasdk.googleapis.com"]
        let paths = ["pagead/", "api/stats/ads", "ptracking", "get_midroll_info"]
        let filters = hosts.map { "^[^:]+://+([^:/]+\\.)?" + $0.replacingOccurrences(of: ".", with: "\\.") + "[:/]" }
            + paths.map { "^[^:]+://+([^:/]+\\.)?youtube\\.com/" + $0 }
        let list = filters.map { ["trigger": ["url-filter": $0], "action": ["type": "block"]] }
        return String(decoding: try! JSONSerialization.data(withJSONObject: list), as: UTF8.self)
    }()

    /// Adds the compiled rules (compiling them once per launch), then calls `done` either way.
    static func installRules(in controller: WKUserContentController, done: @escaping () -> Void) {
        if let compiled {
            controller.add(compiled)
            return done()
        }
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "mt2-ads", encodedContentRuleList: rules) { list, error in
            if let list {
                compiled = list
                controller.add(list)
            } else {
                NSLog("MacTube 2: ad rules failed to compile: \(error?.localizedDescription ?? "unknown error")")
            }
            done()
        }
    }

    static let script = #"""
(() => {
  if (window.__mt2Ads) return;
  window.__mt2Ads = true;

  // 1. Strip ads from the player's data before the player reads it (as uBlock Origin's json-prune does),
  //    both for the first page (an inline ytInitialPlayerResponse) and for in-app navigation (fetched JSON).
  const AD_KEYS = ['adPlacements', 'adSlots', 'playerAds', 'adBreakHeartbeatParams'];
  function prune(data) {
    for (const o of [data, data && data.playerResponse]) {
      if (o && typeof o === 'object') for (const k of AD_KEYS) if (k in o) delete o[k];
    }
    return data;
  }
  let initial;
  Object.defineProperty(window, 'ytInitialPlayerResponse', {
    configurable: true,
    get() { return initial; },
    set(v) { initial = prune(v); },
  });
  const parse = JSON.parse;
  JSON.parse = function () { return prune(parse.apply(this, arguments)); };
  const json = Response.prototype.json;
  Response.prototype.json = function () { return json.apply(this, arguments).then(prune); };

  // 2. Hide ad slots in feeds, search and on watch pages. One rule per selector so an
  //    unsupported one can't invalidate the rest.
  const HIDE = [
    'ytd-ad-slot-renderer',
    'ad-slot-renderer',
    'ytd-rich-item-renderer:has(ytd-ad-slot-renderer)',
    'ytd-rich-item-renderer:has(ad-slot-renderer)',
    'ytd-rich-item-renderer:has(feed-ad-metadata-view-model)',
    'ytd-in-feed-ad-layout-renderer',
    'ytd-display-ad-renderer',
    'ytd-promoted-sparkles-web-renderer',
    'ytd-promoted-video-renderer',
    'ytd-search-pyv-renderer',
    'ytd-banner-promo-renderer',
    'ytd-statement-banner-renderer',
    'ytd-rich-section-renderer:has(ytd-statement-banner-renderer)',
    'ytd-brand-video-singleton-renderer',
    'ytd-brand-video-shelf-renderer',
    'ytd-companion-slot-renderer',
    'ytd-player-legacy-desktop-watch-ads-renderer',
    'ytd-engagement-panel-section-list-renderer[target-id="engagement-panel-ads"]',
    'ytd-merch-shelf-renderer',
    '#masthead-ad',
    '#player-ads',
    '.ytp-ad-overlay-container',
    '.ytp-featured-product',
    // YouTube's "Ad blockers are not allowed" wall.
    'tp-yt-paper-dialog:has(ytd-enforcement-message-view-model)',
    'ytd-enforcement-message-view-model',
    'html:has(ytd-enforcement-message-view-model) tp-yt-iron-overlay-backdrop',
  ];
  const style = document.createElement('style');
  style.textContent = HIDE.map(s => `${s} { display: none !important; }`).join('\n');
  document.documentElement.appendChild(style);

  // 3. Any ad that still plays: mute it, press Skip as soon as it exists, and jump to its end.
  //    The wall above pauses the video; resume it once.
  let mutedByUs = false;
  let wallSeen = false;
  setInterval(() => {
    const player = document.getElementById('movie_player');
    const video = player && player.querySelector('video');
    if (!video) return;
    if (player.classList.contains('ad-showing')) {
      if (!video.muted) { video.muted = true; mutedByUs = true; }
      const skip = player.querySelector('.ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern');
      if (skip) skip.click();
      if (isFinite(video.duration) && video.duration > 0) video.currentTime = video.duration;
    } else if (mutedByUs) {
      video.muted = false;
      mutedByUs = false;
    }
    const wall = !!document.querySelector('ytd-enforcement-message-view-model');
    if (wall && !wallSeen && video.paused) video.play();
    wallSeen = wall;
  }, 250);
})();
"""#
}

enum FilterScript {
    static let source = #"""
(() => {
  if (window.__mt2) return;

  // Viewer-facing text of YouTube's AI disclosure (pages are fetched in English via hl=en).
  const AI_MARKERS = [
    // Only the unique subtitles/headings are used: "Made with AI" alone also shows up in video titles,
    // and "How this (content) was made" also wraps non-AI disclosures such as C2PA "Captured with a camera".
    'Sounds or visuals were altered or fully generated',          // "Made with AI" label, May 2026+ (long-form + Shorts)
    'Sounds or visuals were significantly edited or digitally generated', // earlier Shorts subtitle
    'Altered or synthetic content',                               // earlier heading (2024-26)
  ];
  const SHORTS_SELECTORS = [
    'ytd-reel-shelf-renderer',
    'ytd-rich-shelf-renderer[is-shorts]',
    'ytd-rich-section-renderer:has(ytd-rich-shelf-renderer[is-shorts])',
    'grid-shelf-view-model:has(a[href^="/shorts/"])',
    'ytd-rich-item-renderer:has(a[href^="/shorts/"])',
    'ytd-video-renderer:has(a[href^="/shorts/"])',
    'ytd-compact-video-renderer:has(a[href^="/shorts/"])',
    'ytd-guide-entry-renderer:has(a[title="Shorts"])',
    'ytd-mini-guide-entry-renderer[aria-label="Shorts"]',
    'yt-tab-shape[tab-title="Shorts"]',
  ];
  const ITEMS = 'ytd-rich-item-renderer, ytd-video-renderer, ytd-compact-video-renderer, ytd-grid-video-renderer, yt-lockup-view-model';
  const KEY = 'mt2.aiChannels';

  const root = document.documentElement;
  let settings = Object.assign({ showShorts: true, showAI: true, blocked: [] }, window.__mt2Settings);
  let blocked = new Set(settings.blocked);
  let aiChannels = new Set(load());
  const results = new Map(); // videoId -> Promise<{ ai, channel }>
  const allowed = new Set(); // videoIds the user chose to watch anyway
  let lastUrl = '';
  let blockedId = null;

  function load() { try { return JSON.parse(localStorage.getItem(KEY)) || []; } catch (e) { return []; } }
  function save() { try { localStorage.setItem(KEY, JSON.stringify([...aiChannels])); } catch (e) {} }
  function norm(handle) { try { return decodeURIComponent(handle).toLowerCase(); } catch (e) { return handle.toLowerCase(); } }
  // "/@Name/videos" → "@name", "/channel/UC…" → "channel/uc…" (same form as the app's blocklist).
  function channelKey(href) {
    const m = (href || '').match(/^(?:https?:\/\/(?:www\.)?youtube\.com)?\/(@[^\/?#]+|channel\/[^\/?#]+)/);
    return m ? norm(m[1]) : null;
  }
  const CHANNEL_LINK = 'a[href^="/@"], a[href^="/channel/"]';

  // One rule per selector so an unsupported selector can't invalidate the rest.
  const style = document.createElement('style');
  style.textContent = SHORTS_SELECTORS.map(s => `html[mt2-hide-shorts] ${s} { display: none !important; }`).join('\n') + `
    html[mt2-hide-ai] .mt2-ai { display: none !important; }
    .mt2-blocked { display: none !important; }
    #mt2-block-channel, #mt2-download { display: inline-flex; align-items: center; gap: 6px; flex: none; height: 36px;
      margin-left: 8px; padding: 0 16px 0 12px; border: 0; border-radius: 18px; cursor: pointer;
      font: 500 14px Roboto, Arial, sans-serif; color: var(--yt-spec-text-primary, #0f0f0f);
      background: var(--yt-spec-badge-chip-background, rgba(0,0,0,.05)); }
    #mt2-block-channel:hover, #mt2-download:hover { background: var(--yt-spec-button-chip-background-hover, rgba(0,0,0,.1)); }
    #mt2-block-channel svg, #mt2-download svg { width: 22px; height: 22px; fill: currentColor; }
    #mt2-block { position: fixed; inset: 0; z-index: 2147483647; display: flex; flex-direction: column;
      align-items: center; justify-content: center; gap: 20px; background: rgba(15,15,15,.97);
      color: #fff; font: 16px -apple-system, BlinkMacSystemFont, sans-serif; }
    #mt2-block p { margin: 0; }
    #mt2-block div { display: flex; gap: 12px; }
    #mt2-block button { font: inherit; padding: 8px 18px; border: 0; border-radius: 18px; cursor: pointer;
      background: #fff; color: #0f0f0f; }
    #mt2-block button + button { background: #3f3f3f; color: #fff; }`;
  root.appendChild(style);

  function applyAttrs() {
    root.toggleAttribute('mt2-hide-shorts', !settings.showShorts);
    root.toggleAttribute('mt2-hide-ai', !settings.showAI);
  }

  function videoId() {
    if (location.pathname === '/watch') return new URLSearchParams(location.search).get('v');
    const m = location.pathname.match(/^\/shorts\/([\w-]+)/);
    return m ? m[1] : null;
  }

  function channelOf(html) {
    const m = html.match(/"ownerProfileUrl":"https?:\/\/www\.youtube\.com\/(@[^"\/?]+)"/)
           || html.match(/"canonicalBaseUrl":"\/(@[^"\/?]+)"/);
    return m ? norm(m[1]) : null;
  }

  // Fetch the video's page logged-out, in English, and look for the disclosure text.
  function check(id) {
    if (!results.has(id)) {
      results.set(id, fetch(`/watch?v=${encodeURIComponent(id)}&hl=en`, { credentials: 'omit' })
        .then(r => r.text())
        .then(html => ({ ai: AI_MARKERS.some(m => html.includes(m)), channel: channelOf(html) }))
        .catch(() => { results.delete(id); return { ai: false, channel: null }; }));
    }
    return results.get(id);
  }

  function button(label, onClick) {
    const b = document.createElement('button');
    b.textContent = label;
    b.addEventListener('click', onClick);
    return b;
  }

  function block(id, message) {
    unblock();
    blockedId = id;
    const isShort = location.pathname.startsWith('/shorts/');
    const box = document.createElement('div');
    box.id = 'mt2-block';
    const msg = document.createElement('p');
    msg.textContent = message;
    const actions = document.createElement('div');
    actions.append(
      button(isShort ? 'Next Short' : 'Go back', () => {
        const next = document.querySelector('#navigation-button-down button');
        if (isShort && next) next.click(); else history.back();
      }),
      button('Download', () => {
        window.webkit?.messageHandlers?.mt2?.postMessage({ type: 'download', id });
      }),
      button('Watch anyway', () => {
        allowed.add(id);
        unblock();
        const v = document.querySelector('video');
        if (v) v.play();
      })
    );
    box.append(msg, actions);
    root.appendChild(box);
    document.querySelectorAll('video').forEach(v => v.pause());
  }

  function unblock() {
    blockedId = null;
    const box = document.getElementById('mt2-block');
    if (box) box.remove();
  }

  // Keep playback paused while a video is blocked (YouTube autoplays).
  document.addEventListener('play', e => { if (blockedId) e.target.pause(); }, true);

  async function onUrlChange() {
    const id = videoId();
    if (blockedId && blockedId !== id) unblock();
    if (!settings.showShorts && location.pathname.startsWith('/shorts')) { location.replace('/'); return; }
    if (settings.showAI || !id || allowed.has(id) || blockedId === id) return;
    const r = await check(id);
    if (!r.ai) return;
    if (r.channel && !aiChannels.has(r.channel)) { aiChannels.add(r.channel); save(); }
    if (videoId() === id && !settings.showAI && !allowed.has(id)) block(id, 'Hidden by MacTube 2 — YouTube labels this video as made with AI.');
  }

  // Hide feed items from blocked channels, and mark those from channels caught posting AI-labeled videos.
  // YouTube reuses item elements for new videos, so the blocked mark is re-evaluated every pass.
  function scan() {
    document.querySelectorAll(ITEMS).forEach(el => {
      const a = el.querySelector(CHANNEL_LINK);
      const channel = a && channelKey(a.getAttribute('href'));
      el.classList.toggle('mt2-blocked', !!channel && blocked.has(channel));
      if (channel && !settings.showAI && aiChannels.has(channel)) el.classList.add('mt2-ai');
    });
  }

  function watchedChannel() {
    const a = document.querySelector('ytd-watch-metadata #owner ' + CHANNEL_LINK.replace(', ', ', ytd-watch-metadata #owner '));
    return a && channelKey(a.getAttribute('href'));
  }

  // Stop videos from blocked channels, once the page shows the current video's channel.
  function checkChannel() {
    const id = videoId();
    if (location.pathname !== '/watch' || !id || allowed.has(id) || blockedId === id) return;
    const page = document.querySelector('ytd-watch-flexy');
    if (!page || page.getAttribute('video-id') !== id) return;
    const channel = watchedChannel();
    if (channel && blocked.has(channel)) block(id, 'Hidden by MacTube 2 — you blocked this channel.');
  }

  // A "Download" button next to Like / Share / Save. YouTube re-renders that row, so it's re-added as needed.
  function addDownloadButton() {
    if (location.pathname !== '/watch' || document.getElementById('mt2-download')) return;
    const menu = document.querySelector('ytd-watch-metadata #actions ytd-menu-renderer');
    if (!menu) return;
    const b = document.createElement('button');
    b.id = 'mt2-download';
    b.title = 'Download this video (MacTube 2)';
    const NS = 'http://www.w3.org/2000/svg';
    const icon = document.createElementNS(NS, 'svg');
    icon.setAttribute('viewBox', '0 0 24 24');
    const path = document.createElementNS(NS, 'path');
    path.setAttribute('d', 'M12 16l4-5h-3V4h-2v7H8l4 5zm-7 2v2h14v-2H5z');
    icon.appendChild(path);
    const label = document.createElement('span');
    label.textContent = 'Download';
    b.append(icon, label);
    b.addEventListener('click', () => {
      window.webkit?.messageHandlers?.mt2?.postMessage({ type: 'download', id: videoId() });
    });
    const container = menu.querySelector('#top-level-buttons-computed') || menu;
    const blockBtn = document.getElementById('mt2-block-channel');
    if (blockBtn) container.insertBefore(b, blockBtn);
    else container.appendChild(b);
  }

  // A "Block" button next to Like / Share / Save. YouTube re-renders that row, so it's re-added as needed.
  function addBlockButton() {
    if (location.pathname !== '/watch' || document.getElementById('mt2-block-channel')) return;
    const menu = document.querySelector('ytd-watch-metadata #actions ytd-menu-renderer');
    if (!menu) return;
    const b = document.createElement('button');
    b.id = 'mt2-block-channel';
    b.title = 'Block this channel: hide its videos everywhere (MacTube 2)';
    const NS = 'http://www.w3.org/2000/svg';
    const icon = document.createElementNS(NS, 'svg');
    icon.setAttribute('viewBox', '0 0 24 24');
    const path = document.createElementNS(NS, 'path');
    path.setAttribute('d', 'M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20zm0 2a8 8 0 0 1 6.32 12.9L7.1 5.68A7.96 7.96 0 0 1 12 4zM4 12c0-1.85.63-3.55 1.68-4.9L16.9 18.32A8 8 0 0 1 4 12z');
    icon.appendChild(path);
    const label = document.createElement('span');
    label.textContent = 'Block';
    b.append(icon, label);
    b.addEventListener('click', () => {
      const channel = watchedChannel();
      if (!channel) return;
      blocked.add(channel);
      allowed.delete(videoId());
      window.webkit.messageHandlers.mt2.postMessage({ block: channel });
      checkChannel();
    });
    (menu.querySelector('#top-level-buttons-computed') || menu).appendChild(b);
  }

  // YouTube is a single-page app: poll for URL changes instead of relying on page loads.
  setInterval(() => {
    if (location.href !== lastUrl) { lastUrl = location.href; onUrlChange(); }
    scan();
    checkChannel();
    addDownloadButton();
    addBlockButton();
  }, 400);

  window.__mt2 = {
    update(next) {
      settings = Object.assign(settings, next);
      blocked = new Set(settings.blocked);
      applyAttrs();
      unblock();
      lastUrl = ''; // re-evaluate the current page (blocks again if it still should be)
    },
    forgetChannels() {
      aiChannels.clear();
      save();
      document.querySelectorAll('.mt2-ai').forEach(el => el.classList.remove('mt2-ai'));
    },
  };
  applyAttrs();
})();
"""#
}
