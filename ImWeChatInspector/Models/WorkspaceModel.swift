import Foundation

@MainActor
final class WorkspaceModel: ObservableObject {
    static let shared = WorkspaceModel()

    private static let selectedAccountKey = "selectedAccount"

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
    @Published var emoticonLocalKey: Data?
    @Published var emoticonSeed: String?
    @Published var emoticonKeyStatus: String?
    @Published var emoticonAccessDenied = false

    private let defaults = UserDefaults.standard
    private var didBootstrap = false
    private var emoticonKeyTask: Task<Void, Never>?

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

    func rescan() {
        refreshAccounts()
        guard let dataRoot else {
            databases = []
            keysInfo = nil
            statusMessage = accounts.isEmpty
                ? "尚未抓取数据：请先在“一键抓取”里导出当前WeChat账号"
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
        guard !sandboxSyncing else { return }
        Task { await performSandboxSync() }
    }

    private func performSandboxSync() async {
        // 先刷新账号列表，保证按沙盒登录账号匹配目录时拿到的是最新列表。
        refreshAccounts()

        guard let outRoot, let repoRoot, !accounts.isEmpty else {
            rescan()
            return
        }
        let scripts = repoRoot.appendingPathComponent("scripts", isDirectory: true)
        guard FileManager.default.fileExists(atPath: scripts.appendingPathComponent("just-sync-sandbox.sh").path) else {
            rescan()   // 旧版流水线没有同步脚本，退回纯刷新
            return
        }

        let docs = Self.sandboxDocumentsDirectory()
        guard let target = sandboxSyncTarget(outRoot: outRoot) else {
            statusMessage = "沙盒登录的账号尚未抓取过：请先在「一键抓取」里导出该账号，再同步"
            rescan()
            return
        }

        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

        sandboxSyncing = true
        defer { sandboxSyncing = false }

        statusMessage = "正在从沙盒同步 \(target.lastPathComponent) 的数据…"
        let sync = await Self.runScript(
            scripts.appendingPathComponent("just-sync-sandbox.sh"),
            arguments: ["--src", docs.path, "--out", target.path],
            environment: environment
        )
        guard sync.exitCode == 0 else {
            statusMessage = "沙盒同步失败：" + Self.outputTail(sync.output)
            rescan()
            return
        }

        statusMessage = "同步完成，正在解密数据库…"
        let decrypt = await Self.runScript(
            scripts.appendingPathComponent("decrypt-dbs.sh"),
            arguments: ["--out", target.path],
            environment: environment
        )
        if decrypt.exitCode != 0 {
            statusMessage = "解密失败：" + Self.outputTail(decrypt.output)
        }
        rescan()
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

    private static func runScript(
        _ url: URL,
        arguments: [String],
        environment: [String: String]
    ) async -> (output: String, exitCode: Int32) {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [url.path] + arguments
            process.environment = environment
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
            } catch {
                return ("脚本启动失败：\(error.localizedDescription)", -1)
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (String(data: data, encoding: .utf8) ?? "", process.terminationStatus)
        }.value
    }

    private static func outputTail(_ output: String, maxLines: Int = 4) -> String {
        output
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.isEmpty }
            .suffix(maxLines)
            .joined(separator: "；")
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
