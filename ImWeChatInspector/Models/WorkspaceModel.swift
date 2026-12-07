import Foundation
import AppKit

/// 顶栏刷新等后台操作的即时反馈，独立于 statusMessage（后者会在 rescan 时被清空）。
struct RefreshNotice: Identifiable, Equatable {
    enum Level {
        case info
        case success
        case error
    }

    let id = UUID()
    let text: String
    let level: Level
    /// 可直接复制到终端重试的备用命令；存在时横幅内提供「复制」按钮。
    let copyCommand: String?

    init(text: String, level: Level, copyCommand: String? = nil) {
        self.text = text
        self.level = level
        self.copyCommand = copyCommand
    }

    static func == (lhs: RefreshNotice, rhs: RefreshNotice) -> Bool { lhs.id == rhs.id }
}

@MainActor
final class WorkspaceModel: ObservableObject {
    static let shared = WorkspaceModel()

    private static let selectedAccountKey = "selectedAccount"
    /// 设置页：刷新完成后是否自动复制最新的聊天表情。
    static let autoCopyChatEmojiKey = "autoCopyLatestChatEmoji"
    /// 上次同步因权限失败时提示的终端命令（供账号行「复制」按钮复用）。
    private static let savedSyncCommandKey = "savedSyncCommand"

    @Published var repoRoot: URL?
    @Published private(set) var outRoot: URL?
    @Published private(set) var accounts: [AccountSummary] = []
    @Published private(set) var selectedAccount: String?
    @Published private(set) var dataRoot: URL?
    @Published var databases: [DatabaseEntry] = []
    @Published var keysInfo: KeysInfo?
    @Published var tablesByDB: [String: [TableInfo]] = [:]
    @Published var expandedDBs: Set<String> = []
    @Published var statusMessage: String?
    @Published private(set) var sandboxSyncing = false
    /// 概览页“刷新”（只解密本地镜像、不同步沙盒）进行中。
    @Published private(set) var localRefreshing = false
    @Published var emoticonLocalKey: Data?
    @Published var emoticonSeed: String?
    @Published var emoticonKeyStatus: String?
    @Published var emoticonAccessDenied = false
    /// 每次 rescan（含顶栏刷新同步）自增，驱动依赖磁盘数据的页面重新加载。
    @Published private(set) var dataRevision = 0
    /// 顶栏刷新等操作的即时提示（成功/失败/进行中），全局可见。
    @Published var refreshNotice: RefreshNotice?
    /// 上次同步因权限失败时保存的终端命令；非空时账号行显示「复制」按钮。
    @Published private(set) var savedSyncCommand: String?

    private let defaults = UserDefaults.standard
    private var didBootstrap = false
    private var emoticonKeyTask: Task<Void, Never>?

    var autoCopyLatestChatEmoji: Bool {
        defaults.object(forKey: Self.autoCopyChatEmojiKey) as? Bool ?? true
    }

    var emoticonDatabase: DatabaseEntry? {
        CatalogScanner.emoticonDatabase(in: databases)
    }

    var emoticonAccount: String? {
        if let account = keysInfo?.account, !account.isEmpty { return account }
        guard let first = emoticonDatabase?.relativePath.split(separator: "/").first else { return nil }
        return String(first)
    }

