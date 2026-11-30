import AppKit
import Foundation
import Network

func labProbe(_ rawURL: String, expected: String) -> String? {
    guard let parts = URLComponents(string: rawURL), parts.scheme == "http",
          parts.host == "127.0.0.1", let port = parts.port, (1...65535).contains(port),
          parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
          !expected.isEmpty, let url = parts.url else { return nil }
    let process = Process(); let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    process.arguments = ["-q", "-fsS", "--noproxy", "*", "--proto", "=http", "--max-filesize", "1024", "--max-time", "3", "--write-out", "\n%{http_code}", "--", url.absoluteString]
    process.standardOutput = output; process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, data.suffix(4) == Data("\n200".utf8),
              let d = try JSONSerialization.jsonObject(with: Data(data.dropLast(4))) as? [String: String],
              let route = d["route"], !route.isEmpty else { return "unknown" }
        return route == expected ? "matched" : "mismatch"
    } catch { return "unknown" }
}

// MARK: hachi status --json (read-only; reads a local record file, never touches network or system settings)
let statusHelp = """
用法：Hachi status --json
只读，不修改任何设置：不改网络、路由、DNS、代理、防火墙或系统设置，不联网，不发送任何数据。
在标准输出打印一份 JSON：schema, status, checked_at, checks, successes, observed_prefix, recorded_prefix, needs_cloud_check。
status：ok / attention / unverified / setup_incomplete / stale。地址只保留前三段（IPv6 为前 48 位）。
退出码：0 正常，1 需要留意，2 无法确认或未完成设置。
ok 只表示 24 小时内最近一次预检自身前后一致（比到前三段 / 前 48 位），不代表当前出口，也不代表账号或平台资格。
记录文件：~/Library/Application Support/Hachi/egress-record.json，可用环境变量 HACHI_STATUS_RECORD 指向别的文件。
"""
let statusStaleAfter: TimeInterval = 24 * 3600
let statusClockSkew: TimeInterval = 300

struct EgressRecord: Decodable {
    let checked_at: String?
    let checks: Int?
    let successes: Int?
    let observed_ip: String?
    let recorded_prefix: String?
}

/// First three dotted segments of an IPv4 address (also accepts "a.b.c", "a.b.c.d", "a.b.c.d/n"), or the first 48 bits of
/// an IPv6 address. Returns nil when the text is neither. The full address never leaves this function.
func addressPrefix(_ raw: String?) -> String? {
    guard var text = raw?.trimmingCharacters(in: .whitespaces), !text.isEmpty, text.count <= 64 else { return nil }
    var maskBits: Int?
    if let slash = text.firstIndex(of: "/") {
        // A mask wider than the compared prefix (e.g. /8) cannot be cut to /24 or /48 without inventing segments.
        guard let bits = Int(text[text.index(after: slash)...]), bits >= (text.contains(":") ? 48 : 24),
              bits <= (text.contains(":") ? 128 : 32) else { return nil }
        maskBits = bits
        text = String(text[..<slash])
    }
    if text.contains(":") {
        var addr = in6_addr()
        guard inet_pton(AF_INET6, text, &addr) == 1 else { return nil }
        let b = withUnsafeBytes(of: &addr) { Array($0) }
        // An IPv4-mapped address (RFC 4291: ten zero bytes, two 0xff bytes, then the IPv4 address) is an IPv4 exit: use its IPv4 prefix. Anything else in ::/48 (::, ::1, IPv4-compatible)
        // is not a public exit address, so it is invalid rather than a prefix that would compare equal to all the others.
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff {
            if let bits = maskBits, bits - 96 < 24 { return nil }  // the mask applies to the IPv4 part: same /24 rule
            return "\(b[12]).\(b[13]).\(b[14])"
        }
        if b[0..<6].allSatisfy({ $0 == 0 }) { return nil }
        return (0..<3).map { String(format: "%x", Int(b[$0 * 2]) << 8 | Int(b[$0 * 2 + 1])) }.joined(separator: ":") + "::/48"
    }
    let parts = text.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 3 || parts.count == 4 else { return nil }
    // Validate every segment that is present (including a fourth one) before cutting to three.
    let nums = parts.map { $0.count <= 3 && $0.allSatisfy { $0.isASCII && $0.isNumber } ? Int($0) : nil }
    guard nums.allSatisfy({ $0 != nil && $0! <= 255 }) else { return nil }
    return nums.prefix(3).map { String($0!) }.joined(separator: ".")
}

