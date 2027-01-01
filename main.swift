import Foundation
import AppKit
import Network
import ScreenCaptureKit
import CoreImage
import CoreMedia
import ImageIO
import ServiceManagement

setvbuf(stdout, nil, _IOLBF, 0)

func die(_ m: String) -> Never { fputs("ReviveScreen: \(m)\n", stderr); exit(1) }

// MARK: request parsing

enum Route: Equatable { case page, stream(String), ping(String), touch(String), video, icon, login, forbidden, notFound, badRequest } // payload: page-chosen stream id (t)

enum RangeResult: Equatable { case full, partial(Int, Int) /* inclusive */, unsatisfiable }

// header: value of the Range header, e.g. "bytes=0-1". Anything unsupported or malformed => full.
func parseRange(_ header: String?, size: Int) -> RangeResult {
    guard let h = header?.trimmingCharacters(in: .whitespaces), h.hasPrefix("bytes=") else { return .full }
    let spec = h.dropFirst(6)
    let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.count == 2 else { return .full } // also rejects multi-range ("," fails digits below)
    func digits(_ s: Substring) -> Bool { !s.isEmpty && s.utf8.allSatisfy { (48...57).contains($0) } }
    func num(_ s: Substring) -> Int { Int(s) ?? Int.max } // overflow: treat as huge
    let a = parts[0], b = parts[1]
    if a.isEmpty { // suffix: last n bytes
        guard digits(b) else { return .full }
        let n = num(b)
        if n == 0 || size <= 0 { return .unsatisfiable }
        return .partial(n >= size ? 0 : size - n, size - 1)
    }
    guard digits(a) else { return .full }
    let s = num(a)
    if b.isEmpty { return s >= size ? .unsatisfiable : .partial(s, size - 1) }
    guard digits(b) else { return .full }
    let e = num(b)
    if e < s { return .full }
    if s >= size { return .unsatisfiable }
    return .partial(s, min(e, size - 1))
}

// locked: a password protects the server. The token grants nothing and the handlers check the session cookie.
func parseRoute(_ head: String, token: String, locked: Bool = false) -> Route {
    let line = head.components(separatedBy: "\r\n")[0]
    let p = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
    guard p.count == 3, p[0] == "GET" || p[0] == "POST", p[1].hasPrefix("/"), p[2].hasPrefix("HTTP/"),
          let uc = URLComponents(string: p[1]), p[0] == "GET" || uc.path == "/touch" || (locked && uc.path == "/login") else { return .badRequest }
    if locked {
        let id = uc.queryItems?.first(where: { $0.name == "t" })?.value ?? ""
        if p[0] == "POST" { return uc.path == "/login" ? .login : .touch(id) }
        switch uc.path {
        case "/": return .page
        case "/stream": return .stream(id)
        case "/ping": return .ping(id)
        case "/v/clip.mp4": return .video // public: media requests may not carry cookies
        case "/i/icon.png": return .icon
        default: return .notFound
        }
    }
    if uc.path == "/v/\(token).mp4" { return .video } // token in the path: video element sends no query
    if uc.path == "/i/\(token).png" { return .icon } // token in the path, like the video: no query string
    guard uc.queryItems?.first(where: { $0.name == "k" })?.value == token else { return .forbidden }
    let id = uc.queryItems?.first(where: { $0.name == "t" })?.value ?? ""
    if p[0] == "POST" { return .touch(id) }
    switch uc.path {
    case "/": return .page
    case "/stream": return .stream(id)
    case "/ping": return .ping(id)
    default: return .notFound
    }
}

func selftest() {
    let t = "12345678"
    func r(_ l: String) -> Route { parseRoute(l + "\r\nHost: x\r\n\r\n", token: t) }
    precondition(r("GET /?k=\(t) HTTP/1.1") == .page)
    precondition(r("GET /stream?k=\(t)&t=123 HTTP/1.1") == .stream("123"))
    precondition(r("GET /ping?t=1&k=\(t) HTTP/1.1") == .ping("1"))
    precondition(r("GET /?k=12345679 HTTP/1.1") == .forbidden)
    precondition(r("GET /?k=1234 HTTP/1.1") == .forbidden)
    precondition(r("GET /stream HTTP/1.1") == .forbidden)
    precondition(r("GET /nope HTTP/1.1") == .forbidden)
    precondition(r("GET /nope?k=\(t) HTTP/1.1") == .notFound)
    precondition(r("POST /?k=\(t) HTTP/1.1") == .badRequest)
    precondition(r("POST /touch?k=\(t)&t=123 HTTP/1.1") == .touch("123"))
    precondition(r("POST /touch?k=12345679&t=123 HTTP/1.1") == .forbidden)
    precondition(r("POST /ping?k=\(t) HTTP/1.1") == .badRequest)
    precondition(r("PUT /touch?k=\(t) HTTP/1.1") == .badRequest)
    precondition(r("GET /touch?k=\(t) HTTP/1.1") == .notFound)
    precondition(r("garbage") == .badRequest)
    precondition(r("GET /?k=\(t)") == .badRequest)
    precondition(r("GET /v/\(t).mp4 HTTP/1.1") == .video)
    precondition(r("GET /v/12345679.mp4 HTTP/1.1") == .forbidden)
    precondition(r("GET /v/\(t).mp4x HTTP/1.1") == .forbidden)
    precondition(r("GET /v/\(t).mp4?k=\(t) HTTP/1.1") == .video)
    precondition(r("GET /i/\(t).png HTTP/1.1") == .icon)
    precondition(r("GET /i/12345679.png HTTP/1.1") == .forbidden)
    precondition(r("GET /i/\(t).pngx HTTP/1.1") == .forbidden)
    precondition(iconData.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) // PNG magic: the embedded icon decodes
    let icon = CGImageSourceCreateWithData(iconData as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) } // 180x180 and opaque: iOS home-screen icon requirements
    precondition(icon?.width == 180 && icon?.height == 180)
    precondition(icon.map { [.none, .noneSkipLast, .noneSkipFirst].contains($0.alphaInfo) } == true)
    precondition(parseRange(nil, size: 100) == .full)
    precondition(parseRange("bytes=0-1", size: 100) == .partial(0, 1))
    precondition(parseRange("bytes=0-", size: 100) == .partial(0, 99))
    precondition(parseRange("bytes=10-5000", size: 100) == .partial(10, 99))
    precondition(parseRange("bytes=-10", size: 100) == .partial(90, 99))
    precondition(parseRange("bytes=-500", size: 100) == .partial(0, 99))
    precondition(parseRange("bytes=-0", size: 100) == .unsatisfiable)
    precondition(parseRange("bytes=100-", size: 100) == .unsatisfiable)
    precondition(parseRange("bytes=100-200", size: 100) == .unsatisfiable)
    precondition(parseRange("bytes=5-2", size: 100) == .full)
    precondition(parseRange("bytes=0-1,5-6", size: 100) == .full)
    precondition(parseRange("bytes=+1-2", size: 100) == .full)
    precondition(parseRange("bytes=a-b", size: 100) == .full)
    precondition(parseRange("bytes=-", size: 100) == .full)
    precondition(parseRange("bytes=1", size: 100) == .full)
    precondition(parseRange("items=0-1", size: 100) == .full)
    precondition(parseRange("bytes=99999999999999999999-", size: 100) == .unsatisfiable)
    precondition(parseRange("bytes=0-99999999999999999999", size: 100) == .partial(0, 99))
    precondition(parseRange("bytes=-99999999999999999999", size: 100) == .partial(0, 99))
    func l(_ s: String) -> Route { parseRoute(s + "\r\n\r\n", token: t, locked: true) }
    precondition(l("GET / HTTP/1.1") == .page && l("GET /?k=\(t) HTTP/1.1") == .page)
    precondition(l("GET /stream?t=1 HTTP/1.1") == .stream("1") && l("GET /ping?t=2 HTTP/1.1") == .ping("2"))
    precondition(l("POST /login HTTP/1.1") == .login && l("POST /touch?t=3 HTTP/1.1") == .touch("3"))
    precondition(l("POST /ping HTTP/1.1") == .badRequest && l("GET /login HTTP/1.1") == .notFound)
    precondition(l("GET /v/clip.mp4 HTTP/1.1") == .video && l("GET /i/icon.png HTTP/1.1") == .icon)
    precondition(l("GET /v/\(t).mp4 HTTP/1.1") == .notFound)
    precondition(r("POST /login?k=\(t) HTTP/1.1") == .badRequest && r("GET /v/clip.mp4 HTTP/1.1") == .forbidden)
    selftestAuth()
    selftestServer()
    selftestToken()
    selftestSettings()
    selftestTouch()
}

