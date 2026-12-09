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
    /// 只在真正拖拽悬停时画一圈低调的虚线；不用 layer.border，
    /// 那个是实心粗蓝框，既不搭活动监视器的风格，dragEnd 漏掉还会残留。
    private var isDragTarget = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func urls(from info: NSDraggingInfo) -> [URL] {
        let objects = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil)
        return (objects as? [URL])?.filter { $0.isFileURL } ?? []
    }

    private func setDragTarget(_ on: Bool) {
        guard isDragTarget != on else { return }
        isDragTarget = on
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isDragTarget else { return }
        let inset = bounds.insetBy(dx: 8, dy: 8)
        NSColor.secondaryLabelColor.withAlphaComponent(0.45).setStroke()
        let path = NSBezierPath(roundedRect: inset, xRadius: 4, yRadius: 4)
        path.lineWidth = 1
        path.setLineDash([5, 4], count: 2, phase: 0)
        path.stroke()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let ok = !urls(from: sender).isEmpty
        setDragTarget(ok)
        return ok ? .copy : []
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let ok = !urls(from: sender).isEmpty
        setDragTarget(ok)
        return ok ? .copy : []
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { setDragTarget(false) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        setDragTarget(false)
        let dropped = urls(from: sender)
        guard !dropped.isEmpty else { return false }
        onDrop?(dropped)
        return true
    }
    override func draggingEnded(_ sender: NSDraggingInfo?) { setDragTarget(false) }
}

// MARK: - 表格 / 行视图（活动监视器风格：斑马纹只画在有数据的行，灰选中，无蓝框）

/// 强制表格底色为纯色：cell-based 表格默认拿 controlBackgroundColor 铺满
/// 整个视图（浅色下是 236 灰），连没数据的地方也是灰的；活动监视器下面是白的。
private final class RepoTableView: NSTableView {
    override func drawBackground(inClipRect dirtyRect: NSRect) {
        // 用窗口自己的外观判断：离屏预览会单独给窗口设 darkAqua，
        // 此时 NSApp.effectiveAppearance 还是浅色，拿它判断会得到白底黑窗口。
        let appearance = window?.effectiveAppearance ?? NSApp.effectiveAppearance
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let bg = isDark ? NSColor.windowBackgroundColor : NSColor.white
        bg.setFill()
        dirtyRect.fill()

        // 行下分割线：细浅灰虚线，只画真实存在的行，空白区不画。
        // 系统的 gridStyleMask 画的是实线且一路铺到底，所以自己画。
        let n = numberOfRows
        guard n > 0 else { return }
        let line = isDark
            ? NSColor.separatorColor.withAlphaComponent(0.5)
            : NSColor(calibratedWhite: 0.82, alpha: 1)
        line.setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1
        path.setLineDash([3, 3], count: 2, phase: 0)
        for i in 0..<n {
            // NSTableView 是 flipped 视图：原点在左上，y 向下增长，
            // 第 i 行底边就是 (i+1)*rowHeight，别用 bounds.height 去减。
            let y = floor(CGFloat(i + 1) * rowHeight) + 0.5
            path.move(to: NSPoint(x: dirtyRect.minX, y: y))
            path.line(to: NSPoint(x: dirtyRect.maxX, y: y))
        }
        path.stroke()
    }
}

private final class RepoRowView: NSTableRowView {
    /// 覆盖掉系统那套蓝色圆角高亮，改成活动监视器那种整行浅灰。
    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        dirtyRect.fill()
    }
}

/// NSTextFieldCell 默认把文字贴在单元格顶部，行高一大就上留白小、下留白大。
/// 覆盖 drawInterior，把绘制矩形按文字实际高度在行内居中。
private final class RepoTextFieldCell: NSTextFieldCell {
    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let textHeight = attributedStringValue.size().height
        let rect = NSRect(x: cellFrame.minX,
                          y: cellFrame.minY + max(0, (cellFrame.height - textHeight) / 2),
                          width: cellFrame.width,
                          height: min(cellFrame.height, textHeight))
        super.drawInterior(withFrame: rect, in: controlView)
    }
}

// MARK: - 窗口控制器

final class ReposWindowController: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {

    private var window: NSWindow?
    private var timer: Timer?
    private let scanner = RepoScanner.shared

