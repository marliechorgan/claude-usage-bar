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
// closed each account is checked when its newest reading passes 15 minutes. A reading over 20
// minutes old says so under its row.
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

/// `plan_ends` (YYYY-MM-DD, local time): the last day of a cancelled plan. Through that day the row stays and its
/// subtitle says when it ends; from the day after, the row is left out. nil = keep the row as it is; a bad date is
/// reported and the row kept, so a typo never hides a live account.
func planEndState(_ value: String, now: Date = Date()) -> (show: Bool, note: String)? {
    let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "yyyy-MM-dd"
    f.isLenient = false
    guard value.count == 10, let day = f.date(from: value) else { return nil }
    let cal = Calendar.current
    guard let after = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: day)) else { return nil }
    f.dateFormat = "EEE d MMM"
    return (now < after, "Cancelled · plan ends \(f.string(from: day))")
}

func loadAccounts(_ path: String, now: Date = Date()) -> ([Account], String?) {
    let fallback = [Account(id: "default", name: "Claude", subtitle: "claude login", glyph: "✳︎", symbol: "sparkle",
                            tint: Ink.ink, letter: "C", configDir: nil, tokenFile: nil, desktopProfile: nil)]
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
        var subtitle = text("subtitle") ?? ""
        if let ends = text("plan_ends") {
            if let state = planEndState(ends, now: now) {
                if !state.show { continue }
                subtitle = state.note
            } else {
                unusable.append("\(name)'s plan_ends, not a YYYY-MM-DD date (row kept)")
            }
        }
        let dir = text("config_dir").map { NSString(string: $0).expandingTildeInPath }
        list.append(Account(id: "\(i)", name: name, subtitle: subtitle,
                            glyph: text("glyph") ?? String(name.prefix(1)), symbol: text("symbol") ?? "circle.fill",
                            tint: tints[text("tint") ?? ""] ?? Ink.ink, letter: String(name.prefix(1)).uppercased(),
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
    default: return .mint         // never grey: the panel has no grey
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

/// A time short enough for the status slot or the line under a bar: "tonight 9pm", "tomorrow 10am", "Mon 10:15am".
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
/// 5-hour window or an old reading never colour the percent; they go on the line under the bar.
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

/// How a short piece of text is drawn. Weight carries emphasis; colour is kept for meaning: the
/// warning colour for a week that runs out early (and a cold cache), red for used up.
enum Tone: Equatable { case quiet, plain, strong, warn, out }

/// A short fact for the status slot, the line under a bar or a figure in the detail, with hover
/// text that says it in full. `dot` names a model whose colour leads the fact as a small dot.
struct Fact: Equatable {
    let text: String
    let tone: Tone
    let help: String
    var dot: String? = nil
}

/// The status slot at the right of an account's row: when the week runs out, if it does.
/// - used up (red): "out till Sat 3pm", when it comes back;
/// - runs out early (warning colour): "out Mon 9:45am";
/// - tight: "out Sat 1pm" when it runs out within 6 hours of the reset, else "tight", in black;
/// - lasts: a quiet "ok".
func statusSlot(_ a: Assessment, now: Date = Date(), cal: Calendar = .current) -> Fact {
    let resetHelp = a.week?.resetsAt.map { " It resets \(whenText($0, now: now, approx: false, cal: cal))." } ?? ""
    switch a.status {
    case .out:
        let what = a.fiveOut ? "The 5-hour limit is used up" : "This week is used up"
        return Fact(text: a.backAt.map { "out till " + shortWhen($0, now: now, approx: false, cal: cal) } ?? "used up", tone: .out,
                    help: what + (a.backAt.map { ". It refills \(whenText($0, now: now, approx: false, cal: cal))." } ?? "."))
    case .runsOutEarly, .tight:
        if let o = a.runOut {
            return Fact(text: "out " + shortWhen(o, now: now, cal: cal), tone: a.status == .runsOutEarly ? .warn : .strong,
                        help: "At this week's pace it runs out \(whenText(o, now: now, cal: cal))"
                            + (a.week?.resetsAt.map { ", \(earlyText(o, reset: $0)): it resets \(whenText($0, now: now, approx: false, cal: cal))." } ?? "."))
        }
        let left = a.week.map { pctText($0.left) } ?? "–"
        return Fact(text: "tight", tone: .strong,
                    help: a.projected.map { "It lasts to the reset, but only just: about \(Int($0.rounded()))% used by then at this pace." }
                        ?? "Only \(left) of the week is left." + resetHelp)
    case .onTrack:
        return Fact(text: "ok", tone: .quiet,
                    help: "At this pace the week lasts to its reset" + (a.projected.map { ", ending at about \(Int($0.rounded()))%." } ?? ".") + resetHelp)
    }
}

/// The facts on the small line under an account's bar, most important first: Fable's allowance, the
/// rate right now, the 5-hour limit (once half used), then `extra` (an old split or reading, a failed
/// check), then the reset. The reset is named only when the line is there anyway, or the week runs
/// out before it; a used-up account's slot already says when it is back. Empty: no second line.
func rowFacts(_ a: Assessment, fable: FableInfo?, ratePerHour: Double?, showFive: Bool = true, showReset: Bool = true,
              extra: [Fact] = [], now: Date = Date(), cal: Calendar = .current) -> [Fact] {
    var out: [Fact] = []
    if let s = a.fableStops {
        let soon = s.timeIntervalSince(now) <= 6 * 3600
        out.append(Fact(text: s <= now ? "Fable used up" : "Fable out " + shortWhen(s, now: now, cal: cal), tone: soon ? .strong : .plain,
                        help: (s <= now ? "Fable's own allowance inside the week is used up."
                               : "Fable's own allowance inside the week runs out \(whenText(s, now: now, cal: cal)).")
                            + " Other models keep working until the week runs out.", dot: "fable"))
    } else if let u = fable?.usedPct {
        out.append(Fact(text: "Fable \(Int(u.rounded()))%", tone: .plain,
                        help: "Fable has its own allowance inside the week; \(Int(u.rounded()))% of it is used.", dot: "fable"))
    }
    if let r = ratePerHour, r > 0 {
        out.append(Fact(text: "\(String(format: r < 10 ? "%.1f" : "%.0f", r))%/h", tone: .plain,
                        help: "Over the last hour this account used about \(pctText(r)) of its week per hour."))
    }
    if showFive, a.status != .out, let f = a.five, f.used >= 50 {
        out.append(Fact(text: "5h \(Int(f.used.rounded()))%", tone: f.used >= tightFive ? .strong : .plain,
                        help: "The 5-hour limit is \(Int(f.used.rounded()))% used"
                            + (f.resetsAt.map { "; it refills \(whenText($0, now: now, approx: false, cal: cal))." } ?? ".")))
    }
    out += extra
    if showReset, a.status != .out, let r = a.week?.resetsAt, !out.isEmpty || a.runOut != nil {
        out.append(Fact(text: "resets " + shortWhen(r, now: now, approx: false, cal: cal), tone: .plain,
                        help: "The week refills all at once \(whenText(r, now: now, approx: false, cal: cal))."))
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

/// A countdown to when a conversation's cache goes cold, as short as it can be: "44m" while warm,
/// then "cold" in the warning colour (its hover says what the next message costs once cold). Nil
/// without the field.
func cacheTag(expires: Date?, cold: Double?, now: Date = Date()) -> Fact? {
    guard let expires else { return nil }
    let left = expires.timeIntervalSince(now)
    if left > 0 {
        let m = max(1, Int(left / 60))
        return Fact(text: "\(m)m", tone: .plain,
                    help: "This conversation's cache stays warm for about \(m) more minute\(m == 1 ? "" : "s").")
    }
    return Fact(text: "cold", tone: .warn,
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

/// A detail row: a model dot, the title, then figure columns (size, cache, percent), each as wide as
/// its widest entry in the list. The layout and the self-check both measure with these.
let useTitleFont = NSFont.systemFont(ofSize: 10)
let useFigureFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold)
let useDot: CGFloat = 5
let useGap: CGFloat = 4
func textWidth(_ s: String, _ font: NSFont) -> CGFloat { ceil((s as NSString).size(withAttributes: [.font: font]).width) }
/// Room for a session title in a detail column `width` wide whose figure columns are these widths (0: absent).
func useTitleRoom(width: CGFloat, figureWidths: [CGFloat]) -> CGFloat {
    width - useDot - useGap - figureWidths.filter { $0 > 0 }.map { $0 + useGap }.reduce(0, +)
}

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

    /// Checks the given accounts (one tiny Haiku turn each), each row updating as its turn ends.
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

/// The figure the menu bar leads with, as % left.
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
/// white on black): hierarchy comes from size and weight, never from grey. Model colours appear only
/// inside bars and as small dots.
enum Ink {
    static let warn = Color.orange     // the week runs out early (and a cold cache)
    static let out = Color.red         // used up
    /// Pure black in light mode, pure white in dark. Not `.primary`, which is a translucent near-black
    /// (39, 39, 39 on white) and so a grey.
    static let ink = Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .white : .black })
    /// The big percent: the warning colour only when the week itself runs out early, red when used up.
    static func status(_ s: Status) -> Color { s == .out ? out : s == .runsOutEarly ? warn : ink }
    static func tone(_ t: Tone) -> Color { t == .warn ? warn : t == .out ? out : ink }
    static func weight(_ t: Tone) -> Font.Weight { t == .quiet ? .regular : t == .plain ? .medium : .semibold }
}

/// Layout constants, so every row lines up on the same columns.
enum Metrics {
    static let panelWidth: CGFloat = 500
    static let pad: CGFloat = 12
    static let icon: CGFloat = 20
    static let pctWidth: CGFloat = 56
    static let gap: CGFloat = 8          // between the bar, the percent and the status slot
    static let columnGap: CGFloat = 14   // between the two detail columns
    static let stack: CGFloat = 10       // between the panel's regions
    static let slotFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
    /// The panel never grows past this share of the screen's height; the detail scrolls inside instead.
    static let maxShare: CGFloat = 0.8
    static var inner: CGFloat { panelWidth - 2 * pad }
    static var column: CGFloat { (inner - columnGap) / 2 }
}

/// The weekly bar, read left to right: used so far (solid, coloured by model when the breakdown file
/// says, else black), where the week ends at this pace (an outline, to the reset), a "today" tick,
/// and the reset at the right-hand end.
struct WeekBar: View {
    let limit: Limit
    let parts: [(family: String, points: Double)]?
    let status: Status
    let now: Date
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let used = min(1, limit.used / 100)
        // A used-up week has nothing left to project.
        let proj = status == .out ? nil : projectedEnd(limit, at: now).map { $0 / 100 }
        let tick = limit.through(at: now)
        let paper = scheme == .dark ? Color.black : Color.white
        GeometryReader { g in
            let w = g.size.width
            ZStack(alignment: .leading) {
                Rectangle().fill(Ink.ink).frame(width: w, height: 0.75)                       // the week
                Rectangle().fill(Ink.ink).frame(width: 1.5, height: 10).offset(x: w - 1.5)   // reset edge
                if let proj, proj > used {
                    Rectangle().strokeBorder(Ink.ink, lineWidth: 1).background(Rectangle().fill(paper))
                        .frame(width: max(2, w * (min(1, proj) - used)), height: 8)
                        .offset(x: w * used)
                }
                usedFill(width: w * used)
                if let tick {
                    // A paper-coloured edge either side keeps the tick visible over a black fill.
                    let x = min(w - 2, max(0, w * tick - 1))
                    Rectangle().fill(paper).frame(width: 4, height: 14).offset(x: x - 1)
                    Rectangle().fill(Ink.ink).frame(width: 2, height: 14).offset(x: x)
                }
            }
            .frame(height: 14)
        }
        .frame(height: 14)
        .help(helpText(proj: proj))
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
            // No model split: solid black (white in dark), never grey; red only when used up.
            Rectangle().fill(status == .out ? Ink.out : Ink.ink).frame(width: width, height: 8)
        }
    }

    func helpText(proj: Double?) -> String {
        var lines = ["Solid: \(Int(limit.used.rounded()))% of this week used so far."]
        if let proj { lines.append("Outlined: where the week ends at this pace, about \(Int((proj * 100).rounded()))%" + (proj > 1 ? ", so it runs out before the reset." : ".")) }
        if limit.through(at: now) != nil { lines.append("The upright tick is today: solid past it means faster than an even pace.") }
        if let r = limit.resetsAt { lines.append("The right-hand end is the reset, \(whenText(r, now: now, approx: false)).") }
        lines.append(parts != nil ? "Colours split what's used by model (estimated from logs)." : "No model split for this account.")
        return lines.joined(separator: "\n")
    }
}

/// An account's app icon, or its SF Symbol when it has no app.
struct AccountIcon: View {
    let account: Account
    var size: CGFloat = Metrics.icon
    var body: some View {
        Group {
            if let icon = appIcon(account) {
                Image(nsImage: icon).resizable().interpolation(.high)
            } else {
                Image(systemName: account.symbol).font(.system(size: size * 0.75)).foregroundStyle(account.tint)
            }
        }
        .frame(width: size, height: size)
    }
}

/// One small line of facts separated by middle dots; a fact with a model leads with that model's dot.
struct FactLine: View {
    let facts: [Fact]
    var body: some View {
        facts.enumerated().reduce(Text("")) { line, item in
            var t = line
            if item.offset > 0 { t = t + Text(" · ") }
            if let d = item.element.dot { t = t + Text("● ").foregroundStyle(modelColor(d)) }
            return t + Text(item.element.text).fontWeight(Ink.weight(item.element.tone)).foregroundStyle(Ink.tone(item.element.tone))
        }
        .font(.system(size: 9.5))
        .monospacedDigit()
        .lineLimit(1)
        .truncationMode(.tail)
        .help(facts.map(\.help).joined(separator: "\n"))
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
                    .stroke(Ink.ink, style: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))   // 100%
                Path { p in p.move(to: CGPoint(x: 0, y: h - 0.5)); p.addLine(to: CGPoint(x: w, y: h - 0.5)) }
                    .stroke(Ink.ink, lineWidth: 0.5)
                Path { p in
                    for (i, q) in points.enumerated() {
                        let c = pt(q.t, q.used)
                        if i == 0 { p.move(to: c) } else { p.addLine(to: c) }
                    }
                    p.addLine(to: pt(now.timeIntervalSince1970, limit.used))
                }
                .stroke(Ink.ink, lineWidth: 1.5)
                if let proj = projectedEnd(limit, at: now) {
                    Path { p in
                        p.move(to: pt(now.timeIntervalSince1970, limit.used))
                        p.addLine(to: pt(reset, proj))
                    }
                    .stroke(Ink.ink, style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                }
            }
        }
        .frame(height: 22)
        .help("This week's readings from this app (solid) and where the week ends at this pace (dashed). The top line is 100%.")
    }
}

