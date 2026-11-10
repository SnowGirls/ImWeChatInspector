import Foundation

/// 把打包进 App Resources 的抓取流水线（sh 脚本 + 预编译 dylib）
/// 安装到可写的 Application Support，再交给 run-all.sh 使用。
/// 直接运行副本会被代码签名/TCC 限制，且运行时要写 build/、runtime/、out/。
enum PipelineInstaller {
    static let folderName = "WeChatSqlcipherKeyDumper"
    private static let supportFolderName = "ImWeChatInspector"

    static var bundledRoot: URL? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        let root = resources.appendingPathComponent(folderName, isDirectory: true)
        guard FileManager.default.fileExists(
            atPath: root.appendingPathComponent("scripts/run-all.sh").path
        ) else { return nil }
        return root
    }

    static var workingRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(supportFolderName, isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
    }

    /// 抓取产物目录。与流水线分开，升级脚本/二进制时不会覆盖已抓取的数据。
    static var dataRoot: URL {
        workingRoot.deletingLastPathComponent().appendingPathComponent("out", isDirectory: true)
    }

    /// 返回可用的流水线目录；内置资源不存在时返回 nil（此时仍可浏览已有数据）。
    static func installIfNeeded() -> URL? {
        migrateLegacySupportIfNeeded()
        guard let bundled = bundledRoot else { return nil }
        return install(from: bundled)
    }

    /// 旧版本的数据在 Application Support/WXDataBrowser；改名后一次性搬过来，避免丢已抓取的库。
    private static func migrateLegacySupportIfNeeded() {
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let legacy = support.appendingPathComponent("WXDataBrowser", isDirectory: true)
        let current = support.appendingPathComponent(supportFolderName, isDirectory: true)
        guard fm.fileExists(atPath: legacy.path), !fm.fileExists(atPath: current.path) else { return }
        try? fm.moveItem(at: legacy, to: current)
    }

    static func install(from bundled: URL) -> URL? {
        let fm = FileManager.default
        let dest = workingRoot
        let marker = dest.appendingPathComponent(".pipeline-version")
        let bundledVersion = (try? String(contentsOf: bundled.appendingPathComponent(".pipeline-version"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "dev"
        let installedVersion = (try? String(contentsOf: marker, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if bundledVersion == installedVersion,
           fm.fileExists(atPath: dest.appendingPathComponent("scripts/run-all.sh").path) {
            return dest
        }

        do {
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
            for sub in ["scripts", "build"] {
                let target = dest.appendingPathComponent(sub, isDirectory: true)
                try? fm.removeItem(at: target)
                try fm.copyItem(at: bundled.appendingPathComponent(sub, isDirectory: true), to: target)
            }
            try bundledVersion.write(to: marker, atomically: true, encoding: .utf8)
            return dest
        } catch {
            return nil
        }
    }
}
