import AppKit

/// Chrome's tab strip: tab search button, tabs (Chrome Refresh 2023 geometry), new-tab button.
@MainActor
final class TabStripView: NSView, NSViewToolTipOwner {
    weak var controller: BrowserWindowController?

    /// x of the tab-search button (space for traffic lights before it).
    var leadingX: CGFloat = 93 { didSet { if oldValue != leadingX { relayout(animated: false) } } }

    private var frames: [UUID: CGRect] = [:]       // displayed (animated) view frames
    private var targets: [UUID: CGRect] = [:]      // layout targets
    private var animTimer: Timer?
    private var spinnerTimer: Timer?
    private var spinnerPhase: CGFloat = 0

    private var hoverID: UUID?
    private var hoverClose = false
    private var hoverAudio = false
    private var pressedCloseID: UUID?
    private var hoverTabSearch = false, pressTabSearch = false
    private var hoverNewTab = false, pressNewTab = false
    private var frozenWidth: CGFloat?
    private var trackingArea: NSTrackingArea?

    private struct Drag {
        let tabID: UUID
        let startPoint: NSPoint        // in view
        let grabOffset: CGFloat        // mouse x - tab view x
        var active = false
        var x: CGFloat = 0
        var detachedWindow: BrowserWindowController?
        var windowGrab: NSPoint = .zero   // mouse offset inside the window being moved
        var movingWholeWindow = false
    }
    private var drag: Drag?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var palette: Palette { controller?.palette ?? .light }
    private var tabs: [Tab] { controller?.tabs ?? [] }
    private var activeTab: Tab? { controller?.activeTab }

    // MARK: Geometry

    var tabSearchRect: CGRect {
        CGRect(x: leadingX, y: Metrics.tabTop, width: Metrics.tabSearchSize, height: Metrics.tabSearchSize)
    }

    private var tabsStartX: CGFloat { tabSearchRect.maxX - 6 }

    var newTabRect: CGRect {
        let lastRight: CGFloat
        if let last = tabs.last, let f = (drag?.active == true ? targets[last.id] : frames[last.id]) ?? targets[last.id] {
            lastRight = f.maxX - Metrics.tabExtension
        } else {
            lastRight = tabsStartX + Metrics.tabExtension
        }
        let x = min(lastRight + 5, bounds.width - Metrics.newTabButtonSize - 8)
        return CGRect(x: x, y: Metrics.tabContentCenterY - Metrics.newTabButtonSize / 2, width: Metrics.newTabButtonSize, height: Metrics.newTabButtonSize)
    }

    private func computeTargets(excluding dragID: UUID? = nil, dragInsertIndex: Int? = nil) -> [UUID: CGRect] {
        var result: [UUID: CGRect] = [:]
        let list = tabs
        guard !list.isEmpty else { return result }
        let pinned = list.filter(\.isPinned)
        let unpinnedCount = list.count - pinned.count
        let reserve: CGFloat = Metrics.newTabButtonSize + 5 + 8 - Metrics.tabExtension
        let available = bounds.width - tabsStartX - reserve
        let pinnedAdvance = CGFloat(pinned.count) * (Metrics.tabPinnedWidth - Metrics.tabOverlap)
        var width = Metrics.tabStandardWidth
        if unpinnedCount > 0 {
            let room = available - pinnedAdvance
            width = (room + CGFloat(unpinnedCount - 1) * Metrics.tabOverlap) / CGFloat(unpinnedCount)
            width = min(Metrics.tabStandardWidth, width)
            if let f = frozenWidth { width = min(f, Metrics.tabStandardWidth) }
            width = max(Metrics.tabMinInactiveWidth + Metrics.tabOverlap, width).rounded(.down)
        }
        // Order, with the dragged tab moved to its prospective slot.
        var order = list
        if let dragID, let idx = order.firstIndex(where: { $0.id == dragID }), let ins = dragInsertIndex {
            let t = order.remove(at: idx)
            order.insert(t, at: min(max(0, ins), order.count))
        }
        var x = tabsStartX
        for t in order {
            var w = t.isPinned ? Metrics.tabPinnedWidth : width
            if t === activeTab && !t.isPinned { w = max(w, Metrics.tabMinActiveWidth + 2 * Metrics.tabExtension) }
            result[t.id] = CGRect(x: x, y: 0, width: w, height: Metrics.tabStripHeight)
            x += w - Metrics.tabOverlap
        }
        return result
    }