/// One list in the detail: "Now" (each session's share of the week in the last hour) or "This week"
/// (since the reset). Single-line rows: a model dot, the title, then figure columns.
struct UseList: View {
    let lastHour: Bool
    let rows: [UseRow]
    let width: CGFloat
    let now: Date

    struct Cells { let size: String?; let cache: Fact?; let pct: String }

    func cells(_ row: UseRow) -> Cells {
        let recent = lastHour || (row.lastCallAt.map { now.timeIntervalSince($0) <= cacheRecent } ?? false)
        return Cells(size: row.contextTokens.flatMap { $0 > bigContext ? tokenText($0) : nil },
                     cache: row.isGroup || !recent ? nil : cacheTag(expires: row.cacheExpiresAt, cold: row.coldRestartPct, now: now),
                     pct: pctText(lastHour ? row.lastHour ?? 0 : row.points))
    }

    var body: some View {
        let all = rows.map(cells)
        let widest = { (texts: [String]) in texts.map { textWidth($0, useFigureFont) }.max() ?? 0 }
        let sizeW = widest(all.compactMap(\.size)), cacheW = widest(all.compactMap { $0.cache?.text }), pctW = widest(all.map(\.pct))
        let dupes = collidingTitles(rows)
        VStack(alignment: .leading, spacing: 4) {
            (Text(lastHour ? "Now" : "This week").font(.system(size: 11, weight: .bold))
             + Text(lastHour ? "  % of the week in the last hour" : "  % of the week since the reset").font(.system(size: 9.5, weight: .medium)))
                .help(lastHour ? "Sessions with a call in the last hour, by how much of the week each used in that hour. Estimated from logs."
                               : "Each figure is roughly how much of this account's weekly limit the session used since the reset, estimated from Claude Code's logs.")
            ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                let c = all[i]
                let title = row.isGroup ? "Background · \(row.runs.count) run\(row.runs.count == 1 ? "" : "s")"
                    : dupes.contains(row.title) && !row.model.isEmpty ? "\(row.title) · \(modelName(row.model))" : row.title
                HStack(spacing: useGap) {
                    Circle().fill(row.model.isEmpty ? Ink.ink : modelColor(row.model)).frame(width: useDot, height: useDot)
                    Text(title).font(Font(useTitleFont)).lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if sizeW > 0 {
                        Text(c.size ?? "").frame(width: sizeW, alignment: .trailing)
                            .help(c.size.map { "This conversation is \($0) tokens long, and every step re-reads it, which is why it costs so much." } ?? "")
                    }
                    if cacheW > 0 {
                        Text(c.cache?.text ?? "").foregroundStyle(Ink.tone(c.cache?.tone ?? .plain)).frame(width: cacheW, alignment: .trailing)
                            .help(c.cache?.help ?? "")
                    }
                    Text(c.pct).frame(width: pctW, alignment: .trailing)
                }
                .font(Font(useFigureFont))
                .help(rowHelp(row, title: title))
            }
            if rows.isEmpty {
                Text(lastHour ? "Nothing in the last hour" : "No sessions in the logs this week").font(.system(size: 10.5))
            }
        }
        .frame(width: width, alignment: .leading)
    }

    func rowHelp(_ row: UseRow, title: String) -> String {
        if row.isGroup {
            return "Scheduled and headless runs, grouped:\n" + row.runs.map { "\(backgroundTitle($0)) \(pctText($0.points))" }.joined(separator: "\n")
        }
        var s = "\(row.title): about \(pctText(row.points)) of the week"
        if !row.model.isEmpty { s += ", mostly on \(modelName(row.model))" }
        if let l = row.lastHour, l > 0 { s += ". \(pctText(l)) in the last hour" }
        return s + ". Estimated from logs."
    }
}