// Two sessions against the real server code, on connections that are never started: nothing is sent or posted.
func selftestServer() {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("revivescreen-\(UUID().uuidString)")
    try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let auth = Auth(dir: dir), secret = Data("12345678901234567890".utf8)
    precondition(auth.setPassword(PasswordHash("123456", rounds: 1000)!))
    let fake = "12345678"
    let server = Server(token: fake, localName: "m.local", auth: auth)
    // Server and Auth state belongs to server.queue: every access below goes through it.
    func client() -> Client {
        let c = Client(NWConnection(host: "127.0.0.1", port: 9, using: .tcp))
        server.clients[ObjectIdentifier(c)] = c
        return c
    }
    func head(_ line: String, _ s: String) -> String { "\(line) HTTP/1.1\r\nCookie: rs_s=\(s)" }
    func stream(_ s: String) -> Client {
        let c = client()
        _ = server.handle(c, head("GET /stream?t=1", s), Data())
        return c
    }
    var a = "", b = ""
    server.queue.sync {
        server.touch.allowedIP = "*"
        a = auth.newSession()!
        b = auth.newSession()!
        // no session, or only the old URL code: login page and no stream
        for target in ["/", "/?k=\(fake)", "/stream?t=9", "/stream?k=\(fake)&t=9"] {
            let c = client(), h = "GET \(target) HTTP/1.1\r\nHost: m.local:8765"
            precondition(server.page(h) == loginHTML(totp: false))
            _ = server.handle(c, h, Data())
            precondition(!c.isStream)
            server.drop(c)
        }
        precondition(server.page(head("GET /", a)) == pageHTML(nil))
        // password checks in flight stay below the client limit
        for _ in 0..<6 {
            _ = server.handle(client(), "POST /login HTTP/1.1\r\nHost: m.local:8765\r\nX-ReviveScreen: 1\r\nContent-Length: 3", Data("p=x".utf8))
        }
        precondition(server.checking == Server.maxChecks)
    }
    // wait for the password checks: each one finishes in the block that counts it down
    let deadline = Date() + 30
    while server.queue.sync(execute: { server.checking }) > 0 {
        precondition(Date() < deadline)
        Thread.sleep(forTimeInterval: 0.05)
    }
    server.queue.sync {
        let first = stream(a), intruder = stream(b)
        precondition(first.isStream && !intruder.isStream)
        precondition(server.mayTouch(client(), "1", head("POST /touch", a)) && !server.mayTouch(client(), "1", head("POST /touch", b)))
        let reload = stream(a)
        server.drop(intruder)
        server.drop(reload) // the other stream of this id stays in control
        precondition(server.mayTouch(client(), "1", head("POST /touch", a)))

        precondition(auth.setTOTP(secret) && auth.setApproval(true) && auth.requestApproval("x") != nil)
        let code = totpCode(secret, step: Int(Date().timeIntervalSince1970) / 30)
        server.finishLogin(client(), "127.0.0.1", "", code, true) // answered "busy"
        precondition(auth.matchTOTP(code) != nil)
    }
    selftestHTTP(server, auth, fake)
}

// The real listener on a free loopback port, asked by curl: without a session cookie nothing of the screen comes out.
func selftestHTTP(_ server: Server, _ auth: Auth, _ fake: String) {
    var session = ""
    server.queue.sync {
        server.dropAll()
        precondition(auth.setApproval(false))
        session = auth.newSession()!
        server.newFrame(Data("frame-bytes".utf8))
    }
    server.start(on: .any, loopback: true)
    let deadline = Date() + 5
    var port: UInt16 = 0
    while port == 0 {
        precondition(Date() < deadline, "no loopback listener")
        port = server.queue.sync { server.listener?.port?.rawValue ?? 0 }
        Thread.sleep(forTimeInterval: 0.02)
    }
    defer { server.queue.sync { server.stop() } }
    func curl(_ path: String, _ extra: [String] = []) -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        p.arguments = ["-q", "-s", "-i", "--noproxy", "*", "--max-time", "2"] + extra + ["http://127.0.0.1:\(port)\(path)"]
        p.standardOutput = out
        try! p.run()
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: d, as: UTF8.self)
    }
    func report(_ label: String, _ reply: String) {
        print("curl GET \(label) -> \(reply.components(separatedBy: "\r\n")[0])")
    }
    for path in ["/stream?t=1", "/stream?k=\(fake)&t=1"] {
        let r = curl(path)
        report(path, r)
        precondition(r.hasPrefix("HTTP/1.1 401 ") && !r.contains("--frame") && !r.contains("frame-bytes"))
    }
    for path in ["/", "/?k=\(fake)"] {
        let r = curl(path)
        report(path, r)
        precondition(r.hasPrefix("HTTP/1.1 200 ") && r.contains("<form id=\"f\">") && !r.contains("<img id=\"v\""))
    }
    // control: with the cookie the same listener does stream, so the refusals above mean something
    let r = curl("/stream?t=1", ["--cookie", "rs_s=\(session)"])
    report("/stream?t=1 (with session cookie)", r)
    precondition(r.hasPrefix("HTTP/1.1 200 ") && r.contains("frame-bytes"))
}

// 10 s black H.264 baseline + silent AAC (ffmpeg): the iPad stays awake while it plays.
let clipData = Data(base64Encoded: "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AQAAABwAAAAFAAAAAQAAAB0AAAAEAAAAAQAAAB8AAAAFAAAAAQAAACAAAAAEAAAAAQAAACIAAAAFAAAAAQAAACMAAAAEAAAAAQAAACUAAAAFAAAAAQAAACYAAAAEAAAAAQAAACkAAAAFAAAAAQAAACoAAAAEAAAAAQAAACwAAAAFAAAAAQAAAC0AAAAEAAAAAQAAAC8AAAAFAAAAAQAAADAAAAAEAAAAAQAAADIAAAAFAAAAAQAAADMAAAAEAAAAAQAAA3hzdHN6AAAAAAAAAAAAAADZAAAAEwAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAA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GCAHARggBwAAAAZBmqAR8IwBGCAHARggBwEYIAcBGCAHAAAABkGawBHwjAEYIAcBGCAHARggBwEYIAcBGCAHAAAABkGa4BHwjAEYIAcBGCAHARggBwEYIAcAAAAGQZsAEfCMARggBwEYIAcBGCAHARggBwAAAAZBmyAR8IwBGCAHARggBwEYIAcBGCAHAAAABkGbQBHwjAEYIAcBGCAHARggBwEYIAcBGCAHAAAABkGbYBHwjAEYIAcBGCAHARggBwEYIAcAAAAGQZuAEfCMARggBwEYIAcBGCAHARggBwAAAAZBm6AR8IwBGCAHARggBwEYIAcBGCAHARggBwAAAAZBm8AR8IwBGCAHARggBwEYIAcBGCAHAAAABkGb4BHwjAEYIAcBGCAHARggBwEYIAcAAAAGQZoAEfCMARggBwEYIAcBGCAHARggBwEYIAcAAAAGQZogEfCMARggBwEYIAcBGCAHARggBwAAAAZBmkAR8IwBGCAHARggBwEYIAcBGCAHAAAABkGaYBHwjAEYIAcBGCAHARggBwEYIAcBGCAHAAAABkGagBHwjAEYIAcBGCAHARggBwEYIAcAAAAGQZqgEfCMARggBwEYIAcBGCAHARggBwAAAAZBmsAR8IwBGCAHARggBwEYIAcBGCAHAAAABkGa4BHwjAEYIAcBGCAHARggBwEYIAcBGCAHAAAABkGbABHwjAEYIAcBGCAHARggBwEYIAcAAAAGQZsgEfCMARggBwEYIAcBGCAHARggBwAAAAZBm0AR8IwBGCAHARggBwEYIAcBGCAHARggBwAAAAZBm2AR8IwBGCAHARggBwEYIAcBGCAHAAAABkGbgBHwjAEYIAcBGCAHARggBwEYIAcAAAAGQZugEfCMARggBwEYIAcBGCAHARggBwEYIAcAAAAGQZvAEfCMARggBwEYIAcBGCAHARggBwAAAAZBm+AR8IwBGCAHARggBwEYIAcBGCAHAAAABkGaABDwjAEYIAcBGCAHARggBwEYIAcBGCAHAAAABkGaID/CMAEYIAcBGCAHARggBwEYIAc=")!
// 180x180 home screen icon (PNG); iOS scales it down for smaller iPads.
let iconData = Data(base64Encoded: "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")!