/// Pure evaluation: "cannot confirm" wins, so `ok` is only returned when every input is present, valid, fresh,
/// stable (every check succeeded) and the observed prefix equals the recorded one.
/// The record file keeps one entry per provider (`{"providers": {"claude": {...}, "codex": {...}}}`), so checking one
/// provider never overwrites another's result. Overall status is the most urgent one: attention, then cannot confirm
/// (unverified, stale, setup_incomplete), then ok, so `ok` needs every recorded provider to be ok.
/// A flat single record (no `providers` key) is still read as one entry.
let statusRank = ["attention": 0, "unverified": 1, "stale": 2, "setup_incomplete": 3, "ok": 4]

func egressStatus(record data: Data?, now: Date) -> (json: [String: Any], code: Int32) {
    guard let data = data, let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let providers = top["providers"] as? [String: Any] else { return egressStatusOne(record: data, now: now) }
    var picked: (json: [String: Any], code: Int32)?
    var each: [String: String] = [:]
    for (name, entry) in providers.sorted(by: { $0.key < $1.key }) {
        // A damaged entry (not an object) is unreadable, not a crash: JSONSerialization raises an uncatchable
        // exception for a non-container top level, so check before serializing.
        let entryData = (entry as? [String: Any]).flatMap {
            JSONSerialization.isValidJSONObject($0) ? try? JSONSerialization.data(withJSONObject: $0) : nil
        } ?? Data("damaged".utf8)
        let r = egressStatusOne(record: entryData, now: now)
        let status = r.json["status"] as! String
        each[name] = status
        if picked == nil || statusRank[status]! < statusRank[picked!.json["status"] as! String]! { picked = r }
    }
    var result = picked ?? egressStatusOne(record: nil, now: now)
    result.json["providers"] = each
    return result
}

func egressStatusOne(record data: Data?, now: Date) -> (json: [String: Any], code: Int32) {
    var status = "unverified"
    var checkedAt: Date?
    var checks: Int?, successes: Int?
    var observed: String?, recorded: String?
    if let data = data {
        if let r = try? JSONDecoder().decode(EgressRecord.self, from: data) {
            recorded = addressPrefix(r.recorded_prefix)
            observed = addressPrefix(r.observed_ip)
            if let c = r.checks, let s = r.successes, c >= 0, s >= 0, s <= c { checks = c; successes = s }
            let f = ISO8601DateFormatter()
            checkedAt = r.checked_at.flatMap { f.date(from: $0) }
            if recorded == nil { status = "setup_incomplete" }
            else if observed == nil || checks == nil || checks == 0 || checkedAt == nil
                        || checkedAt!.timeIntervalSince(now) > statusClockSkew || successes != checks { status = "unverified" }
            else if now.timeIntervalSince(checkedAt!) > statusStaleAfter { status = "stale" }
            // IPv4 vs IPv6 cannot be compared (same rule as the probe's family_differs): cannot confirm, not "attention".
            else if observed!.contains(":") != recorded!.contains(":") { status = "unverified" }
            else { status = observed == recorded ? "ok" : "attention" }
        }
    } else { status = "setup_incomplete" }
    let f = ISO8601DateFormatter(); f.timeZone = TimeZone(identifier: "UTC")!
    let json: [String: Any] = [
        "schema": 1, "status": status,
        "checked_at": checkedAt.map { f.string(from: $0) } as Any? ?? NSNull(),
        "checks": checks as Any? ?? NSNull(), "successes": successes as Any? ?? NSNull(),
        "observed_prefix": observed as Any? ?? NSNull(), "recorded_prefix": recorded as Any? ?? NSNull(),
        "needs_cloud_check": status != "ok",
    ]
    return (json, status == "ok" ? 0 : status == "attention" ? 1 : 2)
}

