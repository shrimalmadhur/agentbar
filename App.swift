import SwiftUI
import UserNotifications

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func parseDate(_ v: Any?) -> Date? {
    guard var s = v as? String else { return nil }
    // ISO8601DateFormatter rejects fractional seconds of any length, and
    // Conductor ("2026-09-16 01:51:55") / Antigravity ("2026-12-05 22:29:55.724+00:00")
    // use a space instead of "T".
    s = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
    if !s.contains("T") { s = s.replacingOccurrences(of: " ", with: "T") }
    if s.range(of: #"(Z|[+-]\d\d:?\d\d)$"#, options: .regularExpression) == nil { s += "Z" }
    return ISO8601DateFormatter().date(from: s)
}

let claudeOrange = Color(red: 0.85, green: 0.47, blue: 0.34)
let codexBlue = Color(red: 0.30, green: 0.58, blue: 0.98)
let antigravityPurple = Color(red: 0.64, green: 0.48, blue: 0.96)

func rgb(_ r: Double, _ g: Double, _ b: Double) -> Color { Color(red: r, green: g, blue: b) }
func hex(_ v: Int) -> Color { rgb(Double(v >> 16 & 0xFF) / 255, Double(v >> 8 & 0xFF) / 255, Double(v & 0xFF) / 255) }

enum Chrome {
    static let background = hex(0x101218)
    static let sidebar = hex(0x15171F)
    static let surface = hex(0x1B1E27)
    static let raised = hex(0x242833)
    static let selected = hex(0x333846)
    static let hairline = Color.white.opacity(0.085)
}

func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight, design: .monospaced) }

extension View {
    func surface(hovering: Bool = false, border: Color = Chrome.hairline, tint: Color? = nil) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return background {
            shape.fill(hovering ? Chrome.raised : Chrome.surface)
            shape.fill(LinearGradient(colors: [(tint ?? .white).opacity(tint == nil ? 0.025 : 0.09), .clear],
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        .overlay(shape.strokeBorder(hovering ? Color.white.opacity(0.22) : border))
    }

    func sectionLabel() -> some View {
        font(.system(size: 11, weight: .semibold)).tracking(0.7).textCase(.uppercase).foregroundStyle(.secondary)
    }
}

/// Colors for statuses and for the kinds of work in the activity graph.
struct Palette {
    let working: Color
    let needs: Color
    let subagent: Color
    let command: Color
    let canvas: [Color] // the graph's background gradient, top-leading to bottom-trailing
}

enum Theme: String, CaseIterable, Identifiable {
    case conductor, aurora, ember, ocean, classic, mono
    var id: Self { self }
    var name: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    var palette: Palette {
        switch self {
        case .conductor:
            Palette(working: hex(0x7FC17B), needs: hex(0xE5865F),
                    subagent: hex(0xB39DF2), command: hex(0x7DB4E8),
                    canvas: [hex(0x1B2130), hex(0x11141E)])
        case .aurora:
            Palette(working: rgb(0.33, 0.86, 0.76), needs: rgb(1.0, 0.50, 0.45),
                    subagent: rgb(0.67, 0.52, 1.0), command: rgb(0.35, 0.74, 1.0),
                    canvas: [rgb(0.09, 0.10, 0.17), rgb(0.06, 0.12, 0.14)])
        case .ember:
            Palette(working: rgb(1.0, 0.72, 0.30), needs: rgb(1.0, 0.36, 0.36),
                    subagent: rgb(1.0, 0.47, 0.62), command: rgb(0.96, 0.84, 0.45),
                    canvas: [rgb(0.15, 0.09, 0.08), rgb(0.10, 0.07, 0.10)])
        case .ocean:
            Palette(working: rgb(0.36, 0.72, 1.0), needs: rgb(1.0, 0.62, 0.30),
                    subagent: rgb(0.50, 0.55, 1.0), command: rgb(0.30, 0.85, 0.85),
                    canvas: [rgb(0.05, 0.09, 0.17), rgb(0.04, 0.13, 0.18)])
        case .classic:
            Palette(working: .green, needs: .orange, subagent: .purple, command: .teal,
                    canvas: [rgb(0.10, 0.10, 0.11), rgb(0.08, 0.08, 0.09)])
        case .mono:
            Palette(working: rgb(0.92, 0.92, 0.94), needs: rgb(1.0, 0.55, 0.40),
                    subagent: rgb(0.72, 0.72, 0.76), command: rgb(0.58, 0.58, 0.62),
                    canvas: [rgb(0.10, 0.10, 0.10), rgb(0.07, 0.07, 0.07)])
        }
    }
}

/// The chosen theme's palette. Views re-read it because MainView rebuilds its
/// content when the "theme" setting changes.
var palette: Palette { (Theme(rawValue: UserDefaults.standard.string(forKey: "theme") ?? "") ?? .conductor).palette }

enum Page: String, CaseIterable, Identifiable {
    case agents = "Agents", accounts = "Accounts"
    var id: Self { self }
    var icon: String {
        switch self { case .agents: "square.grid.2x2"; case .accounts: "person.2" }
    }
}

@main
struct AgentBar: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var agents = AgentsStore()
    @StateObject private var accounts = AccountsStore()

    var body: some Scene {
        Window("AgentBar", id: "main") {
            MainView(agents: agents, accounts: accounts)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1120, height: 780)

        Settings { SettingsView().preferredColorScheme(.dark) }
    }
}

struct SettingsView: View {
    @AppStorage("theme") private var theme = Theme.conductor.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Appearance", systemImage: "paintpalette").font(.title2.bold())
            Text("Status and activity colors").foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(Theme.allCases) { t in
                    let selected = theme == t.rawValue
                    Button { theme = t.rawValue } label: {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 4) {
                                ForEach(Array([t.palette.working, t.palette.subagent, t.palette.command, t.palette.needs].enumerated()),
                                        id: \.offset) { _, c in Capsule().fill(c.gradient).frame(height: 9) }
                            }
                            HStack {
                                Text(t.name).fontWeight(.medium)
                                Spacer()
                                if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(t.palette.command) }
                            }
                        }
                        .padding(14).surface(border: selected ? t.palette.command : Chrome.hairline,
                                             tint: selected ? t.palette.command : nil)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
        .padding(22).frame(width: 400).background(Chrome.background)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var item: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item?.button?.image = NSImage(systemSymbolName: "square.grid.2x2.fill", accessibilityDescription: "AgentBar")
        item?.button?.target = self
        item?.button?.action = #selector(showWindow)

        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // Clicking a notification goes to the agent it is about.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        Target(userInfo: response.notification.request.content.userInfo)?.open()
        done()
    }

    // Without this, notifications are dropped while AgentBar is the active app.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    // Opening an app that is already running sends it a reopen event, which
    // SwiftUI handles like a Dock click: it shows the window, re-creating it
    // if it was closed.
    @objc func showWindow() {
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: NSWorkspace.OpenConfiguration())
    }
}

