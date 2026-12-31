import Foundation
import Network
import CoreGraphics
import AppKit

struct TouchEvent: Equatable {
    enum Kind: String { case down = "d", press = "p", hover = "h", wheel = "w", text = "t", key = "k", move = "m", up = "u", click = "c", rightClick = "r", scrollBegin = "b", scrollTo = "s", zoomIn = "i", zoomOut = "o" }
    let n: Int
    let kind: Kind
    let u, v: Double
    var a = 0, b = 0 // wheel: dx, dy; text: code point; key: key code, modifier mask
}

// Mac virtual key codes the network may post: typing, editing, navigation, function and keypad keys. No modifiers or media keys.
let allowedKeys: Set<Int> = Set(0...51).union([53, 65, 67, 69, 75, 76, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92,
    96, 97, 98, 99, 100, 101, 103, 109, 111, 115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 126])
let maxWheel = 2000

// The saved permission survives only while its meaning does: an address without a password, "*" with one.
func keptPermission(_ saved: String?, locked: Bool) -> String? {
    saved.flatMap { ($0 == "*") == locked ? $0 : nil }
}

func parseTouch(_ body: Data) -> [TouchEvent]? {
    guard var s = String(data: body, encoding: .utf8) else { return nil }
    if s.hasSuffix("\n") { s.removeLast() }
    let lines = s.split(separator: "\n", omittingEmptySubsequences: false)
    guard (1...16).contains(lines.count) else { return nil }
    var out: [TouchEvent] = []
    for line in lines {
        let p = line.split(separator: " ", omittingEmptySubsequences: false)
        guard p.count >= 4, let n = Int(p[0]), n > 0, let k = TouchEvent.Kind(rawValue: String(p[1])),
              let u = Double(p[2]), let v = Double(p[3]),
              u.isFinite, v.isFinite, (0...1).contains(u), (0...1).contains(v) else { return nil }
        var e = TouchEvent(n: n, kind: k, u: u, v: v)
        switch k {
        case .wheel:
            guard p.count == 6, let dx = Int(p[4]), let dy = Int(p[5]),
                  (-maxWheel...maxWheel).contains(dx), (-maxWheel...maxWheel).contains(dy) else { return nil }
            (e.a, e.b) = (dx, dy)
        case .text:
            guard p.count == 5, p[4].utf8.count <= 6, p[4].allSatisfy(\.isHexDigit), let c = UInt32(p[4], radix: 16),
                  let scalar = Unicode.Scalar(c), scalar.properties.generalCategory != .control else { return nil }
            e.a = Int(c)
        case .key:
            guard p.count == 6, let code = Int(p[4]), let mods = Int(p[5]),
                  allowedKeys.contains(code), (0...15).contains(mods) else { return nil }
            (e.a, e.b) = (code, mods)
        default:
            guard p.count == 4 else { return nil }
        }
        out.append(e)
    }
    return out
}

enum TouchLength: Equatable { case ok(Int), bad, tooLarge }

// `name` must be lowercase; `head` is the request head as passed to Server.handle.
func headerValues(_ head: String, _ name: String) -> [String] {
    head.components(separatedBy: "\r\n").dropFirst().compactMap { line in
        guard let i = line.firstIndex(of: ":"),
              line[..<i].trimmingCharacters(in: .whitespaces).lowercased() == name else { return nil }
        return line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
    }
}

func touchBodyLength(_ head: String) -> TouchLength {
    let v = headerValues(head, "content-length")
    guard v.count == 1, !v[0].isEmpty, v[0].utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return .bad }
    let n = Int(v[0]) ?? Int.max // all digits: overflow means far above the limit
    return n < 1 ? .bad : n > 1024 ? .tooLarge : .ok(n)
}

// Blocks cross-site and DNS-rebinding POSTs: a browser cannot forge Host or send this custom header cross-origin without preflight.
func touchHeadersOK(_ head: String, localName: String, lanIP: String?) -> Bool {
    guard headerValues(head, "x-revivescreen") == ["1"] else { return false }
    let hosts = headerValues(head, "host")
    guard hosts.count == 1 else { return false }
    let host = hosts[0].lowercased()
    var allowed = [localName.lowercased() + ":8765"]
    if let ip = lanIP { allowed.append(ip + ":8765") }
    guard allowed.contains(host) else { return false }
    let origins = headerValues(head, "origin")
    return origins.isEmpty || (origins.count == 1 && origins[0].lowercased() == "http://" + host)
}