func statusRecordURL() -> URL {
    ProcessInfo.processInfo.environment["HACHI_STATUS_RECORD"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Hachi/egress-record.json")
}

/// Value of `name=` in one line of precheck output (fields are separated by spaces or semicolons).
func outputField(_ name: String, in line: Substring) -> String? {
    for token in line.split(whereSeparator: { $0 == " " || $0 == ";" || $0 == "\t" }) where token.hasPrefix(name + "=") {
        return String(token.dropFirst(name.count + 1))
    }
    return nil
}

/// Turn one precheck's output into the record `status --json` reads. Only prefixes are stored, never full addresses.
/// Each output line with an `IP=` field is one check; it succeeds when that field and its `expected=` are valid addresses. Hachi compares
/// the address with `expected=` itself, so a mismatch shows as `attention`, not as a failed check. Output without
/// these fields (the real entry's format is not in this repo) gives checks = 0, which never evaluates to `ok`.
func egressRecord(from result: Result, at now: Date) -> [String: Any] {
    var checks = 0
    var observed = Set<String>(), expected = Set<String>()
    var successes = 0
    for line in result.evidence.split(separator: "\n") {
        guard let ip = outputField("IP", in: line) else { continue }
        checks += 1
        // A check only counts when both its observed and its expected address are valid: one good line must not
        // supply the expectation for another.
        let seen = addressPrefix(ip), wanted = addressPrefix(outputField("expected", in: line))
        if let seen = seen { observed.insert(seen) }
        if let wanted = wanted { expected.insert(wanted) }
        if seen != nil && wanted != nil { successes += 1 }
    }
    if !result.entryRan { checks = 0; successes = 0; observed = []; expected = [] }
    // The entry failed for some other reason (route, TLS, DNS...) while the addresses agree: that is not a confirmed
    // exit, so never let it read ok. An address mismatch under a failed precheck still shows as attention.
    if result.status != "passed" && observed.count == 1 && observed == expected { successes = 0 }
    let f = ISO8601DateFormatter(); f.timeZone = TimeZone(identifier: "UTC")!
    var record: [String: Any] = ["checked_at": f.string(from: now), "checks": checks, "successes": successes]
    // Several different addresses (or expectations) in one precheck are not one answer: leave the field out → unverified.
    if observed.count == 1 { record["observed_ip"] = observed.first! }
    if expected.count == 1 { record["recorded_prefix"] = expected.first! }
    return record
}

/// Best effort: if the write fails the old record is removed, so a stale `ok` cannot outlive a newer result.
func saveEgressRecord(_ result: Result, at now: Date = Date()) {
    let url = statusRecordURL()
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    // Read-modify-write under an exclusive lock, so two prechecks (two menu items, or the menu and `--check`)
    // finishing together cannot drop each other's provider entry.
    let lock = open(url.path + ".lock", O_CREAT | O_RDWR, 0o600)
    if lock >= 0 { flock(lock, LOCK_EX) }
    defer { if lock >= 0 { flock(lock, LOCK_UN); close(lock) } }
    // Keep the other providers' entries; a flat or unreadable old file is replaced.
    let old = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    var providers = old?["providers"] as? [String: Any] ?? [:]
    providers[result.provider] = egressRecord(from: result, at: now)
    guard let data = try? JSONSerialization.data(withJSONObject: ["providers": providers], options: [.sortedKeys])
    else { return }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    // If the new result cannot be written, do not leave an older `ok` standing: drop the record (→ setup_incomplete).
    do { try data.write(to: url, options: .atomic) } catch { try? FileManager.default.removeItem(at: url) }
}

func runStatus() -> Never {
    let (json, code) = egressStatus(record: try? Data(contentsOf: statusRecordURL()), now: Date())
    let out = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data("{}".utf8)
    print(String(decoding: out, as: UTF8.self)); exit(code)
}

private let wagPeriod: TimeInterval = 0.9
private let frameInterval: TimeInterval = 1.0 / 30
private let maximumWagAngle = 16

func wagPose(elapsed: TimeInterval, reduced: Bool) -> Int {
    guard !reduced, elapsed.isFinite, elapsed >= 0 else { return 0 }
    let progress = elapsed.truncatingRemainder(dividingBy: wagPeriod) / wagPeriod
    let angle = Double(maximumWagAngle) * sin(2 * .pi * progress)
    return Int(angle.rounded())
}

func hachiIcon(size: CGFloat, badge: Bool, pose: Int = 0) -> NSImage {
    NSImage(size: NSSize(width: size, height: size), flipped: true) { bounds in
        let s = size / 32
        func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x * s, y: y * s) }
        func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect { NSRect(x: x*s, y: y*s, width: w*s, height: h*s) }
        let fur = NSColor(srgbRed: 0.96, green: 0.68, blue: 0.37, alpha: 1)
        let cream = NSColor(srgbRed: 1, green: 0.90, blue: 0.73, alpha: 1)
        let dark = NSColor(srgbRed: 0.19, green: 0.13, blue: 0.14, alpha: 1)
        func shape(_ color: NSColor, _ draw: (NSBezierPath) -> Void) {
            let path = NSBezierPath(); draw(path); path.close(); color.setFill(); path.fill()
        }
        func oval(_ rect: NSRect, _ color: NSColor) { color.setFill(); NSBezierPath(ovalIn: rect).fill() }
        func cut(_ draw: () -> Void) {
            guard let cg = NSGraphicsContext.current?.cgContext else { return }
            cg.saveGState(); cg.setBlendMode(.clear); draw(); cg.restoreGState()
        }
        if badge {
            NSColor(srgbRed: 0.13, green: 0.28, blue: 0.27, alpha: 1).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: s, dy: s), xRadius: 7*s, yRadius: 7*s).fill()
        }
        let silhouette = badge ? fur : .black
        // Keep the root and the shape of the tail fixed; rotate the whole curve about the root.
        let angle = CGFloat(pose) * .pi / 180
        let pivot = p(21, 25)
        func tailPoint(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            let dx = (x - 21) * s, dy = (y - 25) * s
            return NSPoint(x: pivot.x + dx*cos(angle) - dy*sin(angle), y: pivot.y + dx*sin(angle) + dy*cos(angle))
        }
        let tail = NSBezierPath(); tail.lineWidth = (badge ? 3.3 : 4.1)*s; tail.lineCapStyle = .round
        tail.move(to: pivot)
        if badge { tail.curve(to: tailPoint(28, 18), controlPoint1: tailPoint(27, 27), controlPoint2: tailPoint(31, 22)) }
        else { tail.curve(to: tailPoint(28.5, 21.5), controlPoint1: tailPoint(25, 27), controlPoint2: tailPoint(28, 25)) }
        silhouette.setStroke(); tail.stroke()
        if !badge {
            // Profile: blunt snout, one long ear, upright foreleg and seated haunch.
            shape(silhouette) { q in
                q.move(to: p(2.4, 10.8)); q.line(to: p(8, 10.8)); q.line(to: p(9.5, 6.6))
                q.curve(to: p(19.6, 5.7), controlPoint1: p(11, 3.6), controlPoint2: p(17, 3.5))
                q.curve(to: p(21.7, 14.4), controlPoint1: p(22.2, 7.2), controlPoint2: p(22.5, 11.8))
                q.curve(to: p(25, 24.5), controlPoint1: p(22.7, 18.8), controlPoint2: p(25.6, 20.5))
                q.quad(to: p(20.1, 28.3), control: p(24.6, 28.3)); q.line(to: p(16.2, 28.3))
                q.line(to: p(16.2, 23)); q.line(to: p(14.9, 23)); q.line(to: p(13.6, 27.5))
                q.quad(to: p(11.7, 28.3), control: p(13.2, 28.3)); q.line(to: p(8.7, 28.3))
                q.quad(to: p(8.2, 25.8), control: p(7, 27.7)); q.line(to: p(10.5, 24.8)); q.line(to: p(10.8, 16.6))
                q.line(to: p(6.4, 16.6)); q.quad(to: p(2.4, 14), control: p(3.1, 16.2))
            }
            cut {
                oval(r(11.3, 8.4, 2.35, 2.45), dark)
                let ear = NSBezierPath(); ear.lineWidth = 1.65*s; ear.lineCapStyle = .round
                ear.move(to: p(16.2, 7.4)); ear.curve(to: p(17.3, 15.2), controlPoint1: p(15.1, 11), controlPoint2: p(15.4, 14.7))
                ear.quad(to: p(19.8, 12.4), control: p(19.1, 16.1)); ear.stroke()
                let mouth = NSBezierPath(); mouth.lineWidth = 1.05*s; mouth.lineCapStyle = .round
                mouth.move(to: p(3.5, 14)); mouth.quad(to: p(8.7, 14.2), control: p(6, 15)); mouth.stroke()
            }
            silhouette.setFill()
            NSBezierPath(roundedRect: r(6.8, 15.8, 2.05, 2.4), xRadius: 1*s, yRadius: 1*s).fill()
            return true
        }
        oval(r(9, 14, 14, 14), silhouette)
        oval(r(8, 24, 8, 4.5), silhouette); oval(r(16, 24, 8, 4.5), silhouette)
        shape(silhouette) { q in
            q.move(to: p(7, 10)); q.line(to: p(7.8, 3.5)); q.quad(to: p(9.2, 3.4), control: p(8, 2.3)); q.line(to: p(13, 7))
            q.quad(to: p(19, 7), control: p(16, 5.7)); q.line(to: p(23, 3.4)); q.quad(to: p(24.3, 3.5), control: p(24.2, 2.5))
            q.line(to: p(25, 10)); q.quad(to: p(25.7, 13.4), control: p(25.7, 11.5)); q.quad(to: p(16, 20), control: p(25.7, 20));
            q.quad(to: p(6.3, 13.4), control: p(6.3, 20)); q.quad(to: p(7, 10), control: p(6.3, 11.5))
        }
        oval(r(10, 12.6, 12, 6.5), cream); oval(r(12, 20.5, 8, 5.5), cream)
        oval(r(10.8, 10.5, 1.9, 2.3), dark); oval(r(19.3, 10.5, 1.9, 2.3), dark)
        oval(r(13.4, 15, 5.2, 3.5), dark); oval(r(14.4, 13, 3.2, 1.75), dark)
        let tongue = r(14.6, 17.2, 2.8, 3.5)
        NSColor(srgbRed: 0.98, green: 0.41, blue: 0.48, alpha: 1).setFill()
        let radius = 1.35 * s
        NSBezierPath(roundedRect: tongue, xRadius: radius, yRadius: radius).fill()
        return true
    }
}

