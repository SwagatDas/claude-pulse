import Cocoa
import Foundation
import WebKit

// Claude Sonnet 4.x pricing (per 1M tokens) - used only for local $ estimate in menu
let PRICE_INPUT: Double = 3.0
let PRICE_OUTPUT: Double = 15.0
let PRICE_CACHE_WRITE: Double = 3.75
let PRICE_CACHE_READ: Double = 0.30

struct UsageStats {
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var cacheCreate: Int = 0
    var cacheRead: Int = 0
    var messages: Int = 0

    var costUSD: Double {
        Double(inputTokens) / 1_000_000 * PRICE_INPUT
            + Double(outputTokens) / 1_000_000 * PRICE_OUTPUT
            + Double(cacheCreate) / 1_000_000 * PRICE_CACHE_WRITE
            + Double(cacheRead) / 1_000_000 * PRICE_CACHE_READ
    }

    var totalTokens: Int { inputTokens + outputTokens }
}

func formatTokens(_ n: Int) -> String {
    if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
    if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
    return "\(n)"
}

struct AllStats {
    var today = UsageStats()
    var week = UsageStats()
    var allTime = UsageStats()
    var latestModelRaw: String? = nil
    var latestModelAt: Date? = nil
}

func displayModel(_ raw: String?) -> String {
    guard let raw = raw?.lowercased() else { return "Claude" }
    if raw.contains("opus") { return "Opus" }
    if raw.contains("sonnet") { return "Sonnet" }
    if raw.contains("haiku") { return "Haiku" }
    return "Claude"
}

func loadAllStats() -> AllStats {
    var result = AllStats()
    let fm = FileManager.default
    let base = (NSHomeDirectory() as NSString).appendingPathComponent(".claude/projects")

    guard let enumerator = fm.enumerator(atPath: base) else { return result }

    let cal = Calendar.current
    let now = Date()
    let todayStart = cal.startOfDay(for: now)
    let weekStart = cal.date(from: cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: now))!

    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let formatter2 = ISO8601DateFormatter()
    formatter2.formatOptions = [.withInternetDateTime]

    while let rel = enumerator.nextObject() as? String {
        guard rel.hasSuffix(".jsonl") else { continue }
        let path = (base as NSString).appendingPathComponent(rel)
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { continue }

        for line in content.components(separatedBy: "\n") {
            guard !line.isEmpty,
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type_ = obj["type"] as? String, type_ == "assistant",
                  let msg = obj["message"] as? [String: Any],
                  let usage = msg["usage"] as? [String: Any]
            else { continue }

            let input = usage["input_tokens"] as? Int ?? 0
            let output = usage["output_tokens"] as? Int ?? 0
            let cCreate = usage["cache_creation_input_tokens"] as? Int ?? 0
            let cRead = usage["cache_read_input_tokens"] as? Int ?? 0

            result.allTime.inputTokens += input
            result.allTime.outputTokens += output
            result.allTime.cacheCreate += cCreate
            result.allTime.cacheRead += cRead
            result.allTime.messages += 1

            var msgDate: Date? = nil
            if let ts = obj["timestamp"] as? String {
                msgDate = formatter.date(from: ts) ?? formatter2.date(from: ts)
            }

            if let d = msgDate {
                if d >= weekStart {
                    result.week.inputTokens += input
                    result.week.outputTokens += output
                    result.week.cacheCreate += cCreate
                    result.week.cacheRead += cRead
                    result.week.messages += 1
                }
                if d >= todayStart {
                    result.today.inputTokens += input
                    result.today.outputTokens += output
                    result.today.cacheCreate += cCreate
                    result.today.cacheRead += cRead
                    result.today.messages += 1
                }

                if let model = msg["model"] as? String, !model.isEmpty {
                    if result.latestModelAt == nil || d > result.latestModelAt! {
                        result.latestModelAt = d
                        result.latestModelRaw = model
                    }
                }
            }
        }
    }
    return result
}

struct RemoteUsage {
    var sessionPct: Double?
    var weekPct: Double?
    var sessionResetsAt: Date?
    var weekResetsAt: Date?
    var lastFetched: Date?
}

class AppDelegate: NSObject, NSApplicationDelegate, WKNavigationDelegate {
    var statusItem: NSStatusItem!
    var timer: Timer?
    var stats: AllStats = AllStats()
    var remote = RemoteUsage()
    var isLoadingLocal = true
    var isLoadingRemote = true
    var authError: String? = nil