    private let tableView = RepoTableView()
    private let addButton = NSButton(title: "添加项目…", target: nil, action: nil)
    private let removeButton = NSButton(title: "移除", target: nil, action: nil)
    private let refreshButton = NSButton(title: "刷新远端", target: nil, action: nil)
    private let finderButton = NSButton(title: "在 Finder 显示", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(labelWithString: "把 git 项目文件夹拖进来")

    private static let frameAutosaveName = "GoodToolsReposWindow"
    private static let bodyFont: CGFloat = 20       // 表格正文
    private static let headerFont: CGFloat = 17     // 表头
    private static let rowH: CGFloat = 42           // 行高
    private static let columns: [(id: String, title: String, width: CGFloat, right: Bool)] = [
        ("name", "项目", 190, false),
        ("branch", "分支", 115, false),
        ("ahead", "领先", 76, true),
        ("behind", "落后", 76, true),
        ("modified", "修改", 76, true),
        ("added", "新增", 76, true),
        ("status", "状态", 360, false)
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
        scheduleNextScan()
    }

    /// 每次刷新后重新排下一次，间隔 = 设定值 ±60 秒随机（默认 300±60）。
    /// 固定间隔会让所有仓库总在整点扎堆刷新，抖动一下把时间摊开。
    private func scheduleNextScan() {
        let t = Timer(timeInterval: Self.nextInterval(base: scanner.interval),
                      repeats: false) { [weak self] _ in
            guard let self, self.isVisible else { return }
            self.scanner.scan(forceFetch: false)
            self.scheduleNextScan()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 设定间隔上下浮动最多 60 秒，最短不低于 30 秒（防止设定值很小时抖成负数）。
    static func nextInterval(base: TimeInterval) -> TimeInterval {
        max(30, base + TimeInterval(Int.random(in: -60...60)))
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    /// 设定页改了扫描间隔：面板开着就按新间隔重启表
    func intervalDidChange() { if isVisible { startTimer() } }

    // MARK: 构建

    private func build() {
        let drop = RepoDropView(frame: NSRect(x: 0, y: 0, width: 1200, height: 720))
        drop.onDrop = { [weak self] urls in self?.addDropped(urls) }

        // 工具栏：只用图标 + 文字，活动监视器那种扁平方按钮
        for b in [addButton, removeButton, refreshButton, finderButton] {
            b.bezelStyle = .rounded
            b.isBordered = false          // ghost 风格：无边框、透明底，只留图标+文字
            b.font = .systemFont(ofSize: 15)
            b.imagePosition = .imageLeft
            b.imageScaling = .scaleProportionallyDown
            b.target = self
        }
        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        removeButton.image = NSImage(systemSymbolName: "minus", accessibilityDescription: nil)
        refreshButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        finderButton.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        addButton.action = #selector(addProject)
        removeButton.action = #selector(removeProject)
        refreshButton.action = #selector(refreshNow)
        finderButton.action = #selector(openInFinder)
        removeButton.isEnabled = false
        finderButton.isEnabled = false

        let toolbar = NSStackView(views: [addButton, removeButton, refreshButton, finderButton])
        toolbar.orientation = .horizontal
        toolbar.spacing = 6
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        // 表格：活动监视器风格——细表头 + 斑马纹 + 灰选中 + 细行线
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = Self.rowH
        tableView.allowsMultipleSelection = false
        tableView.doubleAction = #selector(openInFinder)
        tableView.target = self
        tableView.style = .plain
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.gridStyleMask = []          // 不留横线：活动监视器的空白区是干净的
        tableView.intercellSpacing = NSSize(width: 8, height: 0)
        for (_, col) in Self.columns.enumerated() {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(col.id))
            c.width = col.width
            c.minWidth = col.id == "status" ? 90 : 40
            let cell = RepoTextFieldCell(textCell: "")
            cell.font = .systemFont(ofSize: Self.bodyFont)
            cell.alignment = col.right ? .right : .left
            cell.lineBreakMode = .byTruncatingTail
            c.dataCell = cell
            // 表头：小字灰底，不用系统默认那套粗体
            c.headerCell.title = col.title
            c.headerCell.font = .systemFont(ofSize: Self.headerFont)
            c.headerCell.alignment = col.right ? .right : .left
            tableView.addTableColumn(c)
        }
        tableView.headerView?.frame.size.height = 28
        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        tableView.frame = scroll.bounds

        // 空列表占位
        emptyLabel.font = .systemFont(ofSize: 17)
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        // 底部状态
        statusLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        let hint = NSTextField(labelWithString: "拖入文件夹添加 · 双击行在 Finder 中显示 · 开窗时每 \(Int(scanner.interval / 60)) 分钟自动扫远端")
        hint.font = .systemFont(ofSize: 13)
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

            scroll.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: drop.leadingAnchor, constant: 0),
            scroll.trailingAnchor.constraint(equalTo: drop.trailingAnchor, constant: 0),
            scroll.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -10),

            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),

            bottom.leadingAnchor.constraint(equalTo: drop.leadingAnchor, constant: 16),
            bottom.trailingAnchor.constraint(equalTo: drop.trailingAnchor, constant: -16),
            bottom.bottomAnchor.constraint(equalTo: drop.bottomAnchor, constant: -12)
        ])

        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 720),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "仓库面板"
        w.contentView = drop
        w.minSize = NSSize(width: 900, height: 450)
        if !w.setFrameUsingName(Self.frameAutosaveName) { w.center() }
        // 列宽总和约 970；autosave 里可能存着旧的窄尺寸，
        // 开窗时保证能装下所有列，避免状态列被切掉。
        var frame = w.frame
        if frame.width < 1050 { frame.size.width = 1050 }
        w.setFrame(frame, display: false)
        w.setFrameAutosaveName(Self.frameAutosaveName)
        w.isReleasedWhenClosed = false
        w.delegate = self
        window = w

        scanner.setUpdateHandler { [weak self] in
            guard let self else { return }
            self.tableView.reloadData()
            self.tableView.needsDisplay = true
            self.updateStatus()
        }
        updateStatus()
    }

    // MARK: 表格

    func numberOfRows(in tableView: NSTableView) -> Int { scanner.statuses.count }

    func tableView(_ tv: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let id = NSUserInterfaceItemIdentifier("RepoRowView")
        return (tv.makeView(withIdentifier: id, owner: self) as? RepoRowView) ?? {
            let v = RepoRowView()
            v.identifier = id
            return v
        }()
    }

    func tableView(_ tv: NSTableView, objectValueFor column: NSTableColumn?, row: Int) -> Any? {
        guard let column, let s = status(at: row) else { return nil }
        // 富文本的对齐由段落样式说了算，cell.alignment 管不到 NSAttributedString；
        // 必须把列对齐显式塞进每个 cell，否则表头靠右、数字却贴左。
        let align: NSTextAlignment = Self.columns.first { $0.id == column.identifier.rawValue }?.right == true
            ? .right : .left
        switch column.identifier.rawValue {
        case "name":
            return styled(s.name, color: .labelColor, bold: true, align: align)
        case "branch":
            return styled(s.branch, color: .secondaryLabelColor, align: align)
        case "ahead":
            return number(s.ahead, align: align)
        case "behind":
            return number(s.behind, align: align)
        case "modified":
            return number(s.modified, align: align)
        case "added":
            return number(s.added, align: align)
        case "status":
            return styled(statusText(s), color: statusColor(s), align: align)
        default:
            return nil
        }
    }

    private func status(at row: Int) -> RepoStatus? {
        let all = scanner.statuses
        return row >= 0 && row < all.count ? all[row] : nil
    }

    private func styled(_ text: String, color: NSColor, bold: Bool = false,
                        align: NSTextAlignment = .left) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.alignment = align
        p.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: Self.bodyFont, weight: bold ? .semibold : .regular),
            .foregroundColor: color,
            .paragraphStyle: p
        ])
    }

    /// 活动监视器不靠颜色区分，靠数字本身：0 淡灰、非 0 加粗黑字。
    /// 错误另走状态列的红字，表格里不再堆一屏蓝橙绿。
    private func number(_ value: Int, align: NSTextAlignment = .left) -> NSAttributedString {
        if value == 0 { return styled("0", color: .tertiaryLabelColor, align: align) }
        return styled("\(value)", color: .labelColor, bold: true, align: align)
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
    /// selectRow: 传非 nil 就模拟选中该行，用来验证选中态不是蓝圈
    func writePreviewPNG(to path: String, appearanceName: NSAppearance.Name? = nil,
                         selectRow: Int? = nil) {
        if window == nil { build() }
        if let name = appearanceName { window?.appearance = NSAppearance(named: name) }
        if let row = selectRow, row < tableView.numberOfRows {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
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
