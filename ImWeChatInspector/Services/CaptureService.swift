import Foundation
import AppKit

struct CaptureLogLine: Identifiable, Hashable {
    enum Level {
        case info
        case success
        case warning
        case error
    }

    let id = UUID()
    let text: String
    let level: Level

    static func classify(_ text: String) -> Level {
        let lower = text.lowercased()
        if lower.contains("error") || text.contains("失败") || text.contains("超时") || text.contains("警告") || lower.contains("fail") {
            return .warning
        }
        if text.contains("OK:") || text.contains("✅") || text.contains("完成:") {
            return .success
        }
        if text.contains("无法") || text.contains("拒绝") || text.contains("missing") {
            return .error
        }
        return .info
    }
}

@MainActor
final class CaptureService: ObservableObject {
    static let shared = CaptureService()

    @Published private(set) var lines: [CaptureLogLine] = []
    @Published private(set) var running = false
    @Published private(set) var installingDependency = false
    @Published private(set) var exitCode: Int32?
    @Published private(set) var elapsedSeconds = 0
    /// 顶栏刷新（沙盒同步）期间为 true，日志与本服务共用同一个视图。
    @Published private(set) var syncing = false
    @Published private(set) var syncTitle: String?
    @Published var lastError: String?
    @Published var waitSeconds = 900

    private enum Phase {
        case idle
        case installingDependency
        case capture
        case sync
    }

    private var phase: Phase = .idle
    private var pendingLaunch: (() -> Void)?
    private var wasCanceled = false
    private var process: Process?
    private var pipe: Pipe?
    private var partialLine = ""
    private var runBuffer = ""
    private var timer: Timer?
    private var startedAt: Date?
    private var didFinishHandler: ((Int32, String) -> Void)?

