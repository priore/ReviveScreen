import Foundation
import AppKit
import CryptoKit
import CommonCrypto

// MARK: primitives

func randomBytes(_ n: Int) -> Data {
    var g = SystemRandomNumberGenerator()
    return Data((0..<n).map { _ in UInt8.random(in: .min ... .max, using: &g) })
}

func hexString<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
    bytes.map { String(format: "%02x", $0) }.joined()
}

func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
}

struct PasswordHash: Codable, Equatable {
    static let minLength = 6, maxBytes = 1024, defaultRounds = 200_000
    let salt, hash: Data
    let rounds: Int

    init?(_ password: String, rounds: Int = PasswordHash.defaultRounds) {
        let salt = randomBytes(16)
        guard let hash = PasswordHash.derive(password, salt, rounds) else { return nil }
        self.salt = salt
        self.rounds = rounds
        self.hash = hash
    }

    // Slow on purpose: never call it on the server queue.
    func verify(_ password: String) -> Bool {
        PasswordHash.derive(password, salt, rounds).map { constantTimeEqual($0, hash) } ?? false
    }

    // The password comes from the network: bad input gives nil, never a trap.
    private static func derive(_ password: String, _ salt: Data, _ rounds: Int) -> Data? {
        // one form for both ways of typing an accented letter
        let password = password.precomposedStringWithCanonicalMapping
        guard (1...maxBytes).contains(password.utf8.count), let r = UInt32(exactly: rounds), r > 0 else { return nil }
        var out = [UInt8](repeating: 0, count: 32)
        let s = [UInt8](salt)
        let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count, s, s.count,
                                          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), r, &out, out.count)
        return status == kCCSuccess ? Data(out) : nil
    }
}

// MARK: TOTP (RFC 6238: SHA1, 30 s, 6 digits)

func totpCode(_ secret: Data, step: Int) -> String {
    var counter = UInt64(step).bigEndian
    let mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: Data(bytes: &counter, count: 8), using: SymmetricKey(data: secret)))
    let o = Int(mac[mac.count - 1] & 0x0f)
    let n = mac[o..<o + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } & 0x7fff_ffff
    return String(format: "%06d", n % 1_000_000)
}

// The matching step within one step of clock skew, newer than the last one used.
func totpStep(_ code: String, secret: Data, time: TimeInterval, after last: Int) -> Int? {
    let now = Int(time) / 30
    return (now - 1...now + 1).first { $0 > last && constantTimeEqual(Data(totpCode(secret, step: $0).utf8), Data(code.utf8)) }
}

func base32(_ data: Data) -> String {
    let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
    var out = "", buffer = 0, bits = 0
    for byte in data {
        buffer = (buffer << 8 | Int(byte)) & 0xfff
        bits += 8
        while bits >= 5 {
            bits -= 5
            out.append(alphabet[buffer >> bits & 31])
        }
    }
    if bits > 0 { out.append(alphabet[buffer << (5 - bits) & 31]) }
    return out
}

// MARK: state

// Not thread safe: the server queue owns it.
final class Auth {
    private struct Stored: Codable {
        var password: PasswordHash?
        var totp: Data?
        var lastStep = 0
        var approval = false
        var sessions: [String: TimeInterval] = [:] // token hash: expiry
        var devices: [String: TimeInterval] = [:]
    }
    private struct Attempts { var failures = 0, running = 0; var lockedUntil = 0.0, forgetAt = 0.0 }
    private struct Pending { let id, ip: String; let expires: TimeInterval; var allowed: Bool? }
    enum Poll: Equatable { case wait, granted, denied }

    static let sessionLife: TimeInterval = 30 * 86400, deviceLife: TimeInterval = 365 * 86400
    static let approvalLife: TimeInterval = 60, refusalLife: TimeInterval = 300
    static let failureMemory: TimeInterval = 3600 // after the lockout ends
    static let freeFailures = 5, maxEntries = 64, maxAddresses = 1024

    private let file: URL
    private let now: () -> TimeInterval
    private var data = Stored()
    private var attempts: [String: Attempts] = [:]
    private var pending: Pending?
    private var refused: [String: TimeInterval] = [:] // address: no new approval dialog before this time
    // The file exists but cannot be used: stay locked until the password is set or turned off on the Mac.
    private(set) var broken = false

