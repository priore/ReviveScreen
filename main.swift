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

enum Route: Equatable { case page, stream(String), ping(String), video, forbidden, notFound, badRequest } // payload: page-chosen stream id (t)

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

func parseRoute(_ head: String, token: String) -> Route {
    let line = head.components(separatedBy: "\r\n")[0]
    let p = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
    guard p.count == 3, p[0] == "GET", p[1].hasPrefix("/"), p[2].hasPrefix("HTTP/"),
          let uc = URLComponents(string: p[1]) else { return .badRequest }
    if uc.path == "/v/\(token).mp4" { return .video } // token in the path: video element sends no query
    guard uc.queryItems?.first(where: { $0.name == "k" })?.value == token else { return .forbidden }
    let id = uc.queryItems?.first(where: { $0.name == "t" })?.value ?? ""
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
    precondition(r("garbage") == .badRequest)
    precondition(r("GET /?k=\(t)") == .badRequest)
    precondition(r("GET /v/\(t).mp4 HTTP/1.1") == .video)
    precondition(r("GET /v/12345679.mp4 HTTP/1.1") == .forbidden)
    precondition(r("GET /v/\(t).mp4x HTTP/1.1") == .forbidden)
    precondition(r("GET /v/\(t).mp4?k=\(t) HTTP/1.1") == .video)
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
    selftestToken()
    selftestSettings()
}
if CommandLine.arguments.contains("--selftest") { selftest(); print("selftest ok"); exit(0) }

// 10 s black H.264 baseline + silent AAC (ffmpeg): the iPad stays awake while it plays.
let clipData = Data(base64Encoded: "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AQAAABwAAAAFAAAAAQAAAB0AAAAEAAAAAQAAAB8AAAAFAAAAAQAAACAAAAAEAAAAAQAAACIAAAAFAAAAAQAAACMAAAAEAAAAAQAAACUAAAAFAAAAAQAAACYAAAAEAAAAAQAAACkAAAAFAAAAAQAAACoAAAAEAAAAAQAAACwAAAAFAAAAAQAAAC0AAAAEAAAAAQAAAC8AAAAFAAAAAQAAADAAAAAEAAAAAQAAADIAAAAFAAAAAQAAADMAAAAEAAAAAQAAA3hzdHN6AAAAAAAAAAAAAADZAAAAEwAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAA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GCAHARggBwAAAAZBmqAR8IwBGCAHARggBwEYIAcBGCAHAAAABkGawBHwjAEYIAcBGCAHARggBwEYIAcBGCAHAAAABkGa4BHwjAEYIAcBGCAHARggBwEYIAcAAAAGQZsAEfCMARggBwEYIAcBGCAHARggBwAAAAZBmyAR8IwBGCAHARggBwEYIAcBGCAHAAAABkGbQBHwjAEYIAcBGCAHARggBwEYIAcBGCAHAAAABkGbYBHwjAEYIAcBGCAHARggBwEYIAcAAAAGQZuAEfCMARggBwEYIAcBGCAHARggBwAAAAZBm6AR8IwBGCAHARggBwEYIAcBGCAHARggBwAAAAZBm8AR8IwBGCAHARggBwEYIAcBGCAHAAAABkGb4BHwjAEYIAcBGCAHARggBwEYIAcAAAAGQZoAEfCMARggBwEYIAcBGCAHARggBwEYIAcAAAAGQZogEfCMARggBwEYIAcBGCAHARggBwAAAAZBmkAR8IwBGCAHARggBwEYIAcBGCAHAAAABkGaYBHwjAEYIAcBGCAHARggBwEYIAcBGCAHAAAABkGagBHwjAEYIAcBGCAHARggBwEYIAcAAAAGQZqgEfCMARggBwEYIAcBGCAHARggBwAAAAZBmsAR8IwBGCAHARggBwEYIAcBGCAHAAAABkGa4BHwjAEYIAcBGCAHARggBwEYIAcBGCAHAAAABkGbABHwjAEYIAcBGCAHARggBwEYIAcAAAAGQZsgEfCMARggBwEYIAcBGCAHARggBwAAAAZBm0AR8IwBGCAHARggBwEYIAcBGCAHARggBwAAAAZBm2AR8IwBGCAHARggBwEYIAcBGCAHAAAABkGbgBHwjAEYIAcBGCAHARggBwEYIAcAAAAGQZugEfCMARggBwEYIAcBGCAHARggBwEYIAcAAAAGQZvAEfCMARggBwEYIAcBGCAHARggBwAAAAZBm+AR8IwBGCAHARggBwEYIAcBGCAHAAAABkGaABDwjAEYIAcBGCAHARggBwEYIAcBGCAHAAAABkGaID/CMAEYIAcBGCAHARggBwEYIAc=")!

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
    init(_ c: NWConnection) { conn = c }
}

final class Server {
    let queue = DispatchQueue(label: "revivescreen.srv") // all state lives here
    let token: String
    var clients: [ObjectIdentifier: Client] = [:]
    var latest: Data?
    var seq = 0
    var listener: NWListener?
    init(token: String) { self.token = token }