    var weChatRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.tencent.xinWeChat").isEmpty
    }

    @discardableResult
    func start(repoRoot: URL, dumpRoot: URL, onFinish: @escaping () -> Void) -> Bool {
        guard !running else { return false }
        lastError = nil
        exitCode = nil
        partialLine = ""
        elapsedSeconds = 0
        wasCanceled = false
        installingDependency = false
        syncing = false
        syncTitle = nil
        phase = .idle
        pendingLaunch = nil
        appendSeparator("开始抓取")

        let script = repoRoot.appendingPathComponent("scripts/run-all.sh")
        guard FileManager.default.fileExists(atPath: script.path) else {
            lastError = "找不到 \(script.path)"
            return false
        }

        do {
            try FileManager.default.createDirectory(at: dumpRoot, withIntermediateDirectories: true)
        } catch {
            lastError = "无法创建抓取目录：\(error.localizedDescription)"
            return false
        }

        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["WX_DUMP_DIR"] = dumpRoot.path
        environment["WAIT_SECONDS"] = String(waitSeconds)
        environment["QUIET_SECONDS"] = "15"
        environment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        environment["HOMEBREW_NO_ENV_HINTS"] = "1"
        environment["NONINTERACTIVE"] = "1"

        let launchCapture = { [weak self] in
            guard let self else { return }
            if !self.startCaptureProcess(
                repoRoot: repoRoot,
                script: script,
                dumpRoot: dumpRoot,
                environment: environment,
                onFinish: onFinish
            ), self.lastError == nil {
                self.lastError = "启动抓取脚本失败"
            }
        }

        guard Self.locateExecutable("sqlcipher", environment: environment) == nil else {
            return startCaptureProcess(
                repoRoot: repoRoot,
                script: script,
                dumpRoot: dumpRoot,
                environment: environment,
                onFinish: onFinish
            )
        }

        guard let brew = Self.locateExecutable("brew", environment: environment) else {
            lastError = "未找到 sqlcipher，也没有可用的 Homebrew。请安装 Homebrew 后执行 brew install sqlcipher，或手动安装 sqlcipher 后重试。"
            append(lastError ?? "", level: .error)
            return false
        }

        append("未找到 sqlcipher，正在执行 brew install sqlcipher…", level: .warning)
        phase = .installingDependency
        installingDependency = true
        pendingLaunch = launchCapture
        return launchProcess(
            executable: URL(fileURLWithPath: brew),
            arguments: ["install", "sqlcipher"],
            currentDirectory: repoRoot,
            environment: environment
        )
    }

    @discardableResult
    private func startCaptureProcess(
        repoRoot: URL,
        script: URL,
        dumpRoot: URL,
        environment: [String: String],
        onFinish: @escaping () -> Void
    ) -> Bool {
        phase = .capture
        installingDependency = false
        let started = launchProcess(
            executable: URL(fileURLWithPath: "/bin/bash"),
            arguments: [script.path],
            currentDirectory: repoRoot,
            environment: environment,
            onFinish: { _, _ in onFinish() }
        )
        if started {
            append("$ bash scripts/run-all.sh  (WX_DUMP_DIR=\(dumpRoot.path))", level: .info)
        }
        return started
    }

    private func launchProcess(
        executable: URL,
        arguments: [String],
        currentDirectory: URL,
        environment: [String: String],
        onFinish: ((Int32, String) -> Void)? = nil
    ) -> Bool {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        process.environment = environment

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        self.pipe = pipe
        self.process = process
        self.didFinishHandler = onFinish
        self.runBuffer = ""
        self.startedAt = Date()

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            guard let chunk = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in
                self?.consume(chunk)
            }
        }

        process.terminationHandler = { [weak self] finished in
            Task { @MainActor in
                self?.handleTermination(code: finished.terminationStatus)
            }
        }

        do {
            try process.run()
            running = true
            startTimer()
            return true
        } catch {
            lastError = "启动失败：\(error.localizedDescription)"
            phase = .idle
            installingDependency = false
            pendingLaunch = nil
            cleanup()
            return false
        }
    }

    /// 日志里输出的可直接复制到终端执行的命令。
    static func commandLine(script: URL, arguments: [String]) -> String {
        "bash " + ([script.path] + arguments).map(shellQuote).joined(separator: " ")
    }

    private static func shellQuote(_ value: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./=:@%+")
        if !value.isEmpty, value.unicodeScalars.allSatisfy({ safe.contains($0) }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func locateExecutable(_ name: String, environment: [String: String]) -> String? {
        let directories = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for directory in directories {
            let candidate = (directory as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// “开始抓取”入口：概览页与一键抓取页共用，日志与进度都写在本服务里。
    func beginCapture(model: WorkspaceModel) {
        guard let repoRoot = model.repoRoot else {
            lastError = "抓取工具不可用，请先在“概览”里确认运行要求"
            return
        }

        let begin = {
            guard let staging = model.prepareCaptureStaging() else {
                self.lastError = "无法准备抓取目录，请查看“概览”里的数据目录设置"
                return
            }
            let started = self.start(repoRoot: repoRoot, dumpRoot: staging) {
                model.finishCapture(staging: staging)
            }
            if !started {
                model.discardCaptureStaging(staging)
            }
        }

        guard weChatRunning else {
            begin()
            return
        }

        let alert = NSAlert()
        alert.messageText = "需要先退出WeChat"
        alert.informativeText = "注入抓取要求原版WeChat完全退出。点击“退出WeChat并继续”后会请求WeChat退出，然后启动注入副本；请在副本窗口里登录。"
        alert.addButton(withTitle: "退出WeChat并继续")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.tencent.xinWeChat") {
            app.terminate()
        }

        Task { @MainActor in
            for _ in 0..<40 {
                if !self.weChatRunning { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            if self.weChatRunning {
                let failed = NSAlert()
                failed.messageText = "WeChat仍在运行"
                failed.informativeText = "请手动完全退出WeChat（包括菜单栏图标和正在运行的窗口）后重试。"
                failed.runModal()
                return
            }
            begin()
        }
    }

    /// 顶栏刷新入口：日志写入与“开始抓取”相同的一键抓取日志视图。
    @discardableResult
    func beginSync(_ title: String) -> Bool {
        guard !running else { return false }
        lastError = nil
        exitCode = nil
        partialLine = ""
        elapsedSeconds = 0
        wasCanceled = false
        installingDependency = false
        phase = .sync
        syncing = true
        syncTitle = title
        appendSeparator(title)
        return true
    }

    @discardableResult
    func runSyncScript(
        _ script: URL,
        arguments: [String],
        environment: [String: String],
        onFinish: @escaping (Int32, String) -> Void
    ) -> Bool {
        guard !running else { return false }
        phase = .sync
        syncing = true
        append(Self.commandLine(script: script, arguments: arguments), level: .info)
        return launchProcess(
            executable: URL(fileURLWithPath: "/bin/bash"),
            arguments: [script.path] + arguments,
            currentDirectory: script.deletingLastPathComponent(),
            environment: environment,
            onFinish: onFinish
        )
    }

    func note(_ text: String, level: CaptureLogLine.Level = .info) {
        append(text, level: level)
    }

    /// 没有启动脚本就提前结束时（权限/目标缺失），复位同步状态。
    func endSync() {
        syncing = false
        syncTitle = nil
        if phase == .sync { phase = .idle }
    }

    func cancel() {
        guard let process, process.isRunning else { return }
        wasCanceled = true
        append("正在终止…", level: .warning)
        process.terminate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, let process = self.process, process.isRunning else { return }
            kill(process.processIdentifier, SIGKILL)
        }
    }

    private func consume(_ chunk: String) {
        runBuffer += chunk
        partialLine += chunk
        while let newlineIndex = partialLine.firstIndex(of: "\n") {
            let line = String(partialLine[..<newlineIndex])
            partialLine = String(partialLine[partialLine.index(after: newlineIndex)...])
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                append(trimmed, level: CaptureLogLine.classify(trimmed))
            }
        }
    }

    private func append(_ text: String, level: CaptureLogLine.Level) {
        lines.append(CaptureLogLine(text: text, level: level))
        if lines.count > 4000 {
            lines.removeFirst(lines.count - 4000)
        }
    }

    /// 分隔多次运行的日志，方便在同一面板里区分。
    private func appendSeparator(_ title: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .medium)
        append("── \(title) · \(stamp) ──", level: .info)
    }

    /// 手动清空日志面板。
    func clearLog() {
        lines.removeAll()
        partialLine = ""
    }

    private func handleTermination(code: Int32) {
        if !partialLine.isEmpty {
            let trimmed = partialLine.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                append(trimmed, level: CaptureLogLine.classify(trimmed))
            }
            partialLine = ""
        }
        running = false
        stopTimer()
        let output = runBuffer

        switch phase {
        case .installingDependency:
            installingDependency = false
            phase = .idle
            let pending = pendingLaunch
            pendingLaunch = nil
            cleanup()
            if wasCanceled {
                wasCanceled = false
                append("已取消安装 sqlcipher", level: .warning)
            } else if code == 0 {
                append("sqlcipher 安装完成", level: .success)
                pending?()
            } else {
                lastError = "自动安装 sqlcipher 失败（brew exit \(code)）。请手动执行 brew install sqlcipher 后重试。"
                append(lastError ?? "", level: .error)
            }
        case .capture:
            exitCode = code
            let canceled = wasCanceled
            wasCanceled = false
            if canceled {
                append("已取消抓取", level: .warning)
            } else if code == 0 {
                append("抓取完成", level: .success)
            } else {
                append("进程退出，code=\(code)", level: .error)
            }
            let handler = didFinishHandler
            didFinishHandler = nil
            cleanup()
            handler?(code, output)
        case .sync:
            exitCode = code
            syncing = false
            syncTitle = nil
            if wasCanceled {
                wasCanceled = false
                append("已取消同步", level: .warning)
            }
            let handler = didFinishHandler
            didFinishHandler = nil
            cleanup()
            handler?(code, output)
        case .idle:
            cleanup()
        }
    }

    private func cleanup() {
        pipe?.fileHandleForReading.readabilityHandler = nil
        pipe = nil
        process = nil
        stopTimer()
        running = false
    }

    private func startTimer() {
        stopTimer()
        startedAt = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let startedAt = self.startedAt else { return }
                self.elapsedSeconds = Int(Date().timeIntervalSince(startedAt))
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}
