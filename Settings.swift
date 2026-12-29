import AppKit
import CoreImage
import ServiceManagement

enum DisplayMode: String, CaseIterable {
    case extend, mirror
    var title: String { self == .extend ? "Extend Display" : "Mirror Main Display" }
}

struct Resolution: Equatable {
    let width: Int, height: Int
    var name: String { "\(width)x\(height)" }
    static let all = [Resolution(width: 1024, height: 768), Resolution(width: 1280, height: 800),
                      Resolution(width: 1366, height: 1024), Resolution(width: 1334, height: 750)]

    // largest size with the source aspect ratio that fits inside self
    func fitting(width w: Int, height h: Int) -> Resolution {
        guard w > 0, h > 0 else { return self }
        let k = min(Double(width) / Double(w), Double(height) / Double(h))
        return Resolution(width: Int((Double(w) * k).rounded()), height: Int((Double(h) * k).rounded()))
    }
}

// Read once at launch: a change relaunches the app.
struct Settings {
    static let modeKey = "mode", resolutionKey = "resolution"
    let mode: DisplayMode
    let resolution: Resolution

    init(_ d: UserDefaults) {
        mode = d.string(forKey: Self.modeKey).flatMap(DisplayMode.init) ?? .extend
        let r = d.string(forKey: Self.resolutionKey)
        resolution = Resolution.all.first { $0.name == r } ?? Resolution.all[0]
    }
}

func showAlert(_ title: String, _ text: String) {
    NSApp.activate() // menu bar apps are not frontmost: the alert would open behind other windows
    let a = NSAlert()
    a.messageText = title
    a.informativeText = text
    a.runModal()
}

var relaunching = false

func applyAndRelaunch(_ value: String, forKey key: String) {
    if relaunching { return } // one watcher only, or several instances would fight for the port
    UserDefaults.standard.set(value, forKey: key)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    // open the new instance only after this one has exited and released port 8765
    p.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open -n \"$2\"",
                   "sh", "\(getpid())", Bundle.main.bundlePath]
    do { try p.run() } catch {
        showAlert("Cannot restart", "Quit and reopen ReviveScreen to apply the change. \(error.localizedDescription)")
        return
    }
    relaunching = true
    NSApp.terminate(nil)
}

// MARK: start at login

func loginState() -> NSControl.StateValue {
    switch SMAppService.mainApp.status {
    case .enabled: return .on
    case .requiresApproval: return .mixed
    default: return .off
    }
}

func toggleStartAtLogin() {
    let s = SMAppService.mainApp
    do {
        if s.status == .enabled {
            try s.unregister()
        } else {
            if s.status != .requiresApproval { try s.register() }
            if s.status == .requiresApproval {
                showAlert("Approval needed", "Allow ReviveScreen in System Settings > General > Login Items.")
                SMAppService.openSystemSettingsLoginItems()
            }
        }
    } catch {
        showAlert("Cannot change Start at Login", error.localizedDescription)
    }
}

// MARK: QR code

// Black on white, integer scale (crisp), 4-module quiet zone.
func qrImage(_ text: String, scale: Int = 8) -> CGImage? {
    guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    f.setValue(Data(text.utf8), forKey: "inputMessage")
    f.setValue("M", forKey: "inputCorrectionLevel")
    guard let out = f.outputImage, let code = CIContext().createCGImage(out, from: out.extent) else { return nil }
    let quiet = 4 * scale, w = code.width * scale + 2 * quiet, h = code.height * scale + 2 * quiet
    guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
    c.setFillColor(gray: 1, alpha: 1)
    c.fill(CGRect(x: 0, y: 0, width: w, height: h))
    c.interpolationQuality = .none
    c.draw(code, in: CGRect(x: quiet, y: quiet, width: code.width * scale, height: code.height * scale))
    return c.makeImage()
}

func qrMenuItem(_ url: String) -> NSMenuItem {
    let item = NSMenuItem(title: "Show QR Code", action: nil, keyEquivalent: "")
    guard let img = qrImage(url) else { item.isEnabled = false; return item }
    let size = NSSize(width: img.width / 2, height: img.height / 2) // 2 pixels per point for Retina
    let view = NSImageView(frame: NSRect(origin: .zero, size: size))
    view.image = NSImage(cgImage: img, size: size)
    view.setAccessibilityLabel("QR code for \(url)")
    let code = NSMenuItem()
    code.view = view // a custom view is never dimmed, unlike a disabled item's image
    let sub = NSMenu()
    sub.addItem(code)
    item.submenu = sub
    return item
}

// MARK: self-test

func selftestToken() {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("revivescreen-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let dir = root.appendingPathComponent("support"), legacy = root.appendingPathComponent(".token")
    func mode(_ u: URL) -> Int { (try? fm.attributesOfItem(atPath: u.path)[.posixPermissions] as? Int) ?? -1 }
    try! fm.createDirectory(at: root, withIntermediateDirectories: true)
    try! "87654321\n".write(to: legacy, atomically: true, encoding: .utf8)
    precondition(loadToken(dir: dir, legacy: legacy) == "87654321") // migrated
    precondition(!fm.fileExists(atPath: legacy.path))
    precondition(mode(dir) == 0o700 && mode(dir.appendingPathComponent(".token")) == 0o600)
    precondition(loadToken(dir: dir, legacy: legacy) == "87654321") // stable
    try! "bad".write(to: dir.appendingPathComponent(".token"), atomically: false, encoding: .utf8)
    try! "nope".write(to: legacy, atomically: true, encoding: .utf8)
    let t = loadToken(dir: dir, legacy: legacy) // both invalid: new token
    precondition(t.count == 8 && Int(t) != nil && fm.fileExists(atPath: legacy.path))
}

func selftestSettings() {
    let name = "revivescreen.selftest"
    let d = UserDefaults(suiteName: name)!
    defer { d.removePersistentDomain(forName: name) }
    d.removePersistentDomain(forName: name)
    precondition(Settings(d).mode == .extend && Settings(d).resolution.name == "1024x768")
    d.set("mirror", forKey: Settings.modeKey)
    d.set("1334x750", forKey: Settings.resolutionKey)
    precondition(Settings(d).mode == .mirror && Settings(d).resolution.name == "1334x750")
    d.set("sideways", forKey: Settings.modeKey)
    d.set(42, forKey: Settings.resolutionKey)
    precondition(Settings(d).mode == .extend && Settings(d).resolution.name == "1024x768")
    precondition(Resolution.all[0].fitting(width: 1920, height: 1080) == Resolution(width: 1024, height: 576))
    precondition(Resolution.all[3].fitting(width: 1512, height: 982) == Resolution(width: 1155, height: 750))
    let url = "http://192.168.100.200:8765/?k=12345678"
    let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: nil)!
    let found = detector.features(in: CIImage(cgImage: qrImage(url)!)).first as? CIQRCodeFeature
    precondition(found?.messageString == url)
}