    /// 表情缓存目录：优先用一键抓取镜像的副本（不触发 TCC），没有再回退到WeChat容器。
    var emoticonCacheRoot: URL? {
        if let dataRoot {
            if let account = emoticonAccount {
                let mirror = dataRoot.appendingPathComponent("xwechat_files/\(account)/business/emoticon", isDirectory: true)
                if FileManager.default.fileExists(atPath: mirror.path) { return mirror }
            }
            let legacy = dataRoot.appendingPathComponent("xwechat_files/business/emoticon", isDirectory: true)
            if FileManager.default.fileExists(atPath: legacy.path) { return legacy }
        }
        guard let account = emoticonAccount else { return nil }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files", isDirectory: true)
            .appendingPathComponent(account, isDirectory: true)
            .appendingPathComponent("business/emoticon", isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true

        // 始终使用 App 内置的抓取流水线（构建时打进 Resources，首次运行安装到
        // Application Support），不再探测本地源码仓库。
        defaults.removeObject(forKey: "repoRoot")
        repoRoot = PipelineInstaller.installIfNeeded()
        savedSyncCommand = defaults.string(forKey: Self.savedSyncCommandKey)

        let root = PipelineInstaller.dataRoot
        outRoot = root
        accounts = AccountCatalog.prepareWorkspace(root: root, defaults: defaults)

        let saved = defaults.string(forKey: Self.selectedAccountKey)
        if let saved, accounts.contains(where: { $0.name == saved }) {
            selectAccount(saved)
        } else if let newest = accounts.first {
            selectAccount(newest.name)
        } else {
            selectedAccount = nil
            dataRoot = nil
            rescan()
        }
    }

    func refreshAccounts() {
        guard let outRoot else {
            accounts = []
            return
        }
        accounts = AccountCatalog.scan(root: outRoot)
    }

    func selectAccount(_ name: String) {
        guard let outRoot else { return }
        let url = outRoot.appendingPathComponent(name, isDirectory: true)
        selectedAccount = name
        dataRoot = url
        defaults.set(name, forKey: Self.selectedAccountKey)
        tablesByDB.removeAll()
        expandedDBs.removeAll()
        emoticonLocalKey = nil
        emoticonSeed = nil
        emoticonKeyStatus = nil
        emoticonAccessDenied = false
        rescan()
    }

    /// 概览页“刷新”：不读取WeChat沙盒，只把本地已同步的镜像重新解密并扫描。
    func refreshLocalData() {
        guard !localRefreshing, !sandboxSyncing else { return }
        Task { await performLocalRefresh() }
    }

    private func performLocalRefresh() async {
        let capture = CaptureService.shared
        guard capture.beginSync("概览刷新：解密本地已同步数据（不读取WeChat沙盒）") else {
            statusMessage = "已有抓取或同步任务正在运行，请稍后再试"
            notify("已有抓取或同步任务正在运行，请稍后再试", level: .error)
            return
        }
        localRefreshing = true
        defer { localRefreshing = false }

        guard let repoRoot, let dataRoot else {
            capture.note("抓取流水线不可用，仅重新扫描本地数据", level: .warning)
            capture.endSync()
            notify("抓取流水线不可用，仅重新扫描本地数据", level: .error)
            rescan()
            return
        }
        let decryptScript = repoRoot.appendingPathComponent("scripts/decrypt-dbs.sh")
        guard FileManager.default.fileExists(atPath: decryptScript.path) else {
            capture.note("未找到 decrypt-dbs.sh，仅重新扫描本地数据", level: .warning)
            capture.endSync()
            notify("未找到 decrypt-dbs.sh，仅重新扫描本地数据", level: .error)
            rescan()
            return
        }

        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

        capture.note("解密目标：\(dataRoot.path)")
        statusMessage = "正在解密本地已同步的数据…"
        notify("正在解密本地已同步的数据…", level: .info)
        let result = await Self.runLoggedStep(
            capture,
            script: decryptScript,
            arguments: ["--out", dataRoot.path],
            environment: environment
        )
        if result.code != 0 {
            capture.note("解密脚本退出，code=\(result.code)", level: .error)
            statusMessage = "本地解密失败，详见概览页的日志"
            notify("本地解密失败，详见概览页的日志", level: .error)
            rescan()
        } else {
            capture.note("本地解密完成，已重新扫描", level: .success)
            rescan()
            if autoCopyLatestChatEmoji, let copied = await copyLatestChatEmoji() {
                capture.note("已复制最新聊天表情：\(copied.md5.prefix(8))", level: .success)
                notify("本地数据已解密并重新扫描，已复制最新聊天表情（\(copied.timestampText ?? "无时间")）", level: .success)
            } else {
                notify("本地数据已解密并重新扫描", level: .success)
            }
        }
    }

    func rescan() {
        dataRevision &+= 1
        refreshAccounts()
        guard let dataRoot else {
            databases = []
            keysInfo = nil
            statusMessage = accounts.isEmpty
                ? "尚未抓取数据：请先在概览页的“一键抓取”里导出当前WeChat账号"
                : "请选择一个账号"
            return
        }
        let scanned = CatalogScanner.scan(dataRoot: dataRoot)
        databases = scanned
        tablesByDB = tablesByDB.filter { key, _ in scanned.contains { $0.id == key } }
        keysInfo = KeysInfo.load(dataRoot: dataRoot)
        resolveEmoticonLocalKey(force: true)

        if scanned.isEmpty {
            statusMessage = "在 \(dataRoot.path)/xwechat_files 下没有找到 *_decrypted.db"
        } else {
            statusMessage = nil
        }
    }

    // MARK: - 沙盒同步

    /// 顶栏刷新入口：把沙盒里当前登录账号的最新数据同步到 out/<wxid>/ 对应账号目录，
    /// 重新解密明文副本，最后走一遍 rescan()（内部已包含账号列表刷新）。
    func syncSandboxAndRescan() {
        guard !sandboxSyncing, !localRefreshing else { return }
        Task { await performSandboxSync() }
    }

    private func performSandboxSync() async {
        // 先刷新账号列表，保证按沙盒登录账号匹配目录时拿到的是最新列表。
        refreshAccounts()

        let capture = CaptureService.shared
        guard capture.beginSync("顶栏刷新：同步WeChat沙盒数据") else {
            statusMessage = "已有抓取或同步任务正在运行，请稍后再试"
            notify("已有抓取或同步任务正在运行，请稍后再试", level: .error)
            return
        }
        sandboxSyncing = true
        defer { sandboxSyncing = false }
        notify("正在同步 WeChat 沙盒数据…", level: .info)

        guard let outRoot, let repoRoot, !accounts.isEmpty else {
            capture.note("没有已抓取的账号目录，跳过同步", level: .warning)
            capture.endSync()
            notify("没有已抓取的账号目录，跳过同步。请先在概览页的「一键抓取」导出账号数据。", level: .error)
            rescan()
            return
        }
        let scripts = repoRoot.appendingPathComponent("scripts", isDirectory: true)
        let syncScript = scripts.appendingPathComponent("just-sync-sandbox.sh")
        guard FileManager.default.fileExists(atPath: syncScript.path) else {
            capture.note("旧版流水线没有同步脚本，仅重新扫描本地数据", level: .warning)
            capture.endSync()
            notify("旧版流水线没有同步脚本，仅重新扫描本地数据", level: .error)
            rescan()
            return
        }

        let docs = Self.sandboxDocumentsDirectory()
        guard let target = sandboxSyncTarget(outRoot: outRoot) else {
            capture.note("沙盒登录的账号尚未抓取过，请先在概览页的「一键抓取」里导出该账号", level: .error)
            capture.endSync()
            statusMessage = "沙盒登录的账号尚未抓取过：请先在概览页的「一键抓取」里导出该账号，再同步"
            notify("沙盒登录的账号尚未抓取过：请先在概览页的「一键抓取」里导出该账号，再同步", level: .error)
            rescan()
            return
        }

        let decryptScript = scripts.appendingPathComponent("decrypt-dbs.sh")
        let syncArguments = ["--src", docs.path, "--out", target.path]
        let decryptArguments = ["--out", target.path]

        guard Self.sandboxSourceIsReadable(docs) else {
            emoticonAccessDenied = true
            let syncCommand = CaptureService.commandLine(script: syncScript, arguments: syncArguments)
            saveSyncCommand(syncCommand)
            capture.note("无法读取WeChat沙盒数据。请为 ImWeChatInspector 授予「完全磁盘访问权限」后重试（Xcode 重新构建后可能需要重新授权）。", level: .error)
            capture.note("也可以在终端手动执行下面的命令（终端同样需要完全磁盘访问权限，且已安装 sqlcipher）：", level: .info)
            capture.note(syncCommand, level: .info)
            capture.note(CaptureService.commandLine(script: decryptScript, arguments: decryptArguments), level: .info)
            capture.endSync()
            let message = "无法读取WeChat沙盒数据，请授予「完全磁盘访问权限」后重试，或复制命令到Terminal终端执行。"
            statusMessage = message
            notify(message, level: .error, copyCommand: syncCommand)
            rescan()
            return
        }

        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

        capture.note("同步目标：\(target.path)")
        statusMessage = "正在从沙盒同步 \(target.lastPathComponent) 的数据…"
        notify("正在从沙盒同步 \(target.lastPathComponent) 的数据…", level: .info)
        let sync = await Self.runLoggedStep(
            capture,
            script: syncScript,
            arguments: syncArguments,
            environment: environment
        )
        guard sync.code == 0 else {
            capture.note("沙盒同步脚本退出，code=\(sync.code)", level: .error)
            statusMessage = "沙盒同步失败，详见概览页的日志"
            notify("沙盒同步失败，详见概览页的日志", level: .error)
            rescan()
            return
        }
        if sync.output.contains("完成 0 个库") || sync.output.contains("! 复制失败") {
            emoticonAccessDenied = true
            capture.note("同步没有复制到任何数据库：App 未获得读取WeChat容器的权限。", level: .error)
            capture.note("可以在终端手动执行下面的命令：", level: .info)
            capture.note(CaptureService.commandLine(script: syncScript, arguments: syncArguments), level: .info)
            capture.note(CaptureService.commandLine(script: decryptScript, arguments: decryptArguments), level: .info)
            statusMessage = "沙盒同步没有复制到任何数据库：请授予「完全磁盘访问权限」后重试。"
            notify("沙盒同步没有复制到任何数据库：请授予「完全磁盘访问权限」后重试。", level: .error)
            rescan()
            return
        }

        capture.note("同步完成，正在解密数据库…")
        statusMessage = "同步完成，正在解密数据库…"
        notify("同步完成，正在解密数据库…", level: .info)
        let decrypt = await Self.runLoggedStep(
            capture,
            script: decryptScript,
            arguments: decryptArguments,
            environment: environment
        )
        if decrypt.code != 0 {
            capture.note("解密脚本退出，code=\(decrypt.code)", level: .error)
            statusMessage = "解密失败，详见概览页的日志"
            notify("解密失败，详见概览页的日志", level: .error)
            rescan()
        } else {
            capture.note("同步与解密完成", level: .success)
            clearSavedSyncCommand()
            rescan()
            if autoCopyLatestChatEmoji, let copied = await copyLatestChatEmoji() {
                capture.note("已复制最新聊天表情：\(copied.md5.prefix(8))", level: .success)
                notify("同步与解密完成，已复制最新聊天表情（\(copied.timestampText ?? "无时间")）", level: .success)
            } else {
                notify("同步与解密完成，数据已是最新", level: .success)
            }
        }
    }

    /// 同时更新概览页状态与全局提示条。
    private func notify(_ text: String, level: RefreshNotice.Level, copyCommand: String? = nil) {
        refreshNotice = RefreshNotice(text: text, level: level, copyCommand: copyCommand)
    }

    private func saveSyncCommand(_ command: String) {
        savedSyncCommand = command
        defaults.set(command, forKey: Self.savedSyncCommandKey)
    }

    private func clearSavedSyncCommand() {
        guard savedSyncCommand != nil else { return }
        savedSyncCommand = nil
        defaults.removeObject(forKey: Self.savedSyncCommandKey)
    }

    /// 刷新完成后自动把最新的聊天表情复制到剪贴板，省去用户再去 Emoji 页手动复制。
    /// 没有聊天表情、未找到本地缓存密钥或图片无法解码时返回 nil。
    func copyLatestChatEmoji() async -> EmoticonItem? {
        guard let cacheRoot = emoticonCacheRoot else { return nil }
        if emoticonLocalKey == nil {
            resolveEmoticonLocalKey()
            await emoticonKeyTask?.value
        }
        guard let localKey = emoticonLocalKey else { return nil }

        let databases = self.databases
        let emoticonDatabase = self.emoticonDatabase
        let newest: EmoticonItem? = await Task.detached(priority: .userInitiated) {
            var known = Set<String>()
            if let emoticonDatabase, let items = try? EmoticonCatalog.load(from: emoticonDatabase) {
                known = Set(items.map(\.md5))
            }
            let scan = ChatEmoticonCatalog.scan(from: databases, excluding: known)
            return EmoticonItem.sortedNewestFirst(scan.items).first
        }.value

        guard let item = newest,
              let fileURL = await EmojiImageLoader.shared.cachedImageFile(
                  for: item, cacheRoot: cacheRoot, localKey: localKey
              )
        else { return nil }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.writeObjects([fileURL as NSURL]) else { return nil }
        return item
    }

    private static func runLoggedStep(
        _ capture: CaptureService,
        script: URL,
        arguments: [String],
        environment: [String: String]
    ) async -> (code: Int32, output: String) {
        await withCheckedContinuation { continuation in
            let started = capture.runSyncScript(script, arguments: arguments, environment: environment) { code, output in
                continuation.resume(returning: (code, output))
            }
            if !started {
                capture.note("无法启动脚本：\(script.lastPathComponent)", level: .error)
                continuation.resume(returning: (-1, ""))
            }
        }
    }

    /// 目标账号目录：优先沙盒当前登录账号对应的 out/<wxid>/；
    /// 读不到沙盒登录信息（如未授权读容器）时退回当前选中账号。
    private func sandboxSyncTarget(outRoot: URL) -> URL? {
        if let wxid = Self.sandboxLoggedInWxid(),
           let match = accountDirectory(forWxid: wxid, outRoot: outRoot) {
            return match
        }
        if let selected = selectedAccount {
            return outRoot.appendingPathComponent(selected, isDirectory: true)
        }
        return accounts.first?.url
    }

    /// 按 wxid 找 out/<wxid>/：先精确匹配 keys 的 _account，再按目录名前缀
    /// （数据目录可能带 _xxxx 后缀）。
    private func accountDirectory(forWxid wxid: String, outRoot: URL) -> URL? {
        for account in accounts {
            guard let object = Self.keysObject(at: account.url) else { continue }
            if (object["_account"] as? String) == wxid { return account.url }
        }
        for account in accounts where account.name == wxid || account.name.hasPrefix(wxid + "_") {
            return account.url
        }
        return nil
    }

    private static func sandboxDocumentsDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data/Documents", isDirectory: true)
    }

