import Foundation
import CommonCrypto

struct EmoticonLocalKey: Sendable {
    let seed: String
    let wxid: String
    let key: Data

    var keyHex: String {
        key.map { String(format: "%02x", $0) }.joined()
    }
}

/// WeChat 4.x 把表情缓存（Persist/PersistStore/Thumb/ThumbStore）用同一把密钥加密：
/// AES-128-CBC + PKCS7，key = IV = md5("{seed}{wxid}EMOTICON")[:16]。
/// seed 是账号级十进制常量，只存在于日志/统计文件名与内容里，因此需要本地扫描并校验。
enum EmoticonKeyResolver {
    private static let seedRange = 8...12

    static func resolve(
        cacheRoot: URL,
        account: String,
        cachedSeed: String? = nil,
        dataRoot: URL? = nil
    ) -> EmoticonLocalKey? {
        let samples = validationSamples(cacheRoot: cacheRoot)
        guard !samples.isEmpty else { return nil }
        let wxids = wxidCandidates(account)

        if let cachedSeed, let key = validate(seed: cachedSeed, wxids: wxids, samples: samples) {
            return key
        }

        for seed in fastSeedCandidates(cacheRoot: cacheRoot, dataRoot: dataRoot) {
            if let key = validate(seed: seed, wxids: wxids, samples: samples) {
                return key
            }
        }

        if let seed = scannedSeed(cacheRoot: cacheRoot, dataRoot: dataRoot, isValid: { seed in
            validate(seed: seed, wxids: wxids, samples: samples) != nil
        }), let key = validate(seed: seed, wxids: wxids, samples: samples) {
            return key
        }
        return nil
    }

    static func deriveKey(seed: String, wxid: String) -> Data {
        let digest = md5(Array("\(seed)\(wxid)EMOTICON".utf8))
        return digest.subdata(in: 0..<kCCKeySizeAES128)
    }

