import Foundation

enum SelfTest {
    static func run() -> Int32 {
        var failures = 0
        func check(_ condition: Bool, _ label: String, _ detail: String = "") {
            print((condition ? "PASS  " : "FAIL  ") + label + (detail.isEmpty ? "" : "  — " + detail))
            if !condition { failures += 1 }
        }

        guard let repoRoot = PipelineInstaller.installIfNeeded() else {
            print("FAIL  无法安装内置 WeChatSqlcipherKeyDumper 流水线")
            return 1
        }
        let outRoot = PipelineInstaller.dataRoot
        let accounts = AccountCatalog.prepareWorkspace(root: outRoot, defaults: .standard)
        print("repo      : \(repoRoot.path)")
        print("outRoot   : \(outRoot.path)")
        print("accounts  : \(accounts.map(\.name).joined(separator: ", "))")

        let savedSelection = UserDefaults.standard.string(forKey: "selectedAccount")
        guard let account = accounts.first(where: { $0.name == savedSelection }) ?? accounts.first else {
            print("FAIL  未找到账号目录（先运行 App 执行一次一键抓取）")
            return 1
        }
        let dataRoot = account.url
        print("account   : \(account.name)")

        let bundledPipeline = PipelineInstaller.bundledRoot
        let installedPipeline = bundledPipeline.flatMap { PipelineInstaller.install(from: $0) }
        check(
            installedPipeline.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("scripts/run-all.sh").path) } == true,
            "内置抓取流水线安装",
            installedPipeline?.path ?? (bundledPipeline == nil ? "未打包" : "安装失败")
        )

        let keys = KeysInfo.load(dataRoot: dataRoot)
        check(keys != nil, "密钥文件可读", keys.map { "\($0.keyCount) keys, account=\($0.account)" } ?? "")
        check((keys?.keyCount ?? 0) > 0, "密钥数量 > 0")

        let databases = CatalogScanner.scan(dataRoot: dataRoot)
        check(!databases.isEmpty, "扫描到解密库", "\(databases.count) 个")

        if let messageEntry = databases.first(where: { $0.relativePath.hasSuffix("message/message_0_decrypted.db") }) {
            do {
                let db = try SQLiteDatabase(path: messageEntry.url.path)
                let tables = try db.tables()
                check(!tables.isEmpty, "message_0 表列表", "\(tables.count) 个表/视图")
                if let msgTable = tables.first(where: { $0.name.hasPrefix("Msg_") }) {
                    let columns = try db.columns(of: msgTable.name)
                    check(!columns.isEmpty, "\(msgTable.name) 列信息", "\(columns.count) 列")
                    let rows = try db.fetchPage(table: msgTable.name, columns: columns, filter: "", offset: 0, limit: 3)
                    check(!rows.isEmpty, "\(msgTable.name) 取前 3 行", "\(rows.count) 行")
                    let total = db.countRows(table: msgTable.name, columns: columns, filter: "")
                    check(total != nil, "行数统计", total.map(String.init) ?? "nil")

                    let csvURL = repoRoot.appendingPathComponent("build/selftest.csv")
                    try? FileManager.default.createDirectory(
                        at: repoRoot.appendingPathComponent("build"),
                        withIntermediateDirectories: true
                    )
                    let exported = try db.exportCSV(table: msgTable.name, columns: columns, filter: "", to: csvURL)
                    let size = (try? FileManager.default.attributesOfItem(atPath: csvURL.path)[.size] as? Int) ?? 0
                    check(exported > 0 && size > 0, "CSV 导出", "\(exported) 行, \(size) 字节")
                    try? FileManager.default.removeItem(at: csvURL)
                } else {
                    check(false, "message_0 存在 Msg_ 表")
                }
            } catch {
                check(false, "message_0 查询", error.localizedDescription)
            }
        } else {
            check(false, "找到 message_0_decrypted.db")
        }

        if let emoticonEntry = CatalogScanner.emoticonDatabase(in: databases) {
            do {
                let emoticons = try EmoticonCatalog.load(from: emoticonEntry)
                check(emoticons.count > 0, "表情目录", "\(emoticons.count) 项")
                let mine = emoticons.filter { $0.packageID == nil }
                check(!mine.isEmpty, "我的表情", "\(mine.count) 项")

                let cacheRoot = detectEmoticonCacheRoot(account: keys?.account, dataRoot: dataRoot)
                if let cacheRoot, let account = keys?.account,
                   let localKey = EmoticonKeyResolver.resolve(
                       cacheRoot: cacheRoot, account: account, dataRoot: dataRoot
                   ) {
                    check(true, "本地表情密钥", "seed=\(localKey.seed) key=\(localKey.keyHex.prefix(8))…")

                    let packItem = emoticons.first { $0.packageCacheID != nil && ($0.thumbSize ?? 0) > 0 }
                    let favoriteItem = emoticons.first { $0.packageID == nil }
                    let semaphore = DispatchSemaphore(value: 0)
                    var packBytes = 0
                    var favoriteBytes = 0
                    Task {
                        if let packItem {
                            let data = await EmojiImageLoader.shared.thumbnailData(
                                for: packItem, cacheRoot: cacheRoot, localKey: localKey.key
                            )
                            packBytes = data?.count ?? 0
                        }
                        if let favoriteItem {
                            let data = await EmojiImageLoader.shared.fullData(
                                for: favoriteItem, cacheRoot: cacheRoot, localKey: localKey.key
                            )
                            favoriteBytes = data?.count ?? 0
                        }
                        semaphore.signal()
                    }
                    _ = semaphore.wait(timeout: .now() + 30)
                    check(packBytes > 0, "本地表情包预览解密", "\(packBytes) 字节")
                    check(favoriteBytes > 0, "我的表情本地解密", "\(favoriteBytes) 字节")
                } else {
                    check(false, "本地表情密钥", "未能从WeChat容器解析出 seed")
                }

                if let remoteItem = emoticons.first(where: { !$0.urls.isEmpty }) {
                    let semaphore = DispatchSemaphore(value: 0)
                    var remoteBytes = 0
                    Task {
                        let data = await EmojiImageLoader.shared.thumbnailData(
                            for: remoteItem, cacheRoot: nil, localKey: nil
                        )
                        remoteBytes = data?.count ?? 0
                        semaphore.signal()
                    }
                    _ = semaphore.wait(timeout: .now() + 25)
                    check(remoteBytes > 0, "远端预览下载", "\(remoteItem.md5.prefix(8)) \(remoteBytes) 字节")
                }
            } catch {
                check(false, "表情目录读取", error.localizedDescription)
            }
        } else {
            check(false, "找到 emoticon_decrypted.db")
        }

        let chatScan = ChatEmoticonCatalog.scan(from: databases, excluding: [])
        let chatEmojis = EmoticonItem.sortedNewestFirst(chatScan.items)
        check(Zstd.isAvailable, "libzstd 可用", Zstd.loadedPath ?? "未找到 libzstd，聊天表情无法解压")
        check(true, "聊天表情扫描", "\(chatEmojis.count) 项")
        if let chatItem = chatEmojis.first {
            let stamp = chatItem.timestampText ?? "无时间"
            check(chatItem.timestamp != nil, "聊天表情时间", "\(chatItem.md5.prefix(8)) \(stamp)")
        }
        if let chatItem = chatEmojis.first,
           let cacheRoot = detectEmoticonCacheRoot(account: keys?.account, dataRoot: dataRoot),
           let account = keys?.account,
           let localKey = EmoticonKeyResolver.resolve(
               cacheRoot: cacheRoot, account: account, dataRoot: dataRoot
           ) {
            let semaphore = DispatchSemaphore(value: 0)
            var chatBytes = 0
            Task {
                let data = await EmojiImageLoader.shared.thumbnailData(
                    for: chatItem, cacheRoot: cacheRoot, localKey: localKey.key
                )
                chatBytes = data?.count ?? 0
                semaphore.signal()
            }
            _ = semaphore.wait(timeout: .now() + 30)
            check(chatBytes > 0, "聊天表情缩略图解密", "\(chatItem.md5.prefix(8)) \(chatBytes) 字节")
        }

        print(failures == 0 ? "\nSELFTEST OK" : "\nSELFTEST FAILED (\(failures))")
        return failures == 0 ? 0 : 1
    }

    private static func detectEmoticonCacheRoot(account: String?, dataRoot: URL) -> URL? {
        if let account, !account.isEmpty {
            let mirror = dataRoot.appendingPathComponent("xwechat_files/\(account)/business/emoticon", isDirectory: true)
            if FileManager.default.fileExists(atPath: mirror.path) { return mirror }
        }
        let legacy = dataRoot.appendingPathComponent("xwechat_files/business/emoticon", isDirectory: true)
        if FileManager.default.fileExists(atPath: legacy.path) { return legacy }
        guard let account, !account.isEmpty else { return nil }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files", isDirectory: true)
            .appendingPathComponent(account, isDirectory: true)
            .appendingPathComponent("business/emoticon", isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}