    func relayout(animated: Bool) {
        if let d = drag, d.active, d.detachedWindow == nil {
            let ins = dragInsertIndex(forX: d.x)
            targets = computeTargets(excluding: d.tabID, dragInsertIndex: ins)
            if let w = targets[d.tabID]?.width { targets[d.tabID] = CGRect(x: d.x, y: 0, width: w, height: Metrics.tabStripHeight) }
        } else {
            targets = computeTargets()
        }
        // Drop stale frames.
        let ids = Set(tabs.map(\.id))
        frames = frames.filter { ids.contains($0.key) }
        if !animated || window == nil {
            frames = targets
            animTimer?.invalidate(); animTimer = nil
        } else {
            for (id, t) in targets where frames[id] == nil {
                // New tabs grow from their left edge.
                frames[id] = CGRect(x: t.minX, y: 0, width: Metrics.tabExtension * 2 + 4, height: t.height)
            }
            startAnimation()
        }
        if let d = drag, d.active, let w = targets[d.tabID] { frames[d.tabID] = w }
        updateToolTips()
        updateSpinner()
        needsDisplay = true
    }

    private func startAnimation() {
        guard animTimer == nil else { return }
        animTimer = scheduleTimer(1.0 / 60.0, repeats: true) { [weak self] in self?.stepAnimation() }
    }

    private func stepAnimation() {
        var done = true
        for (id, t) in targets {
            guard var f = frames[id] else { frames[id] = t; continue }
            let k: CGFloat = 0.3
            f.origin.x += (t.minX - f.minX) * k
            f.size.width += (t.width - f.width) * k
            if abs(t.minX - f.minX) < 0.5 && abs(t.width - f.width) < 0.5 { f = t } else { done = false }
            frames[id] = f
        }
        needsDisplay = true
        if done { animTimer?.invalidate(); animTimer = nil }
    }

    override func layout() {
        super.layout()
        relayout(animated: false)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize.width != frame.width
        super.setFrameSize(newSize)
        if changed { relayout(animated: false) }
    }

    private func frame(of tab: Tab) -> CGRect? { frames[tab.id] ?? targets[tab.id] }