/// The week by thread as one thin stacked bar, largest first, the three largest labelled directly;
/// shares scaled to the meter, like the source line.
struct ThreadBar: View {
    let threads: [(name: String, points: Double)]
    let meter: Double?
    var body: some View {
        let rows = threadRows(threads)
        let total = max(rows.map(\.points).reduce(0, +), 0.001)
        let shares = scaledShares(rows.map(\.points), to: meter ?? total)
        HStack(alignment: .top, spacing: 8) {
            Text("By thread").font(.system(size: 11, weight: .bold)).fixedSize()
            GeometryReader { g in
                let w = g.size.width
                let starts = rows.indices.map { i in w * rows[..<i].map(\.points).reduce(0, +) / total }
                let labelled = Array(rows.indices.filter { rows[$0].name != "other" }.prefix(3))
                ZStack(alignment: .topLeading) {
                    ForEach(rows.indices, id: \.self) { i in
                        let segW = max(1, w * rows[i].points / total - 2)
                        Group {
                            if rows[i].name == "other" { Rectangle().strokeBorder(Ink.ink, lineWidth: 1) }
                            else { Rectangle().fill(Ink.ink) }
                        }
                        .frame(width: segW, height: 6)
                        .offset(x: starts[i], y: 4)
                        .help("\(rows[i].name): about \(shares[i])% of the week")
                    }
                    ForEach(Array(labelled.enumerated()), id: \.offset) { k, i in
                        let end = k + 1 < labelled.count ? starts[labelled[k + 1]] : w
                        Text("\(rows[i].name) \(shares[i])%").font(.system(size: 9.5, weight: .medium)).monospacedDigit()
                            .lineLimit(1).truncationMode(.tail)
                            .frame(width: max(0, end - starts[i] - 4), alignment: .leading)
                            .offset(x: starts[i], y: 12)
                    }
                }
            }
            .frame(height: 25)
        }
        .help("The week by thread since the reset, largest first" + (rows.contains { $0.name == "other" } ? "; the outlined end is every other thread." : "."))
    }
}

/// What's using an account's week, from the breakdown file: "Now" and "This week" side by side
/// (or "This week" alone when the file has no last-hour figures), then threads and sources.
struct UsageColumns: View {
    let entry: Breakdown
    let week: Limit?
    let now: Date
    var body: some View {
        let hasNow = entry.activeNow != nil || entry.topSessions.contains { $0.lastHour != nil }
        let live = entry.activeNow ?? entry.topSessions.filter { ($0.lastHour ?? 0) > 0 }
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: Metrics.columnGap) {
                if hasNow { UseList(lastHour: true, rows: useRows(live), width: Metrics.column, now: now) }
                UseList(lastHour: false, rows: useRows(entry.topSessions, preferLastHour: false),
                        width: hasNow ? Metrics.column : Metrics.inner, now: now)
            }
            if !entry.byThread.isEmpty { ThreadBar(threads: entry.byThread, meter: week?.used) }
            if !entry.bySource.isEmpty {
                Text(sourceLine(entry.bySource, meter: week?.used)).font(.system(size: 10, weight: .medium)).lineLimit(1)
                    .help("You: sessions you ran yourself. Helpers: agents those sessions started. Background: scheduled and headless runs. Shares of the week, scaled to add up to the meter.")
            }
        }
    }
}

/// A plain outlined button: black on white, filled while pressed.
struct OutlineButton: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 10.5, weight: .semibold))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .foregroundStyle(configuration.isPressed ? (scheme == .dark ? Color.black : Color.white) : Ink.ink)
            .background(RoundedRectangle(cornerRadius: 5).fill(configuration.isPressed ? Ink.ink : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Ink.ink, lineWidth: 1))
            .contentShape(Rectangle())
    }
}

/// The selected account, below the table: who it is, its week in words, why a check failed, and
/// (with a breakdown file) what is using it.
struct AccountDetail: View {
    let account: Account
    @ObservedObject var model: Model
    let now: Date
    let onOpen: () -> Void