if CommandLine.arguments.contains("--selftest") { selftest(); print("selftest ok"); exit(0) }

// MARK: token

func loadToken(dir: URL, legacy: URL) -> String {
    let path = dir.appendingPathComponent(".token").path
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) // may pre-exist with wider rights
    } catch { die("cannot create \(dir.path): \(error.localizedDescription)") }
    func valid(_ s: String) -> Bool { s.utf8.count == 8 && s.utf8.allSatisfy { (48...57).contains($0) } }
    if let s = try? String(contentsOfFile: path, encoding: .utf8) {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if valid(t) {
            if chmod(path, 0o600) != 0 { die("cannot protect \(path): \(String(cString: strerror(errno)))") }
            return t
        }
        unlink(path) // present but invalid
    }
    // older builds kept the token next to the bundle: move it, so the iPad bookmark keeps working
    var migrated: String?
    if let s = try? String(contentsOf: legacy, encoding: .utf8) {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if valid(t) { migrated = t }
    }
    var g = SystemRandomNumberGenerator()
    let t = migrated ?? String((0..<8).map { _ in "0123456789".randomElement(using: &g)! })
    let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    if fd < 0 { die("cannot create \(path): \(String(cString: strerror(errno)))") }
    let ok = write(fd, t, 8) == 8
    close(fd)
    if !ok { unlink(path); die("cannot write \(path)") }
    if migrated != nil { unlink(legacy.path) } // only after the new copy is safely written
    return t
}

// MARK: virtual display

var vdisplay: CGVirtualDisplay? // keeps the display alive for the process lifetime

func makeDisplay(_ res: Resolution) -> CGDirectDisplayID {
    let d = CGVirtualDisplayDescriptor()
    d.queue = DispatchQueue(label: "revivescreen.vd")
    d.name = "ReviveScreen"
    d.maxPixelsWide = UInt32(res.width)
    d.maxPixelsHigh = UInt32(res.height)
    d.sizeInMillimeters = CGSize(width: 197, height: (197 * Double(res.height) / Double(res.width)).rounded())
    d.vendorID = 0x1A2B
    d.productID = 0x0002
    d.serialNum = 0x0001
    d.terminationHandler = { _, _ in }
    let v: CGVirtualDisplay? = CGVirtualDisplay(descriptor: d)
    guard let vd = v else { die("cannot create virtual display") }
    let s = CGVirtualDisplaySettings()
    s.hiDPI = 0
    s.modes = [CGVirtualDisplayMode(width: UInt32(res.width), height: UInt32(res.height), refreshRate: 60)]
    let id = vd.displayID
    if id == 0 { die("virtual display has id 0") }
    if !vd.apply(s) { die("applySettings failed") }
    vdisplay = vd
    Thread.sleep(forTimeInterval: 1)
    if CGDisplayIsInMirrorSet(id) != 0 {
        var cfg: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&cfg) == .success {
            CGConfigureDisplayMirrorOfDisplay(cfg, id, kCGNullDirectDisplay)
            CGCompleteDisplayConfiguration(cfg, .forSession)
        }
    }
    return id
}

// MARK: HTTP server

final class Client {
    let conn: NWConnection
    var buf = Data()
    var headerDone = false, isStream = false, sending = false, done = false
    var lastSeq = 0, sendID = 0
    var streamID = ""
    var session: String? // set on streams opened while a password is on
    var owner = "" // of a stream: session hash, or address without a password
    init(_ c: NWConnection) { conn = c }
}

final class Server {
    let queue = DispatchQueue(label: "revivescreen.srv") // all state lives here
    let token: String
    var clients: [ObjectIdentifier: Client] = [:]
    var latest: Data?
    var seq = 0
    var listener: NWListener?
    let localName: String
    let touch: TouchControl
    let auth: Auth
    private let kdf = DispatchQueue(label: "revivescreen.kdf") // password hashing is slow by design
    static let controllerIdle = 5.0
    private var controller: (id: String, last: TimeInterval)? // one at a time while a password is on
    private var sweeper: DispatchSourceTimer?
    static let maxChecks = 4 // below the 16 client slots, so waiting logins cannot take them all
    private(set) var checking = 0
    init(token: String, localName: String, auth: Auth) {
        self.auth = auth
        self.token = token
        self.localName = localName
        touch = TouchControl(queue: queue)
    }