private extension NSBezierPath {
    func quad(to end: NSPoint, control: NSPoint) {
        let start = currentPoint
        func towards(_ p: NSPoint) -> NSPoint { NSPoint(x: p.x + (control.x-p.x)*2/3, y: p.y + (control.y-p.y)*2/3) }
        curve(to: end, controlPoint1: towards(start), controlPoint2: towards(end))
    }
}

struct Result: Encodable {
    let provider: String
    let status: String
    let evidence: String
    /// false when the entry could not be started at all (not part of the JSON output).
    let entryRan: Bool
    let mode = "preflight_only"
    let browserOAuth = "not_covered"
    let mcp = "not_covered"
    enum CodingKeys: String, CodingKey { case provider, status, evidence, mode, browserOAuth, mcp }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(provider, forKey: .provider); try c.encode(status, forKey: .status)
        try c.encode(evidence, forKey: .evidence); try c.encode(mode, forKey: .mode)
        try c.encode(browserOAuth, forKey: .browserOAuth); try c.encode(mcp, forKey: .mcp)
    }
    init(provider: String, status: String, evidence: String, entryRan: Bool = true) {
        self.provider = provider; self.status = status; self.evidence = evidence; self.entryRan = entryRan
    }
}

func check(_ provider: String) -> Result {
    runEntry(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/\(provider)-safe"),
             provider: provider)
}

