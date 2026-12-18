import AppKit

/// Geometry taken from Chromium's layout_constants.cc / tab_style.cc (Chrome Refresh 2023).
enum Metrics {
    static let tabStripHeight: CGFloat = 40
    static let tabTop: CGFloat = 6                 // kTabStripPadding
    static let tabContentCenterY: CGFloat = 20
    static let toolbarHeight: CGFloat = 46         // 34 button + 2 * 6 interior margin
    static let bookmarkBarHeight: CGFloat = 34     // 28 button + 6
    static let bookmarkButtonHeight: CGFloat = 28
    static let tabStandardWidth: CGFloat = 256     // 232 + 2 * 12 bottom extension
    static let tabPinnedWidth: CGFloat = 64
    static let tabMinInactiveWidth: CGFloat = 32
    static let tabMinActiveWidth: CGFloat = 56
    static let tabExtension: CGFloat = 12          // bottom corner radius / extension
    static let tabOverlap: CGFloat = 18
    static let tabTopRadius: CGFloat = 10
    static let tabHorizontalInset: CGFloat = 20    // extension + horizontal padding
    static let tabSearchSize: CGFloat = 28
    static let newTabButtonSize: CGFloat = 28
    static let toolbarButtonSize: CGFloat = 34
    static let toolbarIconSize: CGFloat = 20
    static let toolbarMargin: CGFloat = 6
    static let toolbarSpacing: CGFloat = 2
    static let locationBarMargin: CGFloat = 9
    static let locationBarHeight: CGFloat = 34
    static let uiFontSize: CGFloat = 13
    static let omniboxFontSize: CGFloat = 14
}

struct Palette {
    var isDark: Bool
    var frame: NSColor
    var frameInactive: NSColor
    var toolbar: NSColor
    var tabTitle: NSColor
    var tabTitleInactive: NSColor
    var tabHoverOverlay: NSColor
    var tabSeparator: NSColor
    var icon: NSColor
    var iconDisabled: NSColor
    var hoverFill: NSColor
    var pressedFill: NSColor
    var omniboxBg: NSColor
    var omniboxBgHover: NSColor
    var omniboxFocusedBg: NSColor
    var omniboxText: NSColor
    var omniboxDim: NSColor
    var focusRing: NSColor
    var notSecure: NSColor
    var bookmarkText: NSColor
    var bookmarkSeparator: NSColor
    var contentSeparator: NSColor
    var tabSearchOverlay: NSColor
    var toolbarDivider: NSColor
    var popupBg: NSColor
    var popupHover: NSColor
    var popupSelected: NSColor
    var popupText: NSColor
    var popupDim: NSColor
    var popupURL: NSColor
    var accent: NSColor
    var throbberWaiting: NSColor
    var bubbleBg: NSColor
    var bubbleText: NSColor
    var bubbleBorder: NSColor
    var chipBg: NSColor
    var badgeBg: NSColor
    var badgeText: NSColor

    static let light = Palette(
        isDark: false,
        frame: NSColor(hex: 0xD3E3FD),
        frameInactive: NSColor(hex: 0xDDE3E9),
        toolbar: NSColor(hex: 0xFFFFFF),
        tabTitle: NSColor(hex: 0x1F1F1F),
        tabTitleInactive: NSColor(hex: 0x474747),
        tabHoverOverlay: NSColor(white: 1, alpha: 0.45),
        tabSeparator: NSColor(hex: 0x8A93A3),
        icon: NSColor(hex: 0x474747),
        iconDisabled: NSColor(hex: 0x1F1F1F, alpha: 0.32),
        hoverFill: NSColor(hex: 0x1F1F1F, alpha: 0.06),
        pressedFill: NSColor(hex: 0x1F1F1F, alpha: 0.12),
        omniboxBg: NSColor(hex: 0xEDF2FA),
        omniboxBgHover: NSColor(hex: 0xE3E8F0),
        omniboxFocusedBg: NSColor(hex: 0xFFFFFF),
        omniboxText: NSColor(hex: 0x1F1F1F),
        omniboxDim: NSColor(hex: 0x5E5E5E),
        focusRing: NSColor(hex: 0x0B57D0),
        notSecure: NSColor(hex: 0xB3261E),
        bookmarkText: NSColor(hex: 0x1F1F1F),
        bookmarkSeparator: NSColor(hex: 0xD3E3FD),
        contentSeparator: NSColor(hex: 0xE1E3E1),
        tabSearchOverlay: NSColor(white: 1, alpha: 0.57),
        toolbarDivider: NSColor(hex: 0xD3E3FD),
        popupBg: NSColor(hex: 0xFFFFFF),
        popupHover: NSColor(hex: 0x1F1F1F, alpha: 0.05),
        popupSelected: NSColor(hex: 0x1F1F1F, alpha: 0.09),
        popupText: NSColor(hex: 0x1F1F1F),
        popupDim: NSColor(hex: 0x5E5E5E),
        popupURL: NSColor(hex: 0x0B57D0),
        accent: NSColor(hex: 0x0B57D0),
        throbberWaiting: NSColor(hex: 0x747775),
        bubbleBg: NSColor(hex: 0xFFFFFF),
        bubbleText: NSColor(hex: 0x1F1F1F),
        bubbleBorder: NSColor(hex: 0xC4C7C5),
        chipBg: NSColor(hex: 0xFFFFFF),
        badgeBg: NSColor(hex: 0x0B57D0),
        badgeText: NSColor(hex: 0xFFFFFF)
    )

