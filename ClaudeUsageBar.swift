// Claude Usage Bar: a menu-bar readout of how much of your Claude plan's weekly and 5-hour
// limits you've used, for one Claude Code login or several side by side.
//
// How it gets the numbers: for each account it runs one tiny headless Claude Code turn
// (`claude -p hi --model haiku --output-format stream-json --verbose`) and reads the
// `rate_limit_event` Claude Code prints, the same figures its own /usage and statusLine show.
// It uses Claude Code's existing login for that account. It never reads, copies or refreshes
// tokens, cookies or the keychain itself. If another tool already keeps a reading for an account
// in a file (`usage_file`), the app reads that file too and shows whichever reading is newer, so
// it runs fewer turns of its own.
//
// Freshness: while the panel is open no reading is more than about 2 minutes old; while it is
// closed each account is checked when its newest reading passes 15 minutes. Each card says how old
// its own reading is.
//
// Accounts: ~/.config/claude-usage-bar/accounts.json (see accounts.example.json). With no file,
// it shows one account: your normal `claude` login.
//
// What's using it (optional): `breakdown_file` in the config names a JSON file another tool writes with
// an estimate, from Claude Code's logs, of what used each account's week (see readBreakdownFile).
//
// Build + install: ./build.sh   ·   Render the panel to PNGs: ClaudeUsageBar --snapshot <dir>
//   [--config <file>] [--breakdown <file>] [--history <file>]   (with --config: fixture readings only, no checks)
// Check the parsing, status rules, wording and pace maths: ClaudeUsageBar --selftest

import AppKit
import Combine
import ServiceManagement
import SwiftUI
import UserNotifications

// MARK: - Accounts

struct Account: Identifiable {
    let id: String
    let name: String
    let subtitle: String
    let glyph: String       // menu-bar mark
    let symbol: String      // SF Symbol for the panel
    let tint: Color
    let letter: String
    let configDir: String?  // CLAUDE_CONFIG_DIR for this login; nil = the default ~/.claude login
    let tokenFile: String?  // a `claude setup-token` token file, for logins that have no config folder
    let desktopProfile: String?  // the desktop app's --user-data-dir for this account; nil = its default profile
    var hasDesktopApp = true     // false hides the Open button (a login used only from the terminal)
    var group = ""               // the "Use X" hint only suggests an account from the same group
    var desktopLauncher: String? = nil  // an app that starts this account's desktop app; the Open button opens it
    var usageFile: String? = nil        // a file another tool keeps a reading in (statusLine cache shape)
    var roleID: String? = nil           // this account's id in the roles file (see RoleSource)
    var section: String? = nil          // the panel draws a divider where this changes; defaults to group
    var panelSection: String { section ?? group }
}

/// Where the role labels come from: a YAML-style file with a section of `key: id id …` lines, and
/// the label to show for each key. A label list gives one label per position in that key's list.
struct RoleSource {
    let file: String
    let section: String
    let labels: [String: [String]]
}

let home = FileManager.default.homeDirectoryForCurrentUser.path
/// The value after a command-line flag, `--flag value`, with ~ expanded.
func argValue(_ flag: String) -> String? {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return NSString(string: args[i + 1]).expandingTildeInPath
}
let configPath = argValue("--config") ?? ProcessInfo.processInfo.environment["CLAUDE_USAGE_BAR_CONFIG"]
    ?? "\(home)/.config/claude-usage-bar/accounts.json"
let (accounts, configProblem) = loadAccounts(configPath)
let roleSource = loadRoleSource(configPath)
/// Optional file another tool writes with an estimate of what is using each account's week (see readBreakdownFile).
let breakdownPath = argValue("--breakdown") ?? loadBreakdownPath(configPath)
/// A breakdown older than this is not shown as current.
let breakdownMaxAge: TimeInterval = 45 * 60
let lowPercent = 25.0
/// Oldest a reading may get before the app checks that account again: open panel, closed panel.
/// 2 minutes is what "live" needs while you look; 15 minutes keeps the menu-bar numbers within a
/// point or two on a weekly window while costing at most four tiny Haiku turns an hour per account.
let maxAgeOpen: TimeInterval = 120
let maxAgeClosed: TimeInterval = 15 * 60
let failedRetry: TimeInterval = 10 * 60   // after a failed check, wait this long before trying that account again
let weekWindow: TimeInterval = 7 * 24 * 3600
let fiveHourWindow: TimeInterval = 5 * 3600

func loadBreakdownPath(_ path: String) -> String? {
    guard let data = FileManager.default.contents(atPath: path),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let file = json["breakdown_file"] as? String, !file.isEmpty else { return nil }
    return NSString(string: file).expandingTildeInPath
}

func loadRoleSource(_ path: String) -> RoleSource? {
    guard let data = FileManager.default.contents(atPath: path),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let roles = json["roles"] as? [String: Any], let file = roles["file"] as? String,
          let raw = roles["labels"] as? [String: Any] else { return nil }
    var labels: [String: [String]] = [:]
    for (k, v) in raw {
        if let s = v as? String { labels[k] = [s] } else if let l = v as? [String] { labels[k] = l }
    }
    return RoleSource(file: NSString(string: file).expandingTildeInPath,
                      section: roles["section"] as? String ?? "accounts", labels: labels)
}

/// Reads `key: a b c  # comment` lines from one top-level section of a YAML-style file. Only the
/// section's direct children count; values are split on spaces. Returns them in file order.
func parseRoleSection(_ text: String, section: String) -> [(key: String, ids: [String])] {
    var out: [(String, [String])] = []
    var inside = false
    var childIndent: Int?
    for line in text.components(separatedBy: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
        let indent = line.prefix { $0 == " " }.count
        if indent == 0 {
            if inside { break }
            inside = trimmed == "\(section):" || trimmed.hasPrefix("\(section): #") || trimmed.hasPrefix("\(section):#")
            continue
        }
        guard inside else { continue }
        if childIndent == nil { childIndent = indent }
        guard indent == childIndent, let colon = trimmed.firstIndex(of: ":") else { continue }
        let key = String(trimmed[..<colon])
        var value = String(trimmed[trimmed.index(after: colon)...])
        if let hash = value.range(of: " #") ?? (value.hasPrefix("#") ? value.range(of: "#") : nil) {
            value = String(value[..<hash.lowerBound])
        }
        let ids = value.split(separator: " ").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
            .filter { !$0.isEmpty }
        out.append((key, ids))
    }
    return out
}

/// The role labels for each account id, in the order the keys appear in the roles file.
func roleLabels(_ source: RoleSource, text: String, for list: [Account] = accounts) -> [String: [String]] {
    var result: [String: [String]] = [:]
    for (key, ids) in parseRoleSection(text, section: source.section) {
        guard let labels = source.labels[key], !labels.isEmpty else { continue }
        for a in list {
            guard let rid = a.roleID, let pos = ids.firstIndex(of: rid) else { continue }
            let label = labels[min(pos, labels.count - 1)]
            if !label.isEmpty { result[a.id, default: []].append(label) }
        }
    }
    return result
}

