import WebKit
import UniformTypeIdentifiers

@MainActor
final class DownloadItem: NSObject {
    enum State: String { case inProgress, completed, failed, cancelled }
    let id: String
    var sourceURL: URL?
    var filename: String
    var destination: URL?
    var state: State = .inProgress
    var received: Int64 = 0
    var total: Int64 = -1
    var startTime = Date()
    var endTime: Date?
    var error: String?
    var resumeData: Data?
    weak var download: WKDownload?
    var progressObservation: NSKeyValueObservation?
    var isPrivate = false
    var askLocation = false
    private var speedSamples: [(Date, Int64)] = []

    init(id: String = UUID().uuidString, filename: String) {
        self.id = id
        self.filename = filename
    }

    var fraction: Double? { total > 0 ? Double(received) / Double(total) : nil }

    func sample() {
        speedSamples.append((Date(), received))
        if speedSamples.count > 12 { speedSamples.removeFirst() }
    }

    var bytesPerSecond: Double {
        guard let first = speedSamples.first, let last = speedSamples.last, last.0 > first.0 else { return 0 }
        return Double(last.1 - first.1) / last.0.timeIntervalSince(first.0)
    }

    var statusText: String {
        switch state {
        case .completed: return total > 0 ? "\(Fmt.bytes(total)) • Done" : "Done"
        case .cancelled: return "Canceled"
        case .failed: return "Failed – \(error ?? "Network error")"
        case .inProgress:
            if total > 0 {
                var s = "\(Fmt.bytes(received))/\(Fmt.bytes(total))"
                let speed = bytesPerSecond
                if speed > 0 { s += ", \(Fmt.duration(Double(total - received) / speed)) left" }
                return s
            }
            return received > 0 ? Fmt.bytes(received) : "Starting…"
        }
    }

    var json: [String: Any] {
        [
            "id": id, "filename": filename, "url": sourceURL?.absoluteString ?? "", "path": destination?.path ?? "",
            "state": state.rawValue, "received": received, "total": total, "status": statusText,
            "start": startTime.timeIntervalSince1970, "exists": destination.map { FileManager.default.fileExists(atPath: $0.path) } ?? false,
        ]
    }

    var record: [String: Any] {
        ["id": id, "filename": filename, "url": sourceURL?.absoluteString ?? "", "path": destination?.path ?? "",
         "state": state == .inProgress ? State.failed.rawValue : state.rawValue, "received": received, "total": total,
         "start": startTime.timeIntervalSince1970]
    }
}

@MainActor
final class DownloadManager: NSObject, WKDownloadDelegate {
    static let shared = DownloadManager()
    private(set) var items: [DownloadItem] = []
    private let fileURL = AppPaths.file("Downloads.json")
    private let saver = Debouncer(delay: 1)
    private var uiTimer: Timer?