    // loopback: for the self-test, which must not listen on the network or on the real port
    func start(on port: NWEndpoint.Port = 8765, loopback: Bool = false) {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        if loopback { params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port) }
        guard let l = try? loopback ? NWListener(using: params) : NWListener(using: params, on: port) else { die("cannot listen on \(port)") }
        l.stateUpdateHandler = { if case .failed(let e) = $0 { die("listener failed (port busy?): \(e)") } }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: queue)
        listener = l
        // an idle screen sends no frames: close expired sessions anyway
        let s = DispatchSource.makeTimerSource(queue: queue)
        s.schedule(deadline: .now() + 2, repeating: 2)
        s.setEventHandler { [weak self] in self?.dropExpired() }
        s.resume()
        sweeper = s
    }

    func stop() {
        listener?.cancel()
        sweeper?.cancel()
        dropAll()
    }

    func dropExpired() {
        for c in Array(clients.values) where c.isStream {
            if let h = c.session, !auth.isLive(h) { drop(c) }
        }
    }

    // After a settings change: nobody stays connected and no button stays down.
    func dropAll() {
        touch.allowedIP = nil // releases a held button; the menu restores the permission if it still applies
        controller = nil
        for c in Array(clients.values) { drop(c) }
    }

    func accept(_ c: NWConnection) {
        if clients.count >= 16 { c.cancel(); return }
        let cl = Client(c)
        clients[ObjectIdentifier(cl)] = cl
        c.stateUpdateHandler = { [weak self, weak cl] st in
            guard let self, let cl else { return }
            switch st { case .failed, .cancelled: self.drop(cl); default: break }
        }
        c.start(queue: queue)
        receive(cl)
        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak cl] in
            if let self, let cl, !cl.headerDone { self.drop(cl) }
        }
    }

    func drop(_ cl: Client) {
        if cl.done { return }
        cl.done = true
        clients[ObjectIdentifier(cl)] = nil
        if cl.isStream && !clients.values.contains(where: { $0.isStream && $0.streamID == cl.streamID }) {
            touch.streamDropped(cl.streamID)
            if controller?.id == cl.streamID { controller = nil }
        }
        cl.conn.cancel()
    }

    func receive(_ cl: Client) {
        cl.conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak cl] data, _, eof, err in
            guard let self, let cl, !cl.done else { return }
            if err != nil { self.drop(cl); return }
            if let d = data, !cl.headerDone {
                cl.buf.append(d)
                if cl.buf.count > 8192 { self.drop(cl); return }
                if let r = cl.buf.range(of: Data("\r\n\r\n".utf8)) {
                    // false only while a touch body is incomplete: the header deadline and EOF drop then cover it too
                    cl.headerDone = self.handle(cl, String(decoding: cl.buf[..<r.lowerBound], as: UTF8.self), cl.buf[r.upperBound...])
                }
            }
            if eof && (cl.isStream || !cl.headerDone) { self.drop(cl); return }
            if !cl.headerDone || cl.isStream { self.receive(cl) } // stream: keep reading to notice disconnect
        }
    }

    func session(_ head: String) -> String? { auth.session(cookieValue(head, "rs_s")) }

    // Touch needs the stream of this id to be alive and both to come from the allowed iPad.
    // With a password: both need the same session instead, and no other device may be in control.
    func mayTouch(_ cl: Client, _ id: String, _ head: String) -> Bool {
        guard let ip = touch.allowedIP else { return false }
        if auth.enabled {
            guard let h = session(head), clients.values.contains(where: { $0.isStream && $0.streamID == id && $0.session == h }) else { return false }
            guard let c = controller, c.id != id else { return true }
            return ProcessInfo.processInfo.systemUptime - c.last >= Server.controllerIdle
        }
        guard clientIP(cl.conn) == ip else { return false }
        return clients.values.contains { $0.isStream && $0.streamID == id && clientIP($0.conn) == ip }
    }

    func headersOK(_ head: String) -> Bool {
        let names: [String?] = [nil] + lanIPs() // the Mac may have Ethernet and Wi-Fi addresses
        return names.contains { touchHeadersOK(head, localName: localName, lanIP: $0) }
    }

    // false: wait for the rest of the body
    func handleTouch(_ cl: Client, _ id: String, _ head: String, _ body: Data) -> Bool {
        if auth.enabled && session(head) == nil { unauthorized(cl); return true }
        guard mayTouch(cl, id, head), headersOK(head),
              touch.display != nil else {
            reply(cl, 403, "Forbidden", "text/plain", "forbidden")
            return true
        }
        switch touchBodyLength(head) {
        case .bad: reply(cl, 400, "Bad Request", "text/plain", "bad request")
        case .tooLarge: reply(cl, 413, "Payload Too Large", "text/plain", "too large")
        case .ok(let n):
            if body.count < n { return false }
            let admitted = touch.admit()
            let events = parseTouch(body.prefix(n))
            if auth.enabled && events != nil {
                if controller?.id != id { touch.release() }
                controller = (id, ProcessInfo.processInfo.systemUptime)
            }
            if let events { touch.apply(id, events, admitted: admitted) }
            if !admitted { reply(cl, 429, "Too Many Requests", "text/plain", "too many requests") }
            else if events == nil { reply(cl, 400, "Bad Request", "text/plain", "bad request") }
            else { reply(cl, 200, "OK", "text/plain", "ok") }
        }
        return true
    }

    func unauthorized(_ cl: Client) { reply(cl, 401, "Unauthorized", "text/plain", "unauthorized") }

    // false: wait for the rest of the body
    func handleLogin(_ cl: Client, _ head: String, _ body: Data) -> Bool {
        guard headersOK(head), let ip = clientIP(cl.conn) else { reply(cl, 403, "Forbidden", "text/plain", "forbidden"); return true }
        switch touchBodyLength(head) {
        case .bad: reply(cl, 400, "Bad Request", "text/plain", "bad request")
        case .tooLarge: reply(cl, 413, "Payload Too Large", "text/plain", "too large")
        case .ok(let n):
            if body.count < n { return false }
            let form = parseForm(body.prefix(n))
            if let id = form["w"] {
                switch auth.poll(id, ip) {
                case .wait: reply(cl, 200, "OK", "text/plain", "wait")
                case .denied: reply(cl, 403, "Forbidden", "text/plain", "denied")
                case .granted:
                    if let d = auth.newDevice() { grant(cl, device: d) } else { notSaved(cl) }
                }
                return true
            }
            guard checking < Server.maxChecks else { reply(cl, 503, "Service Unavailable", "text/plain", "busy"); return true }
            guard auth.begin(ip) else { reply(cl, 429, "Too Many Requests", "text/plain", "locked"); return true }
            let record = auth.password, password = form["p"] ?? ""
            checking += 1
            kdf.async { [weak self] in
                let ok = record?.verify(password) ?? false
                self?.queue.async { self?.checking -= 1; self?.finishLogin(cl, ip, head, form["c"] ?? "", ok && record == self?.auth.password) }
            }
        }
        return true
    }

    func finishLogin(_ cl: Client, _ ip: String, _ head: String, _ code: String, _ passwordOK: Bool) {
        let step = passwordOK ? auth.matchTOTP(code) : nil
        auth.end(ip, success: step != nil)
        if cl.done { return }
        guard let step else { reply(cl, 403, "Forbidden", "text/plain", "denied"); return }
        guard auth.approvalOn && !auth.isDevice(cookieValue(head, "rs_d")) else {
            if auth.useTOTP(step) { grant(cl) } else { notSaved(cl) }
            return
        }
        guard let id = auth.requestApproval(ip) else { reply(cl, 503, "Service Unavailable", "text/plain", "busy"); return }
        guard auth.useTOTP(step) else { auth.cancelApproval(); notSaved(cl); return } // only now: a "busy" answer must leave the code usable
        reply(cl, 200, "OK", "text/plain", "pending \(id)")
        // common modes: shows even while the menu is open, and leaves the main queue free while the dialog is up
        let until = Date() + Auth.approvalLife
        RunLoop.main.perform(inModes: [.common]) {
            let allow = askApproval(ip, until: until)
            self.queue.async { self.auth.decide(id, allow: allow) }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    func notSaved(_ cl: Client) { reply(cl, 500, "Internal Server Error", "text/plain", "not saved") }

    func grant(_ cl: Client, device: String? = nil) {
        func cookie(_ name: String, _ value: String, _ life: TimeInterval) -> String {
            "Set-Cookie: \(name)=\(value); Max-Age=\(Int(life)); Path=/; HttpOnly; SameSite=Strict"
        }
        guard let session = auth.newSession() else { notSaved(cl); return }
        var headers = [cookie("rs_s", session, Auth.sessionLife)]
        if let device { headers.append(cookie("rs_d", device, Auth.deviceLife)) }
        reply(cl, 200, "OK", "text/plain", Data("ok".utf8), headers)
    }

    func page(_ head: String) -> String {
        if !auth.enabled { return pageHTML(token) }
        return session(head) != nil ? pageHTML(nil) : loginHTML(totp: auth.totpOn)
    }

    // false: the request is not complete yet
    func handle(_ cl: Client, _ head: String, _ body: Data) -> Bool {
        let locked = auth.enabled
        switch parseRoute(head, token: token, locked: locked) {
        case .page: reply(cl, 200, "OK", "text/html; charset=utf-8", page(head))
        case .login: return handleLogin(cl, head, body)
        case .ping(let id): // "0" tells the page its stream is gone (drop or server restart), "2" that it may send touches
            if locked && session(head) == nil { unauthorized(cl); break }
            let owner = session(head) ?? clientIP(cl.conn) ?? ""
            let alive = clients.values.contains { $0.isStream && $0.streamID == id && (!locked || $0.owner == owner) }
            reply(cl, 200, "OK", "text/plain", mayTouch(cl, id, head) ? "2" : alive ? "1" : "0")
        case .touch(let id): return handleTouch(cl, id, head, body)
        case .forbidden: // delay slows guessing of the short key (max 16 clients at once)
            queue.asyncAfter(deadline: .now() + 1) { [weak self, weak cl] in
                if let self, let cl, !cl.done { self.reply(cl, 403, "Forbidden", "text/plain", "forbidden") }
            }
        case .video:
            let size = clipData.count
            let rh = head.components(separatedBy: "\r\n").dropFirst().first { $0.lowercased().hasPrefix("range:") }.map { String($0.dropFirst(6)) }
            switch parseRange(rh, size: size) {
            case .full: reply(cl, 200, "OK", "video/mp4", clipData, ["Accept-Ranges: bytes"])
            case .partial(let a, let b):
                reply(cl, 206, "Partial Content", "video/mp4", clipData.subdata(in: a..<(b + 1)), ["Accept-Ranges: bytes", "Content-Range: bytes \(a)-\(b)/\(size)"])
            case .unsatisfiable:
                reply(cl, 416, "Range Not Satisfiable", "video/mp4", Data(), ["Accept-Ranges: bytes", "Content-Range: bytes */\(size)"])
            }
        case .icon: reply(cl, 200, "OK", "image/png", iconData)
        case .notFound: reply(cl, 404, "Not Found", "text/plain", "not found")
        case .badRequest: reply(cl, 400, "Bad Request", "text/plain", "bad request")
        case .stream(let id):
            if locked {
                guard let h = session(head) else { unauthorized(cl); break }
                cl.session = h
            }
            // a stream id belongs to one owner, so control state keyed by it cannot be shared or cleared by another
            let owner = cl.session ?? clientIP(cl.conn) ?? ""
            if clients.values.contains(where: { $0.isStream && $0.streamID == id && $0.owner != owner }) {
                reply(cl, 409, "Conflict", "text/plain", "stream id in use")
                break
            }
            cl.owner = owner
            cl.isStream = true
            cl.streamID = id
            send(cl, Data("HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=frame\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n--frame\r\n".utf8), close: false)
        }
        return true
    }

    func reply(_ cl: Client, _ code: Int, _ reason: String, _ type: String, _ body: String) {
        reply(cl, code, reason, type, Data(body.utf8))
    }

    func reply(_ cl: Client, _ code: Int, _ reason: String, _ type: String, _ b: Data, _ extra: [String] = []) {
        let x = extra.map { $0 + "\r\n" }.joined()
        var d = Data("HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(b.count)\r\n\(x)Connection: close\r\nCache-Control: no-store\r\n\r\n".utf8)
        d.append(b)
        send(cl, d, close: true)
    }

    // Sets `sending` until the data is processed; then closes or pumps the next frame.
    func send(_ cl: Client, _ d: Data, close: Bool) {
        cl.sending = true
        cl.sendID += 1
        let id = cl.sendID
        cl.conn.send(content: d, completion: .contentProcessed { [weak self, weak cl] err in
            guard let self, let cl, !cl.done else { return }
            if err != nil || close { self.drop(cl); return }
            cl.sending = false
            self.pump(cl)
        })
        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak cl] in
            if let self, let cl, cl.sending, cl.sendID == id { self.drop(cl) }
        }
    }

    func pump(_ cl: Client) {
        guard cl.isStream, !cl.sending, !cl.done, let j = latest, cl.lastSeq != seq else { return }
        cl.lastSeq = seq
        var d = Data("Content-Type: image/jpeg\r\nContent-Length: \(j.count)\r\n\r\n".utf8)
        d.append(j)
        d.append(Data("\r\n--frame\r\n".utf8))
        send(cl, d, close: false)
    }

    func newFrame(_ jpg: Data) {
        latest = jpg
        seq += 1
        dropExpired()
        for c in Array(clients.values) { pump(c) }
    }
}