    static func md5Hex(_ value: String) -> String {
        md5(Array(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func wxidCandidates(_ account: String) -> [String] {
        var out = [account]
        let stripped = account.replacingOccurrences(
            of: "_[0-9a-fA-F]{4}$",
            with: "",
            options: .regularExpression
        )
        if stripped != account, !stripped.isEmpty {
            out.append(stripped)
        }
        return out
    }

    private static func validate(seed: String, wxids: [String], samples: [Data]) -> EmoticonLocalKey? {
        for wxid in wxids {
            let key = deriveKey(seed: seed, wxid: wxid)
            for sample in samples {
                if let plain = decryptPrefix(sample, key: key), ImageBytes.detectAtStart(plain) != nil {
                    return EmoticonLocalKey(seed: seed, wxid: wxid, key: key)
                }
            }
        }
        return nil
    }

    private static func decryptPrefix(_ cipher: Data, key: Data) -> Data? {
        let prefix = cipher.prefix(kCCBlockSizeAES128)
        guard prefix.count == kCCBlockSizeAES128 else { return nil }
        var output = Data(count: kCCBlockSizeAES128)
        var outputLength = 0
        let status = output.withUnsafeMutableBytes { outBuffer in
            prefix.withUnsafeBytes { inBuffer in
                key.withUnsafeBytes { keyBuffer in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(0),
                        keyBuffer.baseAddress, key.count,
                        keyBuffer.baseAddress,
                        inBuffer.baseAddress, prefix.count,
                        outBuffer.baseAddress, outBuffer.count,
                        &outputLength
                    )
                }
            }
        }
        guard status == kCCSuccess, outputLength > 0 else { return nil }
        return output.prefix(outputLength)
    }

    /// 取多个缓存文件的首块做校验，避免单个文件损坏或写入中导致整个解析失败。
    private static func validationSamples(cacheRoot: URL) -> [Data] {
        var samples: [Data] = []
        let limit = 8
        for sub in ["Thumb", "ThumbStore", "PersistStore", "Persist"] {
            let dir = cacheRoot.appendingPathComponent(sub, isDirectory: true)
            guard let enumerator = FileManager.default.enumerator(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let url as URL in enumerator {
                if samples.count >= limit { return samples }
                guard looksLikeCacheFile(url.lastPathComponent),
                      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true,
                      let size = values.fileSize, size >= 32, size % kCCBlockSizeAES128 == 0,
                      let handle = try? FileHandle(forReadingFrom: url),
                      let data = try? handle.read(upToCount: kCCBlockSizeAES128)
                else { continue }
                try? handle.close()
                guard data.count == kCCBlockSizeAES128, ImageBytes.detectAtStart(data) == nil else { continue }
                samples.append(data)
            }
        }
        return samples
    }

    private static func looksLikeCacheFile(_ name: String) -> Bool {
        let base = name.hasSuffix(".thumb") ? String(name.dropLast(6)) : name
        return base.count == 32 && base.allSatisfy(\.isHexDigit)
    }

    /// kvcomm 下的统计文件名形如 key_1924210209_...，是最快的候选来源。
    /// 同时查镜像副本（无需完全磁盘访问权限）和WeChat容器原始位置。
    private static func fastSeedCandidates(cacheRoot: URL, dataRoot: URL?) -> [String] {
        var seeds: [String] = []
        var seen = Set<String>()
        for kvcomm in kvcommDirectories(cacheRoot: cacheRoot, dataRoot: dataRoot) {
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: kvcomm,
                includingPropertiesForKeys: [.isRegularFileKey]
            ) else { continue }
            for entry in entries {
                for component in entry.lastPathComponent.split(separator: "_") {
                    let text = String(component)
                    if isSeed(text), seen.insert(text).inserted {
                        seeds.append(text)
                    }
                }
            }
        }
        return seeds
    }

    private static func kvcommDirectories(cacheRoot: URL, dataRoot: URL?) -> [URL] {
        var dirs: [URL] = []
        if let dataDir = containerDataDir(from: cacheRoot) {
            dirs.append(dataDir.appendingPathComponent("Documents/app_data/net/kvcomm", isDirectory: true))
        }
        if let dataRoot {
            // Capture mirrors kvcomm inside xwechat_files so run-all.sh recycles it
            // together with the DB copies; keep the legacy location as a fallback.
            dirs.append(dataRoot.appendingPathComponent("xwechat_files/.app_data/net/kvcomm", isDirectory: true))
            dirs.append(dataRoot.appendingPathComponent("app_data/net/kvcomm", isDirectory: true))
        }
        return dirs.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// 兜底：扫描WeChat容器内的文件内容（跳过超大文件），提取 8–12 位数字候选。
    /// 每发现新候选立即校验，命中即停止，避免扫完整个容器。
    private static func scannedSeed(
        cacheRoot: URL,
        dataRoot: URL?,
        isValid: (String) -> Bool
    ) -> String? {
        var roots: [URL] = []
        if let dataDir = containerDataDir(from: cacheRoot) { roots.append(dataDir) }
        if let dataRoot { roots.append(dataRoot) }
        for root in roots {
            if let seed = scanSeeds(at: root, isValid: isValid) { return seed }
        }
        return nil
    }

    private static func scanSeeds(at dataDir: URL, isValid: (String) -> Bool) -> String? {
        var seen = Set<String>()
        var visited = 0
        let limit = 4096
        let maxFileSize = 32 * 1024 * 1024

        guard let enumerator = FileManager.default.enumerator(
            at: dataDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return nil }

        for case let url as URL in enumerator {
            if visited >= limit { break }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize,
                  size > 0, size <= maxFileSize
            else { continue }
            visited += 1
            guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { continue }
            var found = Set<String>()
            collectSeeds(from: data, into: &found)
            for seed in found.subtracting(seen) where isValid(seed) {
                return seed
            }
            seen.formUnion(found)
        }
        return nil
    }

    private static func collectSeeds(from data: Data, into seeds: inout Set<String>) {
        let bytes = [UInt8](data)
        var index = 0
        while index < bytes.count {
            guard isASCIIDigit(bytes[index]) else {
                index += 1
                continue
            }
            var end = index + 1
            while end < bytes.count, isASCIIDigit(bytes[end]) {
                end += 1
            }
            let length = end - index
            if seedRange.contains(length) {
                seeds.insert(String(decoding: bytes[index..<end], as: UTF8.self))
            }
            index = end
        }
    }

    private static func isSeed(_ text: String) -> Bool {
        seedRange.contains(text.count) && text.allSatisfy(\.isASCII) && text.allSatisfy(\.isNumber)
    }

    private static func isASCIIDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }

    private static func containerDataDir(from cacheRoot: URL) -> URL? {
        var url = cacheRoot
        for _ in 0..<5 {
            url.deleteLastPathComponent()
        }
        let documents = url.appendingPathComponent("Documents", isDirectory: true)
        return FileManager.default.fileExists(atPath: documents.path) ? url : nil
    }

    private static func md5(_ bytes: [UInt8]) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        CC_MD5(bytes, CC_LONG(bytes.count), &digest)
        return Data(digest)
    }
}