    /// TCC 下目录可能 stat 得到但读不了内容；用真实读取做探测，
    /// 避免同步脚本把 0 个库也当成功。
    private static func sandboxSourceIsReadable(_ docs: URL) -> Bool {
        let fm = FileManager.default
        let root = docs.appendingPathComponent("xwechat_files", isDirectory: true)
        guard let accounts = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return false }
        for account in accounts {
            let db = account.appendingPathComponent("db_storage/emoticon/emoticon.db")
            guard fm.fileExists(atPath: db.path) else { continue }
            return canReadFileHead(db)
        }
        return true
    }

    private static func canReadFileHead(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 16)) != nil
    }

    /// 与 dumper 的 login_intersection_account 同规则：app_data/login 与
    /// xwechat_files/all_users/login 下的 wxid_ 目录交集唯一时，即为当前登录账号。
    static func sandboxLoggedInWxid() -> String? {
        let docs = sandboxDocumentsDirectory()
        let appLogins = wxidDirectories(under: docs.appendingPathComponent("app_data/login", isDirectory: true))
        guard !appLogins.isEmpty else { return nil }
        let mirrorLogins = Set(wxidDirectories(under: docs.appendingPathComponent("xwechat_files/all_users/login", isDirectory: true)))
        let common = appLogins.filter { mirrorLogins.contains($0) }
        return common.count == 1 ? common[0] : nil
    }

    private static func wxidDirectories(under url: URL) -> [String] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return [] }
        return items
            .filter {
                $0.lastPathComponent.hasPrefix("wxid_")
                    && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            .map(\.lastPathComponent)
            .sorted()
    }

    private static func keysObject(at accountDir: URL) -> [String: Any]? {
        let url = accountDir.appendingPathComponent("wechat_db_keys.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }


    /// 抓取先写到 out/.staging-<ts>/，完成后再按登录账号并入 out/<wxid>/。
    func prepareCaptureStaging() -> URL? {
        guard let outRoot else {
            statusMessage = "尚未准备好抓取工具目录"
            return nil
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: outRoot, withIntermediateDirectories: true)
            AccountCatalog.removeStaleStaging(in: outRoot)
            let url = AccountCatalog.stagingDirectory(in: outRoot)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        } catch {
            statusMessage = "无法创建抓取临时目录：\(error.localizedDescription)"
            return nil
        }
    }

    func discardCaptureStaging(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    func finishCapture(staging: URL) {
        let fm = FileManager.default
        guard let outRoot else {
            discardCaptureStaging(staging)
            return
        }

        let keys = staging.appendingPathComponent("wechat_db_keys.json")
        let mirror = staging.appendingPathComponent("xwechat_files", isDirectory: true)
        let account = AccountCatalog.accountName(fromKeysAt: keys)
            ?? AccountCatalog.mirrorAccount(in: mirror)

        guard let account else {
            if fm.fileExists(atPath: keys.path) || fm.fileExists(atPath: mirror.path) {
                statusMessage = "抓取产物无法识别WeChat账号，已保留在 \(staging.lastPathComponent) 供检查"
            } else {
                discardCaptureStaging(staging)
            }
            refreshAccounts()
            return
        }

        let target = outRoot.appendingPathComponent(account, isDirectory: true)
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            for item in AccountCatalog.payloadNames {
                let src = staging.appendingPathComponent(item)
                guard fm.fileExists(atPath: src.path) else { continue }
                AccountCatalog.moveMerging(from: src, to: target.appendingPathComponent(item))
            }
            try? fm.removeItem(at: staging)
        } catch {
            statusMessage = "归档抓取产物失败：\(error.localizedDescription)"
            return
        }
        selectAccount(account)
    }

    /// 解析本地表情缓存密钥（AES key = md5(seed+wxid+"EMOTICON")[:16]），
    /// 首次需要扫描容器找 seed，之后从缓存直接验证。
    func resolveEmoticonLocalKey(force: Bool = false) {
        guard force || emoticonLocalKey == nil else { return }
        guard let account = emoticonAccount, let cacheRoot = emoticonCacheRoot else {
            emoticonKeyStatus = "未找到本机表情缓存目录，预览将使用在线地址"
            emoticonAccessDenied = false
            return
        }
        guard Self.directoryIsReadable(cacheRoot) else {
            emoticonKeyStatus = Self.accessDeniedMessage
            emoticonAccessDenied = true
            return
        }
        let cachedSeed = defaults.string(forKey: Self.emoticonSeedKey(account))
        let mirrorRoot = dataRoot
        emoticonKeyStatus = nil
        emoticonAccessDenied = false
        emoticonKeyTask?.cancel()
        emoticonKeyTask = Task.detached(priority: .userInitiated) { [weak self] in
            let resolved = EmoticonKeyResolver.resolve(
                cacheRoot: cacheRoot,
                account: account,
                cachedSeed: cachedSeed,
                dataRoot: mirrorRoot
            )
            await MainActor.run {
                guard let self, !Task.isCancelled else { return }
                if let resolved {
                    self.emoticonSeed = resolved.seed
                    self.emoticonLocalKey = resolved.key
                    self.emoticonKeyStatus = nil
                    self.emoticonAccessDenied = false
                    self.defaults.set(resolved.seed, forKey: Self.emoticonSeedKey(account))
                } else if !Self.directoryIsReadable(cacheRoot) {
                    self.emoticonKeyStatus = Self.accessDeniedMessage
                    self.emoticonAccessDenied = true
                } else {
                    self.emoticonKeyStatus = "本地表情缓存解密失败，预览将回退到在线地址"
                    self.emoticonAccessDenied = false
                }
            }
        }
    }

    static let accessDeniedMessage = "无法读取WeChat表情缓存。请退出WeChat后重新执行一次“一键抓取”，抓取会同时镜像表情缓存；或为 App 授予“完全磁盘访问权限”后点“重试”。"

    private static func directoryIsReadable(_ url: URL) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil
    }

    private static func emoticonSeedKey(_ account: String) -> String {
        "emoticonSeed.\(account)"
    }

    func loadTables(for database: DatabaseEntry) {
        guard tablesByDB[database.id] == nil else { return }
        let path = database.url.path
        let id = database.id
        Task.detached(priority: .userInitiated) {
            let tables: [TableInfo]
            do {
                let db = try SQLiteDatabase(path: path)
                tables = try db.tables()
            } catch {
                tables = []
            }
            await MainActor.run {
                WorkspaceModel.shared.tablesByDB[id] = tables
            }
        }
    }
}