    func start() {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.noDelay = true
        guard let l = try? NWListener(using: NWParameters(tls: nil, tcp: tcp), on: 8765) else { die("cannot listen on 8765") }
        l.stateUpdateHandler = { if case .failed(let e) = $0 { die("listener failed (port busy?): \(e)") } }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: queue)
        listener = l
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
                    cl.headerDone = true
                    self.handle(cl, String(decoding: cl.buf[..<r.lowerBound], as: UTF8.self))
                }
            }
            if eof && (cl.isStream || !cl.headerDone) { self.drop(cl); return }
            if !cl.headerDone || cl.isStream { self.receive(cl) } // stream: keep reading to notice disconnect
        }
    }

    func handle(_ cl: Client, _ head: String) {
        switch parseRoute(head, token: token) {
        case .page: reply(cl, 200, "OK", "text/html; charset=utf-8", pageHTML(token))
        case .ping(let id): // "0" tells the page its stream is gone (drop or server restart)
            reply(cl, 200, "OK", "text/plain", clients.values.contains { $0.isStream && $0.streamID == id } ? "1" : "0")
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
        case .notFound: reply(cl, 404, "Not Found", "text/plain", "not found")
        case .badRequest: reply(cl, 400, "Bad Request", "text/plain", "bad request")
        case .stream(let id):
            cl.isStream = true
            cl.streamID = id
            send(cl, Data("HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=frame\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n--frame\r\n".utf8), close: false)
        }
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
        for c in Array(clients.values) { pump(c) }
    }
}

func pageHTML(_ token: String) -> String {
    let h = """
    <!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
    <meta name="apple-mobile-web-app-capable" content="yes">
    <meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
    <title>ReviveScreen</title>
    <style>html,body{margin:0;background:#000;height:100%;overflow:hidden}img{position:absolute;top:0;left:0;width:100%;height:100%;object-fit:contain}#w{position:absolute;top:0;left:0;width:1px;height:1px;opacity:0.01}#h{position:fixed;bottom:12px;left:0;right:0;text-align:center;color:#fff;opacity:0.5;font:14px sans-serif}</style></head>
    <body><img id="v"><video id="w" loop preload="auto" webkit-playsinline playsinline src="/v/__T__.mp4"></video><div id="h">Tap to keep the screen on</div>
    <script>
    var K="__T__",img=document.getElementById("v"),vid=document.getElementById("w"),hint=document.getElementById("h"),S,alive=true;
    function load(){S=Date.now();img.src="/stream?k="+K+"&t="+S;}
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
      x.open("GET","/ping?k="+K+"&t="+S);
      x.timeout=2500;
      x.ontimeout=function(){alive=false;pause();};
      x.onerror=function(){alive=false;pause();};
      x.onload=function(){
        if(x.status!==200){alive=false;pause();return;}
        if(x.responseText==="1"){
          alive=true;
          if(vid.paused){hint.style.display="block";if(vid.error){try{vid.load();}catch(e){}}play();}
        }else{alive=false;pause();load();}
      };
      x.send();
    },3000);
    </script></body></html>
    """
    return h.replacingOccurrences(of: "__T__", with: token)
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
var scStream: SCStream? // strong refs: stream and output must outlive the task
var captureStarting = false
var captureStarted = false // true after the first successful start
var captureStoppedByUser = false
var captureParams: (res: Resolution, mirror: Bool)? // session parameters, reused on restart

func startCapture(_ id: CGDirectDisplayID, _ res: Resolution, mirror: Bool) {
    captureStarting = true
    captureParams = (res, mirror)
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
let server = Server(token: token)
server.start()

var host = ProcessInfo.processInfo.hostName
host = (host.split(separator: ".").first.map(String.init) ?? host) + ".local"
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
let urls = ([host] + lanIPs()).map { "http://\($0):8765/?k=\(token)" }
urls.forEach { print($0) }
fflush(stdout)

final class Menu: NSObject, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
    init(_ urls: [String]) {
        super.init()
        item.button?.image = NSImage(systemSymbolName: "ipad.landscape", accessibilityDescription: "ReviveScreen")
        let m = NSMenu()
        for u in urls {
            let i = NSMenuItem(title: "Copy \(u)", action: #selector(copyURL(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = u
            m.addItem(i)
        }
        let c = NSMenuItem(title: "Copy code \(token)", action: #selector(copyURL(_:)), keyEquivalent: "")
        c.target = self
        c.representedObject = token
        m.addItem(c)
        // the first LAN address works on any client; .local is the fallback
        m.addItem(qrMenuItem(urls.count > 1 ? urls[1] : urls[0]))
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
        m.delegate = self
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = m
    }
    // the user can change login items in System Settings at any time
    func menuNeedsUpdate(_ menu: NSMenu) { loginItem.state = loginState() }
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
NSApplication.shared.run()