func loadAccounts(_ path: String) -> ([Account], String?) {
    let fallback = [Account(id: "default", name: "Claude", subtitle: "claude login", glyph: "✳︎", symbol: "sparkle",
                            tint: .orange, letter: "C", configDir: nil, tokenFile: nil, desktopProfile: nil)]
    guard let data = FileManager.default.contents(atPath: path) else { return (fallback, nil) }
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let rows = json["accounts"] as? [[String: Any]], !rows.isEmpty else {
        return (fallback, "Can't read \(path), so only your default login is shown.")
    }
    let tints: [String: Color] = ["red": .red, "orange": .orange, "yellow": .yellow, "green": .green, "mint": .mint,
                                  "teal": .teal, "cyan": .cyan, "blue": .blue, "indigo": .indigo, "purple": .purple,
                                  "pink": .pink, "brown": .brown, "gray": .gray]
    let defaultDir = "\(home)/.claude"
    var list: [Account] = [], unusable: [String] = []
    for (i, row) in rows.enumerated() {
        func text(_ key: String) -> String? { (row[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        guard let name = text("name") else { unusable.append("entry \(i + 1) (no name)"); continue }
        let dir = text("config_dir").map { NSString(string: $0).expandingTildeInPath }
        list.append(Account(id: "\(i)", name: name, subtitle: text("subtitle") ?? "",
                            glyph: text("glyph") ?? String(name.prefix(1)), symbol: text("symbol") ?? "circle.fill",
                            tint: tints[text("tint") ?? ""] ?? .gray, letter: String(name.prefix(1)).uppercased(),
                            configDir: dir == defaultDir ? nil : dir,   // naming ~/.claude explicitly would point at a different keychain login
                            tokenFile: text("token_file").map { NSString(string: $0).expandingTildeInPath },
                            desktopProfile: text("desktop_profile").map { NSString(string: $0).expandingTildeInPath },
                            hasDesktopApp: row["desktop_app"] as? Bool ?? true, group: text("group") ?? "",
                            desktopLauncher: text("desktop_launcher").map { NSString(string: $0).expandingTildeInPath },
                            usageFile: text("usage_file").map { NSString(string: $0).expandingTildeInPath },
                            roleID: text("role_id"), section: text("section")))
    }
    return (list.isEmpty ? fallback : list,
            unusable.isEmpty ? nil : "Skipped in \(path): \(unusable.joined(separator: ", ")).")
}

// MARK: - Usage readings

struct Limit {
    let left: Double      // % left, 0–100
    let resetsAt: Date?   // nil when the window has already rolled over since the reading
    var window: TimeInterval = weekWindow

    var used: Double { 100 - left }
    /// How far through its window the clock is, 0–1; nil when the reset time isn't known.
    func through(at now: Date = Date()) -> Double? {
        resetsAt.map { min(1, max(0, 1 - $0.timeIntervalSince(now) / window)) }
    }
    /// Percentage points used beyond (positive) or short of (negative) an even pace through the window.
    func paceGap(at now: Date = Date()) -> Double? { through(at: now).map { used - $0 * 100 } }
}

enum ReadingSource: Equatable {
    case check            // this app's own Claude Code turn
    case file(String)     // a usage_file another tool keeps
}

struct Reading {
    let weekUsed: Double?
    let weekResets: Date?
    let fiveUsed: Double?
    let fiveResets: Date?
    let takenAt: Date
    var source: ReadingSource = .check

    /// A window whose reset time has passed is full again; Claude Code treats it the same way.
    private func limit(_ used: Double?, _ resets: Date?, _ window: TimeInterval, _ now: Date) -> Limit? {
        if let resets, resets <= now { return Limit(left: 100, resetsAt: nil, window: window) }
        return used.map { Limit(left: max(0, 100 - $0), resetsAt: resets, window: window) }
    }
    func week(at now: Date) -> Limit? { limit(weekUsed, weekResets, weekWindow, now) }
    func fiveHour(at now: Date) -> Limit? { limit(fiveUsed, fiveResets, fiveHourWindow, now) }
    var week: Limit? { week(at: Date()) }
    var fiveHour: Limit? { fiveHour(at: Date()) }
    var binding: Limit? { [week, fiveHour].compactMap { $0 }.min { $0.left < $1.left } }
    var bindingName: String { (fiveHour?.left ?? 101) < (week?.left ?? 101) ? "5-hour" : "week" }
    var ageMinutes: Double { Date().timeIntervalSince(takenAt) / 60 }
}

/// Reads a usage file in Claude Code's statusLine-cache shape:
/// {"seven_day_pct": 52.0, "seven_day_resets_at": "2030-01-05T15:00:00+00:00" (or epoch seconds),
///  "five_hour_pct": 3, "five_hour_resets_at": …, "at_epoch": 1893800000}
/// A file without `at_epoch` or without a weekly figure is ignored: its age can't be known.
func readUsageFile(_ path: String) -> Reading? {
    guard let data = FileManager.default.contents(atPath: path),
          let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let at = (d["at_epoch"] as? NSNumber)?.doubleValue, at > 0,
          let week = (d["seven_day_pct"] as? NSNumber)?.doubleValue else { return nil }
    func date(_ key: String) -> Date? {
        if let n = d[key] as? NSNumber { return Date(timeIntervalSince1970: n.doubleValue) }
        guard let s = d[key] as? String else { return nil }
        let f = ISO8601DateFormatter()
        if let x = f.date(from: s) { return x }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }
    return Reading(weekUsed: week, weekResets: date("seven_day_resets_at"),
                   fiveUsed: (d["five_hour_pct"] as? NSNumber)?.doubleValue, fiveResets: date("five_hour_resets_at"),
                   takenAt: Date(timeIntervalSince1970: at), source: .file(path))
}

// MARK: - What's using it (optional breakdown file)

/// One session's estimated share of an account's week.
struct SessionUse: Equatable {
    let title: String
    let points: Double
    let model: String
    var lastHour: Double? = nil   // % of the week in the last hour (optional field)
    var contextTokens: Double? = nil   // size of the conversation at its latest call (optional)
    var lastCallAt: Date? = nil        // optional
    var sessionID: String? = nil       // optional
    var cacheExpiresAt: Date? = nil    // when this conversation's cache goes cold (optional)
    var coldRestartPct: Double? = nil  // % of the week the next message costs once cold (optional)
}

/// One account's estimated split of its week, from a breakdown file another tool writes from
/// Claude Code's logs. "Points" are estimated percentage points of the weekly limit. The weekly
/// bar stays the real meter; everything here is an estimate.
struct Breakdown {
    let name: String
    let weekPct: Double?
    let byModel: [(family: String, points: Double)]   // known families first, then any others by name
    let bySource: [String: Double]
    let fablePoints: Double?
    let fableCap: Double?
    let fableCapEta: Date?
    let fullEta: Date?
    let topSessions: [SessionUse]
    var ratePerHour: Double? = nil   // % of the week per hour over the last hour (optional field)
    var byThread: [(name: String, points: Double)] = []   // % of the week since reset, largest first (optional)
    var activeNow: [SessionUse]? = nil   // sessions with a call in the last hour (optional)
}

struct BreakdownFile {
    let generatedAt: Date
    let accounts: [Breakdown]
    func entry(for name: String) -> Breakdown? {
        let key = name.trimmingCharacters(in: .whitespaces).lowercased()
        return accounts.first { $0.name.trimmingCharacters(in: .whitespaces).lowercased() == key }
    }
    var ageMinutes: Double { max(0, Date().timeIntervalSince(generatedAt)) / 60 }
    func isStale(at now: Date = Date()) -> Bool { now.timeIntervalSince(generatedAt) > breakdownMaxAge }
}

let modelFamilies = ["fable", "opus", "sonnet", "haiku"]
func modelColor(_ family: String) -> Color {
    switch family.lowercased() {
    case "fable": return .purple
    case "opus": return .blue
    case "sonnet": return .teal
    case "haiku": return .green   // not orange or red: those mean "warning" and "out" in this panel
    default: return .gray
    }
}
func modelName(_ family: String) -> String { family.prefix(1).uppercased() + family.dropFirst().lowercased() }

/// Reads a breakdown file:
/// {"generated_at": <epoch>, "accounts": [{"name": "…", "week_pct": 46, "est_points": 29,
///   "by_model": {"fable": 17.3, …}, "by_source": {"desktop": …, "subagents": …, "fleet": …},
///   "fable_points": 17.3, "fable_cap": 50, "fable_cap_eta": <epoch|null>, "full_eta": <epoch|null>,
///   "top_sessions": [{"title": "…", "points": 4.3, "model": "fable", "last_hour": 0.4}],
///   "rate_per_hour": 3.1}]}   (last_hour and rate_per_hour are optional)
/// A file that is missing, isn't JSON, or has no generated_at or accounts list gives nil, and the
/// panel looks exactly as it does without one. An entry with no name is skipped; other missing
/// fields are left out of the panel rather than shown as zero.
func readBreakdownFile(_ path: String) -> BreakdownFile? {
    guard let data = FileManager.default.contents(atPath: path),
          let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let at = (d["generated_at"] as? NSNumber)?.doubleValue, at > 0,
          let rows = d["accounts"] as? [[String: Any]] else { return nil }
    func num(_ row: [String: Any], _ key: String) -> Double? { (row[key] as? NSNumber)?.doubleValue }
    func date(_ row: [String: Any], _ key: String) -> Date? { num(row, key).map { Date(timeIntervalSince1970: $0) } }
    func split(_ row: [String: Any], _ key: String) -> [String: Double] {
        var out: [String: Double] = [:]
        for (k, v) in row[key] as? [String: Any] ?? [:] { if let n = (v as? NSNumber)?.doubleValue { out[k.lowercased()] = n } }
        return out
    }
    let list: [Breakdown] = rows.compactMap { row in
        guard let name = row["name"] as? String, !name.isEmpty else { return nil }
        let models = split(row, "by_model")
        let order = modelFamilies + models.keys.filter { !modelFamilies.contains($0) }.sorted()
        func items(_ key: String) -> [SessionUse]? {
            (row[key] as? [[String: Any]]).map { $0.compactMap { s -> SessionUse? in
                guard let p = num(s, "points") else { return nil }
                let title = (s["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled session"
                return SessionUse(title: title, points: p, model: (s["model"] as? String ?? "").lowercased(),
                                  lastHour: num(s, "last_hour"), contextTokens: num(s, "context_tokens"),
                                  lastCallAt: date(s, "last_call_at"), sessionID: s["session_id"] as? String,
                                  cacheExpiresAt: date(s, "cache_expires_at"), coldRestartPct: num(s, "cold_restart_pct"))
            } }
        }
        let sessions = items("top_sessions") ?? []
        // Thread names keep their case (by_model and by_source keys are lowercased).
        let threads = (row["by_thread"] as? [String: Any] ?? [:]).compactMapValues { ($0 as? NSNumber)?.doubleValue }.filter { $0.value > 0 }.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
        return Breakdown(name: name, weekPct: num(row, "week_pct"),
                         byModel: order.compactMap { f in models[f].map { (f, $0) } },
                         bySource: split(row, "by_source"), fablePoints: num(row, "fable_points"),
                         fableCap: num(row, "fable_cap"), fableCapEta: date(row, "fable_cap_eta"),
                         fullEta: date(row, "full_eta"), topSessions: sessions, ratePerHour: num(row, "rate_per_hour"),
                         byThread: threads.map { ($0.key, $0.value) }, activeNow: items("active_now"))
    }
    return BreakdownFile(generatedAt: Date(timeIntervalSince1970: at), accounts: list)
}

// MARK: - Plain times

/// English names whatever the system language, like the rest of the panel's text.
func dayName(_ d: Date, short: Bool, cal: Calendar) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_GB")
    f.calendar = cal
    f.timeZone = cal.timeZone
    f.dateFormat = short ? "EEE" : "EEEE"
    return f.string(from: d)
}

/// The time of day as a person says it: "9pm", "9:30pm", "noon", "midnight".
func clockText(_ d: Date, cal: Calendar = .current) -> String {
    let h = cal.component(.hour, from: d), m = cal.component(.minute, from: d)
    if m == 0 && h == 12 { return "noon" }
    if m == 0 && h == 0 { return "midnight" }
    return "\(h % 12 == 0 ? 12 : h % 12)\(m == 0 ? "" : String(format: ":%02d", m))\(h < 12 ? "am" : "pm")"
}

/// Rounds to the nearest `minutes` on the local clock (so half-hour time zones round right too).
func roundedTime(_ d: Date, minutes: Int, cal: Calendar = .current) -> Date {
    let into = Double(cal.component(.minute, from: d) * 60 + cal.component(.second, from: d))
        + d.timeIntervalSince1970.truncatingRemainder(dividingBy: 1)
    let step = Double(minutes * 60)
    let mod = into.truncatingRemainder(dividingBy: step)
    // Whole seconds: floating-point drift would otherwise land on 4:29:59.999 and read "4:29pm".
    return Date(timeIntervalSince1970: d.addingTimeInterval(mod >= step / 2 ? step - mod : -mod).timeIntervalSince1970.rounded())
}

/// Days between the calendar days of two dates (0 = same day).
func dayGap(_ from: Date, _ to: Date, cal: Calendar) -> Int {
    cal.dateComponents([.day], from: cal.startOfDay(for: from), to: cal.startOfDay(for: to)).day ?? 0
}

/// Every projected time is rounded the same way, to the nearest 15 minutes; on the hour it reads "4pm".
let approxStep = 15

/// A time in words, for hover text: "tonight about 9pm", "tomorrow morning", "Monday about 10am".
/// `approx` rounds to `approxStep` and says "about"; an exact time (a reset) says "at".
func whenText(_ d: Date, now: Date, approx: Bool = true, cal: Calendar = .current) -> String {
    if d <= now { return "now" }
    if approx && d.timeIntervalSince(now) < 50 * 60 {
        return "in about \(max(5, Int((d.timeIntervalSince(now) / 300).rounded()) * 5)) minutes"
    }
    let t = approx ? roundedTime(d, minutes: approxStep, cal: cal) : d
    let h = cal.component(.hour, from: t)
    let at = (approx ? "about " : "at ") + clockText(t, cal: cal)
    switch dayGap(now, t, cal: cal) {
    case 0: return (h < 12 ? "this morning" : h < 17 ? "this afternoon" : "tonight") + " " + at
    case 1:
        if h < 5 { return "overnight \(at)" }
        return approx ? "tomorrow " + (h < 12 ? "morning" : h < 17 ? "afternoon" : "evening") : "tomorrow \(at)"
    case 2...6: return dayName(t, short: false, cal: cal) + " " + at
    default: return "next " + dayName(t, short: false, cal: cal) + " " + at
    }
}

/// A time short enough for a tag or a bar label: "tonight 9pm", "tomorrow 10am", "Mon 10:15am".
/// `approx` rounds to `approxStep`, like every projected time.
func shortWhen(_ d: Date, now: Date, approx: Bool = true, cal: Calendar = .current) -> String {
    if d <= now { return "now" }
    let t = approx ? roundedTime(d, minutes: approxStep, cal: cal) : d
    let h = cal.component(.hour, from: t)
    switch dayGap(now, t, cal: cal) {
    case 0: return (h < 17 ? "today " : "tonight ") + clockText(t, cal: cal)
    case 1: return "tomorrow " + clockText(t, cal: cal)
    case 2...6: return dayName(t, short: true, cal: cal) + " " + clockText(t, cal: cal)
    default: return "next " + dayName(t, short: true, cal: cal) + " " + clockText(t, cal: cal)
    }
}

/// A length of time in words: "5 days", "17 hours", "40 minutes".
func spanText(_ seconds: TimeInterval) -> String {
    func n(_ v: Int, _ unit: String) -> String { "\(v) \(unit)\(v == 1 ? "" : "s")" }
    if seconds >= 36 * 3600 { return n(Int((seconds / 86400).rounded()), "day") }
    if seconds >= 90 * 60 { return n(Int((seconds / 3600).rounded()), "hour") }
    return n(max(1, Int((seconds / 60).rounded())), "minute")
}
func earlyText(_ out: Date, reset: Date) -> String { spanText(reset.timeIntervalSince(out)) + " early" }

/// A percentage of the week: one decimal under 10, whole numbers above.
func pctText(_ v: Double) -> String { v < 9.95 ? String(format: "%.1f%%", v) : "\(Int(v.rounded()))%" }

// MARK: - Status, in one place

/// One status per account. The order matters: a later case is worse.
enum Status: Int, Comparable {
    case onTrack, tight, runsOutEarly, out
    static func < (a: Status, b: Status) -> Bool { a.rawValue < b.rawValue }
    var word: String { ["On track", "Tight", "Runs out early", "Out"][rawValue] }
}

/// Fable's own allowance inside the week, from the breakdown file.
struct FableInfo {
    let usedPct: Double?   // % of the Fable allowance used
    let stopsAt: Date?     // when, at this pace, the allowance is used up
}
func fableInfo(_ b: Breakdown) -> FableInfo {
    let used = b.fablePoints.flatMap { p in b.fableCap.flatMap { $0 > 0 ? min(100, p / $0 * 100) : nil } }
    return FableInfo(usedPct: used, stopsAt: b.fableCapEta)
}

/// Thresholds behind the status. A run-out less than `earlyMargin` before the reset is "tight", not
/// "runs out early"; a week heading for `tightEnd`% or more by its reset is tight.
let earlyMargin: TimeInterval = 6 * 3600
let tightEnd = 90.0
let tightLeft = 10.0
let tightFive = 80.0

/// Where this window ends, in % used, if use carries on at its average rate so far; nil when too
/// little of the window is behind us (under 5%) to say. Can be over 100.
func projectedEnd(_ l: Limit, at now: Date = Date()) -> Double? {
    guard let through = l.through(at: now), through >= 0.05 else { return nil }
    return l.used / through
}

struct Assessment {
    let status: Status
    let week: Limit?
    let five: Limit?
    let runOut: Date?        // the week runs out before its reset, at this pace
    let backAt: Date?        // when an "out" account comes back
    let fiveOut: Bool        // out because of the 5-hour limit, not the week
    let fableStops: Date?    // Fable allowance used up before the week resets (may be past)
    let projected: Double?   // % of the week used by the reset, at this pace
}

/// The status rules, all of them: Out, then Runs out early, then Tight, else On track.
/// - Out: the week, or (when shown) the 5-hour limit, is used up.
/// - Runs out early: at this pace the week runs out `earlyMargin` or more before it resets.
/// - Tight: the week runs out within `earlyMargin` of the reset, or heads for `tightEnd`%+, or has
///   `tightLeft`% or less left.
/// The status is the week's own (it colours the big percent). A Fable allowance running out, a busy
/// 5-hour window or an old reading each colour only their own tag or label.
func assess(_ r: Reading, fable: FableInfo?, fiveHour: Bool, now: Date = Date()) -> Assessment {
    let w = r.week(at: now), f = fiveHour ? r.fiveHour(at: now) : nil
    let reset = w?.resetsAt
    let fableStops = fable?.stopsAt.flatMap { s in s < (reset ?? .distantFuture) ? s : nil }
    let projected = w.flatMap { projectedEnd($0, at: now) }
    let weekOut = (w?.left ?? 100) <= 0.5, fiveOut = (f?.left ?? 100) <= 0.5
    if weekOut || fiveOut {
        let back = [weekOut ? w?.resetsAt : nil, fiveOut ? f?.resetsAt : nil].compactMap { $0 }.max()
        return Assessment(status: .out, week: w, five: f, runOut: nil, backAt: back, fiveOut: fiveOut && !weekOut,
                          fableStops: fableStops, projected: projected)
    }
    let out = w.flatMap { runOut($0, at: now) }
    var status = Status.onTrack
    if let out {
        status = reset.map { $0.timeIntervalSince(out) >= earlyMargin } ?? true ? .runsOutEarly : .tight
    } else if (w?.left ?? 100) <= tightLeft || (projected ?? 0) >= tightEnd {
        status = .tight
    }
    return Assessment(status: status, week: w, five: f, runOut: out, backAt: nil, fiveOut: false,
                      fableStops: fableStops, projected: projected)
}

/// The menu-bar warning: an account runs out early, or a Fable allowance stops within 6 hours.
func needsWarning(_ a: Assessment, now: Date = Date()) -> Bool {
    a.status == .runsOutEarly || a.fableStops.map { $0 > now && $0.timeIntervalSince(now) <= 6 * 3600 } ?? false
}

enum ChipTone: Equatable { case plain, warn, out, fable, fableSoon }   // fableSoon: Fable's colour, warning outline

/// A short label under an account's bar, with hover text that says it in full.
struct Chip: Equatable {
    let text: String
    let tone: ChipTone
    let help: String
}

/// The chips for one account, most important first: the week running out (and how early) or used
/// up, Fable, the 5-hour limit (once half used), and the rate right now. A week that lasts gets no tag.
func chips(_ a: Assessment, fable: FableInfo?, ratePerHour: Double?, now: Date = Date(),
           cal: Calendar = .current) -> [Chip] {
    var out: [Chip] = []
    if a.status == .out {
        let back = a.backAt.map { shortWhen($0, now: now, approx: false, cal: cal) } ?? "soon"
        // The week's own reset is already at the end of its bar, so only a 5-hour limit names its time.
        out.append(Chip(text: a.fiveOut ? "5-hour used up · back " + back : "week used up", tone: .out,
                        help: (a.fiveOut ? "The 5-hour limit is used up" : "This week is used up")
                            + (a.backAt.map { ". It refills \(whenText($0, now: now, approx: false, cal: cal))." } ?? ".")))
    } else if let o = a.runOut {
        let early = a.week?.resetsAt.map { earlyText(o, reset: $0) }
        out.append(Chip(text: "runs out " + shortWhen(o, now: now, cal: cal) + (early.map { " · " + $0 } ?? ""), tone: .warn,
                        help: "At this week's pace it runs out \(whenText(o, now: now, cal: cal))"
                            + (a.week?.resetsAt.map { ", \(earlyText(o, reset: $0)): it resets \(whenText($0, now: now, approx: false, cal: cal))." } ?? ".")))
    }
    if let s = a.fableStops {
        let soon = s.timeIntervalSince(now) <= 6 * 3600
        out.append(Chip(text: s <= now ? "Fable used up" : "Fable runs out " + shortWhen(s, now: now, cal: cal),
                        tone: soon ? .fableSoon : .fable,
                        help: (s <= now ? "Fable's own allowance inside the week is used up."
                               : "Fable's own allowance inside the week runs out \(whenText(s, now: now, cal: cal)).")
                            + " Other models keep working until the week runs out."))
    } else if let u = fable?.usedPct {
        out.append(Chip(text: "Fable \(Int(u.rounded()))%", tone: .fable,
                        help: "Fable has its own allowance inside the week; \(Int(u.rounded()))% of it is used."))
    }
    if a.status != .out, let f = a.five, f.used >= 50 {
        out.append(Chip(text: "5-hour \(Int(f.used.rounded()))%", tone: f.used >= tightFive ? .warn : .plain,
                        help: "The 5-hour limit is \(Int(f.used.rounded()))% used"
                            + (f.resetsAt.map { "; it refills \(whenText($0, now: now, approx: false, cal: cal))." } ?? ".")))
    }
    if let r = ratePerHour, r > 0 {
        out.append(Chip(text: "now \(String(format: r < 10 ? "%.1f" : "%.0f", r))%/h", tone: .plain,
                        help: "Over the last hour this account used about \(pctText(r)) of its week per hour."))
    }
    return out
}

// MARK: - What's using it, grouped

/// One line of "What's using it": a session, or every background run grouped as one.
struct UseRow: Equatable {
    let title: String
    let points: Double       // % of the week
    let model: String
    let lastHour: Double?    // % of the week in the last hour
    var contextTokens: Double? = nil
    var lastCallAt: Date? = nil
    var cacheExpiresAt: Date? = nil
    var coldRestartPct: Double? = nil
    var runs: [SessionUse] = []   // non-empty: the background runs this row groups
    var isGroup: Bool { !runs.isEmpty }
}

/// Background runs are sessions whose title starts with "fleet:".
func isBackground(_ s: SessionUse) -> Bool {
    s.title.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("fleet:")
}
func backgroundTitle(_ s: SessionUse) -> String {
    let t = s.title.trimmingCharacters(in: .whitespaces)
    return String(t.dropFirst(6)).trimmingCharacters(in: .whitespaces)
}

/// Sessions as rows: background runs folded into one "Background work" row, then sorted by the last
/// hour when the file has any last-hour figures (what is using it now), else by the week so far.
func useRows(_ sessions: [SessionUse], limit: Int = 5, preferLastHour: Bool = true) -> [UseRow] {
    let byLast = preferLastHour && sessions.contains { $0.lastHour != nil }
    func order(_ a: (points: Double, last: Double?), _ b: (points: Double, last: Double?)) -> Bool {
        if byLast, (a.last ?? 0) != (b.last ?? 0) { return (a.last ?? 0) > (b.last ?? 0) }
        return a.points > b.points
    }
    var rows = sessions.filter { !isBackground($0) }
        .map { UseRow(title: $0.title, points: $0.points, model: $0.model, lastHour: $0.lastHour, contextTokens: $0.contextTokens,
                      lastCallAt: $0.lastCallAt, cacheExpiresAt: $0.cacheExpiresAt, coldRestartPct: $0.coldRestartPct) }
    let runs = sessions.filter(isBackground).sorted { order(($0.points, $0.lastHour), ($1.points, $1.lastHour)) }
    if !runs.isEmpty {
        var models: [String: Double] = [:]
        for r in runs { models[r.model, default: 0] += r.points }
        let lasts = runs.compactMap(\.lastHour)
        rows.append(UseRow(title: "Background work", points: runs.map(\.points).reduce(0, +),
                           model: models.max { $0.value < $1.value }?.key ?? "",
                           lastHour: lasts.isEmpty ? nil : lasts.reduce(0, +), runs: runs))
    }
    return Array(rows.sorted { order(($0.points, $0.lastHour), ($1.points, $1.lastHour)) }.prefix(limit))
}

/// A countdown to when a conversation's cache goes cold: "cache 23m", in the warning colour under
/// 15 minutes, then "cold · +0.4%" (what the next message costs once cold). Nil without the field.
func cacheTag(expires: Date?, cold: Double?, now: Date = Date()) -> Chip? {
    guard let expires else { return nil }
    let left = expires.timeIntervalSince(now)
    if left > 0 {
        let m = max(1, Int(left / 60))
        return Chip(text: "cache \(m)m", tone: left < 15 * 60 ? .warn : .plain,
                    help: "This conversation's cache stays warm for about \(m) more minute\(m == 1 ? "" : "s").")
    }
    return Chip(text: "cold" + (cold.map { " · +" + pctText($0) } ?? ""), tone: .plain,
                help: "This conversation's cache has gone cold" + (cold.map { "; its next message costs about \(pctText($0)) of the week." } ?? "."))
}
/// "This week" rows show the cache clock only for conversations used in the last 4 hours.
let cacheRecent: TimeInterval = 4 * 3600

/// A conversation this big makes every step expensive (each step re-reads it), so its size is shown.
let bigContext = 300_000.0
func tokenText(_ n: Double) -> String {
    n >= 999_500 ? String(format: "%.1fM", n / 1_000_000) : "\(Int((n / 1000).rounded()))K"
}

/// Titles that appear more than once in a list: those rows also show their model, to tell them apart.
func collidingTitles(_ rows: [UseRow]) -> Set<String> {
    var seen: [String: Int] = [:]
    for r in rows where !r.isGroup { seen[r.title, default: 0] += 1 }
    return Set(seen.filter { $0.value > 1 }.keys)
}

/// Width a session title gets on its own line: the row less the percent column (and the last-hour
/// column when shown). The row's second line holds the bar, size and cache clock, so nothing else
/// competes with the title.
let detailRowWidth = Metrics.panelWidth - 2 * Metrics.pad - 16 - Metrics.icon - 10
func titleRoom(valueWidth: CGFloat, lastColumn: Bool) -> CGFloat { detailRowWidth - valueWidth - 6 - (lastColumn ? 56 : 0) }

/// Plain names for the by_source keys the companion tool writes; other keys are shown as written.
let sourceNames: [(key: String, label: String)] = [("desktop", "you"), ("subagents", "helpers"), ("fleet", "background")]

/// Whole-number shares of `total` in proportion to `values`, rounded so they add up to the rounded
/// total exactly (largest remainder).
func scaledShares(_ values: [Double], to total: Double) -> [Int] {
    let sum = values.reduce(0, +)
    guard sum > 0, total > 0 else { return values.map { _ in 0 } }
    let exact = values.map { $0 / sum * total }
    var shares = exact.map { Int($0.rounded(.down)) }
    let missing = Int(total.rounded()) - shares.reduce(0, +)
    for i in exact.indices.sorted(by: { exact[$0] - Double(shares[$0]) > exact[$1] - Double(shares[$1]) }).prefix(max(0, missing)) {
        shares[i] += 1
    }
    return shares
}

/// "you 34% · helpers 11% · background 10%", from by_source. With a meter reading the estimated
/// shares are scaled to add up to it, since the meter is the real figure.
func sourceLine(_ bySource: [String: Double], meter: Double? = nil) -> String {
    let keys = sourceNames.map(\.key).filter { bySource[$0] != nil }
        + bySource.keys.filter { k in !sourceNames.contains { $0.key == k } }.sorted()
    let values = keys.map { bySource[$0] ?? 0 }
    let shares = scaledShares(values, to: meter ?? values.reduce(0, +))
    return zip(keys, shares).map { k, v in "\(sourceNames.first { $0.key == k }?.label ?? k) \(v)%" }.joined(separator: " · ")
}

/// Up to four threads, largest first; past four, the top three and "other".
func threadRows(_ threads: [(name: String, points: Double)]) -> [(name: String, points: Double)] {
    let sorted = threads.filter { $0.points > 0 }.sorted { $0.points > $1.points }
    guard sorted.count > 4 else { return sorted }
    return Array(sorted.prefix(3)) + [("other", sorted.dropFirst(3).map(\.points).reduce(0, +))]
}

// MARK: - History (the app's own week readings, last 14 days)

struct HistoryPoint: Codable, Equatable {
    let t: Double       // when read, epoch seconds
    let used: Double    // % of the week used
    let reset: Double   // that week's reset, epoch seconds
}

/// The points of the week that resets at `reset`, oldest first, or nil when there are too few to
/// draw honestly: at least 3 points spanning at least 6 hours.
func weekHistory(_ points: [HistoryPoint], reset: Date) -> [HistoryPoint]? {
    let r = reset.timeIntervalSince1970
    let week = points.filter { abs($0.reset - r) < 3600 && $0.t <= r }.sorted { $0.t < $1.t }
    guard week.count >= 3, let first = week.first, let last = week.last, last.t - first.t >= 6 * 3600 else { return nil }
    return week
}

/// Keeps each account's week readings, by account name, in a file of the app's own. Snapshot runs
/// read one only if given; self-checks never touch one.
final class History {
    let path: String
    let writable: Bool
    private(set) var byName: [String: [HistoryPoint]] = [:]
    static let keep: TimeInterval = 14 * 86400
    static let spacing: TimeInterval = 10 * 60

    init(path: String, writable: Bool) {
        self.path = path
        self.writable = writable
        if let data = FileManager.default.contents(atPath: path),
           let d = try? JSONDecoder().decode([String: [HistoryPoint]].self, from: data) { byName = d }
    }

    static var defaultPath: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.path
            ?? "\(home)/Library/Application Support"
        return "\(base)/Claude Usage Bar/history.json"
    }

    func record(_ name: String, _ r: Reading) {
        guard writable, let used = r.weekUsed, let reset = r.weekResets else { return }
        let t = r.takenAt.timeIntervalSince1970
        var list = byName[name] ?? []
        if let last = list.last, t - last.t < History.spacing { return }
        list.append(HistoryPoint(t: t, used: used, reset: reset.timeIntervalSince1970))
        let cutoff = Date().timeIntervalSince1970 - History.keep
        byName[name] = list.filter { $0.t >= cutoff }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(byName) { try? data.write(to: URL(fileURLWithPath: path), options: .atomic) }
    }
}

/// Finds the Claude Code CLI. Apps started from Finder get a bare PATH, so look in the usual places,
/// then ask a login shell.
func findClaude() -> String? {
    let fm = FileManager.default
    for p in ["\(home)/.local/bin/claude", "\(home)/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
    where fm.isExecutableFile(atPath: p) { return p }
    let sh = Process()
    sh.executableURL = URL(fileURLWithPath: "/bin/zsh")
    sh.arguments = ["-lc", "command -v claude"]
    let pipe = Pipe()
    sh.standardOutput = pipe
    sh.standardError = FileHandle.nullDevice
    guard (try? sh.run()) != nil else { return nil }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    sh.waitUntilExit()
    return fm.isExecutableFile(atPath: out) ? out : nil
}

/// One headless turn on the account's login; returns its reading or why there isn't one.
func fetchReading(_ account: Account, claude: String) -> Result<Reading, FetchError> {
    let workDir = NSTemporaryDirectory() + "claude-usage-bar"   // empty folder: no project CLAUDE.md or settings load
    try? FileManager.default.createDirectory(atPath: workDir, withIntermediateDirectories: true)
    var env = ProcessInfo.processInfo.environment
    // An API key or gateway would bill the turn to the API and report no plan limits.
    for k in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_OAUTH_TOKEN",
              "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CONFIG_DIR"] { env.removeValue(forKey: k) }
    if let dir = account.configDir { env["CLAUDE_CONFIG_DIR"] = dir }
    if let file = account.tokenFile {
        guard let token = (try? String(contentsOfFile: file, encoding: .utf8))?
                .components(separatedBy: .whitespacesAndNewlines).joined(), !token.isEmpty else {
            return .failure(.message("Can't read the token file \(file)."))
        }
        env["CLAUDE_CODE_OAUTH_TOKEN"] = token   // handed to this one Claude Code run only, never stored
    }
    let bin = (claude as NSString).deletingLastPathComponent
    env["PATH"] = "\(bin):" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")

    let p = Process()
    p.executableURL = URL(fileURLWithPath: claude)
    p.arguments = ["-p", "hi", "--model", "haiku", "--setting-sources", "project", "--strict-mcp-config",
                   "--output-format", "stream-json", "--verbose", "--no-session-persistence"]
    p.environment = env
    p.currentDirectoryURL = URL(fileURLWithPath: workDir)
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    p.standardInput = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return .failure(.message("Couldn't start Claude Code.")) }
    let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: killer)
    let out = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    killer.cancel()

    var windows: [String: Any]?
    var loggedOut = false, apiKey = false, billingError = false
    for line in String(decoding: out, as: UTF8.self).split(separator: "\n") {
        guard let ev = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
        switch ev["type"] as? String {
        case "rate_limit_event":
            if let w = (ev["rate_limit_info"] as? [String: Any])?["unifiedWindows"] as? [String: Any] { windows = w }
        case "system":
            if let src = ev["apiKeySource"] as? String, src != "none" { apiKey = true }
        case "result":
            if (ev["api_error_status"] as? Int) == 401 { loggedOut = true }
            if let r = ev["result"] as? String, r.localizedCaseInsensitiveContains("not logged in") { loggedOut = true }
        case "assistant":
            if (ev["error"] as? String) == "authentication_failed" { loggedOut = true }
            if (ev["error"] as? String) == "billing_error" { billingError = true }
        default: break
        }
    }
    guard let windows else {
        // A login whose tokens were blanked (refresh token expired) is answered with a billing error, not a 401.
        if billingError && !apiKey { loggedOut = true }
        if loggedOut {
            return .failure(.message(account.tokenFile != nil ? "The token was rejected. Make a new one with `claude setup-token`."
                : "Not logged in. Run `claude` and /login" + (account.configDir.map { " with CLAUDE_CONFIG_DIR=\($0)" } ?? "") + "."))
        }
        if apiKey { return .failure(.message("This login uses an API key, which has no plan limits to show.")) }
        if p.terminationReason == .uncaughtSignal { return .failure(.message("Claude Code didn't answer within a minute.")) }
        return .failure(.message("No plan usage came back. Check this login is on a Pro or Max plan (`claude`, then /login), or update with `claude update`."))
    }
    func window(_ key: String) -> (Double?, Date?) {
        let w = windows[key] as? [String: Any]
        let used = (w?["utilization"] as? Double).map { ($0 * 1000).rounded() / 10 }   // Claude Code's own rounding
        let resets = (w?["resetsAt"] as? Double).map { Date(timeIntervalSince1970: $0) }
        return (used, resets)
    }
    let (wu, wr) = window("seven_day"), (fu, fr) = window("five_hour")
    return .success(Reading(weekUsed: wu, weekResets: wr, fiveUsed: fu, fiveResets: fr, takenAt: Date()))
}

enum FetchError: Error { case message(String) }

// MARK: - Desktop app

/// PID of each account's running Claude desktop app, matched on its --user-data-dir.
func claudeProcesses() -> [String: pid_t] {
    let ps = Process()
    ps.executableURL = URL(fileURLWithPath: "/bin/ps")
    ps.arguments = ["-axo", "pid=,command="]
    let pipe = Pipe()
    ps.standardOutput = pipe
    guard (try? ps.run()) != nil else { return [:] }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    ps.waitUntilExit()
    var found: [String: pid_t] = [:]
    for raw in out.split(separator: "\n") {
        let line = raw.drop { $0 == " " }
        guard let space = line.firstIndex(of: " "), let pid = pid_t(line[..<space]) else { continue }
        let cmd = line[line.index(after: space)...]
        // The main process of any copy of the desktop app: Claude.app itself, or a per-account app
        // (desktop_launcher) that runs its own Contents/MacOS/Claude. Helpers live elsewhere in the bundle.
        guard let binEnd = cmd.range(of: ".app/Contents/MacOS/Claude"),
              binEnd.upperBound == cmd.endIndex || cmd[binEnd.upperBound] == " " else { continue }
        let args = cmd[binEnd.upperBound...]
        for a in accounts where a.hasDesktopApp {
            let matches = a.desktopProfile.map { args == " --user-data-dir=\($0)" || args.hasPrefix(" --user-data-dir=\($0) ") }
                ?? !args.contains("--user-data-dir=")
            if matches { found[a.id] = pid }
        }
    }
    return found
}

/// Brings the account's desktop app forward, or starts it. Every instance registers as Claude.app,
/// so a running one is found by PID rather than by name.
func openDesktop(_ account: Account) {
    if let pid = claudeProcesses()[account.id], let app = NSRunningApplication(processIdentifier: pid) {
        app.activate()
        return
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = account.desktopLauncher.map { ["-a", $0] }
        ?? account.desktopProfile.map { ["-n", "-a", "Claude", "--args", "--user-data-dir=\($0)"] } ?? ["-a", "Claude"]
    try? p.run()
}

// MARK: - Model

final class Model: ObservableObject {
    @Published var readings: [String: Reading] = [:]
    @Published var problems: [String: String] = [:]
    @Published var running: [String: pid_t] = [:]
    @Published var checking: Set<String> = []
    @Published var roles: [String: [String]] = [:]
    @Published var breakdown: BreakdownFile?
    var history: History?   // the app's own week readings; nil in self-checks and plain snapshots
    private var lastAttempt: [String: Date] = [:]

    var refreshing: Bool { !checking.isEmpty }

    func reloadRunning() { running = claudeProcesses() }

    /// Re-reads the roles file, so a change there shows on the next open without a restart.
    func reloadRoles() {
        guard let src = roleSource, let text = try? String(contentsOfFile: src.file, encoding: .utf8) else { roles = [:]; return }
        roles = roleLabels(src, text: text)
    }

    func subtitle(_ a: Account) -> String {
        let s = ([a.subtitle] + (roles[a.id] ?? [])).filter { !$0.isEmpty }.joined(separator: " · ")
        return s.prefix(1).uppercased() + s.dropFirst()
    }

    /// Takes any usage_file reading that is newer than what's on screen, and re-reads the breakdown
    /// file. Reading a file costs nothing.
    func loadFiles() {
        breakdown = breakdownPath.flatMap(readBreakdownFile)
        for a in accounts {
            guard let f = a.usageFile, let r = readUsageFile(f), r.takenAt <= Date().addingTimeInterval(60) else { continue }
            if r.takenAt > (readings[a.id]?.takenAt ?? .distantPast) { readings[a.id] = r; history?.record(a.name, r) }
        }
    }

    /// Checks every account whose newest reading is older than maxAge. An account is never checked
    /// twice at once, again within a minute, or within failedRetry of a failed check.
    func refreshStale(maxAge: TimeInterval) {
        loadFiles()
        let now = Date()
        check(accounts.filter { a in
            let age = readings[a.id].map { now.timeIntervalSince($0.takenAt) } ?? .infinity
            let since = lastAttempt[a.id].map { now.timeIntervalSince($0) } ?? .infinity
            return age > maxAge && since > (problems[a.id] != nil ? failedRetry : 60)
        })
    }

    /// Checks the given accounts (one tiny Haiku turn each), each card updating as its turn ends.
    /// A failed check keeps the last good reading on screen, with its age, and shows why it failed.
    func check(_ list: [Account], then done: (() -> Void)? = nil) {
        let list = list.filter { !checking.contains($0.id) }
        guard !list.isEmpty else { done?(); return }
        let group = DispatchGroup()
        for a in list {
            checking.insert(a.id)
            lastAttempt[a.id] = Date()
            group.enter()
            DispatchQueue.global().async {
                let r: Result<Reading, FetchError> = findClaude().map { fetchReading(a, claude: $0) }
                    ?? .failure(.message("Claude Code isn't installed. Get it at claude.com/claude-code."))
                DispatchQueue.main.async {
                    switch r {
                    case .success(let reading):
                        self.readings[a.id] = reading; self.problems[a.id] = nil
                        self.history?.record(a.name, reading)
                    case .failure(.message(let m)): self.problems[a.id] = m
                    }
                    self.checking.remove(a.id)
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            self.reloadRunning()
            done?()
        }
    }

    /// The account's breakdown entry, if there is one; `stale` when the file is too old to show as current.
    func breakdown(for a: Account) -> (entry: Breakdown, stale: Bool)? {
        guard let file = breakdown, let entry = file.entry(for: a.name) else { return nil }
        return (entry, file.isStale())
    }

    /// The account's status, from its reading and (when fresh) its breakdown entry.
    func assessment(for a: Account, now: Date = Date()) -> Assessment? {
        guard let r = readings[a.id] else { return nil }
        let fable = breakdown(for: a).flatMap { $0.stale ? nil : fableInfo($0.entry) }
        let five = UserDefaults.standard.object(forKey: "panel.fiveHour") as? Bool ?? true
        return assess(r, fable: fable, fiveHour: five, now: now)
    }
}

// MARK: - Reset notifications

func scheduleResetNotifications(_ model: Model) {
    let center = UNUserNotificationCenter.current()
    let ids = accounts.flatMap { a in ["week", "five"].map { "reset.\(a.id).\($0)" } }
    guard UserDefaults.standard.object(forKey: "notify.resets") as? Bool ?? true else {
        center.removePendingNotificationRequests(withIdentifiers: ids)
        return
    }
    for a in accounts {
        let r = model.readings[a.id]
        for (key, label, limit) in [("week", "Weekly", r?.week), ("five", "5-hour", r?.fiveHour)] {
            let id = "reset.\(a.id).\(key)"
            guard let limit, limit.left < lowPercent, let at = limit.resetsAt, at > Date() else {
                center.removePendingNotificationRequests(withIdentifiers: [id])
                continue
            }
            let content = UNMutableNotificationContent()
            content.title = "\(a.name) is back"
            content.body = "\(label) limit has reset, so \(a.name) has its full usage again."
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: at.timeIntervalSinceNow + 60, repeats: false)
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        }
    }
}

// MARK: - Formatting

func showUsed() -> Bool { (UserDefaults.standard.string(forKey: "display.mode") ?? "used") == "used" }
func shown(_ left: Double) -> Double { showUsed() ? 100 - left : left }
func modeWord() -> String { showUsed() ? "used" : "left" }
func percent(_ v: Double?) -> String { v.map { "\(Int($0.rounded()))%" } ?? "–" }

/// When this window runs out if use carries on at its average rate so far; nil when it lasts to its
/// reset or there is too little of the window behind us (under 5%) to say. An empty window is out now.
func runOut(_ limit: Limit, at now: Date = Date()) -> Date? {
    if limit.left <= 0.5 { return now }
    guard let through = limit.through(at: now), through >= 0.05, limit.used > 0, let reset = limit.resetsAt else { return nil }
    let rate = limit.used / (through * limit.window)          // points per second so far
    let out = now.addingTimeInterval(limit.left / rate)
    return out < reset ? out : nil
}

/// The account's own Dock icon (its desktop_launcher app, or Claude.app for the default profile).
var iconCache: [String: NSImage] = [:]
func appIcon(_ a: Account) -> NSImage? {
    guard a.hasDesktopApp else { return nil }
    let path = a.desktopLauncher ?? (a.desktopProfile == nil ? "/Applications/Claude.app" : nil)
    guard let path, FileManager.default.fileExists(atPath: path) else { return nil }
    if let hit = iconCache[path] { return hit }
    // The bundle's own icon file first: the Finder icon carries a padlock badge on a locked bundle.
    let file = (Bundle(path: path)?.object(forInfoDictionaryKey: "CFBundleIconFile") as? String).map {
        "\(path)/Contents/Resources/\($0.hasSuffix(".icns") ? $0 : $0 + ".icns")"
    }
    let img = file.flatMap { NSImage(contentsOfFile: $0) } ?? NSWorkspace.shared.icon(forFile: path)
    iconCache[path] = img
    return img
}

func ageText(_ minutes: Double) -> String {
    minutes < 1 ? "just now"
        : minutes < 90 ? "\(Int(minutes)) min ago"
        : minutes < 48 * 60 ? "\(Int((minutes / 60).rounded())) h ago"
        : "\(Int((minutes / 1440).rounded())) days ago"
}

/// Which accounts appear in the menu bar. Keyed by name, so adding or reordering accounts doesn't
/// move a setting to another account; the old position-keyed setting is still honoured.
func showKey(_ a: Account) -> String { "show.\(a.name)" }
func isShown(_ a: Account) -> Bool {
    let d = UserDefaults.standard
    return d.object(forKey: showKey(a)) as? Bool ?? d.object(forKey: "show.\(a.id)") as? Bool ?? true
}

/// The figure a card and the menu bar both lead with, as % left.
func headline(_ r: Reading?) -> Limit? {
    let metric = UserDefaults.standard.string(forKey: "title.metric") ?? "now"
    return metric == "week" ? r?.week : metric == "five" ? r?.fiveHour : r?.binding
}

func menuBarTitle(_ model: Model) -> NSAttributedString {
    let style = UserDefaults.standard.string(forKey: "title.style") ?? "icons"
    let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
    let quiet: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
    let lefts = accounts.filter(isShown).map { a in (a, headline(model.readings[a.id])?.left) }
    guard !lefts.isEmpty else { return NSAttributedString(string: "Claude", attributes: [.font: font]) }
    // "none": bare numbers in config order, a thin dot inside a group and a bar between groups,
    // so six accounts stay readable and you can tell whose number is whose by where it sits.
    let bare = style == "none"
    let title = NSMutableAttributedString()
    for (i, (a, left)) in lefts.enumerated() {
        if i > 0 {
            let newGroup = lefts[i - 1].0.group != a.group
            title.append(NSAttributedString(string: bare ? (newGroup ? "\u{2002}|\u{2002}" : "\u{2009}·\u{2009}") : "   ",
                                            attributes: bare ? quiet : [.font: font]))
        }
        let number = bare ? left.map { "\(Int(shown($0).rounded()))" } ?? "–" : percent(left.map(shown))
        let mark = bare ? "" : "\(style == "icons" ? a.glyph : a.letter) "
        var attrs: [NSAttributedString.Key: Any] = [.font: font]
        if let left, left <= 10 { attrs[.foregroundColor] = NSColor.systemRed }   // nearly out
        title.append(NSAttributedString(string: mark + number, attributes: attrs))
    }
    // A quiet warning mark when any account runs out early or a Fable allowance stops within 6 hours.
    if UserDefaults.standard.object(forKey: "title.warn") as? Bool ?? true,
       accounts.contains(where: { model.assessment(for: $0).map { needsWarning($0) } ?? false }) {
        title.append(NSAttributedString(string: " \u{26A0}\u{FE0E}", attributes: [.font: font, .foregroundColor: NSColor.systemOrange]))
    }
    return title
}

// MARK: - Panel

/// The few colours the panel uses, each meaning one thing. Everything else is black on white (or
/// white on black): hierarchy comes from size and weight, not grey.
enum Ink {
    static let warn = Color.orange     // runs out early, tight, Fable stopping
    static let out = Color.red         // used up
    static func status(_ s: Status) -> Color { s == .out ? out : s == .onTrack ? .primary : warn }
    static func chip(_ t: ChipTone) -> Color {
        switch t {
        case .plain: return .primary
        case .warn: return warn
        case .out: return out
        case .fable, .fableSoon: return modelColor("fable")
        }
    }
}

/// Layout constants, so every row lines up on the same columns.
enum Metrics {
    static let panelWidth: CGFloat = 348
    static let pad: CGFloat = 14
    static let icon: CGFloat = 24
}

/// The weekly bar, read left to right: used so far (solid, split by model when the breakdown file
/// says), where the week ends at this pace (pale, to the reset; orange and capped with a mark if
/// that is past 100%), a "today" mark, and the reset at the right-hand end.
struct WeekBar: View {
    let limit: Limit
    let parts: [(family: String, points: Double)]?
    let status: Status
    let now: Date
    var showReset = true
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let used = min(1, limit.used / 100)
        // A used-up week has nothing left to project.
        let proj = status == .out ? nil : projectedEnd(limit, at: now).map { $0 / 100 }
        let over = (proj ?? 0) > 1.0005
        let tick = limit.through(at: now)
        let paceColor = over ? Ink.warn : Color.primary
        VStack(spacing: 2) {
            GeometryReader { g in
                let w = g.size.width
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.primary).frame(width: w, height: 0.75)   // the week
                    Rectangle().fill(over ? Ink.warn : Color.primary).frame(width: 1.5, height: 10)
                        .offset(x: w - 1.5)                                                 // reset edge
                    if let proj, proj > used {
                        Rectangle().strokeBorder(paceColor, lineWidth: 1)
                            .background(Rectangle().fill(scheme == .dark ? Color.black : Color.white))
                            .frame(width: max(2, w * (min(1, proj) - used)), height: 8)
                            .offset(x: w * used)
                    }
                    usedFill(width: w * used)
                    if let tick {
                        Rectangle().fill(Color.primary).frame(width: 2, height: 14)
                            .offset(x: min(w - 2, max(0, w * tick - 1)))
                    }
                }
                .frame(height: 14)
            }
            .frame(height: 14)
            GeometryReader { g in
                let w = g.size.width
                let resetLabel = limit.resetsAt.flatMap { r in showReset ? r : nil }.map { "resets " + shortWhen($0, now: now, approx: false) } ?? ""
                // "today" is centred under its mark, clamped between the left edge and the reset label.
                let todayW = labelWidth("today"), resetW = resetLabel.isEmpty ? 0 : labelWidth(resetLabel) + 6
                ZStack(alignment: .topLeading) {
                    if let tick, w - resetW >= todayW {
                        Text("today").font(.system(size: 9, weight: .medium)).fixedSize()
                            .offset(x: min(w - resetW - todayW / 2, max(todayW / 2, w * tick)) - todayW / 2)
                    }
                    Text(resetLabel).font(.system(size: 9, weight: .medium)).fixedSize()
                        .frame(width: w, alignment: .trailing).foregroundStyle(over ? Ink.warn : .primary)
                }
            }
            .frame(height: 11)
        }
        .help(helpText(proj: proj))
    }

    func labelWidth(_ s: String) -> CGFloat {
        ceil((s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 9, weight: .medium)]).width)
    }

    @ViewBuilder func usedFill(width: CGFloat) -> some View {
        let shown = (parts ?? []).filter { $0.points > 0 }
        let total = shown.map(\.points).reduce(0, +)
        if total > 0 {
            HStack(spacing: 0) {
                ForEach(shown, id: \.family) { p in modelColor(p.family).frame(width: width * p.points / total) }
            }
            .frame(width: width, height: 8)
        } else {
            // No model split: plain black (white in dark), whatever the status; the number carries the colour.
            Rectangle().fill(status == .out ? Ink.out : Color.primary).frame(width: width, height: 8)
        }
    }

    func helpText(proj: Double?) -> String {
        var lines = ["Solid: \(Int(limit.used.rounded()))% of this week used so far."]
        if let proj { lines.append("Outlined: where the week ends at this pace, about \(Int((proj * 100).rounded()))%" + (proj > 1 ? ", so it runs out before the reset." : ".")) }
        if limit.through(at: now) != nil { lines.append("The upright mark is today: solid past it means faster than an even pace.") }
        if let r = limit.resetsAt { lines.append("The right-hand end is the reset, \(whenText(r, now: now, approx: false)).") }
        lines.append(parts != nil ? "Colours split what's used by model (estimated from logs)." : "No model split for this account.")
        return lines.joined(separator: "\n")
    }
}