    var body: some View {
        let reading = model.readings[account.id]
        let a = model.assessment(for: account, now: now)
        let split = model.breakdown(for: account)
        let running = model.running[account.id] != nil
        let sub = model.subtitle(account)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 7) {
                AccountIcon(account: account, size: 16)
                (Text(account.name).font(.system(size: 12.5, weight: .bold))
                 + Text(sub.isEmpty ? "" : "   " + sub).font(.system(size: 10.5, weight: .medium))
                 + Text(running ? "   app open" : "").font(.system(size: 10.5)))
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                if account.hasDesktopApp {
                    Button(running ? "Switch to its app" : "Open its app", action: onOpen).buttonStyle(OutlineButton())
                        .help(running ? "Bring this account's Claude app forward" : "Start this account's Claude app")
                }
            }
            if let line = summary(reading, a) {
                Text(line).font(.system(size: 10.5)).fixedSize(horizontal: false, vertical: true)
            }
            if let p = model.problems[account.id] {
                Text("⚠︎ " + p).font(.system(size: 10.5, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            }
            if let week = a?.week, let r = week.resetsAt,
               let points = model.history?.byName[account.name].flatMap({ weekHistory($0, reset: r) }) {
                HStack(spacing: 8) {
                    Text("Week so far").font(.system(size: 9.5, weight: .medium)).fixedSize()
                    HistoryLine(points: points, limit: week, now: now)
                }
            }
            if let split {
                if split.stale {
                    Text("The split is \(ageText(model.breakdown?.ageMinutes ?? 0).replacingOccurrences(of: " ago", with: " old")), so what is using this account isn't shown.")
                        .font(.system(size: 10.5)).fixedSize(horizontal: false, vertical: true)
                } else {
                    UsageColumns(entry: split.entry, week: a?.week, now: now).padding(.top, 2)
                }
            }
        }
        .frame(width: Metrics.inner, alignment: .leading)
    }

    /// The week in one sentence of facts: used, where it ends at this pace, the reset, the 5-hour limit, the reading's age.
    func summary(_ r: Reading?, _ a: Assessment?) -> String? {
        guard let r else { return nil }
        var parts: [String] = []
        if let a, let w = a.week {
            parts.append("Week \(percent(shown(w.left))) \(modeWord())")
            if let o = a.runOut {
                parts.append("runs out \(whenText(o, now: now))" + (w.resetsAt.map { ", " + earlyText(o, reset: $0) } ?? ""))
            } else if let p = a.projected, a.status != .out {
                parts.append("about \(Int(p.rounded()))% by the reset at this pace")
            }
            if let reset = w.resetsAt { parts.append("resets \(whenText(reset, now: now, approx: false))") }
            if let f = a.five {
                parts.append("5-hour \(percent(shown(f.left))) \(modeWord())" + (f.resetsAt.map { ", refills \(shortWhen($0, now: now, approx: false))" } ?? ""))
            }
        } else {
            parts.append("No weekly figure in this reading")
        }
        let source = r.source == .check ? "by its own check" : "from its usage file"
        parts.append("read \(ageText(r.ageMinutes)) \(source)")
        return parts.joined(separator: " · ")
    }
}

/// One account as one table row: icon, week bar, percent, status slot; under the bar, only when
/// there is something to say, one small line of facts. Clicking selects it.
struct TableRow: View {
    let account: Account
    @ObservedObject var model: Model
    let selected: Bool
    let showName: Bool
    let slotWidth: CGFloat
    let now: Date
    let onSelect: () -> Void
    @AppStorage("panel.fiveHour") private var showFiveHour = true
    @AppStorage("panel.resets") private var showResets = true
    @State private var hover = false

    var body: some View {
        let reading = model.readings[account.id]
        let problem = model.problems[account.id]
        let checking = model.checking.contains(account.id)
        let split = model.breakdown(for: account)
        let fresh = split.flatMap { $0.stale ? nil : $0.entry }
        let a = model.assessment(for: account, now: now)
        let facts = a.map { rowFacts($0, fable: fresh.map(fableInfo), ratePerHour: fresh?.ratePerHour, showFive: showFiveHour,
                                     showReset: showResets, extra: extraFacts(reading, split: split, problem: problem), now: now) } ?? []
        HStack(alignment: .center, spacing: 10) {
            AccountIcon(account: account)
                .overlay(alignment: .bottomTrailing) {
                    if checking { ProgressView().controlSize(.mini).scaleEffect(0.6).offset(x: 5, y: 5) }
                }
            VStack(alignment: .leading, spacing: 1) {
                if showName { Text(account.name).font(.system(size: 9.5, weight: .semibold)).lineLimit(1) }
                HStack(spacing: Metrics.gap) {
                    if let a, let w = a.week {
                        WeekBar(limit: w, parts: fresh.map(\.byModel), status: a.status, now: now)
                        Text(percent(shown(w.left)))
                            .font(.system(size: 17, weight: .bold)).monospacedDigit()
                            .foregroundStyle(Ink.status(a.status))
                            .lineLimit(1)
                            .frame(width: Metrics.pctWidth, alignment: .trailing)
                            .help("\(a.status.word): \(percent(shown(w.left))) of the week \(modeWord()).")
                        let slot = statusSlot(a, now: now)
                        Text(slot.text)
                            .font(Font(Metrics.slotFont).weight(Ink.weight(slot.tone)))
                            .foregroundStyle(Ink.tone(slot.tone))
                            .lineLimit(1)
                            .frame(width: slotWidth, alignment: .trailing)
                            .help(slot.help)
                    } else {
                        Text(reading != nil ? "No weekly figure in this reading"
                             : problem ?? (checking ? "Checking now…" : "No reading yet"))
                            .font(.system(size: 10.5, weight: .medium)).lineLimit(1)
                            .frame(maxWidth: .infinity, minHeight: 21, alignment: .leading)
                    }
                }
                if !facts.isEmpty { FactLine(facts: facts) }
            }
        }
        .padding(.leading, 10)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            Rectangle().fill(Ink.ink).frame(width: selected ? 3 : hover ? 1 : 0)
        }
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture(perform: onSelect)
        .help(helpText(reading))
    }

    /// Facts only this view knows: an old split, an old reading, a failed check.
    func extraFacts(_ r: Reading?, split: (entry: Breakdown, stale: Bool)?, problem: String?) -> [Fact] {
        var out: [Fact] = []
        if let split, split.stale {
            out.append(Fact(text: "split \(ageText(model.breakdown?.ageMinutes ?? 0).replacingOccurrences(of: " ago", with: " old"))", tone: .plain,
                            help: "The breakdown file hasn't been updated in over 45 minutes, so its model split and what's using it aren't shown."))
        }
        if let r, r.ageMinutes >= 20 {
            let old = ageText(r.ageMinutes).replacingOccurrences(of: " ago", with: " old")
            out.append(Fact(text: "reading \(old)", tone: .strong, help: "This reading is \(old), so it may be out of date. ↻ at the top checks now."))
        }
        if let problem, r != nil {
            out.append(Fact(text: "⚠︎ check failed", tone: .strong, help: problem))
        }
        return out
    }

    func helpText(_ r: Reading?) -> String {
        var parts = [account.name]
        let sub = model.subtitle(account)
        if !sub.isEmpty { parts.append(sub) }
        parts.append(selected ? "Click to close its details" : "Click for its details")
        if let r {
            switch r.source {
            case .check: parts.append("Read by this app's own Claude Code check, \(ageText(r.ageMinutes))")
            case .file(let p): parts.append("Read from \(p.replacingOccurrences(of: home, with: "~")), \(ageText(r.ageMinutes))")
            }
        }
        return parts.joined(separator: "\n")
    }
}

