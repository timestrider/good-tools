//  Good-tools · 仓库面板
//
//  菜单栏 app 里按需开窗：拖进本地 git 仓库，显示相对远端的领先/落后和工作区改动。
//  只在窗口可见时定时扫远端（默认 5 分钟一轮）；fetch 用子进程 + 超时，
//  绝不让认证提示或慢网络把 UI 卡住。

import Cocoa

// MARK: - 数据模型

struct RepoStatus {
    let path: String
    var name: String { (path as NSString).lastPathComponent }
    var branch: String = "—"
    var ahead: Int = 0
    var behind: Int = 0
    var modified: Int = 0          // 已跟踪文件的改动（含暂存 + 未暂存，同一文件只算一次）
    var added: Int = 0             // 已暂存新增（A）+ 未跟踪（??），用 -uall 展开到文件级
    var isDirty: Bool { modified + added > 0 }
    var error: String?
    var lastCheck: Date?
    /// 有分支但没配 upstream（本地仓库 / 没 push 过）时 ahead/behind 无意义
    var noUpstream: Bool = false
    /// 不是 git 仓库（拖错目录）：error 会写清楚，这行不参与 git 命令
    var invalid: Bool = false
}

// MARK: - 扫描引擎

final class RepoScanner {

    static let shared = RepoScanner()

    private let defaults = UserDefaults.standard
    private let pathsKey = "repoPaths"
    private let intervalKey = "repoScanInterval"

    /// 面板打开时的扫描间隔（秒）。设定页改，默认 5 分钟。
    var interval: TimeInterval {
        let v = defaults.double(forKey: intervalKey)
        return v > 0 ? v : 300
    }

    /// 路径列表（去重 + 标准化后落盘）
    private(set) var paths: [String] = []

    /// 最近一次结果，主线程读写
    private(set) var statuses: [RepoStatus] = []

    /// 扫描中标记（UI 用来禁用刷新按钮）
    private(set) var isScanning = false
    /// 上次真正 fetch 的时间，按路径记，避免开关面板就反复 fetch
    private var lastFetch: [String: Date] = [:]

    private let queue = DispatchQueue(label: "goodtools.repo.scan", qos: .utility)
    private let resultLock = NSLock()
    private var onUpdate: (() -> Void)?

    private init() { loadPaths() }

    // MARK: 路径持久化

    private func loadPaths() {
        let raw = defaults.stringArray(forKey: pathsKey) ?? []
        paths = raw.map { Self.normalize($0) }.filter { !$0.isEmpty }
        statuses = []
    }

    func setUpdateHandler(_ handler: @escaping () -> Void) { onUpdate = handler }

    /// 返回加入失败的原因；nil = 成功。重复路径静默跳过（返回 nil）。
    @discardableResult
    func add(path: String) -> String? {
        let p = Self.normalize(path)
        guard !p.isEmpty else { return "路径不存在" }
        guard FileManager.default.fileExists(atPath: p) else { return "路径不存在：\(p)" }
        if paths.contains(p) { return nil }

        // 必须是 git 工作树（git -C <path> rev-parse --is-inside-work-tree 返回 true）
        let check = Self.runGit(["rev-parse", "--is-inside-work-tree"], in: p, timeout: 5)
        guard check.ok && check.out.trimmingCharacters(in: .whitespacesAndNewlines) == "true" else {
            return "不是 git 仓库：\(p)"
        }

        paths.append(p)
        persist()
        // 立刻插一行占位，UI 不用等下一轮扫描就能看到
        statuses.append(RepoStatus(path: p, error: "待扫描"))
        notify()
        return nil
    }

    func remove(path: String) {
        let p = Self.normalize(path)
        paths.removeAll { $0 == p }
        statuses.removeAll { $0.path == p }
        lastFetch.removeValue(forKey: p)
        persist()
        notify()
    }

    func move(from oldPath: String, to newPath: String) {
        let old = Self.normalize(oldPath), new = Self.normalize(newPath)
        guard let i = paths.firstIndex(of: old) else { return }
        paths.remove(at: i)
        paths.insert(new, at: i)
        persist()
    }