    var enabled: Bool { broken || data.password != nil }
    var password: PasswordHash? { broken ? nil : data.password }
    var totpOn: Bool { data.totp != nil }
    var approvalOn: Bool { data.approval }

    init(dir: URL, now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 }) {
        file = dir.appendingPathComponent("auth.json")
        self.now = now
        var st = stat()
        if lstat(file.path, &st) != 0 {
            broken = errno != ENOENT
            return
        }
        guard st.st_mode & S_IFMT == S_IFREG, chmod(file.path, 0o600) == 0, let d = try? Data(contentsOf: file),
              let s = try? JSONDecoder().decode(Stored.self, from: d),
              s.password.map({ $0.rounds > 0 && $0.rounds <= 10_000_000 && !$0.salt.isEmpty && $0.hash.count == 32 }) ?? true
        else { broken = true; return }
        data = s
    }

    // The new file is created 0600 and renamed over the old one, so rights never widen.
    private func write(_ s: Stored) -> Bool {
        guard let d = try? JSONEncoder().encode(s) else { return false }
        let tmp = file.path + "." + hexString(randomBytes(8))
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return false }
        let ok = d.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } == d.count && fsync(fd) == 0
        close(fd)
        if ok && rename(tmp, file.path) == 0 { return true }
        unlink(tmp)
        return false
    }

    // Every settings change signs everybody out. false: not saved, nothing changed.
    private func change(_ edit: (inout Stored) -> Void) -> Bool {
        var s = data
        edit(&s)
        s.sessions = [:]
        s.devices = [:]
        guard write(s) else { return false }
        data = s
        broken = false
        pending = nil
        refused = [:]
        return true
    }

    // nil turns the protection off, second factors included.
    func setPassword(_ p: PasswordHash?) -> Bool {
        let wasBroken = broken
        return change { s in
            if p == nil || wasBroken { s = Stored() }
            s.password = p
        }
    }
    // step: the one of the enrolment code, so that code cannot sign in too.
    func setTOTP(_ secret: Data?, step: Int = 0) -> Bool { password != nil && change { $0.totp = secret; $0.lastStep = step } }
    func setApproval(_ on: Bool) -> Bool { password != nil && change { $0.approval = on } }
    func forgetDevices() -> Bool { !broken && change { _ in } }

    // MARK: attempts

    // Attempts still running count as failures to come, so parallel requests cannot beat the lockout.
    func begin(_ ip: String) -> Bool {
        // Full: forget only addresses with nothing against them, else refuse the new one.
        let t = now()
        if let old = attempts[ip], old.running == 0, old.forgetAt <= t { attempts[ip] = nil }
        if attempts[ip] == nil && attempts.count >= Auth.maxAddresses {
            attempts = attempts.filter { $0.value.running > 0 || $0.value.forgetAt > t }
            if attempts.count >= Auth.maxAddresses { return false }
        }
        var a = attempts[ip] ?? Attempts()
        guard now() >= a.lockedUntil, a.running < max(1, Auth.freeFailures - a.failures) else { return false }
        a.running += 1
        attempts[ip] = a
        return true
    }

    func end(_ ip: String, success: Bool) {
        guard var a = attempts[ip] else { return }
        a.running -= 1
        if success {
            a.failures = 0
            a.lockedUntil = 0
            a.forgetAt = 0
        } else {
            a.failures += 1
            if a.failures >= Auth.freeFailures {
                a.lockedUntil = now() + min(3600, 30 * pow(2, Double(min(a.failures - Auth.freeFailures, 10))))
            }
            a.forgetAt = max(now(), a.lockedUntil) + Auth.failureMemory
        }
        attempts[ip] = a
    }

    // The step the code is valid for (0 with no second factor); useTOTP then spends it.
    func matchTOTP(_ code: String) -> Int? {
        guard let secret = data.totp else { return 0 }
        return totpStep(code, secret: secret, time: now(), after: data.lastStep)
    }

    // false: not saved, so grant nothing. The step is spent in memory either way.
    func useTOTP(_ step: Int) -> Bool {
        guard data.totp != nil else { return true }
        data.lastStep = step
        return write(data)
    }

    // MARK: sessions and devices

    private func tokenHash(_ token: String) -> String { hexString(SHA256.hash(data: Data(token.utf8))) }

    // nil: not saved, so nothing was granted.
    private func add(_ key: WritableKeyPath<Stored, [String: TimeInterval]>, life: TimeInterval) -> String? {
        var s = data, list = data[keyPath: key]
        let token = hexString(randomBytes(32)), t = now()
        list = list.filter { $0.value > t }
        while list.count >= Auth.maxEntries, let old = list.min(by: { $0.value < $1.value }) { list[old.key] = nil }
        list[tokenHash(token)] = t + life
        s[keyPath: key] = list
        guard write(s) else { return nil }
        data = s
        return token
    }

    func newSession() -> String? { add(\.sessions, life: Auth.sessionLife) }
    func newDevice() -> String? { add(\.devices, life: Auth.deviceLife) }

    // The stored hash of a valid session token, nil otherwise.
    func session(_ token: String?) -> String? {
        guard !broken, let token else { return nil }
        let h = tokenHash(token)
        return isLive(h) ? h : nil
    }

    func isLive(_ sessionHash: String) -> Bool { (data.sessions[sessionHash] ?? 0) > now() }

    func isDevice(_ token: String?) -> Bool {
        guard !broken, let token else { return false }
        return (data.devices[tokenHash(token)] ?? 0) > now()
    }

    // MARK: approval on the Mac

    // nil: another request is waiting, or this address was refused a short while ago.
    func requestApproval(_ ip: String) -> String? {
        if let p = pending, p.expires > now(), p.allowed != false { return nil }
        refused = refused.filter { $0.value > now() }
        if refused[ip] != nil { return nil }
        // counted as refused from the start: only an Allow lifts it, so Deny and expiry need no code
        refused[ip] = now() + Auth.approvalLife + Auth.refusalLife
        let id = hexString(randomBytes(16))
        pending = Pending(id: id, ip: ip, expires: now() + Auth.approvalLife, allowed: nil)
        return id
    }

    func decide(_ id: String, allow: Bool) {
        guard let p = pending, p.id == id, p.expires > now() else { return }
        pending?.allowed = allow
        if allow { refused[p.ip] = nil }
    }

    // The request was never shown.
    func cancelApproval() {
        if let p = pending { refused[p.ip] = nil }
        pending = nil
    }

    func poll(_ id: String, _ ip: String) -> Poll {
        guard let p = pending, constantTimeEqual(Data(p.id.utf8), Data(id.utf8)), p.ip == ip, p.expires > now() else { return .denied }
        guard let allowed = p.allowed else { return .wait }
        pending = nil
        return allowed ? .granted : .denied
    }
}