/// Accounts with no reading, folded into one quiet line that opens to say why each has none.
struct NoReadingList: View {
    let list: [Account]
    @ObservedObject var model: Model
    let forceOpen: Bool?
    @AppStorage("panel.noReading.open") private var open = false
    var body: some View {
        let isOpen = forceOpen ?? open
        VStack(alignment: .leading, spacing: 5) {
            Button { open.toggle() } label: {
                HStack(spacing: 5) {
                    Text(list.count == 1 ? "1 more account: no reading yet" : "\(list.count) more accounts: no reading yet")
                        .font(.system(size: 10.5, weight: .medium))
                    Image(systemName: isOpen ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold))
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isOpen ? "Hide them" : "Show which, and why")
            if isOpen {
                ForEach(list) { a in
                    HStack(alignment: .center, spacing: 8) {
                        AccountIcon(account: a, size: 14)
                        Text(a.name).font(.system(size: 10.5, weight: .semibold)).fixedSize()
                        Text(reason(a)).font(.system(size: 10.5)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(.leading, 10)
    }

    func reason(_ a: Account) -> String {
        if let p = model.problems[a.id] { return "⚠︎ " + p }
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
                Capsule().fill(on ? Ink.ink : Color.clear)
                Capsule().strokeBorder(Ink.ink, lineWidth: 1.25)
                Circle().fill(on ? Color(nsColor: .textBackgroundColor) : Ink.ink).frame(width: 12, height: 12).padding(3)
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
    let list: [Account]
    @AppStorage("title.metric") private var metric = "now"
    @AppStorage("title.style") private var style = "icons"
    @AppStorage("title.warn") private var warnMark = true
    @AppStorage("display.mode") private var displayMode = "used"
    @AppStorage("panel.fiveHour") private var showFiveHour = true
    @AppStorage("panel.resets") private var showResets = true
    @AppStorage("panel.names") private var showNames = false
    @AppStorage("notify.resets") private var notifyResets = true
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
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
                ForEach(list) { a in row(a.name) { StoredToggle(a) } }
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
                        Text(list.map(\.glyph).joined(separator: " ")).tag("icons")
                        Text(list.map(\.letter).joined(separator: " ")).tag("letters")
                        Text("None").tag("none")
                    }
                    .fixedSize()   // a pop-up, not segments: six accounts' marks don't fit as segments
                }
                row("Warning mark") { Toggle("", isOn: $warnMark) }
                note("“Tightest limit” is whichever of the weekly and 5-hour limits is closer to running out. The warning mark (⚠︎) shows when an account will run out before it resets, or a Fable allowance stops within 6 hours.")
            }
            section("Panel") {
                row("Show account names") { Toggle("", isOn: $showNames) }
                row("5-hour limit") { Toggle("", isOn: $showFiveHour) }
                row("Reset times") { Toggle("", isOn: $showResets) }
                note("Names show as small text over each bar; hover an icon for its name either way.")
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
                Button("Quit Claude Usage Bar") { NSApp.terminate(nil) }.buttonStyle(OutlineButton())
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
        VStack(alignment: .leading, spacing: 7) {
            Text(title.uppercased()).font(.system(size: 10, weight: .bold))
            content()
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
On each bar, solid is used so far, the outline is where the week ends at this pace, the upright tick is today and the right-hand end is the reset.
Click a row for its details. Fable has its own smaller allowance inside the week, and the model colours and everything about sessions are estimates from Claude Code's logs; the bar's length is Claude's own meter.
"""

/// Heights the panel measures of itself, so the detail can be capped to what the screen has room for.
struct HeightKey: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) { value.merge(nextValue()) { $1 } }
}
extension View {
    func reportHeight(_ key: String) -> some View {
        background(GeometryReader { g in Color.clear.preference(key: HeightKey.self, value: [key: g.size.height]) })
    }
}

/// The widest status-slot text among these accounts, so the column fits all of them and no more.
func slotColumnWidth(_ texts: [String]) -> CGFloat { max(24, texts.map { textWidth($0, Metrics.slotFont) }.max() ?? 0) }

/// The most the detail region may take: the panel stays within `Metrics.maxShare` of the screen.
func detailCap(screen: CGFloat, top: CGFloat, foot: CGFloat) -> CGFloat {
    max(140, screen * Metrics.maxShare - 2 * Metrics.pad - top - foot - 3 * Metrics.stack - 1)
}

struct PanelView: View {
    @ObservedObject var model: Model
    let list: [Account]
    @AppStorage("panel.names") private var showNames = false
    @AppStorage("display.mode") private var displayMode = "used"
    @Environment(\.colorScheme) private var scheme
    @State private var showSettings: Bool
    @State private var selected: String?
    @State private var heights: [String: CGFloat] = [:]
    let forceNames: Bool?
    let forceNoReadingOpen: Bool?
    let screenHeight: CGFloat?
    let now: Date?
    let onOpen: (Account) -> Void

    init(model: Model, list: [Account] = accounts, showSettings: Bool = false, select: String? = nil, forceNames: Bool? = nil,
         forceNoReadingOpen: Bool? = nil, screenHeight: CGFloat? = nil, now: Date? = nil, onOpen: @escaping (Account) -> Void) {
        self.model = model
        self.list = list
        self.forceNames = forceNames
        self.forceNoReadingOpen = forceNoReadingOpen
        self.screenHeight = screenHeight
        self.now = now
        self.onOpen = onOpen
        _showSettings = State(initialValue: showSettings)
        _selected = State(initialValue: select)
    }

    /// Model families drawn in any account's bar, for the foot line.
    var legendFamilies: [String] {
        var found: [String] = []
        for a in list {
            guard let s = model.breakdown(for: a), !s.stale, model.readings[a.id]?.week != nil else { continue }
            for p in s.entry.byModel where p.points > 0 && !found.contains(p.family) { found.append(p.family) }
        }
        return found
    }

    var body: some View {
        let now = self.now ?? Date()
        let anyReading = !model.readings.isEmpty
        // Accounts with no reading fold into one line, once at least one account has a reading.
        let quiet = anyReading ? list.filter { model.readings[$0.id] == nil } : []
        let rows = list.filter { a in !quiet.contains { $0.id == a.id } }
        let slotW = slotColumnWidth(rows.compactMap { a in model.assessment(for: a, now: now).flatMap { $0.week != nil ? statusSlot($0, now: now).text : nil } })
        let chosen = showSettings ? nil : rows.first { $0.id == selected }
        let cap = detailCap(screen: screenHeight ?? NSScreen.main?.visibleFrame.height ?? 900,
                            top: heights["top"] ?? 0, foot: heights["foot"] ?? 0)
        VStack(alignment: .leading, spacing: Metrics.stack) {
            VStack(alignment: .leading, spacing: 8) {
                header
                if showSettings {
                    SettingsPanel(list: list)
                } else {
                    if let problem = configProblem {
                        Text("⚠︎ " + problem).font(.system(size: 11, weight: .semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { i, a in
                            if i > 0, rows[i - 1].panelSection != a.panelSection { Spacer().frame(height: 7) }
                            TableRow(account: a, model: model, selected: chosen?.id == a.id, showName: forceNames ?? showNames,
                                     slotWidth: slotW, now: now) {
                                selected = selected == a.id ? nil : a.id
                            }
                        }
                    }
                    if !quiet.isEmpty {
                        NoReadingList(list: quiet, model: model, forceOpen: forceNoReadingOpen).padding(.top, 2)
                    }
                }
            }
            .reportHeight("top")
            if let chosen {
                Rectangle().fill(Ink.ink).frame(height: 1)
                let detail = AccountDetail(account: chosen, model: model, now: now) { onOpen(chosen) }.reportHeight("detail")
                if (heights["detail"] ?? 0) > cap {
                    ScrollView(.vertical) { detail }.frame(height: cap)
                } else {
                    detail
                }
            }
            if anyReading && !showSettings {
                foot.reportHeight("foot")
            }
        }
        .padding(Metrics.pad)
        .frame(width: Metrics.panelWidth, alignment: .leading)
        .foregroundStyle(Ink.ink)
        .background(scheme == .dark ? Color.black : Color.white)
        .onPreferenceChange(HeightKey.self) { heights.merge($0) { $1 } }
    }

    var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(showSettings ? "Settings" : "Claude usage").font(.system(size: 13, weight: .bold))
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
                    Button { model.loadFiles(); model.check(list) } label: { Image(systemName: "arrow.clockwise") }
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
        .foregroundStyle(Ink.ink)
    }

    /// One line of small print in place of a legend.
    var foot: some View {
        let families = legendFamilies
        var t = Text("solid used · outline at this pace · tick today")
        if !families.isEmpty {
            for f in families { t = t + Text("  ●").foregroundStyle(modelColor(f)) + Text(" " + modelName(f)) }
            t = t + Text(" · estimated from logs")
        }
        return t.font(.system(size: 9, weight: .medium)).lineLimit(1).padding(.leading, 10)
            .help("Each bar is the whole week up to its reset: solid is used so far, the outline is where the week ends at this pace, the upright tick is today."
                  + (families.isEmpty ? "" : " The colours split what's used by model, estimated from Claude Code's logs; the bar's length is Claude's own meter."))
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

/// Renders a panel view offscreen and returns it with its height. The panel measures itself to cap
/// its detail, which takes a few layout passes to settle.
func renderPanel(_ root: some View, scheme: ColorScheme) -> (rep: NSBitmapImageRep?, height: CGFloat) {
    let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    let view = NSHostingView(rootView: root.background(scheme == .dark ? Color.black : Color.white).environment(\.colorScheme, scheme))
    view.appearance = appearance
    view.frame = NSRect(origin: .zero, size: view.fittingSize)
    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.appearance = appearance
    window.contentView = view
    for _ in 0..<6 {
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        let size = view.fittingSize
        if size != view.frame.size { window.setContentSize(size); view.frame = NSRect(origin: .zero, size: size) }
    }
    view.layoutSubtreeIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return (nil, view.bounds.height) }
    view.cacheDisplay(in: view.bounds, to: rep)
    return (rep, view.bounds.height)
}

/// Fetches live numbers, then renders the panel and settings, dark and light, to PNGs. With
/// `--config <file>` it renders that file's accounts from their usage_file readings only: no Claude
/// Code check and no network, so fixture files can be rendered safely. Besides the closed table it
/// renders the table with each account's details open (open-N-*.png), the names shown, and the
/// no-reading line open, and prints each shot's height against the cap for a `--screen-height`
/// tall screen (900 if not given).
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
    let screen = argValue("--screen-height").flatMap { Double($0) }.map { CGFloat($0) } ?? 900
    let shotNow = Date()   // one clock for every shot, so light and dark say the same times
    var views: [(name: String, settings: Bool, select: String?, names: Bool?, noReading: Bool?)] =
        [("panel", false, nil, false, false), ("settings", true, nil, nil, nil), ("panel-names", false, nil, true, false)]
    if accounts.contains(where: { model.readings[$0.id] == nil }) { views.append(("panel-noreading-open", false, nil, false, true)) }
    for (i, a) in accounts.enumerated() where model.readings[a.id] != nil {
        views.append(("open-\(i + 1)", false, a.id, false, false))
    }
    print("cap: the panel stays under \(Int(screen * Metrics.maxShare))pt (\(Int(Metrics.maxShare * 100))% of a \(Int(screen))pt screen)")
    for scheme in [ColorScheme.dark, .light] {
        let look = scheme == .dark ? "dark" : "light"
        for v in views {
            let (rep, height) = renderPanel(PanelView(model: model, showSettings: v.settings, select: v.select, forceNames: v.names,
                                                      forceNoReadingOpen: v.noReading, screenHeight: screen, now: shotNow) { _ in },
                                            scheme: scheme)
            try? rep?.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(v.name)-\(look).png"))
            if scheme == .light { print("height \(v.name): \(Int(height.rounded()))pt\(height > screen * Metrics.maxShare && !v.settings ? "  OVER THE CAP" : "")") }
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

    // plan_ends: shown with a note through its last day, left out from the next, a bad date keeps the row.
    do {
        let cal = Calendar.current
        let day = cal.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 12))!
        expect("plan_ends: shown on its last day", planEndState("2026-12-19", now: day)?.show == true)
        expect("plan_ends: shown at 23:59 on its last day",
               planEndState("2026-12-19", now: cal.date(bySettingHour: 23, minute: 59, second: 0, of: day)!)?.show == true)
        expect("plan_ends: gone the day after", planEndState("2026-12-18", now: day)?.show == false)
        expect("plan_ends: note names the day", planEndState("2026-12-20", now: day)?.note == "Cancelled · plan ends Sun 20 Dec")
        expect("plan_ends: bad dates are nil", ["", "2026-13-01", "19 Dec", "2026-12-1", "2026-02-30"].allSatisfy { planEndState($0, now: day) == nil })
        let tmp = NSTemporaryDirectory() + "cub-plan-\(getpid()).json"
        try? """
        {"accounts":[{"name":"Live"},{"name":"Ending","subtitle":"x","plan_ends":"2026-12-20"},
                     {"name":"Gone","plan_ends":"2026-12-01"},{"name":"Typo","plan_ends":"next week"}]}
        """.write(toFile: tmp, atomically: true, encoding: .utf8)
        let (list, note) = loadAccounts(tmp, now: day)
        try? FileManager.default.removeItem(atPath: tmp)
        expect("plan_ends: ended row left out, others kept in order", list.map(\.name) == ["Live", "Ending", "Typo"])
        expect("plan_ends: ids keep file position", list.map(\.id) == ["0", "1", "3"])
        expect("plan_ends: ending row's subtitle replaced", list[1].subtitle.hasPrefix("Cancelled"))
        expect("plan_ends: typo reported", note?.contains("Typo") == true)
    }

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
    let bd = readBreakdownFile(file("bd.json", #"{"generated_at": 1893800000, "accounts": [{"name": "Side Project", "week_pct": 46, "by_model": {"sonnet": 6.3, "Fable": 17.3, "mystery": 1, "haiku": 0}, "by_source": {"desktop": 20, "fleet": 3}, "fable_points": 17.3, "fable_cap": 50, "fable_cap_eta": null, "full_eta": 1893900000, "top_sessions": [{"title": "Draft report", "points": 4.3, "model": "Fable"}, {"title": "", "points": 1}, {"title": "no points"}]}, {"week_pct": 3}]}"#))
    expect("breakdown: read, nameless entry skipped", bd?.accounts.count == 1 && bd?.generatedAt == Date(timeIntervalSince1970: 1893800000))
    expect("breakdown: name matched ignoring case and spaces", bd?.entry(for: " side project") != nil && bd?.entry(for: "Work") == nil)
    let e = bd?.entry(for: "Side Project")
    expect("breakdown: models in family order, others after", e?.byModel.map(\.family) == ["fable", "sonnet", "haiku", "mystery"])
    expect("breakdown: null eta absent, full eta read", e?.fableCapEta == nil && e?.fullEta == Date(timeIntervalSince1970: 1893900000))
    expect("breakdown: sessions without points dropped, empty title named",
           e?.topSessions.map(\.title) == ["Draft report", "Untitled session"] && e?.topSessions.first?.model == "fable")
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
        let v = NSHostingView(rootView: VStack(spacing: 10) {
                TableRow(account: acct, model: m, selected: true, showName: false, slotWidth: 80, now: drawNow) {}
                AccountDetail(account: acct, model: m, now: drawNow) {}
            }
            .frame(width: Metrics.inner).background(Color.white).environment(\.colorScheme, .light))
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
    expect("status: a busy 5-hour window leaves the week on track (only its fact is bold)", status(read(20, five: 85)) == .onTrack)
    // The big percent: black unless the week itself runs out early or is tight, red when out.
    let lowWeek = Reading(weekUsed: 3, weekResets: now.addingTimeInterval(6.5 * 86400), fiveUsed: nil, fiveResets: nil,
                          takenAt: now.addingTimeInterval(-36 * 60))
    let fableTue = FableInfo(usedPct: 60, stopsAt: now.addingTimeInterval(2 * 86400))
    expect("percent colour: an old reading whose week lasts is black", Ink.status(assess(lowWeek, fable: nil, fiveHour: true, now: now).status) == Ink.ink)
    expect("percent colour: Fable running out early while the week lasts is black",
           Ink.status(assess(read(20), fable: fableTue, fiveHour: true, now: now).status) == Ink.ink)
    expect("percent colour: old reading and Fable running out, week lasts, is black",
           Ink.status(assess(lowWeek, fable: fableTue, fiveHour: true, now: now).status) == Ink.ink)
    expect("percent colour: a tight week is black (the warning colour is only for running out early)",
           Ink.status(assess(read(46), fable: nil, fiveHour: true, now: now).status) == Ink.ink
           && Ink.status(assess(read(51), fable: nil, fiveHour: true, now: now).status) == Ink.ink)
    expect("colour: the warning colour marks exactly the weeks that run out early, from 0 to 100% used",
           stride(from: 0.0, through: 100, by: 0.5).allSatisfy { u in
               let a = assess(read(u), fable: nil, fiveHour: true, now: now)
               return (Ink.status(a.status) == Ink.warn) == (a.status == .runsOutEarly)
                   && (statusSlot(a, now: now, cal: cal).tone == .warn) == (a.status == .runsOutEarly)
           })
    expect("percent colour: the week running out early is orange, used up is red",
           Ink.status(assess(read(60), fable: nil, fiveHour: true, now: now).status) == Ink.warn
           && Ink.status(assess(read(100), fable: nil, fiveHour: true, now: now).status) == Ink.out)
    expect("status: too early in the week to say is on track", status(read(4, resetIn: weekWindow * 0.98)) == .onTrack)
    expect("warning mark: runs out early, or Fable stops within 6 hours",
           needsWarning(assess(read(60), fable: nil, fiveHour: true, now: now), now: now)
           && needsWarning(assess(read(20), fable: FableInfo(usedPct: 90, stopsAt: now.addingTimeInterval(5 * 3600)), fiveHour: true, now: now), now: now)
           && !needsWarning(assess(read(20), fable: FableInfo(usedPct: 80, stopsAt: now.addingTimeInterval(8 * 3600)), fiveHour: true, now: now), now: now)
           && !needsWarning(assess(read(46), fable: nil, fiveHour: true, now: now), now: now))

    func slot(_ r: Reading) -> Fact { statusSlot(assess(r, fable: nil, fiveHour: true, now: now), now: now, cal: cal) }
    func facts(_ r: Reading, fable: FableInfo? = nil, rate: Double? = nil, five: Bool = true, reset: Bool = true) -> [Fact] {
        rowFacts(assess(r, fable: fable, fiveHour: true, now: now), fable: fable, ratePerHour: rate, showFive: five, showReset: reset,
                 now: now, cal: cal)
    }
    let early = slot(read(60))   // runs out 56 hours from now: Tuesday 10pm; resets Thursday 2am
    expect("slot: running out early says when, in the warning colour", early.text == "out Tue 10pm" && early.tone == .warn)
    expect("slot: its hover says how early and when it resets", !early.help.contains("1 day early")
           && early.help.contains("28 hours early") && early.help.contains("Thursday at 2am"))
    expect("slot: a week that lasts is a quiet ok", slot(read(20)).text == "ok" && slot(read(20)).tone == .quiet)
    expect("slot: tight, running out within 6 hours of the reset, says when in black",
           slot(read(51)).text.hasPrefix("out ") && slot(read(51)).tone == .strong)
    expect("slot: heading for 92% says tight, in black", slot(read(46)).text == "tight" && slot(read(46)).tone == .strong)
    expect("slot: a used-up week says when it's back, in red", slot(read(100)).text == "out till Thu 2am" && slot(read(100)).tone == .out)
    expect("slot: a used-up 5-hour limit says when it's back", slot(read(30, five: 100)).text == "out till today 4pm")
    expect("second line: a week that lasts, with nothing else to say, has none", facts(read(20)).isEmpty && facts(read(46)).isEmpty)
    expect("second line: a week that runs out early names the reset", facts(read(60)).map(\.text) == ["resets Thu 2am"])
    expect("second line: a used-up week names no reset (its slot does)", facts(read(100)).isEmpty)
    expect("second line: Fable's allowance as a percent, with Fable's dot",
           facts(read(20), fable: FableInfo(usedPct: 70, stopsAt: nil)).map(\.text) == ["Fable 70%", "resets Thu 2am"]
           && facts(read(20), fable: FableInfo(usedPct: 70, stopsAt: nil)).first?.dot == "fable")
    let full = facts(read(60), fable: FableInfo(usedPct: 95, stopsAt: at(6, 19, 10)), rate: 6.7, five: true)
    expect("second line: Fable out first, then the rate and the reset, one line",
           full.map(\.text).joined(separator: " · ") == "Fable out tonight 7:15pm · 6.7%/h · resets Thu 2am")
    expect("second line: the 5-hour limit once half used, bold from 80, gone when hidden",
           facts(read(20, five: 30)).isEmpty && facts(read(20, five: 55)).first?.text == "5h 55%"
           && facts(read(20, five: 55)).first?.tone == .plain && facts(read(20, five: 85)).first?.tone == .strong
           && facts(read(20, five: 85), five: false).isEmpty)
    expect("second line: Fable within 6 hours is bold, not a new colour",
           facts(read(20), fable: FableInfo(usedPct: 95, stopsAt: now.addingTimeInterval(5 * 3600))).first?.tone == .strong)
    expect("second line: the rate now, when the file has it", facts(read(20), rate: 3.14).first?.text == "3.1%/h")
    expect("second line: reset times off leaves the reset out", facts(read(60), reset: false).isEmpty)
    expect("fable: allowance used, from the breakdown", fableInfo(Breakdown(name: "x", weekPct: nil, byModel: [], bySource: [:], fablePoints: 35,
           fableCap: 50, fableCapEta: nil, fullEta: nil, topSessions: [])).usedPct == 70)

    func s(_ t: String, _ p: Double, _ m: String = "fable", last: Double? = nil) -> SessionUse { SessionUse(title: t, points: p, model: m, lastHour: last) }
    let grouped = useRows([s("Draft report", 6.8), s("fleet: run-1", 1.0, "sonnet"), s("fleet: run-2", 0.7, "sonnet"), s("Inbox", 3.0, "haiku")])
    expect("rows: background runs fold into one row", grouped.map(\.title) == ["Draft report", "Inbox", "Background work"]
           && grouped.last?.runs.count == 2 && abs((grouped.last?.points ?? 0) - 1.7) < 0.001 && grouped.last?.model == "sonnet")
    let many = useRows((1...8).map { s("Fleet: run-\($0)", 1.5) } + [s("Draft report", 6.8)])
    expect("rows: eight background runs outweigh one session", many.first?.title == "Background work" && many.first?.runs.count == 8)
    expect("rows: only a leading fleet: is background, any case, spaces trimmed",
           useRows([s(" FLEET: a", 1), s("Fix fleet: bug", 2)]).map(\.title) == ["Fix fleet: bug", "Background work"]
           && backgroundTitle(s(" FLEET: a", 1)) == "a")
    let byLast = useRows([s("Big", 9), s("Active", 1, last: 0.6), s("fleet: x", 2, last: 0.2)])
    expect("rows: with last-hour figures, what's active now comes first", byLast.map(\.title) == ["Active", "Background work", "Big"])
    expect("rows: without them, the week so far decides", useRows([s("Small", 1), s("Big", 9)]).map(\.title) == ["Big", "Small"])
    expect("rows: at most five", useRows((1...9).map { s("r\($0)", Double($0)) }).count == 5)
    // The widest figures a row can carry (a big conversation, a cold cache, a rate), as the list itself formats them.
    let busy = UseRow(title: "x", points: 8.8, model: "fable", lastHour: 8.8, contextTokens: 824_000, cacheExpiresAt: now.addingTimeInterval(-60))
    let busyCells = UseList(lastHour: true, rows: [busy], width: Metrics.column, now: now).cells(busy)
    let figureWidths = [busyCells.size ?? "", busyCells.cache?.text ?? "", busyCells.pct].map { textWidth($0, useFigureFont) }
    let room = useTitleRoom(width: Metrics.column, figureWidths: figureWidths)
    let titles = ["Quarterly planning and budget review", "Refactor the onboarding flow", "Research vector databases for search",
                  "Weekly Ops Review Meeting Notes", "Draft the investor update"]
    expect("rows: beside the widest figures, a title shows at least 24 characters before it is cut (room \(Int(room))pt)",
           figureWidths.allSatisfy { $0 > 0 } && titles.allSatisfy { textWidth(String($0.prefix(24)) + "…", useTitleFont) <= room })
    let dupRows = useRows([s("Docs review", 7, "sonnet"), s("Docs review", 5), s("Draft report", 4), s("fleet: a", 1), s("fleet: b", 1)])
    expect("rows: colliding titles are found, groups aside", collidingTitles(dupRows) == ["Docs review"]
           && collidingTitles(useRows([s("A", 1), s("B", 2)])).isEmpty)
    expect("source split: scaled to the meter, in whole percents", sourceLine(["desktop": 34, "subagents": 11, "fleet": 12], meter: 55)
           == "you 33% · helpers 11% · background 11%")
    let shares = scaledShares([34, 11, 12], to: 55), shares2 = scaledShares([2.2, 1.1, 0.4], to: 3.4)
    expect("source split: the shares add up to the headline", abs(shares.reduce(0, +) - 55) <= 1 && abs(shares2.reduce(0, +) - 3) <= 1)
    expect("source split: without a meter, its own total", sourceLine(["desktop": 2, "subagents": 1]) == "you 2% · helpers 1%")
    let five5 = threadRows([("a", 21), ("b", 12), ("c", 9), ("d", 6), ("e", 4)])
    expect("threads: past four, the top three and other", five5.map(\.name) == ["a", "b", "c", "other"] && five5.last?.points == 10)
    expect("threads: four or fewer, all of them, largest first", threadRows([("x", 1), ("y", 5)]).map(\.name) == ["y", "x"])
    expect("cache: 23 minutes left is 23m, in black", cacheTag(expires: now.addingTimeInterval(23 * 60 + 20), cold: 0.4, now: now)?.text == "23m"
           && cacheTag(expires: now.addingTimeInterval(23 * 60 + 20), cold: 0.4, now: now)?.tone == .plain)
    expect("cache: under a minute still says 1m", cacheTag(expires: now.addingTimeInterval(20), cold: nil, now: now)?.text == "1m")
    expect("cache: expired says cold in the warning colour, the restart cost on hover",
           cacheTag(expires: now.addingTimeInterval(-60), cold: 0.4, now: now)?.text == "cold"
           && cacheTag(expires: now.addingTimeInterval(-60), cold: 0.4, now: now)?.tone == .warn
           && cacheTag(expires: now.addingTimeInterval(-60), cold: 0.4, now: now)?.help.contains("0.4%") == true)
    expect("cache: no field, no mark", cacheTag(expires: nil, cold: 0.4, now: now) == nil)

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

    // The layout itself, drawn: six made-up accounts, one line each (a second only with something to
    // say), a black bar where there is no model split, and detail that never takes the panel past the cap.
    let ln = Date()
    let six = ["Alder", "Birch", "Cedar", "Dogwood", "Elm", "Fir"].enumerated().map { i, n in
        Account(id: "L\(i)", name: n, subtitle: "", glyph: "", symbol: "circle.fill", tint: .blue, letter: "", configDir: nil,
                tokenFile: nil, desktopProfile: nil, hasDesktopApp: false)
    }
    let lm = Model()
    for (i, u) in [70.0, 22, 100, 35, 30, 12].enumerated() {
        lm.readings["L\(i)"] = Reading(weekUsed: u, weekResets: ln.addingTimeInterval(2.5 * 86400), fiveUsed: i == 4 ? 62 : nil,
                                       fiveResets: ln.addingTimeInterval(2 * 3600), takenAt: ln)
    }
    var longSessions: [SessionUse] = []
    for i in 1...7 {
        let model = i % 2 == 0 ? "opus" : "fable"
        longSessions.append(SessionUse(title: "A long session title for the layout check number \(i)", points: Double(10 - i), model: model,
                                       lastHour: 0.3 * Double(i), contextTokens: 400_000, lastCallAt: ln, cacheExpiresAt: ln.addingTimeInterval(1800)))
    }
    for i in 1...8 { longSessions.append(SessionUse(title: "fleet: run \(i)", points: 1, model: "sonnet", lastHour: 0.1)) }
    lm.breakdown = BreakdownFile(generatedAt: ln, accounts: [
        Breakdown(name: "Alder", weekPct: 70, byModel: [("fable", 40), ("opus", 20), ("sonnet", 10)], bySource: ["desktop": 50, "subagents": 12, "fleet": 8],
                  fablePoints: 40, fableCap: 50, fableCapEta: ln.addingTimeInterval(5 * 3600), fullEta: nil, topSessions: longSessions,
                  ratePerHour: 6.7, byThread: [("Onboarding", 30), ("Data pipeline", 20), ("Reports", 10), ("Misc", 6), ("Other bits", 4)],
                  activeNow: longSessions)])
    func panelHeight(select: String?, screen: CGFloat) -> CGFloat {
        renderPanel(PanelView(model: lm, list: six, select: select, forceNames: false, forceNoReadingOpen: false, screenHeight: screen, now: ln) { _ in },
                    scheme: .light).height
    }
    func rowHeight(_ i: Int) -> CGFloat {
        renderPanel(TableRow(account: six[i], model: lm, selected: false, showName: false, slotWidth: 90, now: ln) {}.frame(width: Metrics.inner),
                    scheme: .light).height
    }
    let plainRow = rowHeight(1), busyRow = rowHeight(0)
    expect("layout: an account with nothing more to say is one line (\(Int(plainRow))pt)", plainRow <= 28)
    expect("layout: an account with facts adds one small line, no more (\(Int(busyRow))pt)", busyRow > plainRow && busyRow <= 44)
    let closed = panelHeight(select: nil, screen: 900), opened = panelHeight(select: "L0", screen: 900), short = panelHeight(select: "L0", screen: 600)
    expect("layout: six accounts closed fit in about twelve lines (\(Int(closed))pt)", closed <= 300)
    expect("layout: one open stays under 80% of a 900pt screen (\(Int(opened))pt)", opened > closed && opened <= 900 * 0.8)
    expect("layout: on a 600pt screen the detail scrolls, keeping the panel to 80% (\(Int(short))pt)", short <= 600 * 0.8 + 1)
    func pixel(_ rep: NSBitmapImageRep?, _ x: CGFloat, _ y: CGFloat, width: CGFloat) -> Double? {
        guard let rep, let c = rep.colorAt(x: Int(x * CGFloat(rep.pixelsWide) / width), y: Int(y * CGFloat(rep.pixelsWide) / width))?
            .usingColorSpace(.sRGB) else { return nil }
        return Double(c.redComponent + c.greenComponent + c.blueComponent) / 3
    }
    let bar = { (s: ColorScheme) in renderPanel(WeekBar(limit: Limit(left: 50, resetsAt: ln.addingTimeInterval(half)), parts: nil, status: .onTrack, now: ln)
        .frame(width: 200), scheme: s).rep }
    // Sampled off the bar's centre line, where the week's hairline runs under the fill.
    let lightFill = pixel(bar(.light), 40, 4.5, width: 200), darkFill = pixel(bar(.dark), 40, 4.5, width: 200)
    expect("bar: no model split is solid black in light and white in dark, never grey",
           (lightFill ?? 1) < 0.08 && (darkFill ?? 0) > 0.92)
    expect("colour: a model the panel doesn't know is not grey", modelColor("mystery") != .gray && modelColor("mystery") != Ink.warn)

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