func runEntry(_ entry: URL, provider: String) -> Result {
    let process = Process()
    process.executableURL = entry
    process.arguments = ["--check-only"]
    let output = Pipe()
    process.standardOutput = output; process.standardError = output
    do {
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(provider: provider, status: process.terminationStatus == 0 ? "passed" : "blocked",
                      evidence: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    } catch {
        return Result(provider: provider, status: "blocked", evidence: "无法运行预检入口：\(error.localizedDescription)", entryRan: false)
    }
}

// Menu, alert and tooltip content, shared by the running app and by --render-ui (CI screenshots of every state).
let pathTag = 1
let idleTooltip = "Hachi · 观察模式（不拦截）"
let checkingTooltip = "Hachi · 预检中"
let networkWaiting = "系统网络：等待状态"
func networkTitle(satisfied: Bool) -> String { "系统网络：" + (satisfied ? "可用（不是出口验证）" : "不可用或待建立") }

func makeMenu(target: AnyObject?, action: Selector?) -> NSMenu {
    let menu = NSMenu()
    // Manual enabling, so that a check in progress really disables its row (autoenabling ignores isEnabled).
    menu.autoenablesItems = false
    for title in ["观察模式 · 不拦截运行中流量", networkWaiting, "浏览器授权 / MCP：未覆盖"] {
        let row = NSMenuItem(title: title, action: nil, keyEquivalent: ""); row.isEnabled = false; menu.addItem(row)
    }
    menu.item(at: 1)?.tag = pathTag
    menu.addItem(.separator())
    for (label, provider) in [("Claude", "claude"), ("Codex", "codex")] {
        let row = NSMenuItem(title: "检查 \(label) 出口", action: action, keyEquivalent: "")
        row.representedObject = provider; row.target = target; menu.addItem(row)
    }
    menu.addItem(.separator())
    menu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    return menu
}

/// Marks a provider's row as checking (greyed out) or idle and returns the matching tooltip. Used by runCheck and
/// by --render-ui. Only takes effect because makeMenu() turns off autoenablesItems (tests/ux_screens.py checks that).
func setChecking(_ row: NSMenuItem, _ on: Bool) -> String {
    row.isEnabled = !on
    return on ? checkingTooltip : idleTooltip
}

func makeAlert(_ result: Result) -> NSAlert {
    let alert = NSAlert()
    alert.messageText = "\(result.provider.capitalized)：\(result.status == "passed" ? "预检通过" : "预检未通过")"
    // "Blocked" only means the entry exited non-zero; Hachi cannot tell which of its checks failed. Say so, because a
    // matching IP with observed_route=NOT OBSERVED (the entry's own output) reads like a contradiction otherwise.
    var hint = ""
    if result.status != "passed" && result.entryRan {
        hint = "\n\n“未通过”表示预检入口返回了失败，Hachi 只转述它的输出，不判断原因。"
        if result.evidence.contains("expected=") {  // only when the output has the fields the sentence talks about
            hint += "未通过不一定是 IP 的问题：请看输出里哪一项没满足，例如 IP 与 expected 不同，或 observed_route=NOT OBSERVED（没有观察到预期路由）。"
        }
    }
    alert.informativeText = result.evidence + hint
        + "\n\n这只是预检：Hachi 没有启动客户端（“未启动客户端”不是失败原因）。浏览器 OAuth、MCP 和运行中拦截未覆盖。"
    return alert
}

/// Draws the items of a real makeMenu() menu (titles, enabled state, separators, shortcuts). It is a rendering of
/// the menu's content, not a capture of the system menu, which needs a logged-in screen.
final class MenuPicture: NSView {
    let source: NSMenu
    init(_ menu: NSMenu) {
        self.source = menu
        let height = menu.items.reduce(CGFloat(10)) { $0 + ($1.isSeparatorItem ? 11 : 22) }
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: height))
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        NSColor.windowBackgroundColor.setFill(); shape.fill()
        NSColor.separatorColor.setStroke(); shape.stroke()
        let font = NSFont.menuFont(ofSize: 0)
        var y: CGFloat = 5
        for item in source.items {
            if item.isSeparatorItem {
                NSColor.separatorColor.setFill(); NSRect(x: 10, y: y + 5, width: bounds.width - 20, height: 1).fill()
                y += 11; continue
            }
            let color: NSColor = item.isEnabled ? .labelColor : .tertiaryLabelColor
            (item.title as NSString).draw(at: NSPoint(x: 14, y: y + 3), withAttributes: [.font: font, .foregroundColor: color])
            if !item.keyEquivalent.isEmpty {
                let key = ("⌘" + item.keyEquivalent.uppercased()) as NSString
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
                key.draw(at: NSPoint(x: bounds.width - 14 - key.size(withAttributes: attrs).width, y: y + 3), withAttributes: attrs)
            }
            y += 22
        }
    }
}