func headHTML(_ icon: String) -> String {
    """
    <!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
    <meta name="apple-mobile-web-app-capable" content="yes">
    <meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
    <link rel="apple-touch-icon" sizes="180x180" href="/i/\(icon).png">
    <title>ReviveScreen</title>
    """
}

func loginHTML(totp: Bool) -> String {
    let code = totp ? #"<input id="c" type="tel" maxlength="6" autocomplete="off" placeholder="Authenticator code" aria-label="Authenticator code">"# : ""
    return headHTML("icon") + """

    <style>html,body{margin:0;background:#000;color:#fff;font:16px sans-serif;text-align:center}form{margin:20% auto 0;width:260px}input,button{display:block;box-sizing:border-box;width:100%;margin:0 0 12px;padding:10px;font-size:16px;border-radius:6px;border:0}button{background:#07f;color:#fff}</style></head>
    <body><form id="f"><input id="p" type="password"
    autocomplete="current-password"
    placeholder="Password"
    aria-label="Password">\(code)<button id="b">Sign in</button><div id="m" role="status"></div></form>
    <script>
    var f=document.getElementById("f"),p=document.getElementById("p"),c=document.getElementById("c"),b=document.getElementById("b"),m=document.getElementById("m");
    function say(t,wait){m.textContent=t;b.disabled=!!wait;}
    function send(body){
      var x=new XMLHttpRequest();
      x.open("POST","/login");
      x.setRequestHeader("X-ReviveScreen","1");
      x.timeout=15000;
      x.ontimeout=x.onerror=function(){say("Cannot reach the Mac.");};
      x.onload=function(){
        var r=x.responseText;
        if(r==="ok"){location.reload();return;}
        if(r==="wait"){poll(body);return;}
        if(r.indexOf("pending ")===0){say("Allow this device on the Mac.",true);poll("w="+r.slice(8));return;}
        say(r==="locked"?"Too many attempts. Wait, then retry.":r==="busy"?"Busy, or approval is not available now. Wait a few minutes.":"Access denied.");
      };
      x.send(body);
    }
    function poll(body){setTimeout(function(){send(body);},2000);}
    f.addEventListener("submit",function(e){
      e.preventDefault();
      if(b.disabled){return;}
      say("Checking...",true);
      send("p="+encodeURIComponent(p.value)+"&c="+(c?encodeURIComponent(c.value):""));
    },false);
    </script></body></html>
    """
}