    private func bodyRect(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX + Metrics.tabExtension, y: Metrics.tabTop, width: r.width - 2 * Metrics.tabExtension, height: Metrics.tabStripHeight - Metrics.tabTop)
    }

    private func topRadius(_ r: CGRect) -> CGFloat {
        min(Metrics.tabTopRadius, max(0, (r.width - Metrics.tabTopRadius * 2) / 3))
    }

    private struct ContentLayout {
        var icon: CGRect?
        var title: CGRect?
        var close: CGRect?
        var audio: CGRect?
    }

    private func contentLayout(for tab: Tab, in r: CGRect, hovered: Bool) -> ContentLayout {
        var l = ContentLayout()
        let cy = Metrics.tabContentCenterY
        let left = r.minX + Metrics.tabHorizontalInset
        let right = r.maxX - Metrics.tabHorizontalInset
        let avail = right - left
        let isActive = tab === activeTab
        if tab.isPinned {
            l.icon = CGRect(x: r.midX - 8, y: cy - 8, width: 16, height: 16)
            return l
        }
        let showClose = (isActive || hovered) && avail >= 16
        let showIcon = !(isActive && avail < 36)
        var x = left
        var titleRight = right
        if showClose {
            l.close = CGRect(x: right - 16, y: cy - 8, width: 16, height: 16)
            titleRight = right - 16 - 4
        }
        if tab.isAudible || tab.isMuted, avail >= 60 {
            l.audio = CGRect(x: titleRight - 16, y: cy - 8, width: 16, height: 16)
            titleRight -= 20
        }
        if showIcon {
            if avail < 34 && !showClose {
                l.icon = CGRect(x: r.midX - 8, y: cy - 8, width: 16, height: 16)
                return l
            }
            l.icon = CGRect(x: x, y: cy - 8, width: 16, height: 16)
            x += 16 + 8
        }
        if titleRight - x >= 8 {
            l.title = CGRect(x: x, y: cy - 9, width: titleRight - x, height: 18)
        }
        return l
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let controller else { return }
        let p = palette
        let windowActive = controller.window?.isMainWindow ?? true
        let frameColor = p.frameColor(active: windowActive)
        frameColor.setFill()
        bounds.fill()

        // Tab search button.
        let ts = tabSearchRect
        let tsPath = NSBezierPath(roundedRect: ts, radius: 8)
        (windowActive || p.isDark ? p.tabSearchOverlay : NSColor.white).setFill()
        tsPath.fill()
        if hoverTabSearch || pressTabSearch {
            (pressTabSearch ? p.pressedFill : p.hoverFill).setFill()
            tsPath.fill()
        }
        Icon.draw(Icon.tabSearch, in: CGRect(x: ts.midX - 8, y: ts.midY - 8, width: 16, height: 16), color: p.icon)

        let list = tabs
        let dragID = drag?.active == true ? drag?.tabID : nil

        // Inactive tabs first.
        for (i, t) in list.enumerated() where t !== activeTab && t.id != dragID {
            guard let r = frame(of: t) else { continue }
            let hovered = hoverID == t.id
            if hovered {
                let b = bodyRect(r)
                let hl = CGRect(x: b.minX, y: Metrics.tabTop, width: b.width, height: 28)
                p.tabHoverOverlay.setFill()
                NSBezierPath(roundedRect: hl, radius: topRadius(r)).fill()
            }
            drawContent(t, in: r, hovered: hovered)
            _ = i
        }

        // Separators (hidden next to active/hovered tabs).
        for (i, t) in list.enumerated() {
            guard let r = frame(of: t), t.id != dragID else { continue }
            let next = i + 1 < list.count ? list[i + 1] : nil
            let involved = [t, next].compactMap { $0 }
            if involved.contains(where: { $0 === activeTab || $0.id == hoverID || $0.id == dragID }) { continue }
            if next == nil && hoverNewTab { continue }
            let sx = r.maxX - Metrics.tabExtension + 2
            let sep = CGRect(x: sx, y: Metrics.tabContentCenterY - 8, width: 2, height: 16)
            p.tabSeparator.setFill()
            NSBezierPath(roundedRect: sep, radius: 1).fill()
        }

        // Active tab on top.
        if let a = activeTab, a.id != dragID, let r = frame(of: a) {
            drawActiveShape(r, color: p.toolbar)
            drawContent(a, in: r, hovered: hoverID == a.id)
        }

        // New tab button.
        let nt = newTabRect
        if hoverNewTab || pressNewTab {
            (pressNewTab ? p.pressedFill : p.hoverFill).setFill()
            NSBezierPath(ovalIn: nt).fill()
        }
        Icon.draw(Icon.add, in: CGRect(x: nt.midX - 9, y: nt.midY - 9, width: 18, height: 18), color: p.icon)

        // Dragged tab above everything.
        if let dragID, let t = list.first(where: { $0.id == dragID }), let r = frame(of: t) {
            drawActiveShape(r, color: t === activeTab ? p.toolbar : p.frame.blended(p.tabHoverOverlay))
            drawContent(t, in: r, hovered: true)
        }
    }

    private func drawActiveShape(_ r: CGRect, color: NSColor) {
        let ext = Metrics.tabExtension
        let left = r.minX, right = r.maxX
        let top = Metrics.tabTop
        let bottom = r.maxY
        let tl = left + ext, tr = right - ext
        let cr = topRadius(r)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: left, y: bottom))
        path.addArc(tangent1End: CGPoint(x: tl, y: bottom), tangent2End: CGPoint(x: tl, y: bottom - ext), radius: ext)
        path.addLine(to: CGPoint(x: tl, y: top + cr))
        path.addArc(tangent1End: CGPoint(x: tl, y: top), tangent2End: CGPoint(x: tl + cr, y: top), radius: cr)
        path.addLine(to: CGPoint(x: tr - cr, y: top))
        path.addArc(tangent1End: CGPoint(x: tr, y: top), tangent2End: CGPoint(x: tr, y: top + cr), radius: cr)
        path.addLine(to: CGPoint(x: tr, y: bottom - ext))
        path.addArc(tangent1End: CGPoint(x: tr, y: bottom), tangent2End: CGPoint(x: right, y: bottom), radius: ext)
        path.addLine(to: CGPoint(x: right, y: bottom + 1))
        path.addLine(to: CGPoint(x: left, y: bottom + 1))
        path.closeSubpath()
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.addPath(path)
        ctx.setFillColor(color.cgColor)
        ctx.fillPath()
    }

    private func drawContent(_ t: Tab, in r: CGRect, hovered: Bool) {
        let p = palette
        let l = contentLayout(for: t, in: r, hovered: hovered)
        let isActive = t === activeTab
        if let icon = l.icon {
            if t.isLoading && !(t.webView.url?.isInternal ?? false) {
                drawSpinner(in: icon, waiting: !t.hasCommitted || t.progress < 0.15)
            } else if let fav = t.favicon {
                fav.draw(in: icon, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            } else if t.webView.url?.isInternal == true || t.isNewTabPage {
                Icon.internalPageIcon(color: p.icon).draw(in: icon)
            } else {
                Icon.defaultFavicon(color: p.icon).draw(in: icon)
            }
        }
        if let tr = l.title {
            let color = isActive ? p.tabTitle : (hovered ? p.tabTitle : p.tabTitleInactive)
            drawFadedTitle(t.title, in: tr, color: color)
        }
        if let a = l.audio {
            if hoverID == t.id && hoverAudio {
                p.hoverFill.setFill()
                NSBezierPath(ovalIn: a.insetBy(dx: -2, dy: -2)).fill()
            }
            Icon.draw(t.isMuted ? Icon.volumeOff : Icon.volumeUp, in: a, color: p.icon)
        }
        if let c = l.close {
            if hoverID == t.id && hoverClose {
                (pressedCloseID == t.id ? p.pressedFill : p.hoverFill).setFill()
                NSBezierPath(ovalIn: c).fill()
            }
            Icon.draw(Icon.close, in: c, color: isActive || hovered ? p.tabTitle : p.tabTitleInactive)
        }
    }

    private static let titleFont = Theme.uiFont(Metrics.uiFontSize)

    private func drawFadedTitle(_ title: String, in rect: CGRect, color: NSColor) {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byClipping
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.titleFont, .foregroundColor: color, .paragraphStyle: para]
        let s = NSAttributedString(string: title.replacingOccurrences(of: "\n", with: " "), attributes: attrs)
        let size = s.size()
        let y = rect.midY - size.height / 2
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.clip(to: rect)
        if size.width > rect.width {
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            s.draw(at: NSPoint(x: rect.minX, y: y))
            let fadeW: CGFloat = min(32, rect.width / 2)
            let colors = [NSColor.black.withAlphaComponent(0).cgColor, NSColor.black.cgColor] as CFArray
            if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                ctx.setBlendMode(.destinationOut)
                ctx.clip(to: CGRect(x: rect.maxX - fadeW, y: rect.minY, width: fadeW, height: rect.height))
                ctx.drawLinearGradient(g, start: CGPoint(x: rect.maxX - fadeW, y: 0), end: CGPoint(x: rect.maxX, y: 0), options: [])
            }
            ctx.endTransparencyLayer()
        } else {
            s.draw(at: NSPoint(x: rect.minX, y: y))
        }
        ctx.restoreGState()
    }

    private func drawSpinner(in r: CGRect, waiting: Bool) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let color = waiting ? palette.throbberWaiting : palette.accent
        let t = spinnerPhase
        // Material-style spinner: rotating arc whose length oscillates.
        let rotation = waiting ? -t * 2 * .pi * 0.9 : t * 2 * .pi * 1.2
        let sweep = (0.15 + 0.6 * (0.5 + 0.5 * sin(t * 2 * .pi * 0.6))) * 2 * .pi
        let center = CGPoint(x: r.midX, y: r.midY)
        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(2)
        ctx.setLineCap(.round)
        ctx.addArc(center: center, radius: r.width / 2 - 1.5, startAngle: rotation, endAngle: rotation + sweep, clockwise: false)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func updateSpinner() {
        let anyLoading = tabs.contains { $0.isLoading && !($0.webView.url?.isInternal ?? false) }
        if anyLoading && spinnerTimer == nil {
            spinnerTimer = scheduleTimer(1.0 / 30.0, repeats: true) { [weak self] in
                guard let self else { return }
                self.spinnerPhase += 1.0 / 30.0
                self.needsDisplay = true
            }
        } else if !anyLoading {
            spinnerTimer?.invalidate()
            spinnerTimer = nil
        }
    }

    func tabUpdated(_ tab: Tab, _ change: TabChange) {
        if change.contains(.loading) { updateSpinner() }
        if change.contains(.title) { updateToolTips() }
        needsDisplay = true
    }

    // MARK: Hit testing

    private func tabAt(_ p: NSPoint) -> Tab? {
        guard p.y >= Metrics.tabTop - 2 else { return nil }
        if let a = activeTab, let r = frame(of: a), bodyRect(r).insetBy(dx: -2, dy: 0).contains(p) { return a }
        for t in tabs.reversed() {
            guard let r = frame(of: t) else { continue }
            let b = bodyRect(r).insetBy(dx: -3, dy: 0)
            if b.contains(p) { return t }
        }
        return nil
    }

    private func updateHover(_ p: NSPoint) {
        let old = (hoverID, hoverClose, hoverAudio, hoverTabSearch, hoverNewTab)
        hoverTabSearch = tabSearchRect.contains(p)
        hoverNewTab = newTabRect.contains(p)
        if let t = tabAt(p), !hoverTabSearch, !hoverNewTab {
            hoverID = t.id
            let l = contentLayout(for: t, in: frame(of: t)!, hovered: true)
            hoverClose = l.close?.insetBy(dx: -2, dy: -2).contains(p) ?? false
            hoverAudio = l.audio?.insetBy(dx: -2, dy: -2).contains(p) ?? false
        } else {
            hoverID = nil; hoverClose = false; hoverAudio = false
        }
        if old != (hoverID, hoverClose, hoverAudio, hoverTabSearch, hoverNewTab) { needsDisplay = true }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingArea { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        trackingArea = t
    }

    override func mouseMoved(with event: NSEvent) { updateHover(convert(event.locationInWindow, from: nil)) }
    override func mouseEntered(with event: NSEvent) { updateHover(convert(event.locationInWindow, from: nil)) }

    override func mouseExited(with event: NSEvent) {
        hoverID = nil; hoverClose = false; hoverAudio = false; hoverTabSearch = false; hoverNewTab = false
        if frozenWidth != nil && drag == nil {
            frozenWidth = nil
            relayout(animated: true)
        }
        needsDisplay = true
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        guard let controller else { return }
        let p = convert(event.locationInWindow, from: nil)
        if tabSearchRect.contains(p) { pressTabSearch = true; needsDisplay = true; return }
        if newTabRect.contains(p) { pressNewTab = true; needsDisplay = true; return }
        if let t = tabAt(p), let r = frame(of: t) {
            let l = contentLayout(for: t, in: r, hovered: true)
            if let c = l.close, c.insetBy(dx: -2, dy: -2).contains(p) {
                pressedCloseID = t.id
                needsDisplay = true
                return
            }
            if let a = l.audio, a.insetBy(dx: -2, dy: -2).contains(p) {
                t.setMuted(!t.isMuted)
                return
            }
            if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.shift) {
                controller.select(t)
                return
            }
            controller.select(t)
            drag = Drag(tabID: t.id, startPoint: p, grabOffset: p.x - r.minX)
            drag?.x = r.minX
            return
        }
        // Empty strip: double-click zooms (per system setting), otherwise drag the window.
        if event.clickCount == 2 {
            Self.performTitlebarDoubleClick(window)
        } else {
            window?.performDrag(with: event)
        }
    }

    static func performTitlebarDoubleClick(_ window: NSWindow?) {
        let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
        switch action {
        case "Minimize": window?.performMiniaturize(nil)
        case "None": break
        default: window?.performZoom(nil)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard var d = drag, let controller, let tab = controller.tabs.first(where: { $0.id == d.tabID }) else { return }
        let p = convert(event.locationInWindow, from: nil)
        if !d.active {
            if hypot(p.x - d.startPoint.x, p.y - d.startPoint.y) < 4 { return }
            d.active = true
            if controller.tabs.count == 1 {
                d.movingWholeWindow = true
                if let w = window { d.windowGrab = NSPoint(x: NSEvent.mouseLocation.x - w.frame.minX, y: NSEvent.mouseLocation.y - w.frame.minY) }
            }
        }
        let mouse = NSEvent.mouseLocation

        if d.movingWholeWindow, let w = window {
            w.setFrameOrigin(NSPoint(x: mouse.x - d.windowGrab.x, y: mouse.y - d.windowGrab.y))
            drag = d
            return
        }
        if let detached = d.detachedWindow, let w = detached.window {
            w.setFrameOrigin(NSPoint(x: mouse.x - d.windowGrab.x, y: mouse.y - d.windowGrab.y))
            drag = d
            return
        }

        // Detach when dragged well outside the strip.
        if (p.y > bounds.maxY + 40 || p.y < -40) && controller.tabs.count > 1 {
            let grab = NSPoint(x: min(d.grabOffset + 40, 200), y: 20)
            if let newController = controller.detachTab(tab, toScreenPoint: mouse, grab: grab) {
                d.detachedWindow = newController
                if let w = newController.window {
                    d.windowGrab = NSPoint(x: mouse.x - w.frame.minX, y: mouse.y - w.frame.minY)
                }
                drag = d
                relayout(animated: true)
            }
            return
        }

        let minX = tabsStartX
        let maxX = max(minX, (targets.values.map(\.maxX).max() ?? minX) - (frame(of: tab)?.width ?? 0))
        d.x = min(max(minX, p.x - d.grabOffset), maxX)
        drag = d
        relayout(animated: true)
    }

    private func dragInsertIndex(forX x: CGFloat) -> Int {
        guard let d = drag, let tab = tabs.first(where: { $0.id == d.tabID }) else { return 0 }
        let w = frame(of: tab)?.width ?? Metrics.tabStandardWidth
        let center = x + w / 2
        let others = tabs.filter { $0.id != d.tabID }
        var idx = 0
        var cursor = tabsStartX
        for o in others {
            let ow = o.isPinned ? Metrics.tabPinnedWidth : (targets[o.id]?.width ?? w)
            if center > cursor + ow / 2 { idx += 1 }
            cursor += ow - Metrics.tabOverlap
        }
        // Pinned tabs stay before unpinned ones.
        let pinnedCount = others.filter(\.isPinned).count
        return tab.isPinned ? min(idx, pinnedCount) : max(idx, pinnedCount)
    }

    override func mouseUp(with event: NSEvent) {
        guard let controller else { return }
        let p = convert(event.locationInWindow, from: nil)
        if pressTabSearch {
            pressTabSearch = false
            needsDisplay = true
            if tabSearchRect.contains(p) { controller.showTabSearch(nil) }
            return
        }
        if pressNewTab {
            pressNewTab = false
            needsDisplay = true
            if newTabRect.contains(p) { controller.newTab(nil) }
            return
        }
        if let id = pressedCloseID {
            pressedCloseID = nil
            if let t = controller.tabs.first(where: { $0.id == id }), let r = frame(of: t),
               let c = contentLayout(for: t, in: r, hovered: true).close, c.insetBy(dx: -2, dy: -2).contains(p) {
                closeWithFrozenWidth(t)
            }
            needsDisplay = true
            return
        }
        if let d = drag {
            drag = nil
            if let detached = d.detachedWindow {
                // Dropped over another window's tab strip → merge into it.
                if let target = BrowserWindowController.windowWithTabStrip(at: NSEvent.mouseLocation, excluding: detached), !target.isPopup,
                   target.isPrivate == detached.isPrivate, let t = detached.tabs.first {
                    let local = target.tabStrip.convert(target.window!.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
                    let idx = target.tabStrip.insertionIndex(atX: local.x)
                    detached.removeTabForTransfer(t)
                    target.insertTransferred(t, at: idx)
                    detached.window?.close()
                } else {
                    detached.window?.makeKeyAndOrderFront(nil)
                }
            } else if d.active && !d.movingWholeWindow {
                let ins = dragInsertIndex(forX: d.x)
                if let from = controller.tabs.firstIndex(where: { $0.id == d.tabID }) {
                    controller.moveTab(from: from, to: ins)
                }
            } else if d.movingWholeWindow {
                if let target = BrowserWindowController.windowWithTabStrip(at: NSEvent.mouseLocation, excluding: controller), !target.isPopup,
                   target.isPrivate == controller.isPrivate, let t = controller.tabs.first {
                    let local = target.tabStrip.convert(target.window!.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
                    let idx = target.tabStrip.insertionIndex(atX: local.x)
                    controller.removeTabForTransfer(t)
                    target.insertTransferred(t, at: idx)
                    controller.window?.close()
                }
            }
            relayout(animated: true)
        }
    }

    func insertionIndex(atX x: CGFloat) -> Int {
        var idx = 0
        for t in tabs {
            guard let r = frame(of: t) else { continue }
            if x > r.midX { idx += 1 }
        }
        return idx
    }

    private func closeWithFrozenWidth(_ t: Tab) {
        guard let controller else { return }
        // Keep tab widths stable while the mouse stays in the strip (Chrome behavior).
        if !t.isPinned, let r = frame(of: t), t !== controller.tabs.last {
            frozenWidth = r.width
        }
        controller.closeTab(t)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return }
        let p = convert(event.locationInWindow, from: nil)
        if let t = tabAt(p) { closeWithFrozenWidth(t) }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let controller else { return }
        let p = convert(event.locationInWindow, from: nil)
        let menu = NSMenu()
        if let t = tabAt(p) {
            menu.items = controller.contextMenuItems(for: t)
        } else {
            let nt = NSMenuItem(title: "New Tab", action: #selector(BrowserWindowController.newTab(_:)), keyEquivalent: "")
            nt.target = controller
            let reopen = NSMenuItem(title: "Reopen Closed Tab", action: #selector(BrowserWindowController.reopenClosedTab(_:)), keyEquivalent: "")
            reopen.target = controller
            menu.items = [nt, reopen]
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    // MARK: Tooltips

    private func updateToolTips() {
        removeAllToolTips()
        for t in tabs {
            guard let r = targets[t.id] else { continue }
            addToolTip(bodyRect(r), owner: self, userData: nil)
        }
        addToolTip(tabSearchRect, owner: self, userData: nil)
        addToolTip(newTabRect, owner: self, userData: nil)
    }

    nonisolated func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        MainActor.assumeIsolated {
            if tabSearchRect.contains(point) { return "Search tabs" }
            if newTabRect.contains(point) { return "New tab" }
            guard let t = tabAt(point) else { return "" }
            var s = t.title
            if let host = t.url?.host, !t.isNewTabPage { s += "\n" + host }
            if t.isMuted { s += " - Audio muted" } else if t.isAudible { s += " - Audio playing" }
            return s
        }
    }
}