/// The status item as it sits in the menu bar, with its tooltip drawn underneath (the system tooltip itself
/// cannot be captured offscreen).
final class MenuBarPicture: NSView {
    let pose: Int, tooltip: String
    init(pose: Int, tooltip: String) {
        self.pose = pose; self.tooltip = tooltip
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: 56))
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill(); bounds.fill()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.toolTipsFont(ofSize: 0), .foregroundColor: NSColor.labelColor]
        let text = tooltip as NSString
        let size = text.size(withAttributes: attrs)
        let bubble = NSRect(x: 8, y: 28, width: size.width + 12, height: size.height + 6)
        let path = NSBezierPath(roundedRect: bubble, xRadius: 4, yRadius: 4)
        NSColor.controlBackgroundColor.setFill(); path.fill(); NSColor.separatorColor.setStroke(); path.stroke()
        text.draw(at: NSPoint(x: bubble.minX + 6, y: bubble.minY + 3), withAttributes: attrs)
        let icon = hachiIcon(size: 19, badge: false, pose: pose)
        let tinted = NSImage(size: icon.size, flipped: false) { rect in
            icon.draw(in: rect); NSColor.labelColor.set(); rect.fill(using: .sourceAtop); return true
        }
        tinted.draw(in: NSRect(x: 14, y: 2.5, width: 19, height: 19), from: .zero, operation: .sourceOver,
                    fraction: 1, respectFlipped: true, hints: nil)
    }
}

func savePNG(_ view: NSView, appearance: NSAppearance, to url: URL) throws {
    view.appearance = appearance
    var failure: Error?
    appearance.performAsCurrentDrawingAppearance {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            failure = CocoaError(.fileWriteUnknown); return
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        // An alert's content view is transparent (the window draws its background), so a bare capture shows dark-mode
        // text on nothing: white on white in any viewer. Put the window background under every screenshot.
        guard let flat = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh,
                                          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: flat) else { failure = CocoaError(.fileWriteUnknown); return }
        flat.size = rep.size  // keep the point size (and so the PNG's DPI) of the original capture
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        let full = NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh)
        NSColor.windowBackgroundColor.setFill(); full.fill()
        rep.draw(in: full, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        guard let png = flat.representation(using: .png, properties: [:]) else { failure = CocoaError(.fileWriteUnknown); return }
        do { try png.write(to: url) } catch { failure = error }
    }
    if let failure { throw failure }
}