// MARK: requests

func cookieValue(_ head: String, _ name: String) -> String? {
    for header in headerValues(head, "cookie") {
        for pair in header.split(separator: ";") {
            let kv = pair.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if kv.count == 2 && kv[0] == name { return String(kv[1]) }
        }
    }
    return nil
}

func parseForm(_ body: Data) -> [String: String] {
    var out: [String: String] = [:]
    for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
        let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        if kv.count == 2, let v = kv[1].removingPercentEncoding { out[String(kv[0])] = v }
    }
    return out
}

// MARK: dialogs (main thread)

// Deny is the default button; the alert closes itself when the request expires.
func askApproval(_ ip: String, until: Date) -> Bool {
    guard Date() < until else { return false }
    NSApp.activate()
    let a = NSAlert()
    a.messageText = "Allow this device?"
    a.informativeText = "A device at \(ip) entered the correct password and asks to view this Mac."
    a.addButton(withTitle: "Deny")
    a.addButton(withTitle: "Allow")
    let timer = Timer(fire: until, interval: 0, repeats: false) { _ in
        if NSApp.modalWindow === a.window { NSApp.abortModal() }
    }
    RunLoop.main.add(timer, forMode: .common)
    RunLoop.main.add(timer, forMode: .modalPanel)
    defer { timer.invalidate() }
    return a.runModal() == .alertSecondButtonReturn
}

private func inputAlert(_ title: String, _ text: String, _ views: [NSView], ok: String) -> Bool {
    NSApp.activate()
    let a = NSAlert()
    a.messageText = title
    a.informativeText = text
    a.addButton(withTitle: ok)
    a.addButton(withTitle: "Cancel")
    let stack = NSStackView(views: views)
    stack.orientation = .vertical
    stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
    a.accessoryView = stack
    a.window.initialFirstResponder = views.first { ($0 as? NSTextField)?.isEditable == true }
    return a.runModal() == .alertFirstButtonReturn
}