// token nil: a password is on and the session cookie authorizes the requests.
func pageHTML(_ token: String?) -> String {
    let h = headHTML("__I__") + """

    <style>html,body{margin:0;background:#000;height:100%;overflow:hidden}img{position:absolute;top:0;left:0;width:100%;height:100%;object-fit:contain;-webkit-touch-callout:none;-webkit-user-select:none}#w{position:absolute;top:0;left:0;width:1px;height:1px;opacity:0.01;pointer-events:none}#h{position:fixed;bottom:12px;left:0;right:0;text-align:center;color:#fff;opacity:0.5;font:14px sans-serif;pointer-events:none}</style></head>
    <body><img id="v"><video id="w" loop preload="auto" webkit-playsinline playsinline src="/v/__V__.mp4"></video><div id="h">Tap to keep the screen on</div>
    <script>
    var Q="__Q__",img=document.getElementById("v"),vid=document.getElementById("w"),hint=document.getElementById("h"),S,alive=true,touchOn=false;
    function load(){S=Date.now();img.src="/stream"+Q+S;}
    function play(){try{var p=vid.play();if(p&&p.catch){p.catch(function(){});}}catch(e){}}
    function pause(){try{vid.pause();}catch(e){}}
    function tap(){if(vid.paused){play();}}
    load();
    vid.addEventListener("playing",function(){hint.style.display="none";},false);
    document.addEventListener("touchend",tap,false);
    document.addEventListener("click",tap,false);
    document.addEventListener("touchmove",function(e){e.preventDefault();},false);
    setInterval(function(){
      var x=new XMLHttpRequest();
      x.open("GET","/ping"+Q+S);
      x.timeout=2500;
      x.ontimeout=function(){alive=false;off();pause();};
      x.onerror=function(){alive=false;off();pause();};
      x.onload=function(){
        if(x.status===401){location.reload();return;}
        if(x.status!==200){alive=false;off();pause();return;}
        if(x.responseText==="2"){on();}else{off();}
        if(touchOn||x.responseText==="1"){
          alive=true;
          if(vid.paused){hint.style.display="block";if(vid.error){try{vid.load();}catch(e){}}play();}
        }else{alive=false;pause();load();}
      };
      x.send();
    },3000);
    // touch control. mode: "" idle, wait, hold, scroll, drag, pinch, dead (ignore until all fingers are up)
    var q=[],seq=0,busy=false,sentMove=0,wait=0,mode="",finger=null,sx,sy,su,sv,lastU,lastV,hold=0,press=0,base=0,firstTap=true,skip=false;
    function moving(k){return k==="m"||k==="s"||k==="h"||k==="w";}
    function clamp(n){return Math.max(-2000,Math.min(2000,n));}
    // x: the extra fields of a key or text line, or the wheel deltas
    function push(k,u,v,x){
      var e={k:k,u:u,v:v,x:x},last=q[q.length-1];
      if(moving(k)&&last&&last.k===k){
        if(k==="w"){e.x=[clamp(last.x[0]+x[0]),clamp(last.x[1]+x[1])];}
        q[q.length-1]=e;
      }else{q.push(e);}
      if(k!=="t"&&k!=="k"){lastU=u;lastV=v;} // keys carry no position: a held drag keeps its own
      clearTimeout(hold);
      if(mode==="drag"){hold=setTimeout(still,300);}
      pump();
    }
    // the Mac releases a press after 2 s of silence
    function still(){if(touchOn&&mode==="drag"){push("m",lastU,lastV);}}
    // ends the current gesture; only a drag holds a button on the Mac
    function stop(next){
      var was=mode;
      mode=next;
      clearTimeout(press);clearTimeout(hold);
      if(was==="drag"){push("u",lastU,lastV);}
    }
    function off(){touchOn=false;q=[];mode="dead";mdown=false;clearTimeout(press);clearTimeout(hold);keys(false);}
    function on(){touchOn=true;keys(true);}
    function pump(){
      if(busy||!q.length){return;}
      var now=Date.now(),b,body="",i,x;
      if(q.length===1&&moving(q[0].k)&&now-sentMove<33){
        if(!wait){wait=setTimeout(function(){wait=0;pump();},33-(now-sentMove));}
        return;
      }
      b=q.splice(0,16);
      for(i=0;i<b.length;i++){
        if(moving(b[i].k)){sentMove=now;}
        seq++;
        body+=seq+" "+b[i].k+" "+b[i].u+" "+b[i].v+(b[i].x===undefined?"":" "+[].concat(b[i].x).join(" "))+"\\n";
      }
      x=new XMLHttpRequest();
      busy=true;
      x.open("POST","/touch"+Q+S);
      x.setRequestHeader("X-ReviveScreen","1");
      x.timeout=2500;
      x.ontimeout=x.onerror=function(){busy=false;q=[];};
      x.onload=function(){
        busy=false;
        if(x.status===401){location.reload();}
        else if(x.status===403){off();}else if(x.status!==200){q=[];}
        pump();
      };
      x.send(body);
    }
    // position on the picture as [u,v]; null without a picture, or in the black bars when inside is set
    function at(t,inside){
      var r=img.getBoundingClientRect(),w=img.naturalWidth,h=img.naturalHeight,k,u,v;
      if(!w||!h||!r.width||!r.height){return null;}
      k=Math.min(r.width/w,r.height/h);
      u=(t.clientX-r.left-(r.width-w*k)/2)/(w*k);
      v=(t.clientY-r.top-(r.height-h*k)/2)/(h*k);
      if(inside&&(u<0||u>1||v<0||v>1)){return null;}
      return [Math.max(0,Math.min(1,u)).toFixed(5),Math.max(0,Math.min(1,v)).toFixed(5)];
    }
    function mine(e){
      var i;
      for(i=0;i<e.changedTouches.length;i++){if(e.changedTouches[i].identifier===finger){return e.changedTouches[i];}}
      return null;
    }
    function far(dx,dy){return Math.sqrt(dx*dx+dy*dy);}
    function gap(l){return far(l[0].clientX-l[1].clientX,l[0].clientY-l[1].clientY);}
    function pinch(l){
      var d,k,p;
      if(l.length!==2){return;}
      d=gap(l);
      if(!d){return;}
      if(!base){base=d;return;}
      if(d/base>=1.2){k="i";}else if(d/base<=1/1.2){k="o";}else{return;}
      p=at({clientX:(l[0].clientX+l[1].clientX)/2,clientY:(l[0].clientY+l[1].clientY)/2},false);
      if(p){base=d;push(k,p[0],p[1]);}
    }
    img.addEventListener("touchstart",function(e){
      var t,p,fresh=e.touches.length===e.changedTouches.length;
      if(!touchOn){return;}
      if(fresh){stop("");skip=false;}
      // the first tap on a paused video only starts it, so it stays a plain tap
      if(firstTap&&fresh&&e.touches.length===1&&vid.paused&&!vid.error){firstTap=false;skip=true;return;}
      e.preventDefault();
      if(skip){return;}
      if(e.touches.length===2&&mode!=="drag"&&mode!=="dead"){stop("pinch");base=gap(e.touches);return;}
      if(e.touches.length!==1){stop("dead");return;}
      t=e.changedTouches[0];
      p=at(t,true);
      if(p){
        finger=t.identifier;sx=t.clientX;sy=t.clientY;su=p[0];sv=p[1];
        mode="wait";
        press=setTimeout(function(){if(mode==="wait"){mode="hold";}},400);
      }
    },false);
    img.addEventListener("touchmove",function(e){
      var t,p;
      if(!touchOn||skip){return;}
      e.preventDefault();
      if(mode==="pinch"){pinch(e.touches);return;}
      t=mine(e);
      p=t&&at(t,false);
      if(!p){return;}
      if(mode==="wait"||mode==="hold"){
        if(far(t.clientX-sx,t.clientY-sy)<=10){return;}
        clearTimeout(press);
        if(mode==="wait"){mode="scroll";push("b",su,sv);}else{mode="drag";push("d",su,sv);}
      }
      if(mode==="scroll"){push("s",p[0],p[1]);}else if(mode==="drag"){push("m",p[0],p[1]);}
    },false);
    img.addEventListener("touchend",function(e){
      var t,p;
      if(!touchOn||skip){return;}
      e.preventDefault();
      if(mode==="pinch"){stop("dead");return;}
      t=mine(e);
      if(!t||mode==="dead"){return;}
      p=at(t,false);
      if(mode==="wait"){push("c",su,sv);}
      else if(mode==="hold"){push("r",su,sv);}
      else if(mode==="scroll"&&p&&(p[0]!==lastU||p[1]!==lastV)){push("s",p[0],p[1]);}
      else if(mode==="drag"&&p){lastU=p[0];lastV=p[1];}
      stop("");
    },false);
    img.addEventListener("touchcancel",function(e){
      if(!touchOn||skip){return;}
      e.preventDefault();
      stop("dead");
    },false);
    img.addEventListener("gesturestart",function(e){if(touchOn){e.preventDefault();}},false);
    // desktop mouse. iOS also sends mouse events after a touch: those are ignored, or a tap would click twice
    var mdown=false,touched=0,fingers=0;
    // no button pressed any more: it was released where no mouseup reached the page
    function released(e){return e.buttons!==undefined?!(e.buttons&1):e.which===0;}
    // a long press can raise contextmenu while the finger is still down: the gesture already sends the right click
    function touching(e){touched=Date.now();fingers=e.touches.length;}
    document.addEventListener("touchstart",touching,false);
    document.addEventListener("touchend",touching,false);
    document.addEventListener("touchcancel",touching,false);
    function mouse(){return touchOn&&!fingers&&Date.now()-touched>800;}
    function mouseUp(e){
      var p;
      if(!mdown){return;}
      mdown=false;
      p=e&&at(e,false);
      if(p){lastU=p[0];lastV=p[1];}
      stop("");
    }
    img.addEventListener("mousedown",function(e){
      var p;
      if(!mouse()){return;}
      e.preventDefault();
      // Ctrl+click on a Mac is a right click: contextmenu sends it
      p=e.button===0&&!(APPLE&&e.ctrlKey)&&at(e,true);
      if(p){stop("");mode="drag";mdown=true;push("p",p[0],p[1]);}
    },false);
    window.addEventListener("mousemove",function(e){
      var p;
      if(!mouse()){return;}
      if(mdown&&released(e)){mouseUp(e);return;}
      p=at(e,!mdown);
      if(p&&(mdown||e.target===img)){push(mdown?"m":"h",p[0],p[1]);}
    },false);
    window.addEventListener("mouseup",function(e){if(e.button===0){mouseUp(e);}},false);
    window.addEventListener("blur",function(){mouseUp();},false);
    img.addEventListener("contextmenu",function(e){
      var p;
      e.preventDefault();
      if(!mouse()){return;}
      mouseUp(e);
      p=at(e,true);
      if(p){push("r",p[0],p[1]);}
    },false);
    img.addEventListener("wheel",function(e){
      var p,k=e.deltaMode===1?40:e.deltaMode===2?800:1,dx,dy;
      if(!mouse()){return;}
      e.preventDefault();
      p=at(e,true);
      dx=clamp(Math.round(-e.deltaX*k));dy=clamp(Math.round(-e.deltaY*k));
      if(p&&(dx||dy)){push("w",p[0],p[1],[dx,dy]);}
    },false);
    // keyboard. Mac virtual key codes, by KeyboardEvent.code and, where that is missing, by keyCode
    var CODES={KeyA:0,KeyS:1,KeyD:2,KeyF:3,KeyH:4,KeyG:5,KeyZ:6,KeyX:7,KeyC:8,KeyV:9,IntlBackslash:10,KeyB:11,KeyQ:12,KeyW:13,KeyE:14,KeyR:15,KeyY:16,KeyT:17,
      Digit1:18,Digit2:19,Digit3:20,Digit4:21,Digit6:22,Digit5:23,Equal:24,Digit9:25,Digit7:26,Minus:27,Digit8:28,Digit0:29,BracketRight:30,KeyO:31,KeyU:32,BracketLeft:33,
      KeyI:34,KeyP:35,Enter:36,KeyL:37,KeyJ:38,Quote:39,KeyK:40,Semicolon:41,Backslash:42,Comma:43,Slash:44,KeyN:45,KeyM:46,Period:47,Tab:48,Space:49,Backquote:50,
      Backspace:51,Escape:53,NumpadDecimal:65,NumpadMultiply:67,NumpadAdd:69,NumpadDivide:75,NumpadEnter:76,NumpadSubtract:78,NumpadEqual:81,Numpad0:82,Numpad1:83,
      Numpad2:84,Numpad3:85,Numpad4:86,Numpad5:87,Numpad6:88,Numpad7:89,Numpad8:91,Numpad9:92,F5:96,F6:97,F7:98,F3:99,F8:100,F9:101,F11:103,F10:109,F12:111,
      Home:115,PageUp:116,Delete:117,F4:118,End:119,F2:120,PageDown:121,F1:122,ArrowLeft:123,ArrowRight:124,ArrowDown:125,ArrowUp:126};
    var OLD={8:"Backspace",9:"Tab",13:"Enter",27:"Escape",32:"Space",33:"PageUp",34:"PageDown",35:"End",36:"Home",37:"ArrowLeft",38:"ArrowUp",39:"ArrowRight",40:"ArrowDown",
      46:"Delete",186:"Semicolon",187:"Equal",188:"Comma",189:"Minus",190:"Period",191:"Slash",192:"Backquote",219:"BracketLeft",220:"Backslash",221:"BracketRight",222:"Quote"};
    var APPLE=/Mac|iPad|iPhone|iPod/.test(navigator.platform),listening=false;
    function keyName(e){
      var n=e.keyCode;
      if(e.code){return e.code;}
      if(n>=65&&n<=90){return "Key"+String.fromCharCode(n);}
      if(n>=48&&n<=57){return "Digit"+(n-48);}
      if(n>=112&&n<=123){return "F"+(n-111);}
      return OLD[n];
    }
    function type(c){push("t",0,0,c.toString(16));}
    // the code point of a key that produces one character, else 0
    function printable(k){
      var a;
      if(!k){return 0;}
      a=k.charCodeAt(0);
      if(k.length===1){return a;}
      if(k.length===2&&a>=0xd800&&a<=0xdbff){return (a-0xd800)*1024+k.charCodeAt(1)-0xdc00+65536;}
      return 0;
    }
    function keydown(e){
      var c=printable(e.key),n=keyName(e),graph=e.getModifierState&&e.getModifierState("AltGraph"),mods;
      // shortcut: dead keys and input methods are not composed; type those characters on the Mac
      if(e.isComposing||e.key==="Dead"||e.key==="Process"){return;}
      if(c&&(graph||!(e.ctrlKey||e.metaKey))){e.preventDefault();type(c);return;}
      // without e.key the character arrives with keypress
      if(e.key===undefined&&!(e.ctrlKey||e.metaKey)&&(!OLD[e.keyCode]||e.keyCode>=186||e.keyCode===32)&&!(e.keyCode>=112&&e.keyCode<=123)){return;}
      if(!CODES.hasOwnProperty(n)){return;}
      e.preventDefault();
      mods=(e.shiftKey?1:0)+(e.altKey?4:0);
      if(APPLE){mods+=(e.ctrlKey?2:0)+(e.metaKey?8:0);}else{mods+=e.ctrlKey?8:0;}
      push("k",0,0,[CODES[n],mods]);
    }
    function keypress(e){
      if(e.key===undefined&&e.charCode>=32&&!e.ctrlKey&&!e.metaKey){e.preventDefault();type(e.charCode);}
    }
    function keys(want){
      var f;
      if(want===listening){return;}
      listening=want;
      f=want?"addEventListener":"removeEventListener";
      document[f]("keydown",keydown,false);
      document[f]("keypress",keypress,false);
    }
    </script></body></html>
    """
    return h.replacingOccurrences(of: "__I__", with: token ?? "icon")
        .replacingOccurrences(of: "__V__", with: token ?? "clip")
        .replacingOccurrences(of: "__Q__", with: token.map { "?k=\($0)&t=" } ?? "?t=")
}

