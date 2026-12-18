import AppKit

/// Renders Chromium vector icons (see IconData.swift) at any size and color.
@MainActor
enum Icon {
    // Friendly names → Chromium icon names.
    static let back = "back_arrow_chrome_refresh_old"
    static let forward = "forward_arrow_chrome_refresh_old"
    static let reload = "reload_chrome_refresh_old"
    static let stop = "navigate_stop_chrome_refresh_old"
    static let menu = "browser_tools_chrome_refresh_old"
    static let extensions = "extension_chrome_refresh_old"
    static let media = "media_toolbar_button_chrome_refresh_old"
    static let add = "add"
    static let tabSearch = "keyboard_arrow_down_chrome_refresh_old"
    static let close = "close_chrome_refresh_old"
    static let overflow = "bookmarkbar_overflow_refresh_old"
    static let folder = "folder_chrome_refresh_old"
    static let star = "star_chrome_refresh_old"
    static let starFilled = "star_active_chrome_refresh_old"
    static let pageInfo = "page_info_custom"
    static let notSecure = "not_secure_warning_chrome_refresh_old"
    static let dangerous = "dangerous_chrome_refresh_old"
    static let search = "search_chrome_refresh_old"
    static let searchSpark = "search_spark"
    static let history = "history_chrome_refresh_old"
    static let download = "download_toolbar_button_chrome_refresh_old"
    static let zoomIn = "zoom_plus_chrome_refresh_old"
    static let zoomOut = "zoom_minus_chrome_refresh_old"
    static let incognito = "incognito_refresh_menu_old"
    static let account = "account_circle_chrome_refresh_old"
    static let volumeUp = "volume_up_chrome_refresh_old"
    static let volumeOff = "volume_off_chrome_refresh_old"
    static let settings = "settings_chrome_refresh_old"
    static let info = "info_refresh_old"
    static let lock = "lock"
    static let bookmarkManager = "bookmark_manager"
    static let chevronRight = "chevron_right_chrome_refresh_old"
    static let findInPage = "find_in_page_chrome_refresh_old"
    static let launch = "launch_chrome_refresh_old"
    static let mic = "mic_chrome_refresh_old"
    static let fileDownload = "file_download_chrome_refresh_old"

    private static var pathCache: [String: [(CGPath, Bool)]] = [:]

    private static func paths(_ name: String) -> (CGFloat, [(CGPath, Bool)])? {
        guard let data = IconData.all[name] else { return nil }
        if let cached = pathCache[name] { return (data.size, cached) }
        var result: [(CGPath, Bool)] = []
        for p in data.paths {
            let path = CGMutablePath()
            let ops = p.ops
            var i = 0
            func v(_ k: Int) -> CGFloat { CGFloat(ops[i + k]) }
            while i < ops.count {
                switch Int(ops[i]) {
                case 0: path.move(to: CGPoint(x: v(1), y: v(2))); i += 3
                case 1: path.addLine(to: CGPoint(x: v(1), y: v(2))); i += 3
                case 2:
                    path.addCurve(to: CGPoint(x: v(5), y: v(6)), control1: CGPoint(x: v(1), y: v(2)), control2: CGPoint(x: v(3), y: v(4)))
                    i += 7
                default: path.closeSubpath(); i += 1
                }
            }
            result.append((path, p.nonzero))
        }
        pathCache[name] = result
        return (data.size, result)
    }

    /// Draws into the current graphics context. `rect` uses flipped (top-left origin) coordinates
    /// when the current context is flipped; otherwise the icon is flipped automatically.
    static func draw(_ name: String, in rect: CGRect, color: NSColor) {
        guard let (canvas, ps) = paths(name), let gc = NSGraphicsContext.current else { return }
        let ctx = gc.cgContext
        ctx.saveGState()
        if gc.isFlipped {
            ctx.translateBy(x: rect.minX, y: rect.minY)
            ctx.scaleBy(x: rect.width / canvas, y: rect.height / canvas)
        } else {
            ctx.translateBy(x: rect.minX, y: rect.maxY)
            ctx.scaleBy(x: rect.width / canvas, y: -rect.height / canvas)
        }
        ctx.setFillColor(color.cgColor)
        for (p, nonzero) in ps {
            ctx.addPath(p)
            ctx.fillPath(using: nonzero ? .winding : .evenOdd)
        }
        ctx.restoreGState()
    }

    private static var imageCache: [String: NSImage] = [:]

    static func image(_ name: String, size: CGFloat, color: NSColor) -> NSImage {
        let key = "\(name)|\(size)|\(color.cssHex)|\(color.alphaComponent)"
        if let img = imageCache[key] { return img }
        let img = NSImage(size: NSSize(width: size, height: size), flipped: true) { r in
            Icon.draw(name, in: r, color: color)
            return true
        }
        imageCache[key] = img
        return img
    }

    /// Template image for menus (adapts to menu highlight automatically).
    static func template(_ name: String, size: CGFloat = 16) -> NSImage {
        let img = image(name, size: size, color: .black).copy() as! NSImage
        img.isTemplate = true
        return img
    }

    /// Generic globe favicon used when a site has none.
    static func defaultFavicon(color: NSColor) -> NSImage {
        let key = "globe|\(color.cssHex)"
        if let img = imageCache[key] { return img }
        let img = NSImage(size: NSSize(width: 16, height: 16), flipped: true) { r in
            let c = NSPoint(x: 8, y: 8)
            color.setStroke()
            let ring = NSBezierPath(ovalIn: r.insetBy(dx: 1.75, dy: 1.75))
            ring.lineWidth = 1.5
            ring.stroke()
            let meridian = NSBezierPath(ovalIn: NSRect(x: c.x - 2.6, y: 2, width: 5.2, height: 12))
            meridian.lineWidth = 1.2
            meridian.stroke()
            let eq = NSBezierPath()
            eq.move(to: NSPoint(x: 2.2, y: 8)); eq.line(to: NSPoint(x: 13.8, y: 8))
            eq.lineWidth = 1.2
            eq.stroke()
            return true
        }
        imageCache[key] = img
        return img
    }

    /// Small icon for chromari:// pages (a filled rounded square with the app's ring).
    static func internalPageIcon(color: NSColor) -> NSImage {
        let key = "internal|\(color.cssHex)"
        if let img = imageCache[key] { return img }
        let img = NSImage(size: NSSize(width: 16, height: 16), flipped: true) { r in
            let ring = NSBezierPath()
            ring.appendArc(withCenter: NSPoint(x: 8, y: 8), radius: 5.2, startAngle: 50, endAngle: 345)
            ring.lineWidth = 2.2
            ring.lineCapStyle = .round
            color.setStroke()
            ring.stroke()
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: 6.3, y: 6.3, width: 3.4, height: 3.4)).fill()
            return true
        }
        imageCache[key] = img
        return img
    }

    /// Apps grid (2x2 rounded squares) used by the bookmarks-bar shortcuts button.
    static func appsGrid(color: NSColor) -> NSImage {
        let key = "apps|\(color.cssHex)"
        if let img = imageCache[key] { return img }
        let img = NSImage(size: NSSize(width: 16, height: 16), flipped: true) { _ in
            color.setStroke()
            for (x, y) in [(1.75, 1.75), (9.25, 1.75), (1.75, 9.25), (9.25, 9.25)] {
                let p = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: 5, height: 5), radius: 1.6)
                p.lineWidth = 1.5
                p.stroke()
            }
            return true
        }
        imageCache[key] = img
        return img
    }
}