    private func persist() { defaults.set(paths, forKey: pathsKey) }

    private static func normalize(_ path: String) -> String {
        // 存在的路径解析符号链接；失效路径也保留标准化形式，不能返回 ""——
        // 否则路径失效的仓库既加载不进列表，remove 时也匹配不上，永远删不掉。
        let url = URL(fileURLWithPath: path)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            return url.resolvingSymlinksInPath().path
        }
        return url.standardizedFileURL.path
    }

    // MARK: 扫描

    /// - Parameter forceFetch: 手动刷新时忽略 60 秒节流，强制拉远端
    func scan(forceFetch: Bool = false) {
        guard !paths.isEmpty else {
            DispatchQueue.main.async { self.statuses = []; self.notify() }
            return
        }
        guard !isScanning else { return }
        isScanning = true
        notify()

        let targets = paths
        queue.async {
            var results = [RepoStatus?](repeating: nil, count: targets.count)
            let lock = self.resultLock
            DispatchQueue.concurrentPerform(iterations: targets.count) { i in
                let s = self.scanOne(path: targets[i], forceFetch: forceFetch)
                lock.lock(); results[i] = s; lock.unlock()
            }
            let finished = results.compactMap { $0 }
            DispatchQueue.main.async {
                self.statuses = finished
                self.isScanning = false
                self.notify()
            }
        }
    }

    /// 调试用：验证失效路径也能被 remove 匹配（纯计算，不落盘、不改状态）
    func debugRemoveMatch(path: String) -> Bool {
        let p = Self.normalize(path)
        return paths.contains(p)
    }

    /// 调试用：只扫给定路径，不写 UserDefaults、不进持久列表
    func debugScan(paths: [String]) -> [RepoStatus] {
        paths.map { scanOne(path: $0, forceFetch: true) }
    }

    /// 调试用：同步扫一遍已登记路径并直接填进 statuses（供窗口预览/回归用）
    func debugLoad() { statuses = debugScan(paths: paths) }

    private func scanOne(path: String, forceFetch: Bool) -> RepoStatus {
        var s = RepoStatus(path: path, lastCheck: Date())

        // 1) 远端引用：先 fetch 再 rev-list，otherwise ahead/behind 是旧数据
        //    只在窗口可见时由 timer / 手动刷新触发，这里再做一层节流：
        //    60 秒内刚拉过就跳过（避免反复开关面板狂 fetch）。
        let now = Date()
        let gap = now.timeIntervalSince(lastFetch[path] ?? .distantPast)
        if gap >= 60 || forceFetch {
            let f = Self.runGit(["fetch", "--no-tags", "--quiet"], in: path, timeout: 20)
            if f.ok {
                lastFetch[path] = now
            } else if f.timedOut {
                s.error = "fetch 超时（20s）"
            } else {
                // 认证失败要给出可行动的信息，别只说"失败"
                let msg = f.err.trimmingCharacters(in: .whitespacesAndNewlines)
                s.error = Self.briefGitError(msg)
            }
        }

        // 2) 当前分支
        let br = Self.runGit(["branch", "--show-current"], in: path, timeout: 5)
        if br.ok {
            let b = br.out.trimmingCharacters(in: .whitespacesAndNewlines)
            s.branch = b.isEmpty ? "(detached)" : b
        }

        // 3) ahead / behind
        let rev = Self.runGit(["rev-list", "--left-right", "--count", "HEAD...@{upstream}"],
                              in: path, timeout: 8)
        if rev.ok {
            let nums = rev.out.trimmingCharacters(in: .whitespacesAndNewlines)
                           .split(whereSeparator: { $0 == " " || $0 == "\t" })
            if nums.count >= 2, let a = Int(nums[0]), let b = Int(nums[1]) {
                s.ahead = a
                s.behind = b
            }
        } else if rev.out.isEmpty && rev.err.localizedCaseInsensitiveContains("upstream") {
            s.noUpstream = true
        }

        // 4) 工作区改动：-uall 把未跟踪目录展开到文件级，否则一个目录只算 1
        let st = Self.runGit(["status", "--porcelain=v1", "-uall", "-z"], in: path, timeout: 12)
        if st.ok {
            let counts = Self.parseStatus(st.out)
            s.modified = counts.modified
            s.added = counts.added
        } else if s.error == nil {
            s.error = "status 读取失败"
        }

        return s
    }

    private func notify() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.notify() }
            return
        }
        onUpdate?()
    }

    // MARK: 解析

    /// porcelain -z 输出：`XY path\0`，重命名是 `R  new\0old\0`（多一条纯路径记录）。
    /// 口径：修改 = 已跟踪文件的任意变动（M/D/R/C，暂存+未暂存去重）；新增 = A 或 ??。
    static func parseStatus(_ raw: String) -> (modified: Int, added: Int) {
        let records = raw.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var modified = 0, added = 0
        var skipNext = false
        for rec in records {
            if skipNext { skipNext = false; continue }
            guard rec.count >= 3 else { continue }
            let chars = Array(rec.prefix(2))
            let x = chars[0], y = chars[1]
            if x == "R" || x == "C" || y == "R" || y == "C" { skipNext = true }
            if x == "?" && y == "?" { added += 1 }
            else if x == "A" { added += 1 }
            else { modified += 1 }
        }
        return (modified, added)
    }

    /// git 认证错误的常见文案压成一句，太长会撑破表格
    static func briefGitError(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("could not read username") || lower.contains("authentication failed")
            || lower.contains("permission denied") || lower.contains("terminal prompts disabled") {
            return "fetch 失败：认证未通过（检查 SSH key / 凭据）"
        }
        if lower.contains("could not resolve host") || lower.contains("network")
            || lower.contains("timed out") || lower.contains("unable to access") {
            return "fetch 失败：网络不通"
        }
        let first = raw.split(separator: "\n").first.map(String.init) ?? "fetch 失败"
        return "fetch 失败：\(first.count > 60 ? String(first.prefix(60)) + "…" : first)"
    }

    // MARK: 子进程

    private struct GitResult {
        let out: String, err: String
        let ok: Bool, timedOut: Bool
    }

    /// 同步跑一条 git 命令，超时就 terminate。必须在后台队列调用。
    /// 关键：readabilityHandler 边读边收，否则大仓库 status 输出填满 pipe 会把子进程卡死，
    /// 主线程再怎么 terminate 也等不到退出。
    private static func runGit(_ args: [String], in dir: String, timeout: TimeInterval) -> GitResult {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        task.arguments = args
        task.currentDirectoryURL = URL(fileURLWithPath: dir)

        var env = ProcessInfo.processInfo.environment
        // 禁止任何交互式认证提示：否则菜单栏 app 会在后台挂一个看不见的密码框
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_ASKPASS"] = "/usr/bin/false"
        env["SSH_ASKPASS"] = "/usr/bin/false"
        env["SSH_ASKPASS_REQUIRE"] = "force"
        env["LC_ALL"] = "C"
        task.environment = env

        let outPipe = Pipe(), errPipe = Pipe()
        task.standardOutput = outPipe
        task.standardError = errPipe

        let lock = NSLock()
        var outData = Data(), errData = Data()
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { lock.lock(); outData.append(d); lock.unlock() }
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { lock.lock(); errData.append(d); lock.unlock() }
        }

        do {
            try task.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return GitResult(out: "", err: error.localizedDescription, ok: false, timedOut: false)
        }

        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false
        while task.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if task.isRunning { timedOut = true; task.terminate() }
        task.waitUntilExit()

        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        if let rest = try? outPipe.fileHandleForReading.readToEnd(), !rest.isEmpty {
            lock.lock(); outData.append(rest); lock.unlock()
        }
        if let rest = try? errPipe.fileHandleForReading.readToEnd(), !rest.isEmpty {
            lock.lock(); errData.append(rest); lock.unlock()
        }

        lock.lock()
        let out = String(data: outData, encoding: .utf8) ?? ""
        let err = String(data: errData, encoding: .utf8) ?? ""
        lock.unlock()
        return GitResult(out: out, err: err,
                         ok: task.terminationStatus == 0 && !timedOut,
                         timedOut: timedOut)
    }
}
