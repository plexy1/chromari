import AppKit
import CryptoKit

// MARK: - Main-actor timer helper

@MainActor
@discardableResult
func scheduleTimer(_ interval: TimeInterval, repeats: Bool = false, _ block: @escaping @MainActor () -> Void) -> Timer {
    let t = Timer(timeInterval: interval, repeats: repeats) { _ in
        MainActor.assumeIsolated { block() }
    }
    RunLoop.main.add(t, forMode: .common)
    return t
}

/// Coalesces repeated calls into one run after `delay`.
@MainActor
final class Debouncer {
    private var timer: Timer?
    let delay: TimeInterval
    init(delay: TimeInterval) { self.delay = delay }
    func call(_ block: @escaping @MainActor () -> Void) {
        timer?.invalidate()
        timer = scheduleTimer(delay) { block() }
    }
    func flush(_ block: @MainActor () -> Void) {
        if timer != nil { timer?.invalidate(); timer = nil; block() }
    }
    func cancel() { timer?.invalidate(); timer = nil }
}

/// String-keypath KVO (for keys without Swift key paths, e.g. WebKit's `_isPlayingAudio`).
final class StringKVO: NSObject {
    private weak var object: NSObject?
    private let keyPath: String
    private let handler: () -> Void
    private var active = false

    init(_ object: NSObject, _ keyPath: String, handler: @escaping () -> Void) {
        self.object = object
        self.keyPath = keyPath
        self.handler = handler
        super.init()
        // Only observe keys the object actually exposes; avoids exceptions if WebKit removes them.
        if object.responds(to: NSSelectorFromString(keyPath)) {
            object.addObserver(self, forKeyPath: keyPath, options: [.new], context: nil)
            active = true
        }
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        handler()
    }

    func invalidate() {
        if active { object?.removeObserver(self, forKeyPath: keyPath); active = false }
    }

    deinit { invalidate() }
}

// MARK: - Colors

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    /// Source-over blend of `top` (with its alpha) on self.
    func blended(_ top: NSColor) -> NSColor {
        guard let a = usingColorSpace(.sRGB), let b = top.usingColorSpace(.sRGB) else { return self }
        let t = b.alphaComponent
        return NSColor(srgbRed: a.redComponent * (1 - t) + b.redComponent * t,
                       green: a.greenComponent * (1 - t) + b.greenComponent * t,
                       blue: a.blueComponent * (1 - t) + b.blueComponent * t, alpha: 1)
    }

    var cssHex: String {
        guard let c = usingColorSpace(.sRGB) else { return "#000000" }
        return String(format: "#%02X%02X%02X", Int(round(c.redComponent * 255)), Int(round(c.greenComponent * 255)), Int(round(c.blueComponent * 255)))
    }
}

// MARK: - Strings / URLs

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nonEmpty: String? { isEmpty ? nil : self }

    var htmlEscaped: String {
        var s = self
        s = s.replacingOccurrences(of: "&", with: "&amp;")
        s = s.replacingOccurrences(of: "<", with: "&lt;")
        s = s.replacingOccurrences(of: ">", with: "&gt;")
        s = s.replacingOccurrences(of: "\"", with: "&quot;")
        s = s.replacingOccurrences(of: "'", with: "&#39;")
        return s
    }

    var sha1: String {
        Insecure.SHA1.hash(data: Data(utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension URL {
    /// Host without a leading "www.".
    var displayHost: String {
        guard var h = host?.lowercased() else { return "" }
        if h.hasPrefix("www.") { h.removeFirst(4) }
        return h
    }

    var isWebURL: Bool { scheme == "http" || scheme == "https" }
    var isInternal: Bool { scheme == InternalScheme.name }

    /// Chrome-style URL formatting: drops https:// and www., keeps http:// visible-less too
    /// (Chrome hides the scheme for both and shows "Not secure" for http instead).
    func chromeDisplayString(full: Bool = false) -> String {
        if full { return absoluteString }
        if scheme == InternalScheme.name {
            return absoluteString.replacingOccurrences(of: "\(InternalScheme.name)://", with: "\(InternalScheme.name)://")
        }
        guard isWebURL, var comps = URLComponents(url: self, resolvingAgainstBaseURL: false) else {
            return absoluteString.removingPercentEncoding ?? absoluteString
        }
        comps.scheme = nil
        if let h = comps.host, h.lowercased().hasPrefix("www.") { comps.host = String(h.dropFirst(4)) }
        var s = comps.string ?? absoluteString
        if s.hasPrefix("//") { s.removeFirst(2) }
        if s.hasSuffix("/") && (comps.path == "/" || comps.path.isEmpty) && comps.query == nil && comps.fragment == nil {
            s.removeLast()
        }
        return s.removingPercentEncoding ?? s
    }
}

// MARK: - Paths

enum AppPaths {
    static let support: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Chromari", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func file(_ name: String) -> URL { support.appendingPathComponent(name) }

    static func dir(_ name: String) -> URL {
        let d = support.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
}

// MARK: - JSON helpers

func jsonString(_ obj: Any) -> String {
    guard JSONSerialization.isValidJSONObject(obj),
          let d = try? JSONSerialization.data(withJSONObject: obj, options: [.fragmentsAllowed]) else {
        if let s = obj as? String, let d = try? JSONSerialization.data(withJSONObject: [s]), var str = String(data: d, encoding: .utf8) {
            str.removeFirst(); str.removeLast(); return str
        }
        return "null"
    }
    return String(data: d, encoding: .utf8) ?? "null"
}

/// Writes data atomically, creating parent directories.
func writeAtomically(_ data: Data, to url: URL) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: url, options: .atomic)
}

// MARK: - Formatting

enum Fmt {
    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    static func duration(_ seconds: Double) -> String {
        if seconds < 60 { return "\(max(1, Int(seconds))) secs" }
        if seconds < 3600 { return "\(Int(seconds / 60)) mins" }
        return "\(Int(seconds / 3600)) hours"
    }
}

// MARK: - Simple rounded-rect drawing

extension NSBezierPath {
    convenience init(roundedRect r: NSRect, radius: CGFloat) {
        self.init(roundedRect: r, xRadius: radius, yRadius: radius)
    }
}

extension NSView {
    func removeAllSubviews() { subviews.forEach { $0.removeFromSuperview() } }
}

extension NSEvent.ModifierFlags {
    var deviceIndependent: NSEvent.ModifierFlags { intersection(.deviceIndependentFlagsMask) }
}