/// Lays its children out left to right and starts a new line when the next one doesn't fit.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    var maxWidth: CGFloat
    /// Always measured and laid out at the row's real width, so sizing probes at other widths (zero,
    /// a sliver, unlimited) can't report a different height from the one drawn.
    func width(_ proposed: CGFloat?) -> CGFloat { maxWidth }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: width(proposal.width), subviews)
        return CGSize(width: rows.map(\.width).max() ?? 0, height: rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1)))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: width(bounds.width), subviews) {
            var x = bounds.minX
            for i in row.items {
                let size = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }
    private func arrange(width: CGFloat, _ subviews: Subviews) -> [(items: [Int], width: CGFloat, height: CGFloat)] {
        var rows: [(items: [Int], width: CGFloat, height: CGFloat)] = []
        for (i, v) in subviews.enumerated() {
            let size = v.sizeThatFits(.unspecified)
            if let last = rows.last, last.width + spacing + size.width <= width {
                rows[rows.count - 1] = (last.items + [i], last.width + spacing + size.width, max(last.height, size.height))
            } else {
                rows.append(([i], size.width, size.height))
            }
        }
        return rows
    }
}

struct ChipView: View {
    let chip: Chip
    var body: some View {
        let c = Ink.chip(chip.tone)
        Text(chip.text)
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(c)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(chip.tone == .fableSoon ? Ink.warn : c, lineWidth: chip.tone == .fableSoon ? 1.5 : 1))
            .help(chip.help)
    }
}

