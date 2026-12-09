//  Good-tools · 仓库面板窗口
//
//  原生 NSTableView。拖文件夹进来，显示相对远端的领先/落后与工作区改动。
//  开窗时切 .regular（键盘快捷键可用），关窗切回 .accessory（只剩菜单栏图标）。
//  定时扫描只在窗口可见时跑，关窗立刻停表。

import Cocoa

// MARK: - 拖放容器

/// 整个内容区都收拖拽：文件夹拖到表格空白处、工具栏、状态栏都能接。
/// NSTableView 默认不注册 fileURL，事件会沿响应链上溯到这里。
private final class RepoDropView: NSView {
    var onDrop: (([URL]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 0
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func urls(from info: NSDraggingInfo) -> [URL] {
        let objects = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil)
        return (objects as? [URL])?.filter { $0.isFileURL } ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let ok = !urls(from: sender).isEmpty
        if ok { layer?.borderWidth = 2; layer?.borderColor = NSColor.controlAccentColor.cgColor }
        return ok ? .copy : []
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        urls(from: sender).isEmpty ? [] : .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        layer?.borderWidth = 0
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        layer?.borderWidth = 0
        let dropped = urls(from: sender)
        guard !dropped.isEmpty else { return false }
        onDrop?(dropped)
        return true
    }
    override func draggingEnded(_ sender: NSDraggingInfo?) { layer?.borderWidth = 0 }
}

// MARK: - 窗口控制器

final class ReposWindowController: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {

    private var window: NSWindow?
    private var timer: Timer?
    private let scanner = RepoScanner.shared

    private let tableView = NSTableView()
    private let addButton = NSButton(title: "添加项目…", target: nil, action: nil)
    private let removeButton = NSButton(title: "移除", target: nil, action: nil)
    private let refreshButton = NSButton(title: "刷新远端", target: nil, action: nil)
    private let finderButton = NSButton(title: "在 Finder 显示", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(labelWithString: "把 git 项目文件夹拖进来")

    private static let frameAutosaveName = "GoodToolsReposWindow"
    private static let columns: [(id: String, title: String, width: CGFloat, right: Bool)] = [
        ("name", "项目", 190, false),
        ("branch", "分支", 110, false),
        ("ahead", "领先", 58, true),
        ("behind", "落后", 58, true),
        ("modified", "修改", 58, true),
        ("added", "新增", 58, true),
        ("status", "状态", 190, false)
    ]

    var isVisible: Bool { window?.isVisible ?? false }

    /// 调试用：当前表格行数与主窗口可见性
    var debugRowCount: Int { scanner.statuses.count }

    /// 调试用：关窗（走真实的 windowWillClose 路径）
    func debugClose() { window?.close() }

    // MARK: 显示 / 关闭

    func show() {
        if window == nil { build() }
        let wasVisible = window?.isVisible ?? false
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if !wasVisible {
            startTimer()
            scanner.scan(forceFetch: false)
        }
    }

    func windowWillClose(_ notification: Notification) {
        let closingWindow = window
        stopTimer()
        DispatchQueue.main.async {
            let stillShowing = NSApp.windows.contains {
                $0.isVisible && $0 !== closingWindow && $0.canBecomeMain
            }
            if !stillShowing { NSApp.setActivationPolicy(.accessory) }
        }
    }

    private func startTimer() {
        stopTimer()
        let t = Timer(timeInterval: scanner.interval, repeats: true) { [weak self] _ in
            guard let self, self.isVisible else { return }
            self.scanner.scan(forceFetch: false)
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    /// 设定页改了扫描间隔：面板开着就按新间隔重启表
    func intervalDidChange() { if isVisible { startTimer() } }

    // MARK: 构建

    private func build() {
        let drop = RepoDropView(frame: NSRect(x: 0, y: 0, width: 780, height: 440))
        drop.onDrop = { [weak self] urls in self?.addDropped(urls) }

        // 工具栏
        for b in [addButton, removeButton, refreshButton, finderButton] {
            b.bezelStyle = .rounded
            b.font = .systemFont(ofSize: 12)
            b.target = self
        }
        addButton.action = #selector(addProject)
        removeButton.action = #selector(removeProject)
        refreshButton.action = #selector(refreshNow)
        finderButton.action = #selector(openInFinder)
        removeButton.isEnabled = false
        finderButton.isEnabled = false

        let toolbar = NSStackView(views: [addButton, removeButton, refreshButton, finderButton])
        toolbar.orientation = .horizontal
        toolbar.spacing = 8
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        // 表格
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = 26
        tableView.headerView = nil            // 表头用文字列代替，省一行高度
        tableView.allowsMultipleSelection = false
        tableView.doubleAction = #selector(openInFinder)
        tableView.target = self
        tableView.style = .inset
        for (i, col) in Self.columns.enumerated() {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(col.id))
            c.width = col.width
            c.minWidth = col.id == "status" ? 90 : 40
            let cell = NSTextFieldCell(textCell: "")
            cell.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            cell.alignment = col.right ? .right : .left
            cell.lineBreakMode = .byTruncatingTail
            c.dataCell = cell
            tableView.addTableColumn(c)
            _ = i
        }
        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        tableView.frame = scroll.bounds

        // 空列表占位
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        // 底部状态
        statusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        let hint = NSTextField(labelWithString: "拖入文件夹添加 · 双击行在 Finder 中显示 · 开窗时每 \(Int(scanner.interval / 60)) 分钟自动扫远端")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        let bottom = NSStackView(views: [statusLabel, hint])
        bottom.orientation = .vertical
        bottom.alignment = .leading
        bottom.spacing = 3
        bottom.translatesAutoresizingMaskIntoConstraints = false

        drop.addSubview(toolbar)
        drop.addSubview(scroll)
        drop.addSubview(emptyLabel)
        drop.addSubview(bottom)
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: drop.topAnchor, constant: 14),
            toolbar.leadingAnchor.constraint(equalTo: drop.leadingAnchor, constant: 16),

            scroll.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: drop.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: drop.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -10),

            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),