/// Regression check for the in-progress row: with a real target/action, mark it checking and let the menu
/// validate its items (as it does before opening). With autoenabling on, update() would re-enable the row.
func checkingRowStaysDisabled() -> Bool {
    let menu = makeMenu(target: NSApplication.shared, action: #selector(NSApplication.terminate(_:)))
    guard let row = menu.items.first(where: { $0.representedObject as? String == "claude" }) else { return false }
    _ = setChecking(row, true)
    menu.update()
    return !row.isEnabled
}

/// Writes a PNG of every menu-bar, menu and alert state in light and dark appearance, plus ui-states.json with
/// the texts shown in each state. The evidence texts in the alerts are labelled as examples.
func renderUI(into dir: URL) throws {
    _ = NSApplication.shared
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var states: [[String: Any]] = []
    func menuState(_ name: String, _ change: (NSMenu) -> Void) -> (String, NSView, [String]) {
        let menu = makeMenu(target: nil, action: nil)
        change(menu)
        let texts = menu.items.filter { !$0.isSeparatorItem }.map { ($0.isEnabled ? "" : "[disabled] ") + $0.title }
        return (name, MenuPicture(menu), texts)
    }
    func alertState(_ name: String, _ result: Result) -> (String, NSView, [String]) {
        let alert = makeAlert(result)
        // The default alert icon (the app icon) is loaded asynchronously and is sometimes still a placeholder when
        // drawn offscreen; draw the same artwork synchronously so the screenshots are stable. The running app keeps the
        // default (the app icon, Hachi.icns, rendered from this same hachiIcon(badge: true) by build.py).
        alert.icon = hachiIcon(size: 128, badge: true)
        alert.layout()
        return (name, alert.window.contentView!, [alert.messageText, alert.informativeText])
    }
    // Hand-written after a real claude-safe --check-only dialog the maintainer shared (2026-11-25), so the screenshots
    // show how a long, multi-line result wraps. The entry scripts are not in this repo, so nothing checks that their
    // output still looks like this. Documentation addresses only (RFC 5737); labelled as an example in the alert.
    func example(_ host: String, passed: Bool) -> String {
        let ip = passed ? "203.0.113.10" : "198.51.100.7"
        let verdict = passed
            ? "PASS = these sampled requests matched expected IP and route only; not proof of kill switch, future requests, app coverage, or account safety."
            : "BLOCKED = the sampled exit IP did not match expected; the client was not started."
        return "示例输出（截图用，不是真实预检结果）\n\(host): \(passed ? "PASS" : "BLOCKED"); IP=\(ip); expected=203.0.113.10; "
            + "trace=200 TLS=0; observed_route=\(passed ? "example-chain" : "unexpected")\n\(verdict)\nCHECK-ONLY: 未启动客户端"
    }
    let builders: [() -> (String, NSView, [String])] = [
        { ("menubar-rest", MenuBarPicture(pose: 0, tooltip: idleTooltip), [idleTooltip]) },
        { ("menubar-wag", MenuBarPicture(pose: maximumWagAngle, tooltip: idleTooltip), [idleTooltip]) },
        { ("menubar-checking", MenuBarPicture(pose: 0, tooltip: setChecking(NSMenuItem(), true)), [checkingTooltip]) },
        { menuState("menu-network-waiting") { _ in } },
        { menuState("menu-network-available") { $0.item(withTag: pathTag)?.title = networkTitle(satisfied: true) } },
        { menuState("menu-network-unavailable") { $0.item(withTag: pathTag)?.title = networkTitle(satisfied: false) } },
        { menuState("menu-checking-claude") { m in
            m.item(withTag: pathTag)?.title = networkTitle(satisfied: true)
            if let row = m.items.first(where: { $0.representedObject as? String == "claude" }) { _ = setChecking(row, true) } } },
        { alertState("alert-claude-passed", Result(provider: "claude", status: "passed", evidence: example("claude.ai", passed: true))) },
        { alertState("alert-claude-blocked", Result(provider: "claude", status: "blocked", evidence: example("claude.ai", passed: false))) },
        { alertState("alert-codex-passed", Result(provider: "codex", status: "passed", evidence: example("chatgpt.com", passed: true))) },
        { alertState("alert-codex-blocked", Result(provider: "codex", status: "blocked", evidence: example("chatgpt.com", passed: false))) },
        // the real failure path: run an entry that does not exist, as check() does when claude-safe is missing
        { alertState("alert-entry-missing", runEntry(dir.appendingPathComponent("missing/claude-safe"), provider: "claude")) },
    ]
    for (label, name) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
        guard let appearance = NSAppearance(named: name) else { continue }
        for build in builders {
            let (state, view, texts) = build()
            let file = "\(state)-\(label).png"
            try savePNG(view, appearance: appearance, to: dir.appendingPathComponent(file))
            states.append(["state": state, "appearance": label, "file": file, "texts": texts])
        }
    }
    let manifest: [String: Any] = ["states": states, "tooltips": ["idle": idleTooltip, "checking": checkingTooltip],
                                   "menuAutoenablesItems": makeMenu(target: nil, action: nil).autoenablesItems,
                                   "checkingRowStaysDisabled": checkingRowStaysDisabled(),
                                   "note": "Menus are drawn from the real menu items; the system menu itself is not captured."]
    let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: dir.appendingPathComponent("ui-states.json"))
}