/// A small line of this week's own readings, with the pace line to the reset dashed.
struct HistoryLine: View {
    let points: [HistoryPoint]
    let limit: Limit
    let now: Date
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            let reset = limit.resetsAt?.timeIntervalSince1970 ?? now.timeIntervalSince1970
            let pt = { (t: Double, used: Double) -> CGPoint in
                CGPoint(x: w * CGFloat((t - (reset - weekWindow)) / weekWindow), y: h - h * CGFloat(min(100, max(0, used)) / 100))
            }
            ZStack {
                Path { p in p.move(to: CGPoint(x: 0, y: 0.5)); p.addLine(to: CGPoint(x: w, y: 0.5)) }
                    .stroke(Color.primary.opacity(0.25), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))   // 100%
                Path { p in p.move(to: CGPoint(x: 0, y: h - 0.5)); p.addLine(to: CGPoint(x: w, y: h - 0.5)) }
                    .stroke(Color.primary.opacity(0.25), lineWidth: 1)
                Path { p in
                    for (i, q) in points.enumerated() {
                        let c = pt(q.t, q.used)
                        if i == 0 { p.move(to: c) } else { p.addLine(to: c) }
                    }
                    p.addLine(to: pt(now.timeIntervalSince1970, limit.used))
                }
                .stroke(Color.primary, lineWidth: 1.5)
                if let proj = projectedEnd(limit, at: now) {
                    Path { p in
                        p.move(to: pt(now.timeIntervalSince1970, limit.used))
                        p.addLine(to: pt(reset, proj))
                    }
                    .stroke(proj > 100 ? Ink.warn : Color.primary, style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                }
            }
        }
        .frame(height: 26)
        .help("This week's readings from this app (solid) and where the week ends at this pace (dashed). The top line is 100%.")
    }
}