    private override init() {
        super.init()
        if let data = try? Data(contentsOf: fileURL), let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            items = arr.compactMap { d in
                guard let id = d["id"] as? String, let name = d["filename"] as? String else { return nil }
                let item = DownloadItem(id: id, filename: name)
                item.sourceURL = (d["url"] as? String).flatMap(URL.init(string:))
                item.destination = (d["path"] as? String).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
                item.state = DownloadItem.State(rawValue: d["state"] as? String ?? "") ?? .completed
                item.received = (d["received"] as? NSNumber)?.int64Value ?? 0
                item.total = (d["total"] as? NSNumber)?.int64Value ?? -1
                item.startTime = Date(timeIntervalSince1970: (d["start"] as? NSNumber)?.doubleValue ?? 0)
                return item
            }
        }
    }

    var active: [DownloadItem] { items.filter { $0.state == .inProgress } }

    /// Items from this session, shown in the toolbar bubble.
    private(set) var sessionItems: [DownloadItem] = []

    private func save() {
        let arr = items.filter { !$0.isPrivate }.prefix(500).map(\.record)
        if let data = try? JSONSerialization.data(withJSONObject: Array(arr)) { writeAtomically(data, to: fileURL) }
    }

    private func changed(_ item: DownloadItem?) {
        NotificationCenter.default.post(name: .downloadsChanged, object: item)
        saver.call { [weak self] in self?.save() }
        InternalBridge.broadcast(page: "downloads", event: "downloads-changed", detail: items.map { $0.json })
        updateDock()
    }

    func flush() { saver.flush { save() } }

    func track(_ download: WKDownload, from tab: Tab?) {
        download.delegate = self
        let item = DownloadItem(filename: download.originalRequest?.url?.lastPathComponent ?? "download")
        item.sourceURL = download.originalRequest?.url
        item.download = download
        item.isPrivate = tab?.isPrivate ?? false
        if let wv = tab?.webView, wv.nextDownloadAsks { item.askLocation = true; wv.nextDownloadAsks = false }
        item.progressObservation = download.progress.observe(\.completedUnitCount, options: [.new]) { [weak item] p, _ in
            let done = p.completedUnitCount, total = p.totalUnitCount
            DispatchQueue.main.async {
                guard let item else { return }
                item.received = done
                item.total = total
            }
        }
        items.insert(item, at: 0)
        sessionItems.insert(item, at: 0)
        startUITimer()
        changed(item)
        BrowserWindowController.all.forEach { $0.downloadsUpdated(started: item) }
    }

    private func startUITimer() {
        guard uiTimer == nil else { return }
        uiTimer = scheduleTimer(0.5, repeats: true) { [weak self] in
            guard let self else { return }
            for i in self.active { i.sample() }
            NotificationCenter.default.post(name: .downloadsChanged, object: nil)
            InternalBridge.broadcast(page: "downloads", event: "downloads-changed", detail: self.items.prefix(100).map { $0.json })
            self.updateDock()
            if self.active.isEmpty { self.uiTimer?.invalidate(); self.uiTimer = nil }
        }
    }

    private func item(for download: WKDownload) -> DownloadItem? { items.first { $0.download === download } }

    // MARK: WKDownloadDelegate

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor (URL?) -> Void) {
        guard let item = item(for: download) else { completionHandler(nil); return }
        let name = Self.sanitize(suggestedFilename.isEmpty ? (response.suggestedFilename ?? "download") : suggestedFilename)
        item.filename = name
        item.total = response.expectedContentLength
        if Settings.shared.askWhereToSave || item.askLocation {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = name
            panel.directoryURL = Settings.shared.downloadDirectory
            panel.canCreateDirectories = true
            let finish: (NSApplication.ModalResponse) -> Void = { r in
                guard r == .OK, let url = panel.url else {
                    item.state = .cancelled
                    self.changed(item)
                    completionHandler(nil)
                    return
                }
                try? FileManager.default.removeItem(at: url)
                item.destination = url
                item.filename = url.lastPathComponent
                self.changed(item)
                completionHandler(url)
            }
            if let w = NSApp.keyWindow { panel.beginSheetModal(for: w, completionHandler: finish) } else { finish(panel.runModal()) }
            return
        }
        let dest = Self.uniqueURL(in: Settings.shared.downloadDirectory, name: name)
        item.destination = dest
        item.filename = dest.lastPathComponent
        changed(item)
        completionHandler(dest)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = item(for: download) else { return }
        item.state = .completed
        item.endTime = Date()
        if let d = item.destination, let size = try? FileManager.default.attributesOfItem(atPath: d.path)[.size] as? NSNumber {
            item.total = size.int64Value
            item.received = size.int64Value
        }
        item.progressObservation = nil
        if let dest = item.destination {
            // Bounce the Downloads stack in the Dock, like Safari/Chrome.
            DistributedNotificationCenter.default().post(name: NSNotification.Name("com.apple.DownloadFileFinished"), object: dest.resolvingSymlinksInPath().path)
            if item.sourceURL != nil { Self.setWhereFrom(dest, item.sourceURL!) }
        }
        changed(item)
        BrowserWindowController.all.forEach { $0.downloadsUpdated(started: nil) }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let item = item(for: download) else { return }
        let e = error as NSError
        item.state = e.code == NSURLErrorCancelled ? .cancelled : .failed
        item.error = e.localizedDescription
        item.resumeData = resumeData
        item.progressObservation = nil
        changed(item)
        BrowserWindowController.all.forEach { $0.downloadsUpdated(started: nil) }
    }

    // MARK: Actions

    func find(_ id: String) -> DownloadItem? { items.first { $0.id == id } }

    func open(_ id: String) {
        guard let i = find(id), let d = i.destination, FileManager.default.fileExists(atPath: d.path) else { return }
        NSWorkspace.shared.open(d)
    }

    func reveal(_ id: String) {
        guard let i = find(id), let d = i.destination else { return }
        if FileManager.default.fileExists(atPath: d.path) {
            NSWorkspace.shared.activateFileViewerSelecting([d])
        } else {
            NSWorkspace.shared.open(d.deletingLastPathComponent())
        }
    }

    func cancel(_ id: String) {
        guard let i = find(id), let dl = i.download else { return }
        dl.cancel { data in
            DispatchQueue.main.async { i.resumeData = data }
        }
    }

    func retry(_ id: String) {
        guard let i = find(id), let url = i.sourceURL else { return }
        let target = BrowserWindowController.current ?? BrowserWindowController.newWindow(isPrivate: false, urls: [])
        guard let wv = target.activeTab?.webView else { return }
        if let data = i.resumeData {
            wv.resumeDownload(fromResumeData: data) { [weak self] dl in
                self?.remove(id)
                self?.track(dl, from: target.activeTab)
            }
        } else {
            wv.startDownload(using: URLRequest(url: url)) { [weak self] dl in
                self?.remove(id)
                self?.track(dl, from: target.activeTab)
            }
        }
    }

    func remove(_ id: String) {
        items.removeAll { $0.id == id }
        sessionItems.removeAll { $0.id == id }
        changed(nil)
        BrowserWindowController.all.forEach { $0.downloadsUpdated(started: nil) }
    }

    func clearFinished() {
        items.removeAll { $0.state != .inProgress }
        sessionItems.removeAll { $0.state != .inProgress }
        changed(nil)
        BrowserWindowController.all.forEach { $0.downloadsUpdated(started: nil) }
    }

    var overallProgress: Double? {
        let a = active
        guard !a.isEmpty else { return nil }
        let total = a.reduce(Int64(0)) { $0 + max(0, $1.total) }
        guard total > 0 else { return 0.05 }
        return Double(a.reduce(Int64(0)) { $0 + $1.received }) / Double(total)
    }

    private func updateDock() {
        let n = active.count
        NSApp.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
    }

    // MARK: Helpers

    static func sanitize(_ name: String) -> String {
        var s = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        s = s.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return s.isEmpty ? "download" : String(s.prefix(200))
    }

    static func uniqueURL(in dir: URL, name: String) -> URL {
        let fm = FileManager.default
        var candidate = dir.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 1
        while fm.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            n += 1
        }
        return candidate
    }

    /// Sets the "Where from" Finder metadata.
    static func setWhereFrom(_ file: URL, _ source: URL) {
        let attr = "com.apple.metadata:kMDItemWhereFroms"
        guard let data = try? PropertyListSerialization.data(fromPropertyList: [source.absoluteString], format: .binary, options: 0) else { return }
        _ = data.withUnsafeBytes { buf in
            setxattr(file.path, attr, buf.baseAddress, buf.count, 0, 0)
        }
    }
}