// MARK: capture

final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    let ci = CIContext()
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let opts = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.6]

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = att.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb),
              let jpg = ci.jpegRepresentation(of: CIImage(cvPixelBuffer: pb), colorSpace: cs, options: opts) else { return }
        server.queue.async { server.newFrame(jpg) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        print("capture stopped: \(error)")
        Task { @MainActor in
            guard stream === scStream else { return }
            scStream = nil
            if (error as? SCStreamError)?.code == .userStopped { captureStoppedByUser = true }
        }
    }
}

let capture = Capture()
var scStream: SCStream? { // strong refs: stream and output must outlive the task
    didSet { // touches map onto the captured display, and only while it is captured
        let id = scStream == nil ? nil : captureParams?.id
        server.queue.async { server.touch.display = id }
    }
}
var captureStarting = false
var captureStarted = false // true after the first successful start
var captureStoppedByUser = false
var captureParams: (res: Resolution, mirror: Bool, id: CGDirectDisplayID)? // session parameters, reused on restart

func startCapture(_ id: CGDirectDisplayID, _ res: Resolution, mirror: Bool) {
    captureStarting = true
    captureParams = (res, mirror, id)
    Task { @MainActor in
        defer { captureStarting = false }
        var disp: SCDisplay?
        for _ in 0..<10 {
            if let c = try? await SCShareableContent.current, let d = c.displays.first(where: { $0.displayID == id }) { disp = d; break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        guard let d = disp else {
            if !captureStarted { die("display not found by ScreenCaptureKit") }
            print("display not found by ScreenCaptureKit")
            return
        }
        let cfg = SCStreamConfiguration()
        // mirror: fit the main display's aspect inside the chosen size; the page centers it
        let out = mirror ? res.fitting(width: d.width, height: d.height) : res
        cfg.width = out.width
        cfg.height = out.height
        cfg.scalesToFit = true
        cfg.showsCursor = true
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 20)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.queueDepth = 3
        do {
            let s = SCStream(filter: SCContentFilter(display: d, excludingWindows: []), configuration: cfg, delegate: capture)
            try s.addStreamOutput(capture, type: .screen, sampleHandlerQueue: DispatchQueue(label: "revivescreen.cap"))
            scStream = s
            try await s.startCapture()
            captureStarted = true
        } catch {
            scStream = nil
            if !captureStarted { die("capture start failed: \(error)") }
            print("capture start failed: \(error)")
        }
    }
}

// MARK: main

let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ReviveScreen")
let token = loadToken(dir: support, legacy: Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(".token"))
let settings = Settings(.standard)
_ = NSApplication.shared
NSApplication.shared.setActivationPolicy(.accessory)
var host = ProcessInfo.processInfo.hostName
host = (host.split(separator: ".").first.map(String.init) ?? host) + ".local"
let auth = Auth(dir: support)
if auth.broken { print("cannot read \(support.path)/auth.json: access is locked until you set or turn off the password") }
let server = Server(token: token, localName: host, auth: auth)
server.start()

func lanIPs() -> [String] {
    var out: [String] = []
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return [] }
    defer { freeifaddrs(head) }
    var p = head
    while let i = p {
        p = i.pointee.ifa_next
        guard let a = i.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET),
              String(cString: i.pointee.ifa_name).hasPrefix("en") else { continue }
        var addr = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
        let s = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let o = s.split(separator: ".").compactMap { Int($0) }
        if o.count == 4, o[0] == 10 || (o[0] == 172 && (16...31).contains(o[1])) || (o[0] == 192 && o[1] == 168) { out.append(s) }
    }
    return out
}
// name.local and the first private address; with a password on they carry no code
func pageURLs(locked: Bool) -> [String] {
    ([host] + lanIPs().prefix(1)).map { "http://\($0):8765/" + (locked ? "" : "?k=\(token)") }
}
let urls = pageURLs(locked: server.queue.sync { server.auth.enabled })
urls.forEach { print($0) }
fflush(stdout)