/// "What's using it" for one account: the sessions, background runs grouped, the split by source,
/// and the week's own history line when there is enough of it.
struct UsageDetails: View {
    let account: Account
    let entry: Breakdown
    let history: [HistoryPoint]?
    let week: Limit?
    let now: Date
    let forceRuns: Bool?
    @AppStorage private var runsOpen: Bool

    init(account: Account, entry: Breakdown, history: [HistoryPoint]?, week: Limit?, now: Date, forceRuns: Bool?) {
        self.account = account; self.entry = entry; self.history = history; self.week = week; self.now = now
        self.forceRuns = forceRuns
        _runsOpen = AppStorage(wrappedValue: false, "breakdown.runs.\(account.name)")
    }

    var body: some View {
        let live = entry.activeNow.flatMap { $0.isEmpty ? nil : $0 }
        let rows = useRows(entry.topSessions, preferLastHour: live == nil)
        let anyLast = live == nil && rows.contains { $0.lastHour != nil }
        let weekDupes = collidingTitles(rows)
        let top = max(rows.map(\.points).max() ?? 1, 0.001)
        VStack(alignment: .leading, spacing: 4) {
            if let live {
                let nowRows = useRows(live)
                let nowDupes = collidingTitles(nowRows)
                let nowTop = max(nowRows.compactMap(\.lastHour).max() ?? 1, 0.001)
                header("Now", right: "an hour",
                       help: "Sessions with a call in the last hour, by how much of the week each used in that hour. Estimated from logs.")
                ForEach(Array(nowRows.enumerated()), id: \.offset) { _, row in
                    line(row, title: row.isGroup ? groupTitle(row) : row.title, chevron: nil, value: row.lastHour ?? 0,
                         suffix: "/h", top: nowTop, anyLast: false, cache: row.isGroup ? nil : cacheTag(expires: row.cacheExpiresAt, cold: row.coldRestartPct, now: now),
                         showModel: nowDupes.contains(row.title))
                }
                header("This week", right: "of the week", help: weekHelp).padding(.top, 3)
            } else {
                header("What's using it", right: "of the week", help: weekHelp, last: anyLast)
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                if row.isGroup {
                    Button { runsOpen.toggle() } label: {
                        line(row, title: groupTitle(row), chevron: (forceRuns ?? runsOpen) ? "chevron.up" : "chevron.down",
                             value: row.points, top: top, anyLast: anyLast)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Scheduled and headless runs, grouped. Click to see each one.")
                    if forceRuns ?? runsOpen {
                        ForEach(Array(row.runs.prefix(5).enumerated()), id: \.offset) { _, run in
                            line(UseRow(title: backgroundTitle(run), points: run.points, model: run.model, lastHour: run.lastHour,
                                        contextTokens: run.contextTokens),
                                 title: backgroundTitle(run), chevron: nil, value: run.points, top: top, anyLast: anyLast,
                                 indent: 12, weight: .regular)
                        }
                        if row.runs.count > 5 {
                            Text("\(row.runs.count - 5) more").font(.system(size: 10.5)).padding(.leading, 12)
                                .help(row.runs.dropFirst(5).map { "\(backgroundTitle($0)) \(pctText($0.points))" }.joined(separator: "\n"))
                        }
                    }
                } else {
                    let recent = row.lastCallAt.map { now.timeIntervalSince($0) <= cacheRecent } ?? false
                    line(row, title: row.title, chevron: nil, value: row.points, top: top, anyLast: anyLast,
                         cache: recent ? cacheTag(expires: row.cacheExpiresAt, cold: row.coldRestartPct, now: now) : nil,
                         showModel: weekDupes.contains(row.title))
                }
            }
            if rows.isEmpty { Text("No sessions in the logs this week").font(.system(size: 10.5)) }
            if !entry.byThread.isEmpty {
                let threads = threadRows(entry.byThread)
                let topThread = max(threads.map(\.points).max() ?? 1, 0.001)
                header("By thread", right: "of the week", help: "The week by thread since the reset, largest first.").padding(.top, 3)
                ForEach(Array(threads.enumerated()), id: \.offset) { _, t in
                    line(UseRow(title: t.name, points: t.points, model: "", lastHour: nil), title: t.name, chevron: nil,
                         value: t.points, top: topThread, anyLast: false, barColor: .primary, twoLines: false)
                }
            }
            if !entry.bySource.isEmpty {
                Text(sourceLine(entry.bySource, meter: week?.used)).font(.system(size: 10, weight: .medium)).lineLimit(1)
                    .padding(.top, 2)
                    .help("You: sessions you ran yourself. Helpers: agents those sessions started. Background: scheduled and headless runs. Shares of the week, scaled to add up to the meter.")
            }
            if let history, let week {
                HStack(spacing: 8) {
                    Text("Week so far").font(.system(size: 9, weight: .medium)).fixedSize()
                    HistoryLine(points: history, limit: week, now: now)
                }
                .padding(.top, 2)
            }
        }
    }

    let weekHelp = "Each figure is roughly how much of this account's weekly limit it used since the reset, estimated from Claude Code's logs."

    func groupTitle(_ row: UseRow) -> String { "Background work · \(row.runs.count) run\(row.runs.count == 1 ? "" : "s")" }

    func header(_ title: String, right: String, help: String, last: Bool = false) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 10.5, weight: .bold))
            Spacer()
            Text(right).font(.system(size: 9, weight: .medium)).frame(width: 82, alignment: .trailing)
            if last { Text("last hour").font(.system(size: 9, weight: .medium)).frame(width: 50, alignment: .trailing) }
        }
        .help(help)
    }

    func line(_ row: UseRow, title: String, chevron: String?, value: Double, suffix: String = "", top: Double, anyLast: Bool,
              indent: CGFloat = 0, weight: Font.Weight = .medium, barColor: Color? = nil, cache: Chip? = nil,
              twoLines: Bool = true, showModel: Bool = false) -> some View {
        let valueWidth: CGFloat = suffix.isEmpty ? 36 : 48
        let bar = ZStack(alignment: .leading) {
            Rectangle().fill(Color.primary).frame(width: 40, height: 0.75)   // hairline track
            Rectangle().fill(barColor ?? modelColor(row.model)).frame(width: max(2, 40 * min(1, value / top)), height: 4)
        }
        let valueText = Text(pctText(value) + suffix).font(.system(size: 10.5, weight: .semibold)).monospacedDigit()
            .frame(width: valueWidth, alignment: .trailing)
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Text(title).font(.system(size: 10.5, weight: weight)).lineLimit(1).truncationMode(.tail)
                    if showModel, !row.model.isEmpty {
                        Text(modelName(row.model)).font(.system(size: 9, weight: .medium)).foregroundStyle(modelColor(row.model)).fixedSize()
                    }
                    if let chevron { Image(systemName: chevron).font(.system(size: 8, weight: .bold)) }
                }
                .padding(.leading, indent)
                Spacer(minLength: 6)
                if !twoLines { bar }
                valueText
                if anyLast {
                    HStack(spacing: 3) {
                        if let l = row.lastHour, l > 0 {
                            Circle().fill(Color.primary).frame(width: 5, height: 5)
                            Text(pctText(l)).font(.system(size: 10.5, weight: .semibold)).monospacedDigit()
                        }
                    }
                    .frame(width: 50, alignment: .trailing)
                }
            }
            if twoLines {
                // The second, smaller line: the share as a bar, then the conversation's size and its cache clock.
                HStack(spacing: 6) {
                    bar
                    if let c = row.contextTokens, c > bigContext {
                        Text(tokenText(c)).font(.system(size: 9, weight: .bold)).monospacedDigit().fixedSize()
                            .help("This conversation is \(tokenText(c)) tokens long, and every step re-reads it, which is why it costs so much.")
                    }
                    if let cache {
                        Text(cache.text).font(.system(size: 9, weight: .bold)).monospacedDigit().fixedSize()
                            .foregroundStyle(Ink.chip(cache.tone))
                            .padding(.horizontal, 3).padding(.vertical, 0.5)
                            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Ink.chip(cache.tone), lineWidth: 1))
                            .help(cache.help)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, indent)
                .padding(.bottom, 2)
            }
        }
        .help(rowHelp(row, title: title))
    }

    func rowHelp(_ row: UseRow, title: String) -> String {
        var s = "\(title): about \(pctText(row.points)) of the week"
        if !row.model.isEmpty { s += ", mostly on \(modelName(row.model))" }
        if let l = row.lastHour, l > 0 { s += ". Active now: \(pctText(l)) in the last hour" }
        return s + ". Estimated from logs."
    }
}

/// One account: name and big percent, the week bar, a few chips, and (with a breakdown file) a
/// "What's using it" that opens below.
struct AccountRow: View {
    let account: Account
    @ObservedObject var model: Model
    let showFiveHour: Bool
    var forceOpen: Bool? = nil
    var forceRuns: Bool? = nil
    let now: Date
    let onOpen: () -> Void
    @State private var hover = false
    @AppStorage private var open: Bool

    init(account: Account, model: Model, showFiveHour: Bool, forceOpen: Bool?, forceRuns: Bool? = nil, now: Date,
         onOpen: @escaping () -> Void) {
        self.account = account; self.model = model; self.showFiveHour = showFiveHour; self.forceOpen = forceOpen
        self.forceRuns = forceRuns
        self.now = now; self.onOpen = onOpen
        _open = AppStorage(wrappedValue: false, "breakdown.open.\(account.name)")
    }

