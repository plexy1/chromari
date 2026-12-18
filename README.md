# Chromari

A native macOS browser that uses **Apple's WebKit** (the engine inside Safari) with **Chrome's look and feel**.

- Tab strip, toolbar, omnibox and bookmarks bar are drawn with Chrome's own geometry
  (Chromium `layout_constants.cc` / `tab_style.cc`) and Chrome's vector icons (BSD-licensed, see
  `Resources/ThirdPartyNotices.txt`).
- Pages render with the system WKWebView, so rendering/JavaScript speed and site compatibility match Safari.
- Safari Web Extensions installed on your Mac (e.g. from the Mac App Store) load through WebKit's
  `WKWebExtension` API.

## Build & run

Requires macOS 15.4 or later and the Xcode Command Line Tools (`xcode-select --install`).

```bash
./build.sh            # release build → build/Chromari.app
open build/Chromari.app
./build.sh install    # build and copy to /Applications
```

## Features

| Area | What works |
| --- | --- |
| Tabs | Chrome tab shapes, hover, separators, loading spinner, audio/mute indicator, pinning, drag to reorder, drag out to a new window or into another window, close-without-reflow, tab search (⇧⌘A), reopen closed tab (⇧⌘T), duplicate, move to new window, context menu |
| Omnibox | URL/search detection, HTTPS-first with HTTP fallback, inline autocomplete, history + bookmark + search-engine suggestions, page-info chip (secure / Not secure / internal / extension), bookmark star, zoom indicator, AI Mode chip (Google), Paste and Go |
| Toolbar | Back/forward (hold or right-click for history), reload/stop (right-click for hard reload), pinned extension buttons with badges, puzzle menu, downloads bubble, media control, profile avatar, ⋮ menu |
| Bookmarks | Bookmarks bar with folders, overflow », All Bookmarks, drag & drop, edit/add, bookmark manager page, import from Chrome / HTML, export HTML |
| History | SQLite history, full history page with search and delete, History menu, import from Chrome |
| Downloads | Downloads bubble, progress ring, downloads page, "Where from" and quarantine metadata, ask-where-to-save option |
| Pages | `chromari://settings`, `history`, `downloads`, `bookmarks`, `extensions`, `newtab` (`chrome://…` URLs map to these) |
| Privacy | Incognito windows (shared ephemeral session), Safe Browsing (WebKit), delete browsing data, per-site camera/mic decisions |
| Other | Session restore with per-tab back/forward history, find in page with all-match highlighting, per-site zoom, print, save as Web Archive/PDF, view source, Web Inspector (⌥⌘I), JS dialogs, HTTP auth, certificate-error interstitial, set as default browser, dark mode |

## Safari extensions

Open **⋮ › Extensions** (or `chromari://extensions`). Safari Web Extensions found in `/Applications`
are listed with an **Add** button; unpacked WebExtension folders can be loaded too.

Limits (WebKit/macOS, not fixable from a third-party browser):
- Native messaging to the extension's companion app is not available (WebKit only routes it inside Safari).
  Password managers that depend on it (1Password, Bitwarden's desktop link) won't fully work.
- Safari **content blocker** extensions (old-style JSON rule lists, e.g. AdGuard for Safari) are not
  WebExtensions and can't be loaded. Ad blockers built as Safari Web Extensions (e.g. Ghostery) work.

## Data

Profile data lives in `~/Library/Application Support/Chromari/` (bookmarks, history, session, favicons,
downloads list, extensions list). Website data (cookies, storage) is managed by WebKit.