            bottom.leadingAnchor.constraint(equalTo: drop.leadingAnchor, constant: 16),
            bottom.trailingAnchor.constraint(equalTo: drop.trailingAnchor, constant: -16),
            bottom.bottomAnchor.constraint(equalTo: drop.bottomAnchor, constant: -12)
        ])

        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 440),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "Good-tools · 仓库面板"
        w.contentView = drop
        w.minSize = NSSize(width: 620, height: 300)
        if !w.setFrameUsingName(Self.frameAutosaveName) { w.center() }
        w.setFrameAutosaveName(Self.frameAutosaveName)
        w.isReleasedWhenClosed = false
        w.delegate = self
        window = w

        scanner.setUpdateHandler { [weak self] in
            guard let self else { return }
            self.tableView.reloadData()
            self.updateStatus()
        }
        updateStatus()
    }

    // MARK: 表格

    func numberOfRows(in tableView: NSTableView) -> Int { scanner.statuses.count }

    func tableView(_ tv: NSTableView, objectValueFor column: NSTableColumn?, row: Int) -> Any? {
        guard let column, let s = status(at: row) else { return nil }
        switch column.identifier.rawValue {
        case "name":
            return styled(s.name, color: .labelColor, bold: true)
        case "branch":
            return styled(s.branch, color: .secondaryLabelColor)
        case "ahead":
            return number(s.ahead, color: .systemBlue)
        case "behind":
            return number(s.behind, color: .systemOrange)
        case "modified":
            return number(s.modified, color: .systemOrange)
        case "added":
            return number(s.added, color: .systemGreen)
        case "status":
            return styled(statusText(s), color: statusColor(s))
        default:
            return nil
        }
    }

    private func status(at row: Int) -> RepoStatus? {
        let all = scanner.statuses
        return row >= 0 && row < all.count ? all[row] : nil
    }

    private func styled(_ text: String, color: NSColor, bold: Bool = false) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: bold ? .semibold : .regular),
            .foregroundColor: color
        ])
    }

    private func number(_ value: Int, color: NSColor) -> NSAttributedString {
        if value == 0 { return styled("0", color: .tertiaryLabelColor) }
        return styled("\(value)", color: color, bold: true)
    }

    private func statusText(_ s: RepoStatus) -> String {
        if let e = s.error { return e }
        if s.noUpstream { return "无上游" }
        return "已检查 · \(ago(s.lastCheck))"
    }

    private func statusColor(_ s: RepoStatus) -> NSColor {
        s.error != nil ? .systemRed : .secondaryLabelColor
    }

    private func ago(_ date: Date?) -> String {
        guard let date else { return "—" }
        let sec = Date().timeIntervalSince(date)
        if sec < 5 { return "刚刚" }
        if sec < 60 { return "\(Int(sec)) 秒前" }
        if sec < 3600 { return "\(Int(sec / 60)) 分钟前" }
        return "\(Int(sec / 3600)) 小时前"
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let selected = tableView.selectedRow >= 0
        removeButton.isEnabled = selected
        finderButton.isEnabled = selected
    }

    /// 相对时间会自己变旧，但没必要为它单独起表——扫描/交互时会重绘
    private func updateStatus() {
        let count = scanner.statuses.count
        let dirty = scanner.statuses.filter { $0.isDirty }.count
        let behind = scanner.statuses.filter { $0.behind > 0 }.count
        statusLabel.stringValue = scanner.isScanning
            ? "扫描中…"
            : "\(count) 个项目 · \(dirty) 个有改动 · \(behind) 个落后远端"
        refreshButton.isEnabled = !scanner.isScanning
        emptyLabel.isHidden = count > 0
    }

    // MARK: 动作

    @objc private func addProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "添加"
        panel.message = "选择 git 项目文件夹（可多选）"
        panel.beginSheetModal(for: window!) { [weak self] reply in
            guard reply == .OK, let self else { return }
            self.addDropped(panel.urls)
        }
    }

    private func addDropped(_ urls: [URL]) {
        var failures: [String] = []
        for url in urls {
            if let err = scanner.add(path: url.path) { failures.append(err) }
        }
        if !failures.isEmpty { showAddError(failures.joined(separator: "\n")) }
        scanner.scan(forceFetch: true)
    }

    private func showAddError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "没能添加这些项目"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }

    @objc private func removeProject() {
        let row = tableView.selectedRow
        guard let s = status(at: row) else { return }
        scanner.remove(path: s.path)
    }

    @objc private func refreshNow() { scanner.scan(forceFetch: true) }

    @objc private func openInFinder() {
        guard let s = status(at: tableView.selectedRow) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s.path)])
    }

    /// 调试入口用：建窗口但不显示，返回窗口尺寸与行数
    func debugSummary() -> String {
        if window == nil { build() }
        return "window=\(Int(window!.frame.width))x\(Int(window!.frame.height))  rows=\(debugRowCount)  interval=\(Int(scanner.interval))s"
    }

    /// 调试用：离屏渲染窗口内容成 PNG，检查排版
    func writePreviewPNG(to path: String, appearanceName: NSAppearance.Name? = nil) {
        if window == nil { build() }
        if let name = appearanceName { window?.appearance = NSAppearance(named: name) }
        guard let view = window?.contentView else { return }
        view.layoutSubtreeIfNeeded()
        let scale: CGFloat = 2
        let size = view.bounds.size
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: Int(size.width * scale),
                                         pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size
        let appearance = window?.appearance ?? NSApp.effectiveAppearance
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        appearance.performAsCurrentDrawingAppearance {
            (window?.backgroundColor ?? NSColor.windowBackgroundColor).setFill()
            NSRect(origin: .zero, size: size).fill()
            view.cacheDisplay(in: view.bounds, to: rep)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
        print("→ \(path)  \(rep.pixelsWide)x\(rep.pixelsHigh)")
    }
}