    var body: some View {
        let reading = model.readings[account.id]
        let problem = model.problems[account.id]
        let running = model.running[account.id] != nil
        let checking = model.checking.contains(account.id)
        let split = model.breakdown(for: account)
        let fresh = split.flatMap { $0.stale ? nil : $0.entry }
        let a = model.assessment(for: account, now: now)
        HStack(alignment: .top, spacing: 10) {
            Group {
                if let icon = appIcon(account) {
                    Image(nsImage: icon).resizable().interpolation(.high)
                } else {
                    Image(systemName: account.symbol).font(.system(size: 16)).foregroundStyle(account.tint)
                }
            }
            .frame(width: Metrics.icon, height: Metrics.icon)
            .padding(.top, 2)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(account.name).font(.system(size: 13, weight: .bold)).lineLimit(1)
                    if running { Circle().fill(Color.primary).frame(width: 5, height: 5).help("Its desktop app is open") }
                    if checking { ProgressView().controlSize(.mini) }
                    if let r = reading, r.ageMinutes >= 20 {
                        Text(ageText(r.ageMinutes).replacingOccurrences(of: " ago", with: " old"))
                            .font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Ink.warn)
                            .help("This reading is \(ageText(r.ageMinutes).replacingOccurrences(of: " ago", with: " old")), so it may be out of date. ↻ at the top checks now.")
                    }
                    Spacer(minLength: 6)
                    if let w = a?.week {
                        Text(percent(shown(w.left)))
                            .font(.system(size: 20, weight: .bold)).monospacedDigit()
                            .foregroundStyle(Ink.status(a?.status ?? .onTrack))
                            .help("\(a?.status.word ?? ""): \(percent(shown(w.left))) of the week \(modeWord()).")
                    }
                }
                if let a, let w = a.week {
                    WeekBar(limit: w, parts: fresh.map(\.byModel), status: a.status, now: now,
                            showReset: UserDefaults.standard.object(forKey: "panel.resets") as? Bool ?? true)
                    let list = chips(a, fable: fresh.map(fableInfo), ratePerHour: fresh?.ratePerHour, now: now)
                        .filter { showFiveHour || !$0.text.hasPrefix("5-hour") || $0.tone == .out }
                    if !list.isEmpty || split != nil {
                        HStack(alignment: .top, spacing: 4) {
                            // Tags in reading order, wrapping onto a new line when the next one doesn't fit.
                            // The row's width less the icon column, its padding and the chevron.
                            FlowLayout(spacing: 4, maxWidth: Metrics.panelWidth - 2 * Metrics.pad - 16 - Metrics.icon - 10 - 22) {
                                ForEach(Array(list.enumerated()), id: \.offset) { _, c in ChipView(chip: c) }
                                if let split, split.stale { staleNote }
                            }
                            Spacer(minLength: 0)
                            if let split, !split.stale {
                                Button { open.toggle() } label: {
                                    Image(systemName: (forceOpen ?? open) ? "chevron.up" : "chevron.down")
                                        .font(.system(size: 10, weight: .bold)).frame(width: 18, height: 16).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help((forceOpen ?? open) ? "Hide what's using it" : "Show what's using it")
                            }
                        }
                    }
                } else if reading != nil {
                    Text("No weekly figure in this reading").font(.system(size: 10.5))
                }
                if let split {
                    if split.stale {
                    } else if forceOpen ?? open {
                        UsageDetails(account: account, entry: split.entry,
                                     history: a?.week?.resetsAt.flatMap { r in model.history?.byName[account.name].flatMap { weekHistory($0, reset: r) } },
                                     week: a?.week, now: now, forceRuns: forceRuns)
                            .padding(.top, 2)
                    }
                }
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Ink.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .stroke(Color.primary.opacity(hover && account.hasDesktopApp ? 0.5 : 0), lineWidth: 1))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { if account.hasDesktopApp { onOpen() } }
        .help(helpText(reading, running: running))
    }

    /// In place of the model split when the breakdown file is too old to show as current.
    var staleNote: some View {
        Text("split \(ageText(model.breakdown?.ageMinutes ?? 0).replacingOccurrences(of: " ago", with: " old"))")
            .font(.system(size: 10, weight: .semibold)).fixedSize()
            .help("The breakdown file hasn't been updated in over 45 minutes, so its model split and what's using it aren't shown.")
    }

    func helpText(_ r: Reading?, running: Bool) -> String {
        var parts: [String] = []
        let sub = model.subtitle(account)
        if !sub.isEmpty { parts.append(sub) }
        if account.hasDesktopApp { parts.append(running ? "Click to switch to its Claude app" : "Click to open its Claude app") }
        if let r { parts.append("\(sourceText(r)), \(ageText(r.ageMinutes))") }
        return parts.joined(separator: "\n")
    }

    func sourceText(_ r: Reading) -> String {
        switch r.source {
        case .check: return "Read by this app's own Claude Code check"
        case .file(let path): return "Read from \(path.replacingOccurrences(of: home, with: "~"))"
        }
    }
}

/// Accounts with no reading, folded into one line that opens to say why each has none.
struct NoReadingList: View {
    let list: [Account]
    @ObservedObject var model: Model
    let forceOpen: Bool?
    @AppStorage("panel.noReading.open") private var open = false
    var body: some View {
        let isOpen = forceOpen ?? open
        VStack(alignment: .leading, spacing: 6) {
            Button { open.toggle() } label: {
                HStack(spacing: 5) {
                    Text(list.count == 1 ? "1 more account: no reading yet" : "\(list.count) more accounts: no reading yet")
                        .font(.system(size: 11, weight: .semibold))
                    Image(systemName: isOpen ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold))
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isOpen ? "Hide them" : "Show which, and why")
            if isOpen {
                ForEach(list) { a in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Group {
                            if let icon = appIcon(a) { Image(nsImage: icon).resizable().interpolation(.high) }
                            else { Image(systemName: a.symbol).font(.system(size: 11)).foregroundStyle(a.tint) }
                        }
                        .frame(width: 16, height: 16)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                        Text(a.name).font(.system(size: 11, weight: .semibold)).fixedSize()
                        Text(reason(a)).font(.system(size: 10.5))
                            .foregroundStyle(model.problems[a.id] != nil ? Ink.warn : .primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(.horizontal, 8)
    }

    func reason(_ a: Account) -> String {
        if let p = model.problems[a.id] { return p }
        if model.checking.contains(a.id) { return "Checking now…" }
        return "Not checked yet. ↻ checks it now."
    }
}

/// A switch that is plainly on (filled, knob right) or off (outlined, knob left), in any window state.
struct OnOffStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        Button { configuration.isOn.toggle() } label: {
            ZStack(alignment: on ? .trailing : .leading) {
                Capsule().fill(on ? Color.primary : Color.clear)
                Capsule().strokeBorder(Color.primary, lineWidth: 1.25)
                Circle().fill(on ? Color(nsColor: .textBackgroundColor) : Color.primary).frame(width: 12, height: 12).padding(3)
            }
            .frame(width: 34, height: 18)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityValue(on ? "on" : "off")
    }
}

struct StoredToggle: View {
    @AppStorage private var on: Bool
    init(_ account: Account) { _on = AppStorage(wrappedValue: isShown(account), showKey(account)) }
    var body: some View { Toggle("", isOn: $on) }
}

struct SettingsPanel: View {
    @AppStorage("title.metric") private var metric = "now"
    @AppStorage("title.style") private var style = "icons"
    @AppStorage("title.warn") private var warnMark = true
    @AppStorage("display.mode") private var displayMode = "used"
    @AppStorage("panel.fiveHour") private var showFiveHour = true
    @AppStorage("panel.resets") private var showResets = true
    @AppStorage("notify.resets") private var notifyResets = true
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Numbers") {
                row("Show as") {
                    Picker("", selection: $displayMode) {
                        Text("Used").tag("used")
                        Text("Left").tag("left")
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                note("“Used” matches Claude's own usage screen. The bars always show what's used.")
            }
            section("Menu bar") {
                ForEach(accounts) { a in row(a.name) { StoredToggle(a) } }
                row("Number") {
                    Picker("", selection: $metric) {
                        Text("Tightest limit").tag("now")
                        Text("Weekly").tag("week")
                        Text("5-hour").tag("five")
                    }
                    .fixedSize()
                }
                row("Mark") {
                    Picker("", selection: $style) {
                        Text(accounts.map(\.glyph).joined(separator: " ")).tag("icons")
                        Text(accounts.map(\.letter).joined(separator: " ")).tag("letters")
                        Text("None").tag("none")
                    }
                    .fixedSize()   // a pop-up, not segments: six accounts' marks don't fit as segments
                }
                row("Warning mark") { Toggle("", isOn: $warnMark) }
                note("“Tightest limit” is whichever of the weekly and 5-hour limits is closer to running out. The warning mark (⚠︎) shows when an account will run out before it resets, or a Fable allowance stops within 6 hours.")
            }
            section("Panel") {
                row("5-hour limit") { Toggle("", isOn: $showFiveHour) }
                row("Reset times") { Toggle("", isOn: $showResets) }
            }
            section("App") {
                row("Notify when a limit resets") { Toggle("", isOn: $notifyResets) }
                row("Open at login") {
                    Toggle("", isOn: $openAtLogin)
                        .onChange(of: openAtLogin) { _, on in
                            try? on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
                            openAtLogin = SMAppService.mainApp.status == .enabled
                        }
                }
                // Only the user's own accounts file: not a fixture passed with --config.
                if argValue("--config") == nil, FileManager.default.fileExists(atPath: configPath) {
                    note("Accounts: \(configPath.replacingOccurrences(of: home, with: "~"))").textSelection(.enabled)
                }
                Button("Quit Claude Usage Bar") { NSApp.terminate(nil) }
            }
        }
        .toggleStyle(OnOffStyle())
        .labelsHidden()
        .controlSize(.small)
    }

    private func note(_ s: String) -> some View {
        Text(s).font(.system(size: 10)).fixedSize(horizontal: false, vertical: true)
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.system(size: 10, weight: .bold))
            VStack(alignment: .leading, spacing: 8) { content() }
                .padding(10)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.2), lineWidth: 1))
        }
    }

    private func row<C: View>(_ label: String, @ViewBuilder _ control: () -> C) -> some View {
        HStack {
            Text(label).font(.system(size: 12))
            Spacer()
            control()
        }
    }
}

let panelHelp = """
Each account has a weekly limit that refills all at once at its reset, and a 5-hour limit inside it; the big number is the week.
On each bar, solid is used so far, the outline is where the week ends at this pace, the upright mark is today and the right-hand end is the reset.
Fable has its own smaller allowance inside the week, and everything under "What's using it" is an estimate from Claude Code's logs; the bar is Claude's own meter.
"""

struct PanelView: View {
    @ObservedObject var model: Model
    @AppStorage("panel.fiveHour") private var showFiveHour = true
    @AppStorage("display.mode") private var displayMode = "used"
    @Environment(\.colorScheme) private var scheme
    @State private var showSettings: Bool
    let forceOpen: Bool?
    let now: Date?
    let onOpen: (Account) -> Void

    let forceRuns: Bool?

    init(model: Model, showSettings: Bool = false, forceOpen: Bool? = nil, forceRuns: Bool? = nil, now: Date? = nil,
         onOpen: @escaping (Account) -> Void) {
        self.model = model
        self.onOpen = onOpen
        self.forceOpen = forceOpen
        self.forceRuns = forceRuns
        self.now = now
        _showSettings = State(initialValue: showSettings)
    }

    /// Model families drawn in any account's bar, for the one legend under the accounts.
    var legendFamilies: [String] {
        var found: [String] = []
        for a in accounts {
            guard let s = model.breakdown(for: a), !s.stale, model.readings[a.id]?.week != nil else { continue }
            for p in s.entry.byModel where p.points > 0 && !found.contains(p.family) { found.append(p.family) }
        }
        return found
    }

    var body: some View {
        let now = self.now ?? Date()
        let anyReading = !model.readings.isEmpty
        // Accounts with no reading fold into one line, once at least one account has a reading.
        let quiet = anyReading ? accounts.filter { model.readings[$0.id] == nil } : []
        let shownAccounts = accounts.filter { a in !quiet.contains { $0.id == a.id } }
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(showSettings ? "Settings" : "Claude usage").font(.system(size: 14, weight: .bold))
                    .help(showSettings ? "" : panelHelp)
                if !showSettings {
                    Text("% of week \(modeWord())" + (oldest.map { " · \(ageText($0))" } ?? ""))
                        .font(.system(size: 10, weight: .medium))
                        .help(panelHelp)
                }
                Spacer()
                if !showSettings {
                    if model.refreshing {
                        ProgressView().controlSize(.small).frame(width: 16, height: 16)
                    } else {
                        Button { model.loadFiles(); model.check(accounts) } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless)
                            .help("Check every account now")
                    }
                }
                Button { showSettings.toggle() } label: {
                    Image(systemName: showSettings ? "chevron.backward" : "gearshape")
                }
                .buttonStyle(.borderless)
                .help(showSettings ? "Back" : "Settings")
            }
            .foregroundStyle(.primary)
            if showSettings {
                SettingsPanel()
            } else {
                if let problem = configProblem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Ink.warn)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                VStack(spacing: 0) {
                    ForEach(Array(shownAccounts.enumerated()), id: \.element.id) { i, a in
                        if i > 0, shownAccounts[i - 1].panelSection != a.panelSection {
                            Rectangle().fill(Color.primary.opacity(0.2)).frame(height: 1)
                                .padding(.vertical, 4).padding(.horizontal, 8)
                        }
                        AccountRow(account: a, model: model, showFiveHour: showFiveHour, forceOpen: forceOpen, forceRuns: forceRuns,
                                   now: now) { onOpen(a) }
                    }
                }
                if !quiet.isEmpty {
                    Rectangle().fill(Color.primary.opacity(0.2)).frame(height: 1).padding(.horizontal, 8)
                    NoReadingList(list: quiet, model: model, forceOpen: forceOpen)
                }
                if anyReading {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 10) {
                            HStack(spacing: 3) { Rectangle().fill(Color.primary).frame(width: 12, height: 6); Text("used") }
                            HStack(spacing: 3) {
                                Rectangle().strokeBorder(Color.primary, lineWidth: 1).frame(width: 12, height: 6)
                                Text("at this pace")
                            }
                            HStack(spacing: 3) { Rectangle().fill(Color.primary).frame(width: 2, height: 10); Text("today") }
                            HStack(spacing: 3) { Rectangle().fill(Color.primary).frame(width: 1.5, height: 10); Text("reset") }
                            Spacer(minLength: 0)
                        }
                        .help("Each bar is the whole week up to its reset: solid is used so far, the outline is where the week ends at this pace, the upright mark is today.")
                        let families = legendFamilies
                        if !families.isEmpty {
                            HStack(spacing: 8) {
                                ForEach(families, id: \.self) { f in
                                    HStack(spacing: 3) {
                                        Rectangle().fill(modelColor(f)).frame(width: 9, height: 6)
                                        Text(modelName(f)).fixedSize()
                                    }
                                }
                                Text("· estimated").fixedSize()
                                Spacer(minLength: 0)
                            }
                            .help("The colours split what's used by model, and the shares under \"What's using it\" are estimated from Claude Code's logs; the bar's length is Claude's own meter.")
                        }
                    }
                    .font(.system(size: 9.5, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.top, 2)
                }
            }
        }
        .padding(Metrics.pad)
        .frame(width: Metrics.panelWidth)
        .background(scheme == .dark ? Color.black : Color.white)
    }

    /// Age of the oldest reading on screen, for the header.
    var oldest: Double? { model.readings.values.map(\.ageMinutes).max() }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let model = Model()
    let popover = NSPopover()
    var item: NSStatusItem!
    var timer: Timer?
    var outsideClicks: Any?
    private var bag = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        let host = NSHostingController(rootView: PanelView(model: model) { [weak self] account in
            self?.popover.performClose(nil)
            openDesktop(account)
        })
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient
        popover.delegate = self
        if UserDefaults.standard.object(forKey: "notify.resets") as? Bool ?? true {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        model.$readings.receive(on: RunLoop.main).sink { [weak self] _ in self?.readingsChanged() }.store(in: &bag)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged),
                                               name: UserDefaults.didChangeNotification, object: nil)
        model.history = History(path: History.defaultPath, writable: true)
        model.reloadRoles()
        model.refreshStale(maxAge: maxAgeClosed)
        // Every 30 s: pick up newer usage files (free), redraw ages and pace ticks, and check any
        // account whose newest reading is past the limit for the panel's state.
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = 5
    }

    func tick() {
        model.refreshStale(maxAge: popover.isShown ? maxAgeOpen : maxAgeClosed)
        readingsChanged()
    }

    func readingsChanged() {
        item.button?.attributedTitle = menuBarTitle(model)
        scheduleResetNotifications(model)
    }

    @objc func settingsChanged() { readingsChanged() }

    @objc func togglePanel() {
        guard let button = item.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            model.reloadRunning()
            model.reloadRoles()
            model.refreshStale(maxAge: maxAgeOpen)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate()
            // An accessory app often isn't active, so .transient alone misses clicks in other apps.
            outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                self?.popover.performClose(nil)
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        if let m = outsideClicks { NSEvent.removeMonitor(m) }
        outsideClicks = nil
    }
}