private func inputField(_ field: NSTextField, _ label: String) -> NSTextField {
    field.placeholderString = label
    field.setAccessibilityLabel(label)
    field.widthAnchor.constraint(equalToConstant: 240).isActive = true
    return field
}

// nil: cancelled.
func askNewPassword() -> String? {
    while true {
        let first = inputField(NSSecureTextField(), "New password"), second = inputField(NSSecureTextField(), "Repeat password")
        guard inputAlert("Set Password", "At least \(PasswordHash.minLength) characters. All devices are signed out.", [first, second], ok: "Set") else { return nil }
        let p = first.stringValue
        if p.count < PasswordHash.minLength || p.count > 64 { showAlert("Password not set", "Use \(PasswordHash.minLength) to 64 characters.") }
        else if p != second.stringValue { showAlert("Password not set", "The two entries differ.") }
        else { return p }
    }
}

// Returns the secret once a code from the authenticator app proves it was stored.
func enrollTOTP(_ host: String) -> (secret: Data, step: Int)? {
    let secret = randomBytes(20), text = base32(secret)
    let name = host.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-."))) ?? "Mac"
    let uri = "otpauth://totp/ReviveScreen:\(name)?secret=\(text)&issuer=ReviveScreen"
    while true {
        var views: [NSView] = []
        if let img = qrImage(uri, scale: 4) {
            let size = NSSize(width: img.width / 2, height: img.height / 2)
            let view = NSImageView(image: NSImage(cgImage: img, size: size))
            view.setAccessibilityLabel("QR code for the authenticator app")
            views.append(view)
        }
        let label = NSTextField(labelWithString: text)
        label.isSelectable = true
        label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        let code = inputField(NSTextField(), "6-digit code")
        views += [label, code]
        guard inputAlert("Authenticator Code", "Scan with an authenticator app on your phone, or type the key. Then enter the current code.", views, ok: "Enable") else { return nil }
        if let step = totpStep(code.stringValue.trimmingCharacters(in: .whitespaces), secret: secret, time: Date().timeIntervalSince1970, after: 0) { return (secret, step) }
        showAlert("Wrong code", "Check the clock of the phone and try again.")
    }
}

// MARK: self-test