// MARK: - Toolbar download bubble

@MainActor
final class DownloadBubbleController: NSViewController {
    private let stack = NSStackView()
    weak var browser: BrowserWindowController?

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 100))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
            root.widthAnchor.constraint(equalToConstant: 360),
        ])
        view = root
        NotificationCenter.default.addObserver(self, selector: #selector(rebuild), name: .downloadsChanged, object: nil)
        rebuild()
    }

    @objc func rebuild() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let header = NSTextField(labelWithString: "Recent downloads")
        header.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let headerWrap = NSView()
        headerWrap.translatesAutoresizingMaskIntoConstraints = false
        header.translatesAutoresizingMaskIntoConstraints = false
        headerWrap.addSubview(header)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: headerWrap.leadingAnchor, constant: 16),
            header.topAnchor.constraint(equalTo: headerWrap.topAnchor, constant: 6),
            header.bottomAnchor.constraint(equalTo: headerWrap.bottomAnchor, constant: -8),
        ])
        stack.addArrangedSubview(headerWrap)
        let list = DownloadManager.shared.sessionItems.prefix(6)
        for item in list {
            let row = DownloadRow(item: item)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        let full = NSButton(title: "Full download history", target: self, action: #selector(openAll))
        full.isBordered = false
        full.contentTintColor = NSColor(hex: 0x0B57D0)
        full.font = NSFont.systemFont(ofSize: 13)
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        full.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(full)
        NSLayoutConstraint.activate([
            full.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 16),
            full.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 8),
            full.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -2),
        ])
        stack.addArrangedSubview(wrap)
        view.layoutSubtreeIfNeeded()
        preferredContentSize = view.fittingSize
    }

    @objc private func openAll() {
        browser?.openSingleton(InternalScheme.url("downloads"))
        view.window?.performClose(nil)
    }
}