/// Fetches live numbers, then renders the panel and settings, dark and light, to PNGs. With
/// `--config <file>` it renders that file's accounts from their usage_file readings only: no Claude
/// Code check and no network, so fixture files can be rendered safely. With a breakdown file it also
/// renders the panel with every "What's using it" section open (panel-expanded-*.png).
func snapshot(to dir: String) {
    let model = Model()
    // A history file is only read, and only when named: a snapshot never writes the app's own one.
    model.history = argValue("--history").map { History(path: $0, writable: false) }
    model.reloadRoles()
    model.loadFiles()
    if argValue("--config") == nil {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { model.check(accounts) { done.signal() } }
        while done.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
    }
    var views: [(String, Bool, Bool?, Bool?)] = [("panel", false, false, false), ("settings", true, nil, nil)]
    if model.breakdown != nil {
        views.append(("panel-expanded", false, true, false))
        if model.breakdown?.accounts.contains(where: { $0.topSessions.contains(where: isBackground) }) == true {
            views.append(("panel-runs-open", false, true, true))
        }
    }
    let shotNow = Date()   // one clock for every shot, so light and dark say the same times
    for (look, scheme, appearance, bg) in [("dark", ColorScheme.dark, NSAppearance.Name.darkAqua, Color.black),
                                           ("light", ColorScheme.light, NSAppearance.Name.aqua, Color.white)] {
        for (name, settings, open, runs) in views {
            let view = NSHostingView(rootView: PanelView(model: model, showSettings: settings, forceOpen: open, forceRuns: runs,
                                                         now: shotNow) { _ in }
                .background(bg)
                .environment(\.colorScheme, scheme))
            view.appearance = NSAppearance(named: appearance)
            view.frame = NSRect(origin: .zero, size: view.fittingSize)
            let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearance)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name)-\(look).png"))
        }
    }
    print(menuBarTitle(model).string)
    for a in accounts {
        let r = model.readings[a.id]
        let from = r.map { $0.source == .check ? "own check" : "usage file" } ?? "no reading"
        print("\(a.name) [\(model.subtitle(a))]: week \(percent(r?.weekUsed)) used, 5-hour \(percent(r?.fiveUsed)) used, "
              + "\(r.map { ageText($0.ageMinutes) } ?? "-") from \(from)\(model.problems[a.id].map { " — \($0)" } ?? "")")
    }
}