    var webView: WKWebView!
    var loginWindow: NSWindow?
    var pendingAuthCheck = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "Claude ..."
        statusItem.button?.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: cfg)
        webView.navigationDelegate = self

        loadLocalInBackground()
        loadRemoteUsagePage()

        timer = Timer.scheduledTimer(withTimeInterval: 65, repeats: true) { [weak self] _ in
            self?.loadLocalInBackground()
            self?.fetchRemoteUsage()
        }

        buildMenu()
    }

    // MARK: - Local JSONL

    func loadLocalInBackground() {
        DispatchQueue.global(qos: .background).async { [weak self] in
            let loaded = loadAllStats()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.stats = loaded
                self.isLoadingLocal = false
                self.updateDisplay()
            }
        }
    }

    // MARK: - Remote claude.ai

    func loadRemoteUsagePage() {
        let url = URL(string: "https://claude.ai/settings/usage")!
        webView.load(URLRequest(url: url))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        fetchRemoteUsage()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        authError = "Load failed: \(error.localizedDescription)"
        updateDisplay()
    }

    func readOrgId(completion: @escaping (String?) -> Void) {
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
            let c = cookies.first { $0.name == "lastActiveOrg" && $0.domain.contains("claude.ai") }
            completion(c?.value)
        }
    }

    func hasSessionCookie(completion: @escaping (Bool) -> Void) {
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
            let c = cookies.first { $0.name == "sessionKey" && $0.domain.contains("claude.ai") }
            completion(c != nil)
        }
    }

    func fetchRemoteUsage() {
        hasSessionCookie { [weak self] hasCookie in
            guard let self = self else { return }
            guard hasCookie else {
                self.showLoginWindow()
                self.isLoadingRemote = false
                self.updateDisplay()
                return
            }
            self.readOrgId { orgId in
                guard let orgId = orgId, !orgId.isEmpty else {
                    self.authError = "Missing org id"
                    self.isLoadingRemote = false
                    self.updateDisplay()
                    return
                }
                self.runUsageFetch(orgId: orgId)
            }
        }
    }

    func runUsageFetch(orgId: String) {
        let js = """
        try {
            const r = await fetch('/api/organizations/' + orgId + '/usage', {
                credentials: 'include',
                headers: {
                    'accept': '*/*',
                    'anthropic-client-platform': 'web_claude_ai',
                    'content-type': 'application/json'
                }
            });
            if (!r.ok) return 'ERR:' + r.status;
            const j = await r.json();
            return JSON.stringify(j);
        } catch (e) {
            return 'ERR:' + (e && e.message ? e.message : 'unknown');
        }
        """
        webView.callAsyncJavaScript(js, arguments: ["orgId": orgId], in: nil, in: .defaultClient) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let error):
                self.authError = "JS error: \(error.localizedDescription)"
                self.isLoadingRemote = false
                self.updateDisplay()
            case .success(let value):
                guard let str = value as? String else {
                    self.authError = "No response"
                    self.isLoadingRemote = false
                    self.updateDisplay()
                    return
                }
                if str.hasPrefix("ERR:") {
                    let code = str.dropFirst(4)
                    if code == "401" || code == "403" {
                        self.showLoginWindow()
                    } else {
                        self.authError = "Fetch error: \(code)"
                    }
                    self.isLoadingRemote = false
                    self.updateDisplay()
                    return
                }
                self.parseUsageJSON(str)
            }
        }
    }

    func parseUsageJSON(_ str: String) {
        guard let data = str.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            authError = "Parse failed"
            isLoadingRemote = false
            updateDisplay()
            return
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso2 = ISO8601DateFormatter()
        iso2.formatOptions = [.withInternetDateTime]

        func parseDate(_ s: String?) -> Date? {
            guard let s = s else { return nil }
            return iso.date(from: s) ?? iso2.date(from: s)
        }

        if let five = obj["five_hour"] as? [String: Any] {
            remote.sessionPct = five["utilization"] as? Double
            remote.sessionResetsAt = parseDate(five["resets_at"] as? String)
        }
        if let seven = obj["seven_day"] as? [String: Any] {
            remote.weekPct = seven["utilization"] as? Double
            remote.weekResetsAt = parseDate(seven["resets_at"] as? String)
        }
        remote.lastFetched = Date()
        authError = nil
        isLoadingRemote = false
        hideLoginWindow()
        updateDisplay()
    }

    // MARK: - Login window

    func showLoginWindow() {
        if loginWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered, defer: false)
            window.title = "Sign in to Claude"
            window.center()
            window.isReleasedWhenClosed = false
            window.contentView = webView
            loginWindow = window
        }
        loginWindow?.makeKeyAndOrderFront(nil)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func hideLoginWindow() {
        guard let win = loginWindow, win.isVisible else { return }
        win.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    // MARK: - Display

    func updateDisplay() {
        let model = displayModel(stats.latestModelRaw)
        let label: String
        if isLoadingLocal && isLoadingRemote {
            label = "Claude ..."
        } else if let pct = remote.sessionPct {
            label = "\(model) \(Int(pct.rounded()))%"
        } else if authError != nil {
            label = "\(model) !"
        } else {
            label = "\(model) ..."
        }
        statusItem.button?.title = label
        buildMenu()
    }

    func buildMenu() {
        let menu = NSMenu()

        let header = NSMenuItem(title: "Claude Code Usage", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        addRemoteSection(to: menu)
        menu.addItem(.separator())

        if isLoadingLocal {
            let loading = NSMenuItem(title: "Loading local usage...", action: nil, keyEquivalent: "")
            loading.isEnabled = false
            menu.addItem(loading)
        } else {
            addSection(to: menu, title: "Today", stats: stats.today)
            menu.addItem(.separator())
            addSection(to: menu, title: "This Week", stats: stats.week)
            menu.addItem(.separator())
            addSection(to: menu, title: "All Time", stats: stats.allTime)
        }

        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "Refresh", action: #selector(refreshNow), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let signInItem = NSMenuItem(title: "Sign in to claude.ai...", action: #selector(signInAgain), keyEquivalent: "")
        signInItem.target = self
        menu.addItem(signInItem)

        let quitItem = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    func addRemoteSection(to menu: NSMenu) {
        let titleItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        titleItem.attributedTitle = NSAttributedString(string: "CLAUDE.AI LIMITS", attributes: attrs)
        menu.addItem(titleItem)

        let model = displayModel(stats.latestModelRaw)
        menu.addItem(row("  Model:   ", model))

        if let pct = remote.sessionPct {
            var text = "\(Int(pct.rounded()))% used"
            if let reset = remote.sessionResetsAt {
                text += " · resets \(relativeTime(reset))"
            }
            menu.addItem(row("  Session: ", text))
        } else {
            menu.addItem(row("  Session: ", isLoadingRemote ? "loading..." : "unavailable"))
        }

        if let pct = remote.weekPct {
            var text = "\(Int(pct.rounded()))% used"
            if let reset = remote.weekResetsAt {
                text += " · resets \(relativeTime(reset))"
            }
            menu.addItem(row("  Weekly:  ", text))
        } else {
            menu.addItem(row("  Weekly:  ", isLoadingRemote ? "loading..." : "unavailable"))
        }

        if let err = authError {
            menu.addItem(row("  Status:  ", err))
        } else if let when = remote.lastFetched {
            let df = DateFormatter()
            df.timeStyle = .short
            menu.addItem(row("  Updated: ", df.string(from: when)))
        }
    }

    func relativeTime(_ date: Date) -> String {
        let delta = date.timeIntervalSinceNow
        if delta <= 0 { return "now" }
        let h = Int(delta) / 3600
        let m = (Int(delta) % 3600) / 60
        if h > 0 { return "in \(h)h \(m)m" }
        return "in \(m)m"
    }

    func row(_ label: String, _ value: String) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.isEnabled = false
        let str = NSMutableAttributedString()
        let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: monoFont,
            .foregroundColor: NSColor.labelColor
        ]
        let valAttrs: [NSAttributedString.Key: Any] = [
            .font: monoFont,
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        str.append(NSAttributedString(string: label, attributes: labelAttrs))
        str.append(NSAttributedString(string: value, attributes: valAttrs))
        item.attributedTitle = str
        return item
    }

    func addSection(to menu: NSMenu, title: String, stats: UsageStats) {
        let titleItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        titleItem.attributedTitle = NSAttributedString(string: title.uppercased(), attributes: attrs)
        menu.addItem(titleItem)

        menu.addItem(row("  Tokens:  ", "\(formatTokens(stats.inputTokens)) in / \(formatTokens(stats.outputTokens)) out"))
        menu.addItem(row("  Cache:   ", "\(formatTokens(stats.cacheRead)) read"))
        menu.addItem(row("  Cost:    ", String(format: "~$%.3f", stats.costUSD)))
        menu.addItem(row("  Msgs:    ", "\(stats.messages)"))
    }

    @objc func refreshNow() {
        isLoadingLocal = true
        isLoadingRemote = true
        statusItem.button?.title = "\(displayModel(stats.latestModelRaw)) ..."
        buildMenu()
        loadLocalInBackground()
        fetchRemoteUsage()
    }

    @objc func signInAgain() {
        loadRemoteUsagePage()
        showLoginWindow()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