func touchPoint(_ u: Double, _ v: Double, _ b: CGRect) -> CGPoint {
    CGPoint(x: min(b.minX + u * b.width, b.maxX - 1), y: min(b.minY + v * b.height, b.maxY - 1))
}

func clientIP(_ c: NWConnection) -> String? {
    guard case .hostPort(let host, _) = c.endpoint else { return nil }
    switch host {
    case .ipv4(let a): return a.rawValue.map { String($0) }.joined(separator: ".")
    case .ipv6(let a):
        let b = [UInt8](a.rawValue)
        if b.count == 16, b[..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff {
            return b[12...].map { String($0) }.joined(separator: ".")
        }
        return "\(a)".split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
    default: return nil
    }
}

final class TouchControl {
    enum Phase: Equatable { case down, drag, up, rightDown, rightUp, move, scroll, key(CGKeyCode), stroke(CGKeyCode, Int), text(Unicode.Scalar) }
    private struct Press { let stream: String; var last: CGPoint; let bounds: CGRect; var state = 1 }
    private struct Scroll { let stream: String; let begin: CGPoint; var last: CGPoint; let bounds: CGRect }

    static let timeout = 2.0
    static let maxRate = 60
    static let doubleClickDistance = 30.0
    // Keypad keys do not depend on the keyboard layout. The only keys ever posted: the network never selects one.
    // (Keyboard input does select keys, but only from allowedKeys.)
    static let zoomInKey: CGKeyCode = 0x45
    static let zoomOutKey: CGKeyCode = 0x4E

    let queue: DispatchQueue
    // (phase, point, click state, scroll dx, scroll dy); dx and dy only matter for .scroll.
    private let post: (Phase, CGPoint, Int, Int, Int) -> Void
    private let displayBounds: (CGDirectDisplayID) -> CGRect
    private let now: () -> TimeInterval
    private let doubleClickInterval: TimeInterval

    // Any change of these releases a held press, so the button never stays down.
    var allowedIP: String? { didSet { if allowedIP != oldValue { release() } } }
    var display: CGDirectDisplayID? { didSet { if display != oldValue { release() } } }

    private var press: Press?
    private var scroll: Scroll?
    private var lastClick: [String: (time: TimeInterval, point: CGPoint)] = [:]
    private var lastAccepted = 0.0
    private(set) var generation = 0
    private var lastN: [String: Int] = [:]
    private var requestTimes: [TimeInterval] = []

    var isPressed: Bool { press != nil }

    init(queue: DispatchQueue,
         post: @escaping (Phase, CGPoint, Int, Int, Int) -> Void = TouchControl.postMouse,
         displayBounds: @escaping (CGDirectDisplayID) -> CGRect = { CGDisplayBounds($0) },
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         doubleClickInterval: TimeInterval = NSEvent.doubleClickInterval) {
        self.queue = queue
        self.post = post
        self.displayBounds = displayBounds
        self.now = now
        self.doubleClickInterval = doubleClickInterval
    }

    static func postMouse(_ phase: Phase, _ p: CGPoint, _ clickState: Int, _ dx: Int, _ dy: Int) {
        let e: CGEvent?
        switch phase {
        case .key(let code):
            for isDown in [true, false] {
                let k = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: isDown)
                k?.flags = .maskCommand
                k?.post(tap: .cghidEventTap)
            }
            return
        case .stroke(let code, let mods):
            let all: [CGEventFlags] = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
            var flags: CGEventFlags = []
            for (bit, flag) in all.enumerated() where mods & (1 << bit) != 0 { flags.insert(flag) }
            for isDown in [true, false] {
                let k = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: isDown)
                k?.flags = isDown ? flags : [] // no modifier stays held
                k?.post(tap: .cghidEventTap)
            }
            return
        case .text(let scalar):
            let units = Array(String(Character(scalar)).utf16)
            for isDown in [true, false] {
                let k = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: isDown)
                k?.flags = []
                k?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                k?.post(tap: .cghidEventTap)
            }
            return
        case .down: e = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)
        case .drag: e = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left)
        case .up: e = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)
        case .rightDown: e = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: p, mouseButton: .right)
        case .rightUp: e = CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: p, mouseButton: .right)
        case .move: e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)
        case .scroll:
            e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)
            e?.location = p
        }
        guard let e else { return }
        if phase != .scroll { e.setIntegerValueField(.mouseEventClickState, value: Int64(clickState)) }
        e.post(tap: .cghidEventTap)
    }

    // Counts one request; false means over the rate limit (answer 429).
    func admit() -> Bool {
        let t = now()
        requestTimes.removeAll { $0 <= t - 1 }
        guard requestTimes.count < TouchControl.maxRate else { return false }
        requestTimes.append(t)
        return true
    }

    // Not admitted: only an `up` may act, so a flooded client cannot leave the button down.
    func apply(_ stream: String, _ events: [TouchEvent], admitted: Bool) {
        guard allowedIP != nil else { return } // remote control is off: no input of any kind
        for e in events where admitted || e.kind == .up {
            guard e.n > (lastN[stream] ?? 0) else { continue }
            lastN[stream] = e.n
            if e.kind != .scrollTo { scroll = nil }
            switch e.kind {
            case .down:
                release()
                guard let d = display else { continue }
                let b = displayBounds(d)
                let p = touchPoint(e.u, e.v, b)
                post(.down, p, 1, 0, 0)
                press = Press(stream: stream, last: p, bounds: b)
                arm()
            case .move:
                guard var pr = press, pr.stream == stream else { continue }
                let p = touchPoint(e.u, e.v, pr.bounds)
                post(.drag, p, pr.state, 0, 0)
                // a real drag is not the first half of a double click
                if let c = lastClick[stream], hypot(p.x - c.point.x, p.y - c.point.y) > TouchControl.doubleClickDistance { lastClick[stream] = nil }
                pr.last = p
                press = pr
                arm()
            case .up:
                guard let pr = press, pr.stream == stream else { continue }
                post(.up, touchPoint(e.u, e.v, pr.bounds), pr.state, 0, 0)
                press = nil
                generation += 1
            case .click:
                release()
                guard let d = display else { continue }
                let (p, state) = countClick(stream, touchPoint(e.u, e.v, displayBounds(d)))
                post(.down, p, state, 0, 0)
                post(.up, p, state, 0, 0)
            case .press: // mouse button down; "u" releases it
                release()
                guard let d = display else { continue }
                let b = displayBounds(d)
                let (p, state) = countClick(stream, touchPoint(e.u, e.v, b))
                post(.down, p, state, 0, 0)
                press = Press(stream: stream, last: p, bounds: b, state: state)
                arm()
            case .hover:
                guard press == nil, let d = display else { continue }
                post(.move, touchPoint(e.u, e.v, displayBounds(d)), 1, 0, 0)
            case .wheel:
                guard let d = display else { continue }
                let p = touchPoint(e.u, e.v, displayBounds(d))
                if press == nil { post(.move, p, 1, 0, 0) } // scrolling acts under the pointer
                post(.scroll, p, 1, e.a, e.b)
            case .text:
                guard display != nil, let scalar = Unicode.Scalar(UInt32(e.a)) else { continue }
                lastClick[stream] = nil
                post(.text(scalar), .zero, 1, 0, 0)
            case .key:
                guard display != nil else { continue }
                lastClick[stream] = nil
                post(.stroke(CGKeyCode(e.a), e.b), .zero, 1, 0, 0)
            case .rightClick:
                release()
                guard let d = display else { continue }
                let p = touchPoint(e.u, e.v, displayBounds(d))
                post(.rightDown, p, 1, 0, 0)
                post(.rightUp, p, 1, 0, 0)
            case .scrollBegin:
                release()
                guard let d = display else { continue }
                let b = displayBounds(d)
                let p = touchPoint(e.u, e.v, b)
                post(.move, p, 1, 0, 0)
                scroll = Scroll(stream: stream, begin: p, last: p, bounds: b)
            case .scrollTo:
                guard var sc = scroll, sc.stream == stream else { continue }
                let p = touchPoint(e.u, e.v, sc.bounds)
                let dx = Int((p.x - sc.last.x).rounded(.towardZero))
                let dy = Int((p.y - sc.last.y).rounded(.towardZero))
                guard dx != 0 || dy != 0 else { continue }
                post(.scroll, sc.begin, 1, dx, dy)
                // Advance only by what was posted, so the fraction carries into the next event.
                sc.last.x += Double(dx)
                sc.last.y += Double(dy)
                scroll = sc
            case .zoomIn, .zoomOut:
                release()
                lastClick = [:]
                guard display != nil else { continue }
                post(.key(e.kind == .zoomIn ? TouchControl.zoomInKey : TouchControl.zoomOutKey), .zero, 1, 0, 0)
            }
        }
    }

    // Second click close in time and place: same point as the first, click state 2.
    private func countClick(_ stream: String, _ p: CGPoint) -> (CGPoint, Int) {
        let t = now()
        if let prev = lastClick[stream], t - prev.time <= doubleClickInterval,
           hypot(p.x - prev.point.x, p.y - prev.point.y) <= TouchControl.doubleClickDistance {
            lastClick[stream] = nil // a third click starts again at 1
            return (prev.point, 2)
        }
        lastClick[stream] = (t, p)
        return (p, 1)
    }

    func streamDropped(_ id: String) {
        lastN[id] = nil
        lastClick[id] = nil
        if scroll?.stream == id { scroll = nil }
        if press?.stream == id { release() }
    }

    func release() {
        scroll = nil
        guard let pr = press else { return }
        post(.up, pr.last, pr.state, 0, 0)
        press = nil
        generation += 1
    }

    // Takes the generation of the scheduling call; the clock check keeps it testable without sleeping.
    func expire(_ g: Int) {
        guard g == generation, press != nil, now() - lastAccepted >= TouchControl.timeout else { return }
        release()
    }

    private func arm() {
        lastAccepted = now()
        generation += 1
        let g = generation
        queue.asyncAfter(deadline: .now() + TouchControl.timeout) { [weak self] in self?.expire(g) }
    }
}