/// Checks the pure parts (roles file, usage files, pace maths, reset text) on fixed inputs.
/// Prints one line per case and exits 1 if any fails.
func selftest() -> Int32 {
    var failed = 0
    func expect(_ name: String, _ ok: Bool) { print(ok ? "ok   \(name)" : "FAIL \(name)"); if !ok { failed += 1 } }

    let yaml = """
    top: 1
    accounts:
      primary: c            # first choice
      spares: b a      # ordered
      # a comment line
      phone: "c"
      fallback: none
      nested:
        deeper: z
    reserve:
      primary: a
    """
    let parsed = parseRoleSection(yaml, section: "accounts")
    expect("roles: keys in file order, direct children only", parsed.map(\.key) == ["primary", "spares", "phone", "fallback", "nested"])
    expect("roles: comment stripped, list split", parsed.first { $0.key == "spares" }?.ids == ["b", "a"])
    expect("roles: quotes stripped", parsed.first { $0.key == "phone" }?.ids == ["c"])
    expect("roles: next section not read", !parsed.contains { $0.key == "primary" && $0.ids == ["a"] })
    expect("roles: missing section gives nothing", parseRoleSection(yaml, section: "nope").isEmpty)
    let mk = { (id: String, rid: String?) in
        Account(id: id, name: id, subtitle: "", glyph: "", symbol: "", tint: .gray, letter: "", configDir: nil,
                tokenFile: nil, desktopProfile: nil, roleID: rid)
    }
    let src = RoleSource(file: "", section: "accounts",
                         labels: ["primary": ["home"], "phone": ["desk"], "spares": ["spare", "last resort"]])
    let labels = roleLabels(src, text: yaml, for: [mk("0", "a"), mk("1", "b"), mk("2", "c"), mk("3", nil), mk("4", "z")])
    expect("labels: two roles in file order", labels["2"] == ["home", "desk"])
    expect("labels: first in list", labels["1"] == ["spare"])
    expect("labels: second in list", labels["0"] == ["last resort"])
    expect("labels: no role id, no label", labels["3"] == nil)
    expect("labels: id not listed, no label", labels["4"] == nil)

    let dir = NSTemporaryDirectory() + "claude-usage-bar-selftest-\(getpid())"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    func file(_ name: String, _ body: String) -> String {
        let p = "\(dir)/\(name)"; try? body.write(toFile: p, atomically: true, encoding: .utf8); return p
    }
    let good = readUsageFile(file("good.json", #"{"seven_day_pct": 52.0, "seven_day_resets_at": "2030-01-05T15:00:00+00:00", "five_hour_pct": null, "five_hour_resets_at": null, "at_epoch": 1893800000, "source": "x"}"#))
    expect("usage file: week and age read", good?.weekUsed == 52 && good?.takenAt == Date(timeIntervalSince1970: 1893800000))
    expect("usage file: ISO reset read", good?.weekResets == ISO8601DateFormatter().date(from: "2030-01-05T15:00:00Z"))
    expect("usage file: null 5-hour stays absent", good?.fiveUsed == nil && good?.fiveResets == nil)
    let epoch = readUsageFile(file("epoch.json", #"{"seven_day_pct": 3, "seven_day_resets_at": 1794800000, "five_hour_pct": 7, "five_hour_resets_at": 1794710000.5, "at_epoch": 1794700000}"#))
    expect("usage file: epoch resets and int percent", epoch?.weekResets == Date(timeIntervalSince1970: 1794800000) && epoch?.fiveUsed == 7)
    expect("usage file: no at_epoch is ignored", readUsageFile(file("noage.json", #"{"seven_day_pct": 3}"#)) == nil)
    expect("usage file: no weekly figure is ignored", readUsageFile(file("noweek.json", #"{"at_epoch": 1794700000}"#)) == nil)
    expect("usage file: junk is ignored", readUsageFile(file("junk.json", "not json")) == nil)
    expect("usage file: missing file is ignored", readUsageFile("\(dir)/absent.json") == nil)
    let bd = readBreakdownFile(file("bd.json", #"{"generated_at": 1893800000, "accounts": [{"name": "Side Project", "week_pct": 46, "by_model": {"sonnet": 6.3, "Fable": 17.3, "mystery": 1, "haiku": 0}, "by_source": {"desktop": 20, "fleet": 3}, "fable_points": 17.3, "fable_cap": 50, "fable_cap_eta": null, "full_eta": 1893900000, "top_sessions": [{"title": "Research notes", "points": 4.3, "model": "Fable"}, {"title": "", "points": 1}, {"title": "no points"}]}, {"week_pct": 3}]}"#))
    expect("breakdown: read, nameless entry skipped", bd?.accounts.count == 1 && bd?.generatedAt == Date(timeIntervalSince1970: 1893800000))
    expect("breakdown: name matched ignoring case and spaces", bd?.entry(for: " side project") != nil && bd?.entry(for: "Work") == nil)
    let e = bd?.entry(for: "Side Project")
    expect("breakdown: models in family order, others after", e?.byModel.map(\.family) == ["fable", "sonnet", "haiku", "mystery"])
    expect("breakdown: null eta absent, full eta read", e?.fableCapEta == nil && e?.fullEta == Date(timeIntervalSince1970: 1893900000))
    expect("breakdown: sessions without points dropped, empty title named",
           e?.topSessions.map(\.title) == ["Research notes", "Untitled session"] && e?.topSessions.first?.model == "fable")
    expect("breakdown: missing source absent, not zero", e?.bySource["subagents"] == nil && e?.bySource["fleet"] == 3)
    expect("breakdown: old file is stale", bd?.isStale(at: Date(timeIntervalSince1970: 1893800000 + 46 * 60)) == true
           && bd?.isStale(at: Date(timeIntervalSince1970: 1893800000 + 44 * 60)) == false)
    expect("breakdown: junk is ignored", readBreakdownFile(file("bdjunk.json", "{\"generated_at\": 1893800000, \"accounts\": [")) == nil)
    expect("breakdown: no generated_at is ignored", readBreakdownFile(file("bdnoage.json", #"{"accounts": []}"#)) == nil)
    expect("breakdown: accounts not a list is ignored", readBreakdownFile(file("bdshape.json", #"{"generated_at": 1, "accounts": {}}"#)) == nil)
    expect("breakdown: missing file is ignored", readBreakdownFile("\(dir)/absent-bd.json") == nil)
    let opt = readBreakdownFile(file("bdopt.json", #"{"generated_at": 1893800000, "accounts": [{"name": "A", "rate_per_hour": 3.1, "top_sessions": [{"title": "t", "points": 2, "model": "opus", "last_hour": 0.4}, {"title": "u", "points": 1}]}, {"name": "B"}]}"#))
    expect("breakdown: optional rate_per_hour and last_hour read", opt?.entry(for: "A")?.ratePerHour == 3.1
           && opt?.entry(for: "A")?.topSessions.map(\.lastHour) == [0.4, nil])
    expect("breakdown: optional fields absent stay absent", opt?.entry(for: "B")?.ratePerHour == nil)
    let hp = "\(dir)/history.json"
    let h = History(path: hp, writable: true)
    let hReset = Date().addingTimeInterval(3 * 86400)
    h.record("A", Reading(weekUsed: 10, weekResets: hReset, fiveUsed: nil, fiveResets: nil, takenAt: Date().addingTimeInterval(-3600)))
    h.record("A", Reading(weekUsed: 11, weekResets: hReset, fiveUsed: nil, fiveResets: nil, takenAt: Date().addingTimeInterval(-3300)))
    h.record("A", Reading(weekUsed: 12, weekResets: hReset, fiveUsed: nil, fiveResets: nil, takenAt: Date()))
    h.record("Old", Reading(weekUsed: 5, weekResets: hReset, fiveUsed: nil, fiveResets: nil, takenAt: Date().addingTimeInterval(-15 * 86400)))
    expect("history: kept on disk, one point per 10 minutes", History(path: hp, writable: false).byName["A"]?.map(\.used) == [10, 12])
    expect("history: readings over 14 days old are dropped", History(path: hp, writable: false).byName["Old"]?.isEmpty ?? true)
    let ro = History(path: "\(dir)/ro.json", writable: false)
    ro.record("A", Reading(weekUsed: 1, weekResets: hReset, fiveUsed: nil, fiveResets: nil, takenAt: Date()))
    expect("history: a read-only history writes nothing", !FileManager.default.fileExists(atPath: "\(dir)/ro.json"))
    // A file with none of the optional fields must draw exactly as one where they are absent always did:
    // the same row, pixel for pixel, as the same file with every optional field null. With them it must differ.
    let drawNow = Date(), gen = Int(drawNow.timeIntervalSince1970)
    let base = #""name": "Selftest", "by_model": {"fable": 20, "opus": 10}, "by_source": {"desktop": 20, "fleet": 10}, "fable_points": 20, "fable_cap": 50"#
    let legacyJSON = #"{"generated_at": \#(gen), "accounts": [{\#(base), "top_sessions": [{"title": "A", "points": 12, "model": "fable"}, {"title": "fleet: x", "points": 5, "model": "sonnet"}]}]}"#
    let nullJSON = #"{"generated_at": \#(gen), "accounts": [{\#(base), "rate_per_hour": null, "by_thread": null, "active_now": null, "top_sessions": [{"title": "A", "points": 12, "model": "fable", "last_hour": null, "context_tokens": null, "last_call_at": null, "session_id": null}, {"title": "fleet: x", "points": 5, "model": "sonnet"}]}]}"#
    let fullJSON = #"{"generated_at": \#(gen), "accounts": [{\#(base), "rate_per_hour": 2.5, "by_thread": {"T1": 20, "T2": 10}, "active_now": [{"title": "A", "points": 12, "model": "fable", "last_hour": 1.2}], "top_sessions": [{"title": "A", "points": 12, "model": "fable", "last_hour": 1.2, "context_tokens": 640000, "last_call_at": \#(gen), "session_id": "s"}, {"title": "fleet: x", "points": 5, "model": "sonnet"}]}]}"#
    func drawRow(_ json: String, _ name: String) -> Data? {
        let acct = Account(id: "selftest", name: "Selftest", subtitle: "", glyph: "", symbol: "circle.fill", tint: .gray, letter: "S",
                           configDir: nil, tokenFile: nil, desktopProfile: nil, hasDesktopApp: false)
        let m = Model()
        m.breakdown = readBreakdownFile(file(name, json))
        m.readings[acct.id] = Reading(weekUsed: 40, weekResets: drawNow.addingTimeInterval(3 * 86400), fiveUsed: nil, fiveResets: nil, takenAt: drawNow)
        let v = NSHostingView(rootView: AccountRow(account: acct, model: m, showFiveHour: true, forceOpen: true, now: drawNow) {}
            .frame(width: 320).background(Color.white).environment(\.colorScheme, .light))
        v.frame = NSRect(origin: .zero, size: v.fittingSize)
        v.layoutSubtreeIfNeeded()
        guard v.bounds.height > 40, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }
        v.cacheDisplay(in: v.bounds, to: rep)
        return rep.tiffRepresentation
    }
    let legacyDraw = drawRow(legacyJSON, "legacy.json"), nullDraw = drawRow(nullJSON, "null.json"), fullDraw = drawRow(fullJSON, "full.json")
    expect("drawing: a file without the optional fields draws exactly as with them absent", legacyDraw != nil && legacyDraw == nullDraw)
    expect("drawing: the optional fields, when present, change the drawing", fullDraw != nil && fullDraw != legacyDraw)
    try? FileManager.default.removeItem(atPath: dir)

    // A fixed clock: Sunday 6 January 2030, 14:00 in London.
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Europe/London")!
    func at(_ d: Int, _ h: Int, _ m: Int = 0) -> Date { cal.date(from: DateComponents(year: 2030, month: 1, day: d, hour: h, minute: m))! }
    let now = at(6, 14)
    expect("time: tonight about 9pm", whenText(at(6, 21, 6), now: now, cal: cal) == "tonight about 9pm")
    expect("time: every projected time rounds to 15 minutes, so 3:59 reads 4pm",
           shortWhen(at(9, 15, 59), now: now, cal: cal) == "Wed 4pm" && whenText(at(9, 15, 59), now: now, cal: cal) == "Wednesday about 4pm"
           && shortWhen(at(9, 16, 10), now: now, cal: cal) == "Wed 4:15pm")
    // Times between 4:22:30 and 4:37:29 with fractional seconds, as a projection produces them: all must read 4:30pm.
    expect("time: fractional seconds never drift to 4:29pm", (0..<2000).allSatisfy { i in
        shortWhen(at(9, 16, 22).addingTimeInterval(30 + Double(i) * 0.4497 + 0.0001234 * Double(i % 7)), now: now, cal: cal) == "Wed 4:30pm" })
    expect("time: tomorrow morning", whenText(at(7, 9, 40), now: now, cal: cal) == "tomorrow morning")
    expect("time: Monday about 10am", whenText(at(14, 10, 5), now: at(9, 14), cal: cal) == "Monday about 10am")
    expect("time: rounds to the quarter hour", whenText(at(6, 21, 35), now: now, cal: cal) == "tonight about 9:30pm")
    expect("time: an exact reset says at", whenText(at(13, 7), now: now, approx: false, cal: cal) == "next Sunday at 7am")
    expect("time: soon is in minutes", whenText(now.addingTimeInterval(21 * 60), now: now, cal: cal) == "in about 20 minutes")
    expect("time: past is now", whenText(now.addingTimeInterval(-60), now: now, cal: cal) == "now")
    expect("time: 5 days early", earlyText(at(14, 10, 12), reset: at(19, 10)) == "5 days early")
    expect("time: hours early, and one minute singular", earlyText(at(6, 16), reset: at(7, 9)) == "17 hours early" && spanText(60) == "1 minute")
    expect("short time: tonight 9pm", shortWhen(at(6, 21, 5), now: now, cal: cal) == "tonight 9pm")
    expect("short time: Mon 10am", shortWhen(at(14, 10, 5), now: at(9, 14), cal: cal) == "Mon 10am")
    expect("short time: exact keeps minutes, noon by name", shortWhen(at(10, 18, 26), now: now, approx: false, cal: cal) == "Thu 6:26pm"
           && shortWhen(at(7, 12), now: now, approx: false, cal: cal) == "tomorrow noon")
    expect("percent text: one decimal under 10", pctText(6.84) == "6.8%" && pctText(12.4) == "12%" && pctText(9.96) == "10%")

    let half = weekWindow / 2
    func read(_ used: Double, resetIn: TimeInterval = half, five: Double? = nil) -> Reading {
        Reading(weekUsed: used, weekResets: now.addingTimeInterval(resetIn), fiveUsed: five,
                fiveResets: five == nil ? nil : now.addingTimeInterval(2 * 3600), takenAt: now)
    }
    func status(_ r: Reading, fable: FableInfo? = nil, five: Bool = true) -> Status { assess(r, fable: fable, fiveHour: five, now: now).status }
    expect("status: 20 used at half way is on track", status(read(20)) == .onTrack)
    expect("status: 60 used at half way runs out early", status(read(60)) == .runsOutEarly)
    expect("status: running out 3 hours before the reset is tight, not early", status(read(51)) == .tight)
    // 52 used at half way runs out 6.5 hours early, 51.7 used 5.5 hours early: the 6-hour line sits between.
    expect("status: the 6-hour line between early and tight", status(read(52)) == .runsOutEarly && status(read(51.7)) == .tight)
    expect("status: heading for 92% is tight", status(read(46)) == .tight)
    expect("status: Fable stopping before the reset leaves the week on track", status(read(20), fable: FableInfo(usedPct: 90, stopsAt: now.addingTimeInterval(5 * 3600))) == .onTrack)
    expect("status: Fable stopping after the reset doesn't count", status(read(20), fable: FableInfo(usedPct: 50, stopsAt: now.addingTimeInterval(half + 3600))) == .onTrack)
    expect("status: a used-up week is out", status(read(100)) == .out)
    let fiveOut = assess(read(30, five: 100), fable: nil, fiveHour: true, now: now)
    expect("status: an empty 5-hour window is out until it refills", fiveOut.status == .out && fiveOut.fiveOut
           && fiveOut.backAt == now.addingTimeInterval(2 * 3600))
    expect("status: the 5-hour limit is ignored when hidden", status(read(30, five: 100), five: false) == .onTrack)
    expect("status: a busy 5-hour window leaves the week on track (only its tag warns)", status(read(20, five: 85)) == .onTrack)
    // The big percent: black unless the week itself runs out early or is tight, red when out.
    let lowWeek = Reading(weekUsed: 3, weekResets: now.addingTimeInterval(6.5 * 86400), fiveUsed: nil, fiveResets: nil,
                          takenAt: now.addingTimeInterval(-36 * 60))
    let fableTue = FableInfo(usedPct: 60, stopsAt: now.addingTimeInterval(2 * 86400))
    expect("percent colour: an old reading whose week lasts is black", Ink.status(assess(lowWeek, fable: nil, fiveHour: true, now: now).status) == .primary)
    expect("percent colour: Fable running out early while the week lasts is black",
           Ink.status(assess(read(20), fable: fableTue, fiveHour: true, now: now).status) == .primary)
    expect("percent colour: old reading and Fable running out, week lasts, is black",
           Ink.status(assess(lowWeek, fable: fableTue, fiveHour: true, now: now).status) == .primary)
    expect("percent colour: the week running out early is orange, used up is red",
           Ink.status(assess(read(60), fable: nil, fiveHour: true, now: now).status) == Ink.warn
           && Ink.status(assess(read(100), fable: nil, fiveHour: true, now: now).status) == Ink.out)
    expect("status: too early in the week to say is on track", status(read(4, resetIn: weekWindow * 0.98)) == .onTrack)
    expect("warning mark: runs out early, or Fable stops within 6 hours",
           needsWarning(assess(read(60), fable: nil, fiveHour: true, now: now), now: now)
           && needsWarning(assess(read(20), fable: FableInfo(usedPct: 90, stopsAt: now.addingTimeInterval(5 * 3600)), fiveHour: true, now: now), now: now)
           && !needsWarning(assess(read(20), fable: FableInfo(usedPct: 80, stopsAt: now.addingTimeInterval(8 * 3600)), fiveHour: true, now: now), now: now)
           && !needsWarning(assess(read(46), fable: nil, fiveHour: true, now: now), now: now))

    func chipList(_ r: Reading, fable: FableInfo? = nil, rate: Double? = nil) -> [Chip] {
        chips(assess(r, fable: fable, fiveHour: true, now: now), fable: fable, ratePerHour: rate, now: now, cal: cal)
    }
    let early = chipList(read(60))   // runs out 56 hours from now: Tuesday 10pm
    expect("chips: running out early says what, when and how early", early.first?.text == "runs out Tue 10pm · 28 hours early" && early.first?.tone == .warn)
    expect("chips: a week that lasts gets no tag", chipList(read(20)).isEmpty && chipList(read(46)).isEmpty)
    expect("chips: its hover says how early and when it resets", early.first?.help.contains("1 day early") == false
           && early.first?.help.contains("28 hours early") == true && early.first?.help.contains("Thursday at 2am") == true)
    expect("chips: a used-up week says so", chipList(read(100)).first?.text == "week used up" && chipList(read(100)).first?.tone == .out)
    expect("chips: a used-up 5-hour limit says when it's back", chipList(read(30, five: 100)).first?.text == "5-hour used up · back today 4pm")
    expect("chips: Fable allowance as a percent", chipList(read(20), fable: FableInfo(usedPct: 70, stopsAt: nil)).map(\.text) == ["Fable 70%"])
    let fableOut = chipList(read(60), fable: FableInfo(usedPct: 95, stopsAt: at(6, 21, 5)))
    expect("chips: Fable running out names Fable, in Fable's colour, after the week",
           fableOut.map(\.text) == ["runs out Tue 10pm · 28 hours early", "Fable runs out tonight 9pm"] && fableOut[1].tone == .fable)
    expect("chips: Fable within 6 hours gets the warning outline",
           chipList(read(20), fable: FableInfo(usedPct: 95, stopsAt: now.addingTimeInterval(5 * 3600))).first?.tone == .fableSoon)
    expect("chips: 5-hour shows once half used, warns at 80",
           chipList(read(20, five: 30)).isEmpty && chipList(read(20, five: 55)).first?.text == "5-hour 55%"
           && chipList(read(20, five: 55)).first?.tone == .plain && chipList(read(20, five: 85)).first?.tone == .warn)
    expect("chips: rate now, when the file has it", chipList(read(20), rate: 3.14).map(\.text) == ["now 3.1%/h"] && chipList(read(20)).isEmpty)
    expect("chips: fable info from the breakdown", fableInfo(Breakdown(name: "x", weekPct: nil, byModel: [], bySource: [:], fablePoints: 35,
           fableCap: 50, fableCapEta: nil, fullEta: nil, topSessions: [])).usedPct == 70)

    func s(_ t: String, _ p: Double, _ m: String = "fable", last: Double? = nil) -> SessionUse { SessionUse(title: t, points: p, model: m, lastHour: last) }
    let grouped = useRows([s("Research notes", 6.8), s("fleet: run-1", 1.0, "sonnet"), s("fleet: run-2", 0.7, "sonnet"), s("Inbox", 3.0, "haiku")])
    expect("rows: background runs fold into one row", grouped.map(\.title) == ["Research notes", "Inbox", "Background work"]
           && grouped.last?.runs.count == 2 && abs((grouped.last?.points ?? 0) - 1.7) < 0.001 && grouped.last?.model == "sonnet")
    let many = useRows((1...8).map { s("Fleet: run-\($0)", 1.5) } + [s("Research notes", 6.8)])
    expect("rows: eight background runs outweigh one session", many.first?.title == "Background work" && many.first?.runs.count == 8)
    expect("rows: only a leading fleet: is background, any case, spaces trimmed",
           useRows([s(" FLEET: a", 1), s("Fix fleet: bug", 2)]).map(\.title) == ["Fix fleet: bug", "Background work"]
           && backgroundTitle(s(" FLEET: a", 1)) == "a")
    let byLast = useRows([s("Big", 9), s("Active", 1, last: 0.6), s("fleet: x", 2, last: 0.2)])
    expect("rows: with last-hour figures, what's active now comes first", byLast.map(\.title) == ["Active", "Background work", "Big"])
    expect("rows: without them, the week so far decides", useRows([s("Small", 1), s("Big", 9)]).map(\.title) == ["Big", "Small"])
    expect("rows: at most five", useRows((1...9).map { s("r\($0)", Double($0)) }).count == 5)
    let longTitle = "Quarterly planning and budget review for the team"
    let w24 = (String(longTitle.prefix(24)) as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium)]).width
    expect("rows: a title gets room for at least 24 characters on its own line",
           w24 <= titleRoom(valueWidth: 48, lastColumn: false) && w24 <= titleRoom(valueWidth: 36, lastColumn: true))
    let dupRows = useRows([s("Onboarding redesign", 7, "sonnet"), s("Onboarding redesign", 5), s("Research notes", 4), s("fleet: a", 1), s("fleet: b", 1)])
    expect("rows: colliding titles are found, groups aside", collidingTitles(dupRows) == ["Onboarding redesign"]
           && collidingTitles(useRows([s("A", 1), s("B", 2)])).isEmpty)
    expect("source split: scaled to the meter, in whole percents", sourceLine(["desktop": 34, "subagents": 11, "fleet": 12], meter: 55)
           == "you 33% · helpers 11% · background 11%")
    let shares = scaledShares([34, 11, 12], to: 55), shares2 = scaledShares([2.2, 1.1, 0.4], to: 3.4)
    expect("source split: the shares add up to the headline", abs(shares.reduce(0, +) - 55) <= 1 && abs(shares2.reduce(0, +) - 3) <= 1)
    expect("source split: without a meter, its own total", sourceLine(["desktop": 2, "subagents": 1]) == "you 2% · helpers 1%")
    let five5 = threadRows([("a", 21), ("b", 12), ("c", 9), ("d", 6), ("e", 4)])
    expect("threads: past four, the top three and other", five5.map(\.name) == ["a", "b", "c", "other"] && five5.last?.points == 10)
    expect("threads: four or fewer, all of them, largest first", threadRows([("x", 1), ("y", 5)]).map(\.name) == ["y", "x"])
    expect("cache: 23 minutes left is plain", cacheTag(expires: now.addingTimeInterval(23 * 60 + 20), cold: 0.4, now: now) == Chip(text: "cache 23m", tone: .plain, help: cacheTag(expires: now.addingTimeInterval(23 * 60 + 20), cold: 0.4, now: now)?.help ?? ""))
    expect("cache: 9 minutes left is a warning", cacheTag(expires: now.addingTimeInterval(9 * 60 + 5), cold: 0.4, now: now)?.text == "cache 9m"
           && cacheTag(expires: now.addingTimeInterval(9 * 60 + 5), cold: 0.4, now: now)?.tone == .warn)
    expect("cache: expired says cold and the restart cost", cacheTag(expires: now.addingTimeInterval(-60), cold: 0.4, now: now)?.text == "cold · +0.4%")
    expect("cache: no field, no tag", cacheTag(expires: nil, cold: 0.4, now: now) == nil)

    let wr = now.addingTimeInterval(3 * 86400)
    func hpt(_ hoursAgo: Double, _ u: Double, _ reset: Date = wr) -> HistoryPoint {
        HistoryPoint(t: now.timeIntervalSince1970 - hoursAgo * 3600, used: u, reset: reset.timeIntervalSince1970)
    }
    expect("history line: three points over six hours draw", weekHistory([hpt(30, 10), hpt(20, 14), hpt(2, 20)], reset: wr)?.count == 3)
    expect("history line: too few or too short a span draws nothing",
           weekHistory([hpt(30, 10), hpt(2, 20)], reset: wr) == nil && weekHistory([hpt(5, 10), hpt(3, 12), hpt(1, 13)], reset: wr) == nil)
    expect("history line: last week's points are left out",
           weekHistory([hpt(200, 80, wr.addingTimeInterval(-weekWindow)), hpt(30, 10), hpt(2, 20)], reset: wr) == nil)

    let pace = Limit(left: 40, resetsAt: now.addingTimeInterval(half))
    expect("pace: half way through the week", abs((pace.through(at: now) ?? -1) - 0.5) < 0.0001)
    expect("pace: 60 used at half way is 10 over", abs((pace.paceGap(at: now) ?? 0) - 10) < 0.01)
    expect("pace: projected end 120% at this pace", abs((projectedEnd(pace, at: now) ?? 0) - 120) < 0.01)
    let five = Limit(left: 90, resetsAt: now.addingTimeInterval(fiveHourWindow * 0.75), window: fiveHourWindow)
    expect("pace: 5-hour window uses its own length", abs((five.through(at: now) ?? -1) - 0.25) < 0.0001)
    let passed = Reading(weekUsed: 99, weekResets: now.addingTimeInterval(-10), fiveUsed: nil, fiveResets: nil, takenAt: now)
    expect("pace: a passed reset is full with no tick", passed.week(at: now)?.left == 100 && passed.week(at: now)?.through() == nil)
    let fastOut = runOut(pace, at: now)
    expect("run-out: 60 used at half way runs out a third of a week from now",
           fastOut.map { abs($0.timeIntervalSince(now) - weekWindow / 3) < 60 } ?? false)
    expect("run-out: 20 used at half way lasts to the reset", runOut(Limit(left: 80, resetsAt: now.addingTimeInterval(half)), at: now) == nil)
    expect("run-out: too early in the window to say", runOut(Limit(left: 90, resetsAt: now.addingTimeInterval(weekWindow * 0.98)), at: now) == nil)

    print(failed == 0 ? "selftest: all passed" : "selftest: \(failed) failed")
    return failed == 0 ? 0 : 1
}

@main
struct Main {
    static func main() {
        let app = NSApplication.shared
        let args = CommandLine.arguments
        if args.contains("--selftest") { exit(selftest()) }
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            app.setActivationPolicy(.prohibited)
            snapshot(to: args[i + 1])
            return
        }
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