    static let dark = Palette(
        isDark: true,
        frame: NSColor(hex: 0x1F2020),
        frameInactive: NSColor(hex: 0x2A2B2D),
        toolbar: NSColor(hex: 0x35363A),
        tabTitle: NSColor(hex: 0xE3E3E3),
        tabTitleInactive: NSColor(hex: 0xC4C7C5),
        tabHoverOverlay: NSColor(white: 1, alpha: 0.08),
        tabSeparator: NSColor(hex: 0x6B6E73),
        icon: NSColor(hex: 0xC7C7C7),
        iconDisabled: NSColor(hex: 0xE3E3E3, alpha: 0.32),
        hoverFill: NSColor(hex: 0xFFFFFF, alpha: 0.08),
        pressedFill: NSColor(hex: 0xFFFFFF, alpha: 0.14),
        omniboxBg: NSColor(hex: 0x282A2C),
        omniboxBgHover: NSColor(hex: 0x2F3133),
        omniboxFocusedBg: NSColor(hex: 0x1F1F1F),
        omniboxText: NSColor(hex: 0xE3E3E3),
        omniboxDim: NSColor(hex: 0xA8ABAF),
        focusRing: NSColor(hex: 0xA8C7FA),
        notSecure: NSColor(hex: 0xF2B8B5),
        bookmarkText: NSColor(hex: 0xE3E3E3),
        bookmarkSeparator: NSColor(hex: 0x4A4C50),
        contentSeparator: NSColor(hex: 0x4A4C50),
        tabSearchOverlay: NSColor(white: 1, alpha: 0.08),
        toolbarDivider: NSColor(hex: 0x4A4C50),
        popupBg: NSColor(hex: 0x282A2C),
        popupHover: NSColor(hex: 0xFFFFFF, alpha: 0.06),
        popupSelected: NSColor(hex: 0xFFFFFF, alpha: 0.11),
        popupText: NSColor(hex: 0xE3E3E3),
        popupDim: NSColor(hex: 0xA8ABAF),
        popupURL: NSColor(hex: 0xA8C7FA),
        accent: NSColor(hex: 0xA8C7FA),
        throbberWaiting: NSColor(hex: 0x9AA0A6),
        bubbleBg: NSColor(hex: 0x282A2C),
        bubbleText: NSColor(hex: 0xE3E3E3),
        bubbleBorder: NSColor(hex: 0x4A4C50),
        chipBg: NSColor(hex: 0x35363A),
        badgeBg: NSColor(hex: 0xA8C7FA),
        badgeText: NSColor(hex: 0x062E6F)
    )

    static let incognito: Palette = {
        var p = Palette.dark
        p.frame = NSColor(hex: 0x1F1F1F)
        p.frameInactive = NSColor(hex: 0x2B2B2B)
        p.toolbar = NSColor(hex: 0x3C3C3C)
        p.omniboxBg = NSColor(hex: 0x282828)
        p.omniboxBgHover = NSColor(hex: 0x303030)
        p.omniboxFocusedBg = NSColor(hex: 0x1F1F1F)
        p.popupBg = NSColor(hex: 0x303030)
        p.chipBg = NSColor(hex: 0x3C3C3C)
        return p
    }()

    func frameColor(active: Bool) -> NSColor { active ? frame : frameInactive }

    /// Chrome dims toolbar and bookmarks-bar contents in background windows.
    static let inactiveContentAlpha: CGFloat = 0.45
}

@MainActor
enum Theme {
    static func palette(for appearance: NSAppearance, isPrivate: Bool) -> Palette {
        if isPrivate { return .incognito }
        switch Settings.shared.theme {
        case "light": return .light
        case "dark": return .dark
        default:
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return dark ? .dark : .light
        }
    }

    static func uiFont(_ size: CGFloat = Metrics.uiFontSize, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.systemFont(ofSize: size, weight: weight)
    }
}