func selftestTouch() {
    // parsing
    func parse(_ s: String) -> [TouchEvent]? { parseTouch(Data(s.utf8)) }
    precondition(parse("1 d 0.5 0.5") == [TouchEvent(n: 1, kind: .down, u: 0.5, v: 0.5)])
    precondition(parse("1 d 0 1\n2 m 1 0\n3 u 0.25 0.75\n")?.map(\.kind) == [.down, .move, .up])
    precondition(parse("1 d nan 0.5") == nil)
    precondition(parse("1 d inf 0.5") == nil)
    precondition(parse("1 d 1.5 0") == nil)
    precondition(parse("1 d 0 -0.1") == nil)
    precondition(parse("1 x 0 0") == nil)
    precondition(parse("0 d 0 0") == nil)
    precondition(parse("-1 d 0 0") == nil)
    precondition(parse("1 d 0") == nil)
    precondition(parse("1 d 0 0 0") == nil)
    precondition(parse("") == nil)
    precondition(parse("\n") == nil)
    precondition(parse("1 d 0 0\n\n") == nil)
    let lines = (1...17).map { "\($0) m 0.5 0.5" }
    precondition(parse(lines[..<16].joined(separator: "\n"))?.count == 16)
    precondition(parse(lines.joined(separator: "\n")) == nil)
    precondition(parse("1 c 0.5 0.5\n2 r 0 1\n3 b 0 0\n4 s 1 1")?.map(\.kind) == [.click, .rightClick, .scrollBegin, .scrollTo])
    precondition(parse("1 c 0.5") == nil)
    precondition(parse("1 i 0.5 0.5\n2 o 0 1")?.map(\.kind) == [.zoomIn, .zoomOut])

    // body length
    func len(_ v: String...) -> TouchLength { touchBodyLength((["POST /touch HTTP/1.1"] + v).joined(separator: "\r\n")) }
    precondition(len("Content-Length: 12") == .ok(12))
    precondition(len("content-length:1024") == .ok(1024))
    precondition(len("Content-Length: 1025") == .tooLarge)
    precondition(len("Content-Length: 99999999999999999999999") == .tooLarge)
    precondition(len("Content-Length: 0") == .bad)
    precondition(len() == .bad)
    precondition(len("Content-Length: 5", "Content-Length: 5") == .bad)
    precondition(len("Content-Length: -5") == .bad)
    precondition(len("Content-Length: 5x") == .bad)
    precondition(len("Content-Length: 0x10") == .bad)
    precondition(len("Content-Length: ") == .bad)

    // headers
    func hdr(_ v: String...) -> Bool { touchHeadersOK((["POST /touch HTTP/1.1"] + v).joined(separator: "\r\n"), localName: "Mac-Mini.local", lanIP: "192.168.1.5") }
    precondition(hdr("Host: mac-mini.local:8765", "X-ReviveScreen: 1"))
    precondition(hdr("host: MAC-MINI.LOCAL:8765", "x-revivescreen: 1"))
    precondition(hdr("Host: 192.168.1.5:8765", "X-ReviveScreen: 1", "Origin: http://192.168.1.5:8765"))
    precondition(hdr("Host: 192.168.1.5:8765", "X-ReviveScreen: 1", "origin: HTTP://192.168.1.5:8765"))
    precondition(!hdr("Host: 192.168.1.5:8765"))
    precondition(!hdr("Host: 192.168.1.5:8765", "X-ReviveScreen: 2"))
    precondition(!hdr("Host: 192.168.1.5:8765", "X-ReviveScreen: 1", "X-ReviveScreen: 1"))
    precondition(!hdr("X-ReviveScreen: 1"))
    precondition(!hdr("Host: 192.168.1.5:8765", "Host: 192.168.1.5:8765", "X-ReviveScreen: 1"))
    precondition(!hdr("Host: evil.com:8765", "X-ReviveScreen: 1"))
    precondition(!hdr("Host: 192.168.1.5", "X-ReviveScreen: 1"))
    precondition(!hdr("Host: 192.168.1.6:8765", "X-ReviveScreen: 1"))
    precondition(!hdr("Host: 192.168.1.5:8765", "X-ReviveScreen: 1", "Origin: http://evil.com"))
    precondition(!hdr("Host: 192.168.1.5:8765", "X-ReviveScreen: 1", "Origin: https://192.168.1.5:8765"))
    precondition(!hdr("Host: 192.168.1.5:8765", "X-ReviveScreen: 1", "Origin: null"))
    precondition(!touchHeadersOK("POST / HTTP/1.1\r\nHost: 192.168.1.5:8765\r\nX-ReviveScreen: 1", localName: "m.local", lanIP: nil))

    // mapping
    let neg = CGRect(x: -100, y: 0, width: 200, height: 100)
    precondition(touchPoint(0, 0, neg) == CGPoint(x: -100, y: 0))
    precondition(touchPoint(0.5, 0.5, neg) == CGPoint(x: 0, y: 50))
    precondition(touchPoint(1, 1, neg) == CGPoint(x: 99, y: 99))

    // control
    var log: [String] = []
    var t = 0.0
    var nextN = 0
    let tc = TouchControl(queue: DispatchQueue(label: "revivescreen.touch.selftest"),
                          post: { ph, p, cs, dx, dy in
                              // Click state 1 is the plain case and stays unmarked.
                              log.append("\(ph)\(Int(p.x)),\(Int(p.y))" + (cs == 1 ? "" : "x\(cs)") + (ph == .scroll ? ":\(dx),\(dy)" : ""))
                          },
                          displayBounds: { _ in neg },
                          now: { t },
                          doubleClickInterval: 0.5)
    func ev(_ k: TouchEvent.Kind, _ u: Double = 0.5, _ v: Double = 0.5) -> TouchEvent {
        nextN += 1
        return TouchEvent(n: nextN, kind: k, u: u, v: v)
    }
    func run(_ s: String, _ e: TouchEvent...) { tc.apply(s, e, admitted: true) }
    func take() -> [String] { defer { log = [] }; return log }

    tc.allowedIP = "10.0.0.2"
    run("a", ev(.down)) // display nil: nothing
    precondition(take().isEmpty && !tc.isPressed)
    tc.display = 1

    // sequencing
    run("a", ev(.move)) // no press
    run("a", ev(.up))
    precondition(take().isEmpty)
    run("a", ev(.down), ev(.move, 1, 1), ev(.up, 0, 0))
    precondition(take() == ["down0,50", "drag99,99", "up-100,0"] && !tc.isPressed)
    run("a", ev(.down))
    let dup = nextN
    tc.apply("a", [TouchEvent(n: dup, kind: .move, u: 0, v: 0), TouchEvent(n: dup - 1, kind: .up, u: 0, v: 0)], admitted: true)
    precondition(take() == ["down0,50"] && tc.isPressed) // duplicate and older n ignored
    run("b", ev(.move), ev(.up)) // other stream cannot move or release
    precondition(take().isEmpty && tc.isPressed)
    run("a", ev(.down, 1, 0)) // down while pressed: release first
    precondition(take() == ["up0,50", "down99,0"])
    run("a", ev(.up))
    _ = take()

    // timeout, without sleeping
    run("a", ev(.down))
    var g = tc.generation
    t = 1.9
    tc.expire(g)
    precondition(tc.isPressed)
    run("a", ev(.move)) // re-arms: old generation is stale
    t = 2.5
    tc.expire(g)
    precondition(tc.isPressed)
    g = tc.generation
    t = 3.8
    tc.expire(g)
    precondition(tc.isPressed)
    t = 4.5
    tc.expire(g)
    precondition(!tc.isPressed && take().last == "up0,50")

    // every other release cause
    func held() { run("a", ev(.down)); _ = take(); precondition(tc.isPressed) }
    held(); tc.streamDropped("b"); precondition(tc.isPressed)
    tc.streamDropped("a"); precondition(!tc.isPressed && take() == ["up0,50"])
    held(); tc.allowedIP = "10.0.0.3"; precondition(!tc.isPressed && take() == ["up0,50"])
    held(); tc.allowedIP = nil; precondition(!tc.isPressed && take() == ["up0,50"])
    tc.allowedIP = "10.0.0.3"
    held(); tc.display = 2; precondition(!tc.isPressed && take() == ["up0,50"])
    held(); tc.display = nil; precondition(!tc.isPressed && take() == ["up0,50"])
    tc.display = 1
    held(); tc.release(); precondition(!tc.isPressed && take() == ["up0,50"]) // app terminate
    tc.release(); precondition(take().isEmpty)

    // rate limit
    t = 10
    for _ in 0..<TouchControl.maxRate { precondition(tc.admit()) }
    precondition(!tc.admit())
    held()
    tc.apply("a", [ev(.move, 0, 0)], admitted: false)
    precondition(take().isEmpty && tc.isPressed) // move not applied
    tc.apply("a", [ev(.up)], admitted: false)
    precondition(take() == ["up0,50"] && !tc.isPressed) // up still releases
    t = 11.1
    precondition(tc.admit())
    tc.apply("a", [ev(.click), ev(.rightClick), ev(.scrollBegin)], admitted: false)
    precondition(take().isEmpty && !tc.isPressed) // new kinds need admission
    tc.apply("a", [ev(.zoomIn), ev(.zoomOut)], admitted: false)
    precondition(take().isEmpty)

    // gestures; u and v are multiples of 1/8 so the points are exact (x = -100 + 200u, y = 100v)
    let click = ["down0,50", "up0,50"]
    t = 20
    run("a", ev(.click))
    precondition(take() == click && !tc.isPressed)
    t = 20.3 // double click: in time and 25 points away, posted at the FIRST point
    run("a", ev(.click, 0.625, 0.5))
    precondition(take() == ["down0,50x2", "up0,50x2"] && !tc.isPressed)
    t = 20.4 // third click starts again at 1
    run("a", ev(.click))
    precondition(take() == click)
    t = 20.5 // and the third one is the first of a new pair
    run("a", ev(.click))
    precondition(take() == ["down0,50x2", "up0,50x2"])
    t = 30
    run("a", ev(.click))
    t = 30.6 // too late
    run("a", ev(.click))
    precondition(take() == click + click && !tc.isPressed)
    t = 40
    run("a", ev(.click))
    t = 40.1 // too far: 50 points
    run("a", ev(.click, 0.75, 0.5))
    precondition(take() == click + ["down50,50", "up50,50"] && !tc.isPressed)
    t = 50
    run("a", ev(.click))
    t = 50.1 // other stream has no previous click
    run("b", ev(.click))
    precondition(take() == click + click)
    t = 60
    run("a", ev(.rightClick, 1, 0))
    precondition(take() == ["rightDown99,0", "rightUp99,0"] && !tc.isPressed)

    // click, right click and begin during a drag release first
    t = 70
    held()
    run("a", ev(.click, 1, 0))
    precondition(take() == ["up0,50", "down99,0", "up99,0"] && !tc.isPressed)
    held()
    run("a", ev(.rightClick, 1, 0))
    precondition(take() == ["up0,50", "rightDown99,0", "rightUp99,0"] && !tc.isPressed)
    held()
    run("a", ev(.scrollBegin))
    precondition(take() == ["up0,50", "move0,50"] && !tc.isPressed)

    // scroll: finger down (+y) gives +dy; the fraction is carried, never lost or doubled
    func begin() { run("a", ev(.scrollBegin)); precondition(take() == ["move0,50"]) }
    begin()
    run("a", ev(.scrollTo, 0.5, 0.625)) // 12.5 -> 12
    precondition(take() == ["scroll0,50:0,12"])
    run("a", ev(.scrollTo, 0.5, 0.625)) // 0.5 left: nothing
    precondition(take().isEmpty)
    run("a", ev(.scrollTo, 0.5, 0.75)) // 75 - 62 = 13: total 25 = 75 - 50
    precondition(take() == ["scroll0,50:0,13"])
    run("a", ev(.scrollTo, 0.625, 0.75)) // horizontal, +dx
    precondition(take() == ["scroll0,50:25,0"])
    run("a", ev(.scrollTo, 0.625, 0.375)) // -37.5 truncates toward zero
    precondition(take() == ["scroll0,50:0,-37"])
    run("a", ev(.scrollTo, 0.625, 0.375)) // -0.5 left: nothing
    precondition(take().isEmpty && !tc.isPressed)

    // scroll without begin, from another stream, after any other kind, stream drop, release, config change
    tc.release()
    run("a", ev(.scrollTo, 0.5, 0.75))
    precondition(take().isEmpty)
    begin()
    run("b", ev(.scrollTo, 0.5, 0.75))
    precondition(take().isEmpty)
    run("a", ev(.scrollTo, 0.5, 0.75))
    precondition(take() == ["scroll0,50:0,25"])
    func forgotten(_ why: () -> Void) {
        begin(); why(); _ = take()
        run("a", ev(.scrollTo, 0.5, 0.75))
        precondition(take().isEmpty && !tc.isPressed)
    }
    forgotten { run("a", ev(.click)) }
    forgotten { run("a", ev(.rightClick)) }
    forgotten { run("a", ev(.up)) }
    forgotten { run("a", ev(.move)) }
    forgotten { run("a", ev(.down)); run("a", ev(.up)) }
    forgotten { tc.streamDropped("a") }
    forgotten { tc.release() } // no press: still forgets
    forgotten { tc.allowedIP = "10.0.0.9" }
    forgotten { tc.display = 2 }
    forgotten { tc.display = 1 }
    begin(); tc.streamDropped("b")
    run("a", ev(.scrollTo, 0.5, 0.75))
    precondition(take() == ["scroll0,50:0,25"]) // other stream dropped: scroll stays
    begin()
    tc.apply("a", [ev(.scrollTo, 0.5, 0.75)], admitted: false)
    precondition(take().isEmpty) // only u acts when not admitted

    // zoom: fixed keys only, releases a drag, forgets scroll and double click
    t = 80
    run("a", ev(.zoomIn), ev(.zoomOut))
    precondition(take() == ["key(69)0,0", "key(78)0,0"] && !tc.isPressed)
    held()
    run("a", ev(.zoomIn))
    precondition(take() == ["up0,50", "key(69)0,0"] && !tc.isPressed)
    forgotten { run("a", ev(.zoomOut)) }
    run("a", ev(.click))
    _ = take()
    run("a", ev(.zoomIn), ev(.click))
    precondition(take() == ["key(69)0,0"] + click)

    // mouse and keyboard events
    precondition(parse("1 p 0 0\n2 h 1 1")?.map(\.kind) == [.press, .hover])
    precondition(parse("1 w 0 0 -5 2000")?.first.map { [$0.a, $0.b] } == [-5, 2000])
    precondition(parse("1 w 0 0 0 2001") == nil && parse("1 w 0 0 1.5 0") == nil && parse("1 w 0 0 nan 0") == nil && parse("1 w 0 0 1") == nil)
    precondition(parse("1 t 0 0 1f600")?.first?.a == 0x1F600)
    for bad in ["0", "a", "7f", "85", "d800", "110000", "+41", "0000041", "zz"] { precondition(parse("1 t 0 0 \(bad)") == nil) }
    precondition(parse("1 k 0 0 36 15")?.first.map { [$0.a, $0.b] } == [36, 15])
    precondition(parse("1 k 0 0 55 0") == nil && parse("1 k 0 0 36 16") == nil && parse("1 k 0 0 -1 0") == nil && parse("1 k 0 0 36") == nil)
    precondition(parse("1 c 0 0 1") == nil)

    tc.release()
    tc.display = 1
    log = []
    t = 100
    run("a", ev(.press), ev(.up))
    t = 100.2
    run("a", ev(.press, 0.625, 0.5), ev(.up, 0.625, 0.5))
    precondition(take() == ["down0,50", "up0,50", "down0,50x2", "up25,50x2"] && !tc.isPressed)
    t = 110
    run("a", ev(.press), ev(.move, 1, 1), ev(.up, 1, 1))
    t = 110.1
    run("a", ev(.press)) // after a drag it is a single click again
    precondition(take() == ["down0,50", "drag99,99", "up99,99", "down0,50"] && tc.isPressed)
    run("a", ev(.hover, 0, 0)) // no hover while a button is held
    precondition(take().isEmpty)
    tc.release()
    _ = take()
    run("a", ev(.hover, 0, 0), TouchEvent(n: nextN + 2, kind: .wheel, u: 0.5, v: 0.5, a: 3, b: -4))
    nextN += 2
    precondition(take() == ["move-100,0", "move0,50", "scroll0,50:3,-4"])
    run("a", TouchEvent(n: nextN + 1, kind: .text, u: 0, v: 0, a: 0x41), TouchEvent(n: nextN + 2, kind: .key, u: 0, v: 0, a: 8, b: 9))
    nextN += 2
    precondition(take() == ["\(TouchControl.Phase.text("A"))0,0", "stroke(8, 9)0,0"] && !tc.isPressed)

    // remote control off: nothing is posted, whatever the event
    tc.allowedIP = nil
    t = 120
    for kind in ["d", "p", "m", "u", "h", "c", "r", "b", "s", "i", "o", "w", "t", "k"] {
        let extra = ["w": " 1 1", "t": " 41", "k": " 36 0"][kind] ?? ""
        nextN += 1
        tc.apply("a", parse("\(nextN) \(kind) 0.5 0.5\(extra)")!, admitted: true)
    }
    precondition(take().isEmpty && !tc.isPressed)

    // turning the password on or off never carries the permission over
    precondition(keptPermission("10.0.0.2", locked: true) == nil && keptPermission("*", locked: false) == nil)
    precondition(keptPermission("10.0.0.2", locked: false) == "10.0.0.2" && keptPermission("*", locked: true) == "*")
    precondition(keptPermission(nil, locked: true) == nil && keptPermission(nil, locked: false) == nil)
}