func selftestAuth() {
    // RFC 6238 appendix B, truncated to 6 digits
    let secret = Data("12345678901234567890".utf8)
    precondition(totpCode(secret, step: 59 / 30) == "287082")
    precondition(totpCode(secret, step: 1111111109 / 30) == "081804")
    precondition(totpStep("287082", secret: secret, time: 59, after: 0) == 1)
    precondition(totpStep("287082", secret: secret, time: 89, after: 0) == 1) // one step of skew
    precondition(totpStep("287082", secret: secret, time: 119, after: 0) == nil)
    precondition(totpStep("287082", secret: secret, time: 59, after: 1) == nil) // no reuse
    precondition(base32(secret) == "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ")

    let hash = PasswordHash("123456", rounds: 1000)!
    precondition(!hash.verify(String(repeating: "a", count: PasswordHash.maxBytes + 1)))
    precondition(PasswordHash("", rounds: 1000) == nil && PasswordHash(String(repeating: "a", count: 1025), rounds: 1000) == nil)
    precondition(PasswordHash("123456", rounds: 0) == nil)
    let composed = "\u{e9}t\u{e9}-123", split = "e\u{301}te\u{301}-123"
    precondition(Array(composed.utf8) != Array(split.utf8))
    precondition(PasswordHash(composed, rounds: 1000)!.verify(split) && PasswordHash(split, rounds: 1000)!.verify(composed))
    precondition(hash.verify("123456") && !hash.verify("123457") && !hash.verify(""))
    precondition(parseForm(Data("p=a%26b%3D+c&c=".utf8)) == ["p": "a&b=+c", "c": ""])
    precondition(cookieValue("GET / HTTP/1.1\r\nCookie: a=1; rs_s=ab", "rs_s") == "ab")
    precondition(cookieValue("GET / HTTP/1.1\r\nCookie: xrs_s=ab", "rs_s") == nil)

    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("revivescreen-\(UUID().uuidString)")
    try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let file = dir.appendingPathComponent("auth.json")
    var t = 1000.0
    let a = Auth(dir: dir, now: { t })
    precondition(!a.enabled && !a.setTOTP(secret) && !a.setApproval(true))
    precondition(a.setPassword(hash) && a.enabled)
    precondition((try? fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) == 0o600)

    // lockout: running attempts count too
    for _ in 0..<5 { precondition(a.begin("x")) }
    precondition(!a.begin("x") && a.begin("y"))
    for _ in 0..<5 { a.end("x", success: false) }
    precondition(!a.begin("x"))
    t += 30
    precondition(a.begin("x") && !a.begin("x"))
    a.end("x", success: false)
    t += 59
    precondition(!a.begin("x")) // the wait doubles
    t += 1
    precondition(a.begin("x"))
    a.end("x", success: true)
    precondition(a.begin("x") && a.begin("x"))

    // sessions and devices persist, expire and die with any settings change
    let s = a.newSession()!, d = a.newDevice()!
    precondition(a.session(s) != nil && a.session(d) == nil && a.isDevice(d) && a.session("nope") == nil && a.session(nil) == nil)
    precondition(Auth(dir: dir, now: { t }).session(s) != nil)
    precondition(!String(decoding: try! Data(contentsOf: file), as: UTF8.self).contains(s))
    t += Auth.sessionLife
    precondition(a.session(s) == nil && a.isDevice(d))
    let s2 = a.newSession()!
    precondition(a.setApproval(true) && a.session(s2) == nil && !a.isDevice(d))

    // approval
    var id = a.requestApproval("x")!
    precondition(a.requestApproval("y") == nil && a.poll(id, "x") == .wait && a.poll(id, "y") == .denied)
    a.decide(id, allow: true)
    precondition(a.poll(id, "x") == .granted && a.poll(id, "x") == .denied)
    id = a.requestApproval("x")!
    t += Auth.approvalLife
    a.decide(id, allow: true) // late
    precondition(a.poll(id, "x") == .denied)
    precondition(a.requestApproval("x") == nil) // expired: no new dialog for a while
    t += Auth.refusalLife
    id = a.requestApproval("x")!
    a.decide(id, allow: false)
    precondition(a.requestApproval("x") == nil && a.requestApproval("y") != nil)

    // code reuse
    precondition(a.setTOTP(secret, step: 1)) // enrolled with the code of step 1
    t = 59
    precondition(a.matchTOTP("287082") == nil)
    precondition(a.setTOTP(secret) && a.matchTOTP("287082") == 1)
    precondition(a.useTOTP(1))
    precondition(a.matchTOTP("287082") == nil)

    // every address counts alone, and a full table keeps the failures it has
    for (bad, other) in [("fe80::1", "fe80::2"), ("fd00:1:2:3::1", "fd00:1:2:3::2")] {
        for _ in 0..<5 { precondition(a.begin(bad)); a.end(bad, success: false) }
        precondition(!a.begin(bad) && a.begin(other))
        a.end(other, success: true)
    }
    for n in 0..<Auth.maxAddresses { if a.begin("n\(n)") { a.end("n\(n)", success: false) } }
    precondition(!a.begin("fe80::1") && a.begin("n0"))
    for n in 0..<Auth.maxAddresses { if a.begin("m\(n)") { a.end("m\(n)", success: false) } }
    precondition(!a.begin("new") && !a.begin("fe80::1"))
    t += 2 * Auth.failureMemory // old failures are forgotten: the table takes new addresses again
    precondition(a.begin("new") && a.begin("fe80::1"))

    // a failed write grants nothing
    try! fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    precondition(a.newSession() == nil && a.newDevice() == nil && !a.useTOTP(2) && !a.setApproval(false) && a.approvalOn)
    try! fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

    precondition(a.setPassword(nil) && !a.enabled && !a.totpOn && !a.approvalOn)
    // a damaged file keeps the door shut
    try! Data("{".utf8).write(to: file)
    let broken = Auth(dir: dir)
    precondition(broken.enabled && broken.broken && broken.password == nil)
    precondition(broken.setPassword(nil) && !broken.enabled)
    // a symlink is refused even when it points to a good file
    let target = dir.appendingPathComponent("target.json")
    try! fm.moveItem(at: file, to: target)
    try! fm.createSymbolicLink(at: file, withDestinationURL: target)
    precondition(Auth(dir: dir).broken)
}