final class MenuAgent: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let pathMonitor = NWPathMonitor()
    var pathStatus = NSMenuItem()
    let startedAt = ProcessInfo.processInfo.systemUptime
    var wagTimer: Timer?
    var motionObserver: NSObjectProtocol?
    var frames: [Int: NSImage] = [:]
    var currentPose = 0
    func applicationDidFinishLaunching(_ note: Notification) {
        showTail(pose: 0)
        item.button?.toolTip = idleTooltip
        item.button?.setAccessibilityLabel("Hachi 小八")
        motionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.updateTailAnimation() }
        updateTailAnimation()
        let menu = makeMenu(target: self, action: #selector(runCheck(_:)))
        pathStatus = menu.item(withTag: pathTag)!
        item.menu = menu
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let title = networkTitle(satisfied: path.status == .satisfied)
            DispatchQueue.main.async { [weak self] in self?.pathStatus.title = title }
        }
        pathMonitor.start(queue: DispatchQueue(label: "app.egress.path-observer"))
    }
    private func updateTailAnimation() {
        wagTimer?.invalidate()
        wagTimer = nil
        refreshTail()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let timer = Timer(timeInterval: frameInterval, repeats: true) { [weak self] _ in self?.refreshTail() }
        timer.tolerance = 0.003
        wagTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    private func refreshTail() {
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let pose = wagPose(elapsed: elapsed, reduced: reduced)
        if pose != currentPose { showTail(pose: pose) }

    }
    private func showTail(pose: Int) {
        if frames[pose] == nil {
            let icon = hachiIcon(size: 19, badge: false, pose: pose)
            icon.isTemplate = true; frames[pose] = icon
        }
        currentPose = pose; item.button?.image = frames[pose]
    }
    func applicationWillTerminate(_ notification: Notification) {
        wagTimer?.invalidate()
        if let observer = motionObserver { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        pathMonitor.cancel()
    }
    @objc func runCheck(_ sender: NSMenuItem) {
        guard let provider = sender.representedObject as? String else { return }
        item.button?.toolTip = setChecking(sender, true)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = check(provider)
            saveEgressRecord(result)
            DispatchQueue.main.async {
                self.item.button?.toolTip = setChecking(sender, false)
                NSApp.activate(ignoringOtherApps: true)
                makeAlert(result).runModal()
            }
        }
    }
}

let args = Array(CommandLine.arguments.dropFirst())
if !args.isEmpty {
    if args == ["status", "--json"] { runStatus() }
    if args == ["--help"] || args == ["status", "--help"] || args == ["status"] { print(statusHelp); exit(args == ["status"] ? 2 : 0) }
    if args.count == 4, args[0] == "--lab-record", ["passed", "blocked", "not-run"].contains(args[1]),
       let seconds = Double(args[2]), seconds.isFinite, ["claude", "codex"].contains(args[3]) {
        // Only into an explicitly named file: the hook must never write the user's real record.
        guard ProcessInfo.processInfo.environment["HACHI_STATUS_RECORD"] != nil else { exit(2) }
        // Test hook: synthetic precheck output on stdin → the record file a real check would write.
        let evidence = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        saveEgressRecord(Result(provider: args[3], status: args[1] == "passed" ? "passed" : "blocked", evidence: evidence,
                                entryRan: args[1] != "not-run"), at: Date(timeIntervalSince1970: seconds))
        exit(0)
    }
    if args.count == 3, args[0] == "--lab-probe" {
        guard let status = labProbe(args[1], expected: args[2]) else { exit(2) }
        let data = try JSONEncoder().encode(["status": status, "mode": "synthetic_probe_only"])
        print(String(decoding: data, as: UTF8.self)); exit(0)
    }
    if args.count == 3, args[0] == "--wag-frame", let elapsed = Double(args[1]), let reduced = Bool(args[2]) {
        let data = try JSONEncoder().encode(["pose": wagPose(elapsed: elapsed, reduced: reduced)])
        print(String(decoding: data, as: UTF8.self)); exit(0)
    }
    if (args.count == 3 || args.count == 4), ["--draw-icon", "--draw-menu-icon"].contains(args[0]),
       let size = Int(args[1]), (16...1024).contains(size),
       let pose = args.count == 4 ? Int(args[3]) : 0, (-maximumWagAngle...maximumWagAngle).contains(pose),
       let tiff = hachiIcon(size: CGFloat(size), badge: args[0] == "--draw-icon", pose: pose).tiffRepresentation,
       let bitmap = NSBitmapImageRep(data: tiff), let png = bitmap.representation(using: .png, properties: [:]) {
        try png.write(to: URL(fileURLWithPath: args[2])); exit(0)
    }
    if args.count == 2, args[0] == "--render-ui" {
        try renderUI(into: URL(fileURLWithPath: args[1])); exit(0)
    }
    guard args.count == 2, args[0] == "--check", ["claude", "codex"].contains(args[1]) else { exit(2) }
    let result = check(args[1]); saveEgressRecord(result); let data = try JSONEncoder().encode(result)
    print(String(decoding: data, as: UTF8.self)); exit(0)
}
let app = NSApplication.shared
let delegate = MenuAgent()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