final class Menu: NSObject, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
    let touchItem = NSMenuItem(title: "Allow Remote Control", action: #selector(toggleTouch), keyEquivalent: "")
    static let touchKey = "touchIP" // the only iPad allowed to control the Mac; absent = off
    // ("*" while a password is on: any signed-in device)
    var urlItems: [NSMenuItem] = []
    let codeItem = NSMenuItem(title: "", action: #selector(copyURL(_:)), keyEquivalent: "")
    let qrItem = NSMenuItem(title: "Show QR Code", action: nil, keyEquivalent: "")
    let passwordItem = NSMenuItem(title: "Set Password…", action: #selector(setPassword), keyEquivalent: "")
    let passwordOffItem = NSMenuItem(title: "Turn Off Password", action: #selector(turnOffPassword), keyEquivalent: "")
    let totpItem = NSMenuItem(title: "Require Authenticator Code", action: #selector(toggleTOTP), keyEquivalent: "")
    let approvalItem = NSMenuItem(title: "Require Approval on Mac", action: #selector(toggleApproval), keyEquivalent: "")
    let forgetItem = NSMenuItem(title: "Forget Devices", action: #selector(forgetDevices), keyEquivalent: "")
    init(_ urls: [String]) {
        super.init()
        item.button?.image = NSImage(systemSymbolName: "ipad.landscape", accessibilityDescription: "ReviveScreen")
        let m = NSMenu()
        m.autoenablesItems = false // the second factors are disabled without a password
        for _ in 0..<2 { // a LAN address may appear later
            let i = NSMenuItem(title: "", action: #selector(copyURL(_:)), keyEquivalent: "")
            i.target = self
            urlItems.append(i)
            m.addItem(i)
        }
        codeItem.title = "Copy code \(token)"
        codeItem.target = self
        codeItem.representedObject = token
        m.addItem(codeItem)
        m.addItem(qrItem)
        m.addItem(.separator())
        for mode in DisplayMode.allCases {
            let i = NSMenuItem(title: mode.title, action: #selector(chooseMode(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = mode.rawValue
            i.state = mode == settings.mode ? .on : .off
            m.addItem(i)
        }
        let sizes = NSMenu()
        for r in Resolution.all {
            let i = NSMenuItem(title: r.name, action: #selector(chooseResolution(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = r.name
            i.state = r == settings.resolution ? .on : .off
            sizes.addItem(i)
        }
        let res = NSMenuItem(title: "Resolution", action: nil, keyEquivalent: "")
        res.submenu = sizes
        m.addItem(res)
        loginItem.target = self
        m.addItem(loginItem)
        touchItem.target = self
        m.addItem(touchItem)
        m.addItem(.separator())
        for i in [passwordItem, passwordOffItem, totpItem, approvalItem, forgetItem] {
            i.target = self
            m.addItem(i)
        }
        refreshAuth()
        m.delegate = self
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = m
    }
    // the user can change login items in System Settings at any time
    func menuNeedsUpdate(_ menu: NSMenu) {
        loginItem.state = loginState()
        refreshAuth()
    }
    // URLs, QR and the security items all depend on the password
    func refreshAuth() {
        let (locked, usable, totp, approval) = server.queue.sync {
            (server.auth.enabled, server.auth.password != nil, server.auth.totpOn, server.auth.approvalOn)
        }
        let urls = pageURLs(locked: locked)
        for (n, i) in urlItems.enumerated() {
            i.isHidden = n >= urls.count
            if n >= urls.count { continue }
            i.title = "Copy \(urls[n])"
            i.representedObject = urls[n]
        }
        codeItem.isHidden = locked
        // the first LAN address works on any client; .local is the fallback
        let qr = qrMenuItem(urls.count > 1 ? urls[1] : urls[0])
        let sub = qr.submenu
        qr.submenu = nil // a submenu can have one parent only
        qrItem.submenu = sub
        qrItem.isEnabled = sub != nil
        passwordOffItem.isHidden = !locked
        totpItem.isEnabled = usable
        totpItem.state = totp ? .on : .off
        approvalItem.isEnabled = usable
        approvalItem.state = approval ? .on : .off
        forgetItem.isEnabled = usable
        refreshTouch()
    }
    // Every change signs all devices out.
    func changeAuth(_ change: (Auth) -> Bool) {
        let saved = server.queue.sync { () -> Bool in
            guard change(server.auth) else { return false }
            server.dropAll()
            return true
        }
        if !saved { showAlert("Cannot save", "The security settings could not be written. Nothing changed.") }
        refreshAuth()
    }
    @objc func setPassword() {
        guard let p = askNewPassword() else { return }
        guard let hash = PasswordHash(p) else { showAlert("Password not set", "It is too long."); return }
        changeAuth { $0.setPassword(hash) }
    }
    @objc func turnOffPassword() { changeAuth { $0.setPassword(nil) } }
    @objc func toggleTOTP() {
        if totpItem.state == .on { changeAuth { $0.setTOTP(nil) } }
        else if let e = enrollTOTP(host) { changeAuth { $0.setTOTP(e.secret, step: e.step) } }
    }
    @objc func toggleApproval() {
        let on = approvalItem.state != .on
        changeAuth { $0.setApproval(on) }
    }
    @objc func forgetDevices() { changeAuth { $0.forgetDevices() } }
    // active only with a saved address and the Accessibility permission
    func refreshTouch() {
        var saved = UserDefaults.standard.string(forKey: Self.touchKey)
        // turning the password on or off changes who "allowed" means: back to off
        if saved != nil && keptPermission(saved, locked: server.queue.sync { server.auth.enabled }) == nil {
            UserDefaults.standard.removeObject(forKey: Self.touchKey)
            saved = nil
        }
        let active = CGPreflightPostEventAccess() ? saved : nil
        server.queue.async { server.touch.allowedIP = active }
        touchItem.title = "Allow Remote Control" + (saved.map { $0 == "*" ? "" : " (\($0))" } ?? "")
        touchItem.state = active != nil ? .on : saved != nil ? .mixed : .off
        item.button?.image = NSImage(systemSymbolName: active != nil ? "hand.tap.fill" : "ipad.landscape", accessibilityDescription: "ReviveScreen")
    }
    @objc func toggleTouch() {
        if UserDefaults.standard.string(forKey: Self.touchKey) != nil {
            UserDefaults.standard.removeObject(forKey: Self.touchKey)
        } else {
            var allowed = "*"
            if !server.queue.sync(execute: { server.auth.enabled }) {
                let ips = server.queue.sync { Set(server.clients.values.filter(\.isStream).compactMap { clientIP($0.conn) }) }
                guard ips.count == 1, let ip = ips.first else {
                    showAlert("Cannot allow remote control", ips.isEmpty ? "Open the page on the iPad first." : "More than one device is showing the page. Close it on all but the iPad.")
                    return
                }
                allowed = ip
            }
            UserDefaults.standard.set(allowed, forKey: Self.touchKey)
            if !CGPreflightPostEventAccess() {
                _ = CGRequestPostEventAccess()
                showAlert("Permission needed", "Allow ReviveScreen in System Settings > Privacy & Security > Accessibility, then reopen the app.")
            }
        }
        refreshTouch()
    }
    @objc func toggleLogin() { toggleStartAtLogin() }
    @objc func chooseMode(_ i: NSMenuItem) {
        guard let v = i.representedObject as? String, v != settings.mode.rawValue else { return }
        applyAndRelaunch(v, forKey: Settings.modeKey)
    }
    @objc func chooseResolution(_ i: NSMenuItem) {
        guard let v = i.representedObject as? String, v != settings.resolution.name else { return }
        applyAndRelaunch(v, forKey: Settings.resolutionKey)
    }
    @objc func copyURL(_ i: NSMenuItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(i.representedObject as? String ?? "", forType: .string)
    }
}
let menu = Menu(urls)

if CGPreflightScreenCaptureAccess() {
    let mirror = settings.mode == .mirror
    startCapture(mirror ? CGMainDisplayID() : makeDisplay(settings.resolution), settings.resolution, mirror: mirror)
} else {
    _ = CGRequestScreenCaptureAccess()
    print("Screen Recording permission missing. Grant it to ReviveScreen in System Settings > Privacy & Security > Screen Recording, then restart. HTTP server runs without capture.")
}
func restartCapture() {
    // while the physical display sleeps ScreenCaptureKit would only fail: wait for wake
    guard captureStarted, !captureStarting, scStream == nil, !captureStoppedByUser,
          CGDisplayIsAsleep(CGMainDisplayID()) == 0, let p = captureParams else { return }
    guard let id = p.mirror ? CGMainDisplayID() : vdisplay?.displayID else { return }
    startCapture(id, p.res, mirror: p.mirror)
}
// the stream stops at display sleep; the timer covers other stops and a display not ready at wake
NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in restartCapture() }
Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in restartCapture() }
// never leave the mouse button down behind
NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
    server.queue.sync { server.touch.release() }
}
// with separate Spaces off, macOS keeps the Dock and menu bar on the virtual display: warn once at launch
if settings.mode == .extend, !NSScreen.screensHaveSeparateSpaces {
    Task { @MainActor in
        showAlert("Displays have separate Spaces is off", "Turn it on in System Settings > Desktop & Dock > Mission Control, then log out and back in. Otherwise the Dock and menu bar can stay on the ReviveScreen display.")
    }
}
NSApplication.shared.run()