struct MainView: View {
    @ObservedObject var agents: AgentsStore
    @ObservedObject var accounts: AccountsStore
    @State private var page: Page = .agents
    @AppStorage("theme") private var theme = Theme.conductor.rawValue

    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 36, height: 36)
                    Text("AgentBar").font(.system(size: 18, weight: .bold, design: .rounded))
                }.padding(.bottom, 20)
                ForEach(Page.allCases) { p in sidebarRow(p) }
                Spacer()
                VStack(alignment: .leading, spacing: 12) {
                    Text("Agent status").sectionLabel().foregroundStyle(Color.white.opacity(0.65))
                    ForEach([Status.needsYou, .working, .idle], id: \.self) { status in
                        HStack(spacing: 8) {
                            Circle().fill(color(status)).frame(width: 7, height: 7)
                            Text(status == .working ? "Working" : status == .idle ? "Idle" : "Needs you")
                            Spacer()
                            Text(agents.count(status).formatted()).fontWeight(.semibold).monospacedDigit()
                        }.font(.system(size: 12))
                    }
                    Divider().padding(.vertical, 4)
                    SettingsLink { Label("Settings", systemImage: "gearshape").foregroundStyle(Color.white.opacity(0.72)) }
                        .buttonStyle(.plain)
                }.padding(10)
            }
            .padding(.horizontal, 12).padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .foregroundStyle(Color.white.opacity(0.92))
            .background(Chrome.sidebar)
            .environment(\.colorScheme, .dark)
            .navigationSplitViewColumnWidth(min: 176, ideal: 196, max: 240)
        } detail: {
            detail.id(theme)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(LinearGradient(colors: [palette.command.opacity(0.055), .clear],
                                           startPoint: .topLeading, endPoint: .center).background(Chrome.background))
                .tint(palette.command)
                .toolbarBackground(Chrome.background, for: .windowToolbar)
        }
    }

    func sidebarRow(_ p: Page) -> some View {
        let needs = p == .agents ? agents.count(.needsYou) : 0
        return Button { page = p } label: {
            HStack(spacing: 9) {
                Image(systemName: p.icon).symbolVariant(page == p ? .fill : .none).frame(width: 18)
                Text(p.rawValue)
                Spacer()
                if needs > 0 { Text("\(needs)").font(mono(11, .semibold)).foregroundStyle(needsColor) }
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(page == p ? palette.command : Color.white.opacity(0.72))
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(page == p ? palette.command.opacity(0.14) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder var detail: some View {
        switch page {
        case .agents:
            AgentsView(store: agents)
                .toolbar {
                    Button { Task { await agents.refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                }
        case .accounts:
            AccountsView(store: accounts)
                .navigationTitle("Accounts")
                .toolbar {
                    Button { Task { await accounts.saveCurrent() } } label: {
                        Label("Save Current Login", systemImage: "plus")
                    }
                    .help("Save the login Claude Code is using now as an account")
                    Button { Task { await accounts.reload(force: true) } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        .disabled(accounts.loading)
                }
        }
    }
}