@MainActor
private final class DownloadRow: NSView {
    let item: DownloadItem
    private var hovering = false
    private var tracking: NSTrackingArea?

    init(item: DownloadItem) {
        self.item = item
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 52).isActive = true
        let icon = NSImageView()
        icon.image = item.destination.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .data)
        icon.imageScaling = .scaleProportionallyUpOrDown
        let name = NSTextField(labelWithString: item.filename)
        name.font = NSFont.systemFont(ofSize: 13)
        name.lineBreakMode = .byTruncatingMiddle
        let status = NSTextField(labelWithString: item.statusText)
        status.font = NSFont.systemFont(ofSize: 12)
        status.textColor = item.state == .failed ? NSColor(hex: 0xB3261E) : .secondaryLabelColor
        let action = NSButton()
        action.isBordered = false
        action.bezelStyle = .regularSquare
        action.imagePosition = .imageOnly
        if item.state == .inProgress {
            action.image = Icon.template(Icon.close, size: 16)
            action.toolTip = "Cancel"
            action.action = #selector(cancel)
        } else if item.state == .completed {
            action.image = Icon.template(Icon.folder, size: 18)
            action.toolTip = "Show in folder"
            action.action = #selector(reveal)
        } else {
            action.image = Icon.template(Icon.reload, size: 18)
            action.toolTip = "Retry"
            action.action = #selector(retry)
        }
        action.target = self
        for v in [icon, name, status, action] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 28), icon.heightAnchor.constraint(equalToConstant: 28),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            name.trailingAnchor.constraint(lessThanOrEqualTo: action.leadingAnchor, constant: -8),
            name.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            status.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            status.trailingAnchor.constraint(lessThanOrEqualTo: action.leadingAnchor, constant: -8),
            status.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2),
            action.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            action.centerYAnchor.constraint(equalTo: centerYAnchor),
            action.widthAnchor.constraint(equalToConstant: 28), action.heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(tracking!)
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        if hovering { NSColor.labelColor.withAlphaComponent(0.06).setFill(); bounds.fill() }
    }

    override func mouseUp(with event: NSEvent) {
        if item.state == .completed { DownloadManager.shared.open(item.id) }
    }

    @objc private func cancel() { DownloadManager.shared.cancel(item.id) }
    @objc private func reveal() { DownloadManager.shared.reveal(item.id) }
    @objc private func retry() { DownloadManager.shared.retry(item.id) }
}
