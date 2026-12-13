import Charts
import Foundation
import SwiftUI

// The Accounts tab: switches the Claude Code login and shows Claude Code,
// Codex, and Antigravity usage limits.
//
// Storage is shared with cc-auth (github.com/rsnodgrass/claude-code-auth), so
// accounts saved there show up here without logging in again:
//   - each slot's login: Keychain service "cc-auth", account = slot name
//   - the slot list: directories under ~/.claude/cc-auth/slots, each with the
//     profile.json captured when it was saved
//
// Keychain access goes through /usr/bin/security rather than the Security
// framework: Claude Code writes its item with that tool, so it is already on
// the item's access list, while this ad-hoc signed app would get an access
// prompt per item, again after every rebuild.

let activeService = "Claude Code-credentials"
let slotService = "cc-auth"
let slotsDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".claude/cc-auth/slots")
// Cloudflare in front of console.anthropic.com rejects requests without a User-Agent.
let userAgent = "agentbar/1.0"

// MARK: Keychain

@discardableResult
func security(_ args: [String]) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { return nil }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

// Claude Code keeps a second item under its service (account "unknown", MCP
// tokens), so reads pin the account or `security` may return that one.
func readItem(_ service: String, _ account: String) -> [String: Any]? {
    guard let s = security(["find-generic-password", "-s", service, "-a", account, "-w"]) else { return nil }
    return (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
}

func writeItem(_ obj: [String: Any], _ service: String, _ account: String) throws {
    let json = String(decoding: try JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
    guard security(["add-generic-password", "-U", "-s", service, "-a", account, "-w", json]) != nil
    else { throw Failure("Could not write Keychain item \(service) / \(account)") }
}

// The "claudeAiOauth" object Claude Code stores: accessToken, refreshToken, expiresAt (ms), …
typealias OAuth = [String: Any]

func activeOAuth() -> OAuth? { readItem(activeService, NSUserName())?["claudeAiOauth"] as? OAuth }
func slotOAuth(_ name: String) -> OAuth? { readItem(slotService, name)?["claudeAiOauth"] as? OAuth }

// Replaces only the login: the item may also hold `mcpOAuth` (MCP server
// tokens), which belong to this machine, not to the account.
func setOAuth(_ oauth: OAuth, _ service: String, _ account: String) throws {
    var item = readItem(service, account) ?? [:]
    item["claudeAiOauth"] = oauth
    try writeItem(item, service, account)
}

func token(_ o: OAuth) -> String { o["accessToken"] as? String ?? "" }

func isExpired(_ o: OAuth) -> Bool {
    guard let ms = o["expiresAt"] as? Double else { return false }
    return ms / 1000 - 60 < Date().timeIntervalSince1970
}

// MARK: API

struct RateLimited: LocalizedError {
    let retryAfter: TimeInterval
    var errorDescription: String? { "rate limited (HTTP 429)" }
}

func send(_ req: URLRequest) async throws -> [String: Any] {
    let (data, resp) = try await URLSession.shared.data(for: req)
    let http = resp as? HTTPURLResponse
    let code = http?.statusCode ?? 0
    if code == 429 {
        throw RateLimited(retryAfter: http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 600)
    }
    guard code == 200, let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { throw Failure("\(req.url?.path ?? ""): HTTP \(code)") }
    return obj
}

func get(_ path: String, _ o: OAuth) async throws -> [String: Any] {
    var req = URLRequest(url: URL(string: "https://api.anthropic.com" + path)!)
    req.setValue("Bearer \(token(o))", forHTTPHeaderField: "Authorization")
    req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
    req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    return try await send(req)
}

// The server rotates the refresh token on every call, so the caller must save
// the result wherever the old one was stored.
func refreshed(_ o: OAuth) async throws -> OAuth {
    var req = URLRequest(url: URL(string: "https://console.anthropic.com/v1/oauth/token")!)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    req.httpBody = try JSONSerialization.data(withJSONObject: [
        "grant_type": "refresh_token",
        "refresh_token": o["refreshToken"] as? String ?? "",
        "client_id": "9d1c250a-e61b-44d9-88ed-5944d1962f5e", // Claude Code's public OAuth client
    ])
    let r = try await send(req)
    guard let access = r["access_token"] as? String else { throw Failure("Refresh returned no access token") }
    var n = o
    n["accessToken"] = access
    n["refreshToken"] = r["refresh_token"] as? String ?? o["refreshToken"]
    n["expiresAt"] = Int((Date().timeIntervalSince1970 + (r["expires_in"] as? Double ?? 0)) * 1000)
    return n
}

// MARK: Usage cache

/// Usage responses are saved to disk so a relaunch reuses them instead of
/// calling the usage endpoints, which answer 429 when called often. Claude
/// accounts use cc-auth's file for the slot, which records "_fetched_at" too.
func cacheFile(_ name: String) -> URL {
    FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/local.agentbar/\(name)")
}

func usageFile(slot: String?) -> URL {
    guard let slot else { return cacheFile("codex-usage.json") }
    return slotsDir.appendingPathComponent(slot).appendingPathComponent("usage.json")
}

func cachedUsage(_ file: URL, maxAge: TimeInterval) -> [String: Any]? {
    guard let data = try? Data(contentsOf: file),
          let u = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let at = parseDate(u["_fetched_at"]), -at.timeIntervalSinceNow < maxAge
    else { return nil }
    return u
}

func saveUsage(_ u: [String: Any], _ file: URL) {
    var u = u
    u["_fetched_at"] = ISO8601DateFormatter().string(from: Date())
    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? JSONSerialization.data(withJSONObject: u).write(to: file)
}

func email(_ profile: [String: Any]?) -> String? {
    (profile?["account"] as? [String: Any])?["email"] as? String
}

// MARK: Slots

func slotNames() -> [String] {
    let dirs = (try? FileManager.default.contentsOfDirectory(
        at: slotsDir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
    return dirs.filter { $0.hasDirectoryPath }.map(\.lastPathComponent).sorted()
}

// Read from disk, not the API: the slot's saved token may already be revoked.
func slotProfile(_ name: String) -> [String: Any]? {
    let url = slotsDir.appendingPathComponent(name).appendingPathComponent("profile.json")
    guard let data = try? Data(contentsOf: url) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

func slotEmail(_ name: String) -> String? { email(slotProfile(name)) }

// "default_claude_max_20x" → "Max 20x"
func slotTier(_ name: String) -> String? {
    guard let t = (slotProfile(name)?["organization"] as? [String: Any])?["rate_limit_tier"] as? String
    else { return nil }
    let s = t.replacingOccurrences(of: "default_claude_", with: "").replacingOccurrences(of: "_", with: " ")
    return s.prefix(1).uppercased() + s.dropFirst()
}

struct UsageWindow {
    var pct: Double?
    var resetsAt: Date?
}

extension UsageWindow {
    // Claude's usage shape: {"utilization": 38.0, "resets_at": "2026-…"}
    init(claude json: Any?) {
        let w = json as? [String: Any]
        self.init(pct: w?["utilization"] as? Double, resetsAt: parseDate(w?["resets_at"]))
    }

    // Claude's per-model weekly cap lives in "limits": {"kind": "weekly_scoped",
    // "scope": {"model": {"display_name": "Fable"}}, "percent": 20, "resets_at": "…"}
    init?(claudeModel name: String, in u: [String: Any]) {
        guard let l = (u["limits"] as? [[String: Any]])?.first(where: {
            (($0["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String == name
        }) else { return nil }
        self.init(pct: l["percent"] as? Double, resetsAt: parseDate(l["resets_at"]))
    }
}

struct Slot: Identifiable {
    let name: String
    var id: String { name }
    var email: String?
    var subtitle: String?
    var tier: String?
    // nil when the plan has no such window (Codex Pro only has a weekly one).
    var fiveHour: UsageWindow?
    var sevenDay: UsageWindow?
    var fable: UsageWindow?
    var problem: String?
}

// MARK: Codex

// Codex keeps its ChatGPT login in a file, not the Keychain. Only the logged-in
// account is shown, and it is never refreshed here: Codex rotates the refresh
// token and running sessions hold the current one.
let codexAuthFile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/auth.json")

func loadCodex(cacheMaxAge: TimeInterval) async throws -> Slot? {
    guard let data = try? Data(contentsOf: codexAuthFile),
          let auth = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let tokens = auth["tokens"] as? [String: Any],
          let access = tokens["access_token"] as? String
    else { return nil }
    var s = Slot(name: "Codex")
    do {
        var req = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!)
        req.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        req.setValue(tokens["account_id"] as? String, forHTTPHeaderField: "ChatGPT-Account-Id")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let file = usageFile(slot: nil)
        let u: [String: Any]
        if let c = cachedUsage(file, maxAge: cacheMaxAge) {
            u = c
        } else {
            u = try await send(req)
            saveUsage(u, file)
        }
        s = Slot(name: u["email"] as? String ?? "Codex",
                 tier: (u["plan_type"] as? String)?.capitalized)
        let limits = u["rate_limit"] as? [String: Any]
        // Which window is which comes from its length, not primary/secondary.
        for key in ["primary_window", "secondary_window"] {
            guard let w = limits?[key] as? [String: Any] else { continue }
            let window = UsageWindow(pct: w["used_percent"] as? Double,
                                resetsAt: (w["reset_at"] as? Double).map { Date(timeIntervalSince1970: $0) })
            switch w["limit_window_seconds"] as? Int {
            case 5 * 3600: s.fiveHour = window
            case 7 * 24 * 3600: s.sevenDay = window
            default: break
            }
        }
    } catch let e as RateLimited {
        throw e
    } catch {
        s.problem = "\(error.localizedDescription) – run codex to refresh"
    }
    return s
}

// MARK: Antigravity

/// Antigravity quota comes from `agy usage --json`, which returns remaining
/// fractions for each model group (Gemini Models, Claude and GPT models).
func loadAntigravity(cacheMaxAge: TimeInterval) async -> [Slot] {
    let candidates = ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
    guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return [] }
    let file = cacheFile("antigravity-usage.json")
    let u: [String: Any]
    if let c = cachedUsage(file, maxAge: cacheMaxAge) {
        u = c
    } else {
        guard let data = await Task.detached(operation: { run(bin, ["usage", "--json"]) }).value,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (json["status"] as? String) == "SUCCESS"
        else {
            return [Slot(name: "Antigravity", problem: "`agy usage` failed – run agy to refresh")]
        }
        u = json
        saveUsage(u, file)
    }
    guard let groups = ((u["command"] as? [String: Any])?["data"] as? [String: Any])?["groups"] as? [[String: Any]],
          !groups.isEmpty
    else {
        return [Slot(name: "Antigravity", problem: "unexpected `agy usage` response")]
    }
    return groups.map { g in
        let name = g["name"] as? String ?? "Antigravity"
        let desc = (g["description"] as? String)?
            .replacingOccurrences(of: "Models within this group: ", with: "")
            .trimmingCharacters(in: .whitespaces)
        var s = Slot(name: name, subtitle: desc?.isEmpty == false ? desc : nil)
        for b in g["buckets"] as? [[String: Any]] ?? [] {
            let used = (b["remaining_fraction"] as? Double).map { max(0, min(100, ((1 - $0) * 100).rounded())) }
            let rawReset = parseDate(b["reset_time"])
            // Unstarted buckets report the Unix epoch (1970-01-01T00:00:00Z).
            let resetsAt = rawReset.flatMap { $0.timeIntervalSince1970 > 86400 ? $0 : nil }
            let window = UsageWindow(pct: used, resetsAt: resetsAt)
            switch b["window"] as? String {
            case "5h": s.fiveHour = window
            case "weekly": s.sevenDay = window
            default: break
            }
        }
        return s
    }
}

@MainActor
final class AccountsStore: ObservableObject {
    @Published var reportRefresh = 0
    @Published var slots: [Slot] = []
    @Published var active: String?
    @Published var message: String?
    @Published var loading = false
    @Published var switching: String?
    @Published var switchedTo: String?
    @Published var updatedAt: Date?
    @Published var codex: Slot?
    @Published var antigravity: [Slot] = []
    private var emailByToken: [String: String] = [:]
    private var timer: Timer?
    private var retryAt: Date?
    // The usage endpoints answer 429 when polled every couple of minutes;
    // cc-auth refreshes after 15.
    private let maxAge: TimeInterval = 600

    init() {
        Task { await reloadIfStale() }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { await self?.reloadIfStale() }
        }
    }

    /// The automatic refresh: skipped while the numbers are under `maxAge` old
    /// or a 429 asked us to wait. The Refresh button calls `reload` directly.
    func reloadIfStale() async {
        if let u = updatedAt, -u.timeIntervalSinceNow < maxAge { return }
        if let r = retryAt, r > Date() { return }
        await reload()
    }

    /// A failed refresh keeps the card's last numbers instead of blanking it.
    private func keepingNumbers(_ new: Slot?, _ old: Slot?) -> Slot? {
        guard let new, let p = new.problem, let old, old.problem == nil else { return new }
        message = "\(new.name): \(p). Showing the last numbers."
        return old
    }

    private func activeEmail(_ o: OAuth) async throws -> String {
        if let e = emailByToken[token(o)] { return e }
        guard let e = email(try await get("/api/oauth/profile", o)) else { throw Failure("Profile has no email") }
        emailByToken[token(o)] = e
        return e
    }

    /// Finds the slot the active login belongs to and copies the active login
    /// into it: Claude Code rotates the refresh token while it runs, which
    /// revokes the slot's saved copy.
    private func syncActive() async throws -> String? {
        guard let a = activeOAuth() else { return nil }
        let names = slotNames()
        if let n = names.first(where: { slotOAuth($0).map(token) == token(a) }) { return n }
        let e = try await activeEmail(a)
        guard let n = names.first(where: { slotEmail($0)?.lowercased() == e.lowercased() }) else { return nil }
        try setOAuth(a, slotService, n)
        return n
    }

    /// `force` (the Refresh button) skips the saved usage and asks the server.
    func reload(force: Bool = false) async {
        reportRefresh += 1
        let cacheMaxAge = force ? 0 : maxAge
        guard !loading else { return }
        loading = true
        defer { loading = false }
        message = nil
        do { active = try await syncActive() } catch { message = error.localizedDescription }
        var out: [Slot] = []
        for name in slotNames() {
            var s = Slot(name: name, email: slotEmail(name), tier: slotTier(name))
            let file = usageFile(slot: name)
            if let u = cachedUsage(file, maxAge: cacheMaxAge) {
                s.sevenDay = UsageWindow(claude: u["seven_day"])
                s.fable = UsageWindow(claudeModel: "Fable", in: u)
                out.append(s)
                continue
            }
            do {
                let o: OAuth
                if name == active {
                    // Claude Code refreshes this one; refreshing here would revoke
                    // the refresh token held by running sessions.
                    guard let a = activeOAuth(), !isExpired(a) else { throw Failure("expired – run claude to refresh") }
                    o = a
                } else {
                    guard var so = slotOAuth(name) else { throw Failure("no saved login") }
                    if isExpired(so) {
                        so = try await refreshed(so)
                        try setOAuth(so, slotService, name)
                    }
                    o = so
                }
                let u = try await get("/api/oauth/usage", o)
                saveUsage(u, file)
                s.sevenDay = UsageWindow(claude: u["seven_day"])
                s.fable = UsageWindow(claudeModel: "Fable", in: u)
            } catch {
                if let r = error as? RateLimited { retryAt = Date().addingTimeInterval(r.retryAfter) }
                s.problem = error.localizedDescription
            }
            out.append(keepingNumbers(s, slots.first { $0.name == name })!)
        }
        slots = out
        var c: Slot?
        do {
            c = try await loadCodex(cacheMaxAge: cacheMaxAge)
        } catch {
            if let r = error as? RateLimited { retryAt = Date().addingTimeInterval(r.retryAfter) }
            c = Slot(name: codex?.name ?? "Codex", problem: error.localizedDescription)
        }
        codex = keepingNumbers(c, codex)
        let agy = await loadAntigravity(cacheMaxAge: cacheMaxAge)
        if agy.count == 1, let p = agy[0].problem, !antigravity.isEmpty, antigravity.allSatisfy({ $0.problem == nil }) {
            message = "Antigravity: \(p). Showing the last numbers."
        } else {
            antigravity = agy
        }
        updatedAt = Date()
    }

    func switchTo(_ name: String) async {
        switching = name
        defer { switching = nil }
        do {
            // Overwriting a login that no slot holds would lose it.
            if try await syncActive() == nil, activeOAuth() != nil {
                throw Failure("Current login isn't saved – use Save Current Login first")
            }
            guard var o = slotOAuth(name) else { throw Failure("No saved login for \(name)") }
            if isExpired(o) {
                o = try await refreshed(o)
                try setOAuth(o, slotService, name)
            }
            try setOAuth(o, activeService, NSUserName())
            switchedTo = name
        } catch {
            message = error.localizedDescription
            return
        }
        await reload()
    }

    func saveCurrent() async {
        do {
            guard let a = activeOAuth() else { throw Failure("No Claude Code login – run claude and /login") }
            if let n = try await syncActive() { throw Failure("Already saved as \(n)") }
            let profile = try await get("/api/oauth/profile", a)
            guard let e = email(profile) else { throw Failure("Profile has no email") }
            let dir = slotsDir.appendingPathComponent(e)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: profile).write(to: dir.appendingPathComponent("profile.json"))
            try setOAuth(a, slotService, e)
        } catch {
            message = error.localizedDescription
            return
        }
        await reload()
    }
}

// MARK: UI

func severity(_ pct: Double?) -> Color {
    switch pct ?? 0 {
    case ..<60: Color(red: 0.20, green: 0.78, blue: 0.55)
    case ..<85: Color(red: 0.98, green: 0.70, blue: 0.20)
    default: Color(red: 0.95, green: 0.33, blue: 0.30)
    }
}

func resetText(_ d: Date?) -> String {
    guard let d else { return "not started" }
    let s = Int(d.timeIntervalSinceNow)
    if s <= 0 { return "resetting" }
    if s < 24 * 3600 { return s >= 3600 ? "resets in \(s / 3600)h \(s / 60 % 60)m" : "resets in \(s / 60)m" }
    return "resets " + d.formatted(.dateTime.weekday(.abbreviated).hour())
}

struct Ring: View {
    let pct: Double?
    let color: Color
    var width: CGFloat = 5

    var body: some View {
        let frac = min(pct ?? 0, 100) / 100
        ZStack {
            Circle().stroke(color.opacity(0.2), lineWidth: width)
            Circle()
                .trim(from: 0, to: frac)
                .stroke(
                    AngularGradient(colors: [color.opacity(0.6), color], center: .center,
                                    startAngle: .zero, endAngle: .degrees(360 * frac)),
                    style: StrokeStyle(lineWidth: width, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(width / 2)
    }
}

struct AccountsView: View {
    @ObservedObject var store: AccountsStore
    private let grid = [GridItem(.adaptive(minimum: 380), spacing: 14, alignment: .top)]

    var body: some View {
        ScrollView { content }
        .onAppear { Task { await store.reloadIfStale() } }
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 22) {
            if let m = store.message {
                Label(m, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            } else if let n = store.switchedTo {
                Label("Switched to \(n). Restart Claude Code sessions to use it.",
                      systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
            }

            if store.slots.isEmpty && !store.loading {
                Text("No saved Claude Code accounts yet. Log in with `claude`, then click Save Current Login.")
                    .foregroundStyle(.secondary)
            }
            LazyVGrid(columns: grid, spacing: 14) {
                ForEach(store.slots) { s in
                    AccountCard(slot: s, provider: .claude, isActive: s.name == store.active,
                                isSwitching: s.name == store.switching) {
                        Task { await store.switchTo(s.name) }
                    }
                }
                if let c = store.codex {
                    AccountCard(slot: c, provider: .codex, isActive: true, isSwitching: false, onSwitch: nil)
                }
                ForEach(store.antigravity) { s in
                    AccountCard(slot: s, provider: .antigravity, isActive: true, isSwitching: false, onSwitch: nil)
                }
            }

            UsageDashboard(refresh: store.reportRefresh)

            if let d = store.updatedAt {
                Text("Checked \(Text(d, style: .relative)) ago")
                    .font(mono(10)).foregroundStyle(.tertiary)
            }
        }
        .padding(20)
    }
}

struct AccountCard: View {
    let slot: Slot
    let provider: Kind
    let isActive: Bool
    let isSwitching: Bool
    let onSwitch: (() -> Void)?
    @State private var hovering = false

    var body: some View {
        let tint = brand(provider)
        let name = provider == .claude ? "Claude Code" : provider == .codex ? "Codex" : "Antigravity"
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: kindIcon(provider)).frame(width: 16)
                Text(name).fontWeight(.semibold)
                if let tier = slot.tier {
                    Text(tier).font(.caption).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(tint.opacity(0.12), in: Capsule())
                }
                Spacer()
                trailing
            }
            .foregroundStyle(tint).frame(height: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(slot.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    .truncationMode(.middle).help(slot.name)
                if let detail = slot.subtitle ?? slot.email, detail != slot.name {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(detail)
                }
            }.frame(height: 36, alignment: .leading)
            Divider()
            if let p = slot.problem {
                Label(p, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            } else {
                HStack(spacing: 12) {
                    if let w = slot.fiveHour { UsageGauge(label: "5-hour", window: w) }
                    if let w = slot.sevenDay { UsageGauge(label: "Weekly", window: w) }
                    if let w = slot.fable { UsageGauge(label: "Fable", window: w) }
                }
            }
        }
        .padding(16)
        .surface(hovering: hovering && !isActive, border: isActive ? tint.opacity(0.35) : Chrome.hairline,
                 tint: isActive ? tint : nil)
        .contentShape(Rectangle())
        .onTapGesture { if !isActive && !isSwitching { onSwitch?() } }
        .onHover { hovering = $0 }
    }

    @ViewBuilder var trailing: some View {
        if isSwitching {
            ProgressView().controlSize(.small)
        } else if isActive {
            HStack(spacing: 5) {
                Circle().fill(workingColor).frame(width: 6, height: 6)
                Text("Active").font(.system(size: 11, weight: .medium))
            }
            .fixedSize().padding(.horizontal, 8).padding(.vertical, 4)
            .background(workingColor.opacity(0.12), in: Capsule())
            .foregroundStyle(workingColor)
        } else if onSwitch != nil {
            Text("Switch")
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(hovering ? Chrome.selected : Chrome.raised))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Chrome.hairline))
        }
    }
}

struct UsageGauge: View {
    let label: String
    let window: UsageWindow

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                Ring(pct: window.pct, color: severity(window.pct), width: 4.5)
                Text(window.pct.map { "\(Int($0))%" } ?? "–")
                    .font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit())
            }
            .frame(width: 44, height: 44)
            .animation(.spring(duration: 0.6), value: window.pct)
            VStack(alignment: .leading, spacing: 1) {
                Text(label).font(.system(size: 12, weight: .semibold))
                Text(resetText(window.resetsAt)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: Local usage history

struct UsageReport: Decodable {
    struct Period: Decodable {
        let period: String
        let agents: [Row]
    }
    struct Row: Decodable {
        let agent: String
        let period: String?
        let totalTokens, cacheReadTokens: Int
        let totalCost: Double
        let modelBreakdowns: [Model]
    }
    struct Model: Decodable {
        let modelName: String
        let inputTokens, outputTokens, cacheCreationTokens, cacheReadTokens: Int
        let cost: Double
        var tokens: Int { inputTokens + outputTokens + cacheCreationTokens + cacheReadTokens }
    }
    struct Totals: Decodable { let unpricedModels: [String]? }
    let daily, weekly, monthly: [Period]
    let session: [Row]
    let totals: Totals

    static func load(since: String?, until: String?) throws -> (UsageReport, String) {
        guard let bin = Bundle.main.path(forAuxiliaryExecutable: "ccusage") else {
            throw Failure("Rebuild AgentBar to include ccusage.")
        }
        // A skipped source can still produce a successful, partial report.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let log = try FileHandle(forWritingTo: file)
        defer { try? log.close() }
        var args = ["daily", "--json", "--by-agent", "--sections", "daily,weekly,monthly,session",
                    "--timezone", TimeZone.current.identifier]
        if let since { args += ["--since", since] }
        if let until { args += ["--until", until] }
        let data = run(bin, args, stderr: log)
        let warning = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data else { throw Failure(warning.isEmpty ? "Couldn’t run ccusage." : warning) }
        return (try JSONDecoder().decode(UsageReport.self, from: data), warning)
    }
}

struct UsageDashboard: View {
    let refresh: Int
    @State private var range = "7D"
    @State private var count = 2
    @State private var unit: Calendar.Component = .month
    @State private var start = Calendar.current.date(byAdding: .day, value: -29, to: Date())!
    @State private var end = Date()
    @State private var breakdown = "Agents"
    @State private var grouping = "Daily"
    @State private var hoveredPeriod: String?
    @State private var pointer = CGPoint.zero
    @State private var selected = "All agents"
    @State private var cost = true
    @State private var report: UsageReport?
    @State private var warning = ""

    private func name(_ agent: String) -> String {
        ["claude": "Claude Code", "codex": "Codex", "antigravity": "Antigravity"][agent] ?? agent.capitalized
    }

    private func color(_ agent: String) -> Color {
        switch agent {
        case "claude": claudeOrange
        case "codex": codexBlue
        case "antigravity": antigravityPurple
        default: [.mint, .yellow, .pink, .cyan][agent.utf8.reduce(0) { $0 + Int($1) } % 4]
        }
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = .current
        return calendar
    }

    // ccusage --last counts the current period and cannot be combined with --sections.
    private func firstDay(today: Date) -> Date? {
        let period: Calendar.Component
        let length: Int
        switch range {
        case "All Time": return nil
        case "Custom dates": return calendar.startOfDay(for: start)
        case "Last N": (period, length) = (unit, min(9999, max(1, count)))
        case "Last 2 months": (period, length) = (.month, 2)
        case "This month": (period, length) = (.month, 1)
        case "30D": (period, length) = (.day, 30)
        case "7D": (period, length) = (.day, 7)
        default: return today
        }
        let current = calendar.dateInterval(of: period, for: today)!.start
        return calendar.date(byAdding: period, value: 1 - length, to: current)
    }

    private var format: Date.ISO8601FormatStyle {
        Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
    }

    var body: some View {
        let today = calendar.startOfDay(for: Date())
        let since = firstDay(today: today)?.formatted(format)
        let until = range == "Custom dates" ? end.formatted(format) : nil
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Usage on this Mac", systemImage: "chart.bar.fill").font(.headline)
                Spacer()
                Picker("Period", selection: $range) {
                    ForEach(["Today", "7D", "30D", "This month", "Last 2 months", "All Time",
                             "Last N", "Custom dates"], id: \.self) { Text($0) }
                }.labelsHidden().fixedSize()
            }
            if range == "Custom dates" {
                HStack {
                    DatePicker("From", selection: $start, in: ...end, displayedComponents: .date)
                    DatePicker("Through", selection: $end, in: start...Date(), displayedComponents: .date)
                }
            } else {
                HStack {
                    if range == "Last N" {
                        Text("Last")
                        TextField("Count", value: $count, format: .number).frame(width: 56)
                            .onChange(of: count) { _, n in count = min(9999, max(1, n)) }
                        Picker("Unit", selection: $unit) {
                            Text("Days").tag(Calendar.Component.day)
                            Text("Weeks").tag(Calendar.Component.weekOfYear)
                            Text("Months").tag(Calendar.Component.month)
                        }.labelsHidden().fixedSize()
                    }
                    Spacer()
                    if let first = since ?? report?.daily.first?.period {
                        Text("\(first) – \(today.formatted(format))").font(mono(11)).foregroundStyle(.secondary)
                    }
                }
            }
            if !warning.isEmpty {
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.yellow)
            }
            if let report {
                if report.daily.isEmpty {
                    Text("No local usage in this period.").foregroundStyle(.secondary)
                } else {
                    overview(report, since: since ?? report.daily.first!.period, until: until ?? today.formatted(format))
                }
            } else if warning.isEmpty {
                ProgressView("Reading local usage…").controlSize(.small)
            }
        }
        .padding(16).surface()
        .task(id: "\(refresh)-\(range)-\(since ?? "all")-\(until ?? today.formatted(format))") {
            warning = ""
            report = nil
            do {
                let result = try await Task.detached(priority: .utility) {
                    try UsageReport.load(since: since, until: until)
                }.value
                guard !Task.isCancelled else { return }
                (report, warning) = result
                if !result.0.daily.contains(where: { $0.agents.contains { $0.agent == selected } }) {
                    selected = "All agents"
                }
            } catch {
                if !Task.isCancelled { warning = error.localizedDescription }
            }
        }
    }

    private func money(_ value: Double) -> String { value.formatted(.currency(code: "USD")) }
    private func compact(_ value: Int) -> String { value.formatted(.number.notation(.compactName).precision(.significantDigits(1...3))) }

    @ViewBuilder private func overview(_ report: UsageReport, since: String, until: String) -> some View {
        let all = selected == "All agents"
        let daily = report.daily.flatMap(\.agents)
        let agents = Set(daily.map(\.agent)).sorted()
        let rows = daily.filter { all || $0.agent == selected }
        let sessions = report.session.filter { all || $0.agent == selected }
        let total = rows.reduce(0) { $0 + $1.totalTokens }
        let dollars = rows.reduce(0.0) { $0 + $1.totalCost }
        let models = Set(rows.flatMap(\.modelBreakdowns).map(\.modelName))
        let missing = Set(report.totals.unpricedModels ?? []).intersection(models)
        HStack {
            Picker("Agent", selection: $selected) {
                Text("All agents").tag("All agents")
                ForEach(agents, id: \.self) { Text(name($0)).tag($0) }
            }.labelsHidden().fixedSize()
            Spacer()
            Picker("Group by", selection: $grouping) {
                ForEach(["Daily", "Weekly", "Monthly"], id: \.self) { Text($0) }
            }.labelsHidden().fixedSize()
            Picker("Measure", selection: $cost) {
                Text("Cost").tag(true)
                Text("Tokens").tag(false)
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
        }
        HStack {
            metric(missing.isEmpty ? "Est. cost" : "Est. cost*", money(dollars))
            metric("Tokens", compact(total))
            metric("Sessions", sessions.count.formatted())
            metric("Cache reads", compact(rows.reduce(0) { $0 + $1.cacheReadTokens }))
        }
        let periods = grouping == "Monthly" ? report.monthly : grouping == "Weekly" ? report.weekly : report.daily
        let component: Calendar.Component = grouping == "Monthly" ? .month : grouping == "Weekly" ? .weekOfYear : .day
        let first = (try? format.parse(since)) ?? Date()
        let last = (try? format.parse(until)) ?? Date()
        let lower = calendar.dateInterval(of: component, for: first)!.start
        let finalPeriod = calendar.dateInterval(of: component, for: last)!
        Chart {
            ForEach(periods, id: \.period) { period in
                let key = grouping == "Monthly" ? period.period + "-01" : period.period
                if let date = try? format.parse(key) {
                    ForEach(period.agents, id: \.agent) { row in
                        if all || selected == row.agent {
                            BarMark(x: .value("Period", date, unit: component, calendar: calendar),
                                    y: .value(cost ? "USD" : "Tokens", cost ? row.totalCost : Double(row.totalTokens)),
                                    width: .ratio(lower == finalPeriod.start ? 0.14 : 0.75))
                                .foregroundStyle(color(row.agent))
                                .opacity(hoveredPeriod == nil || hoveredPeriod == period.period ? 1 : 0.45)
                                .accessibilityLabel("\(period.period), \(name(row.agent))")
                        }
                    }
                }
            }
        }
        .chartXScale(domain: lower...finalPeriod.end)
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 6)) }
        .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) {
            AxisGridLine()
            AxisValueLabel(format: Decimal.FormatStyle.number.notation(.compactName))
        } }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                if let anchor = proxy.plotFrame {
                    let plot = geometry[anchor]
                    Color.clear.contentShape(Rectangle())
                        .onContinuousHover { phase in
                            guard case .active(let point) = phase, plot.contains(point),
                                  let date: Date = proxy.value(atX: point.x - plot.minX)
                            else { hoveredPeriod = nil; return }
                            pointer = point
                            let start = calendar.dateInterval(of: component, for: date)!.start
                            let key = String(start.formatted(format).prefix(component == .month ? 7 : 10))
                            hoveredPeriod = periods.first { $0.period == key }?.agents.contains {
                                all || selected == $0.agent
                            } == true ? key : nil
                        }
                    if let period = periods.first(where: { $0.period == hoveredPeriod }) {
                        let items = period.agents.filter { all || selected == $0.agent }
                        if !items.isEmpty {
                            let point = pointer
                            periodDetails(period.period, items)
                                .visualEffect { content, tooltip in
                                    let size = tooltip.size
                                    let right = point.x + 12
                                    let left = point.x - size.width - 12
                                    let x = right + size.width <= plot.maxX ? right : max(plot.minX, left)
                                    let y = max(plot.minY, min(point.y - size.height / 2, plot.maxY - size.height))
                                    return content.offset(x: x, y: y)
                                }
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
        }
        .onDisappear { hoveredPeriod = nil }
        .frame(height: 145)
        Divider()
        HStack {
            Picker("Breakdown", selection: $breakdown) {
                ForEach(["Agents", "Models", "Sessions"], id: \.self) { Text($0) }
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
            Spacer()
            if all && breakdown != "Agents" {
                ViewThatFits {
                    HStack(spacing: 12) {
                        ForEach(agents, id: \.self) { agent in
                            HStack(spacing: 5) {
                                Circle().fill(color(agent)).frame(width: 7, height: 7)
                                Text(name(agent)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.fixedSize()
                    EmptyView()
                }
            }
        }
        usageTable(rows, sessions: sessions, missing: missing, total: cost ? dollars : Double(total))
        Text(missing.isEmpty ? "Estimated API cost • Local ccusage data" :
            "* Estimated cost excludes models without pricing. Their tokens are included.")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func periodDetails(_ period: String, _ items: [UsageReport.Row]) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 6) {
            GridRow {
                Text(grouping == "Weekly" ? "Week of \(period)" : period).gridColumnAlignment(.leading)
                Text("Tokens")
                Text("Est. USD")
            }.foregroundStyle(.secondary)
            ForEach(items, id: \.agent) { row in
                GridRow {
                    Text(name(row.agent)).foregroundStyle(color(row.agent))
                    Text(row.totalTokens.formatted())
                    Text(money(row.totalCost))
                }
            }
            if items.count > 1 {
                GridRow {
                    Text("Total")
                    Text(items.reduce(0) { $0 + $1.totalTokens }.formatted())
                    Text(money(items.reduce(0) { $0 + $1.totalCost }))
                }.fontWeight(.bold)
            }
        }
        .font(.system(size: 12).monospacedDigit())
        .padding(12).surface().shadow(color: .black.opacity(0.35), radius: 6, y: 3)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).sectionLabel()
            Text(value).font(.system(size: 21, weight: .semibold, design: .rounded))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Chrome.background.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
    }

    private struct Entry {
        let agent, title: String
        let tokens: Int
        let dollars: Double?
        var sessionCount: Int? = nil
    }

    private func usageTable(_ rows: [UsageReport.Row], sessions: [UsageReport.Row],
                            missing: Set<String>, total: Double) -> some View {
        var entries: [Entry] = []
        if breakdown == "Sessions" {
            entries = sessions.map { row in
                Entry(agent: row.agent, title: row.period ?? name(row.agent),
                      tokens: row.totalTokens, dollars: row.totalCost)
            }
        } else {
            for (agent, group) in Dictionary(grouping: rows, by: \.agent) {
                let tokens = group.reduce(0) { $0 + $1.totalTokens }
                if breakdown == "Agents" {
                    entries.append(Entry(agent: agent, title: name(agent), tokens: tokens,
                                         dollars: group.reduce(0) { $0 + $1.totalCost },
                                         sessionCount: sessions.filter { $0.agent == agent }.count))
                } else {
                    let models = group.flatMap(\.modelBreakdowns)
                    for (model, parts) in Dictionary(grouping: models, by: \.modelName) {
                        entries.append(Entry(agent: agent, title: model, tokens: parts.reduce(0) { $0 + $1.tokens },
                                             dollars: missing.contains(model) ? nil : parts.reduce(0) { $0 + $1.cost }))
                    }
                    let extra = tokens - models.reduce(0) { $0 + $1.tokens }
                    if extra > 0 {
                        entries.append(Entry(agent: agent, title: "Unattributed tokens", tokens: extra, dollars: nil))
                    }
                }
            }
        }
        func value(_ entry: Entry) -> Double { cost ? (entry.dollars ?? -1) : Double(entry.tokens) }
        let ranked = entries.sorted { value($0) == value($1) ? $0.title < $1.title : value($0) > value($1) }
        return LazyVStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(breakdown)
                Spacer()
                Text(cost ? "Cost share" : "Token share")
                Text("Tokens").frame(width: 78, alignment: .trailing)
                Text("Est. USD").frame(width: 94, alignment: .trailing)
            }
            .sectionLabel().padding(.horizontal, 12).padding(.vertical, 8).background(Chrome.raised)
            ForEach(ranked.indices, id: \.self) { i in
                let entry = ranked[i]
                let tint = color(entry.agent)
                let share = total > 0 ? value(entry) / total : 0
                HStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Circle().fill(tint).frame(width: 8, height: 8).help(name(entry.agent))
                        if let n = entry.sessionCount {
                            Button(entry.title) { selected = selected == entry.agent ? "All agents" : entry.agent }
                                .buttonStyle(.plain).fontWeight(.medium)
                            Text("\(n) sessions").foregroundStyle(.secondary).font(.caption)
                        } else {
                            Text(entry.title).font(.system(size: 12, weight: .medium))
                                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                                .help("\(name(entry.agent)) · \(entry.title)")
                        }
                    }.frame(maxWidth: 260, alignment: .leading).layoutPriority(1)
                    GeometryReader { bar in
                        Capsule().fill(Chrome.selected)
                            .overlay(alignment: .leading) {
                                if share > 0 {
                                    Capsule().fill(tint).frame(width: max(2, bar.size.width * min(1, share)))
                                }
                            }
                    }.frame(minWidth: 32).frame(height: 6)
                        .padding(.vertical, 8).contentShape(Rectangle())
                        .help("\(entry.tokens.formatted()) tokens · \(entry.dollars.map(money) ?? "No price")")
                    Text(value(entry) < 0 ? "—" : share > 0 && share < 0.001 ? "<0.1%" :
                            share.formatted(.percent.precision(.fractionLength(1))))
                        .foregroundStyle(.secondary).frame(width: 54, alignment: .trailing)
                    Text(compact(entry.tokens)).frame(width: 78, alignment: .trailing)
                        .foregroundStyle(cost ? Color.secondary : Color.primary).help(entry.tokens.formatted())
                    Text(entry.dollars.map(money) ?? (entry.title == "Unattributed tokens" ? "—" : "Unpriced"))
                        .foregroundStyle(cost && entry.dollars != nil ? Color.primary : Color.secondary)
                        .frame(width: 94, alignment: .trailing)
                }
                .font(.system(size: 12).monospacedDigit())
                .padding(.horizontal, 12).frame(minHeight: 34)
                .background(i.isMultiple(of: 2) ? Color.clear : Color.white.opacity(0.025))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Chrome.hairline))
    }
}
