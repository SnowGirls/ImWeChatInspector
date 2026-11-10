import Foundation
import AppKit
import CommonCrypto

enum ImageBytes {
    static func detectAtStart(_ data: Data) -> String? {
        guard data.count >= 4 else { return nil }
        let head = [UInt8](data.prefix(12))
        if Array(head[0..<4]) == Array("wxgf".utf8) { return "wxgf" }
        guard data.count >= 12 else { return nil }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "png" }
        if head.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if head.starts(with: Array("GIF87a".utf8)) || head.starts(with: Array("GIF89a".utf8)) { return "gif" }
        if head.starts(with: Array("RIFF".utf8)), Array(head[8..<12]) == Array("WEBP".utf8) { return "webp" }
        return nil
    }

    /// wxgf 是WeChat自有的 HEVC 容器，NSImage 无法直接渲染，只用于导出。
    static func isRenderable(_ data: Data) -> Bool {
        guard let format = detectAtStart(data) else { return false }
        return format != "wxgf"
    }

    /// 在任意容器的字节流里寻找内嵌图片（WeChat本地表情缓存常见做法）。
    static func locateEmbedded(in data: Data) -> (data: Data, ext: String)? {
        let bytes = [UInt8](data)
        let count = bytes.count
        var index = 0

        while index < count {
            if index + 8 <= count, Array(bytes[index..<index + 8]) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
                var pos = index + 8
                while pos + 8 <= count {
                    let length = Int(bytes[pos]) << 24 | Int(bytes[pos + 1]) << 16 | Int(bytes[pos + 2]) << 8 | Int(bytes[pos + 3])
                    let type = Array(bytes[pos + 4..<pos + 8])
                    let next = pos + 12 + length
                    guard next <= count else { break }
                    pos = next
                    if type == Array("IEND".utf8) {
                        return (data.subdata(in: index..<pos), "png")
                    }
                }
            }

            if index + 3 <= count, bytes[index] == 0xFF, bytes[index + 1] == 0xD8, bytes[index + 2] == 0xFF {
                var pos = index + 2
                while pos + 1 < count {
                    if bytes[pos] == 0xFF, bytes[pos + 1] == 0xD9 {
                        return (data.subdata(in: index..<(pos + 2)), "jpg")
                    }
                    pos += 1
                }
            }

            if index + 6 <= count {
                let head = Array(bytes[index..<index + 6])
                if head == Array("GIF87a".utf8) || head == Array("GIF89a".utf8) {
                    var pos = index + 6
                    while pos < count {
                        if bytes[pos] == 0x3B {
                            return (data.subdata(in: index..<(pos + 1)), "gif")
                        }
                        pos += 1
                    }
                }
            }

            if index + 12 <= count {
                let riff = Array(bytes[index..<index + 4])
                let webp = Array(bytes[index + 8..<index + 12])
                if riff == Array("RIFF".utf8), webp == Array("WEBP".utf8) {
                    let size = Int(bytes[index + 4]) | Int(bytes[index + 5]) << 8 | Int(bytes[index + 6]) << 16 | Int(bytes[index + 7]) << 24
                    let end = index + 8 + size
                    if end <= count {
                        return (data.subdata(in: index..<end), "webp")
                    }
                }
            }

            index += 1
        }
        return nil
    }
}

extension Data {
    init?(hexString: String) {
        let trimmed = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(trimmed.count / 2)
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let next = trimmed.index(index, offsetBy: 2)
            guard let byte = UInt8(trimmed[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}

enum EmojiDecrypt {
    /// WeChat表情文件：AES-128-CBC，key = IV，本地缓存为 PKCS7 填充。
    static func aes128CBC(data: Data, key: Data, pkcs7: Bool) -> Data? {
        guard key.count == kCCKeySizeAES128, !data.isEmpty else { return nil }
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var outputLength = 0

        let status: CCCryptorStatus = output.withUnsafeMutableBytes { outBuffer in
            data.withUnsafeBytes { inBuffer in
                key.withUnsafeBytes { keyBuffer in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(pkcs7 ? kCCOptionPKCS7Padding : 0),
                        keyBuffer.baseAddress, key.count,
                        keyBuffer.baseAddress,
                        inBuffer.baseAddress, data.count,
                        outBuffer.baseAddress, outBuffer.count,
                        &outputLength
                    )
                }
            }
        }

        guard status == kCCSuccess, outputLength > 0 else { return nil }
        return output.prefix(outputLength)
    }

    /// 先按 PKCS7 解，失败再按无填充解（远端老格式没有填充）。
    static func decryptImage(data: Data, key: Data) -> Data? {
        if let plain = aes128CBC(data: data, key: key, pkcs7: true), ImageBytes.detectAtStart(plain) != nil {
            return plain
        }
        if let plain = aes128CBC(data: data, key: key, pkcs7: false), ImageBytes.detectAtStart(plain) != nil {
            return plain
        }
        return aes128CBC(data: data, key: key, pkcs7: true)
    }

    static func aes128CBC(data: Data, keyHex: String) -> Data? {
        guard let key = Data(hexString: keyHex) else { return nil }
        return aes128CBC(data: data, key: key, pkcs7: false)
    }
}

actor EmojiImageLoader {
    static let shared = EmojiImageLoader()

    private var cache: [String: Data] = [:]
    private var packCache: [String: Data] = [:]
    private var inflight: [String: Task<Data?, Never>] = [:]
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 20
        configuration.httpAdditionalHeaders = ["User-Agent": "WeChat/4.0 (iPhone; iOS 17.0)"]
        session = URLSession(configuration: configuration)
    }

    func thumbnailData(for item: EmoticonItem, cacheRoot: URL?, localKey: Data?) async -> Data? {
        await load(item: item, cacheRoot: cacheRoot, localKey: localKey, preferThumb: true)
    }

    func fullData(for item: EmoticonItem, cacheRoot: URL?, localKey: Data?) async -> Data? {
        await load(item: item, cacheRoot: cacheRoot, localKey: localKey, preferThumb: false)
    }

    /// 只读本地缓存的可渲染预览，不访问网络，用于列表先出图。
    func localPreviewData(for item: EmoticonItem, cacheRoot: URL?, localKey: Data?) -> Data? {
        if let full = localData(item: item, cacheRoot: cacheRoot, localKey: localKey, preferThumb: false),
           ImageBytes.isRenderable(full) {
            return full
        }
        if let thumb = localData(item: item, cacheRoot: cacheRoot, localKey: localKey, preferThumb: true),
           ImageBytes.isRenderable(thumb) {
            return thumb
        }
        return nil
    }

    /// 与 export-wechat-emoji 对齐：列表预览优先远端原图（保留动态 GIF），
    /// 本地缓存只作兜底；wxgf 等不可渲染的响应会被忽略。
    func remoteData(for item: EmoticonItem) async -> Data? {
        guard let firstURL = item.urls.first else { return nil }
        let key = item.id + ":r:" + firstURL
        if let cached = cache[key] { return cached }
        if let task = inflight[key] { return await task.value }

        let task = Task<Data?, Never> {
            for urlString in item.urls {
                guard let bytes = await self.fetch(urlString) else { continue }
                if let resolved = Self.resolveRemote(bytes, aesKey: item.aesKey),
                   ImageBytes.isRenderable(resolved) {
                    return resolved
                }
            }
            return nil
        }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
        if let result { cache[key] = result }
        return result
    }

    private func load(item: EmoticonItem, cacheRoot: URL?, localKey: Data?, preferThumb: Bool) async -> Data? {
        let key = item.id + (preferThumb ? ":t" : ":f")
            + (localKey.map { ":" + $0.base64EncodedString() } ?? "")
        if let cached = cache[key] { return cached }
        if let task = inflight[key] { return await task.value }

        let task = Task<Data?, Never> { [cacheRoot] in
            if let local = await self.localData(item: item, cacheRoot: cacheRoot, localKey: localKey, preferThumb: preferThumb) {
                return local
            }
            for urlString in item.urls {
                guard let bytes = await self.fetch(urlString) else { continue }
                if let resolved = Self.resolveRemote(bytes, aesKey: item.aesKey) {
                    return resolved
                }
            }
            return nil
        }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
        if let result { cache[key] = result }
        return result
    }

    private func localData(item: EmoticonItem, cacheRoot: URL?, localKey: Data?, preferThumb: Bool) -> Data? {
        guard let cacheRoot, let localKey else { return nil }

        if preferThumb {
            if let data = Self.individualFile(md5: item.md5, folder: "Thumb", suffix: ".thumb", cacheRoot: cacheRoot, key: localKey),
               ImageBytes.isRenderable(data) {
                return data
            }
            if let slice = packSlice(folder: "ThumbStore", cacheID: item.packageCacheID, cacheRoot: cacheRoot, key: localKey,
                                     offset: item.thumbOffset, size: item.thumbSize),
               ImageBytes.isRenderable(slice) {
                return slice
            }
            if let data = Self.individualFile(md5: item.md5, folder: "Persist", suffix: "", cacheRoot: cacheRoot, key: localKey),
               ImageBytes.isRenderable(data) {
                return data
            }
            return nil
        }

        if let slice = packSlice(folder: "PersistStore", cacheID: item.packageCacheID, cacheRoot: cacheRoot, key: localKey,
                                 offset: item.fileOffset, size: item.fileSize) {
            return slice
        }
        if let data = Self.individualFile(md5: item.md5, folder: "Persist", suffix: "", cacheRoot: cacheRoot, key: localKey) {
            return data
        }
        if let slice = packSlice(folder: "ThumbStore", cacheID: item.packageCacheID, cacheRoot: cacheRoot, key: localKey,
                                 offset: item.thumbOffset, size: item.thumbSize) {
            return slice
        }
        return Self.individualFile(md5: item.md5, folder: "Thumb", suffix: ".thumb", cacheRoot: cacheRoot, key: localKey)
    }

    private func packSlice(folder: String, cacheID: String?, cacheRoot: URL, key: Data, offset: Int?, size: Int?) -> Data? {
        guard let cacheID, cacheID.count >= 2,
              let offset, let size, offset >= 0, size > 0
        else { return nil }
        let shard = String(cacheID.prefix(2))
        let url = cacheRoot.appendingPathComponent("\(folder)/\(shard)/\(cacheID)")

        let pack: Data
        if let cached = packCache[url.path] {
            pack = cached
        } else {
            guard let raw = try? Data(contentsOf: url),
                  let plain = EmojiDecrypt.aes128CBC(data: raw, key: key, pkcs7: true)
            else { return nil }
            packCache[url.path] = plain
            pack = plain
        }

        guard offset + size <= pack.count else { return nil }
        return pack.subdata(in: offset..<(offset + size))
    }

    private static func individualFile(md5: String, folder: String, suffix: String, cacheRoot: URL, key: Data) -> Data? {
        guard md5.count >= 2 else { return nil }
        let shard = String(md5.prefix(2))
        let url = cacheRoot.appendingPathComponent("\(folder)/\(shard)/\(md5)\(suffix)")
        guard let raw = try? Data(contentsOf: url) else { return nil }
        return EmojiDecrypt.decryptImage(data: raw, key: key)
    }

    private static func resolveRemote(_ bytes: Data, aesKey: String?) -> Data? {
        if ImageBytes.detectAtStart(bytes) != nil { return bytes }
        if let aesKey, let key = Data(hexString: aesKey), key.count == kCCKeySizeAES128 {
            if let plain = EmojiDecrypt.decryptImage(data: bytes, key: key),
               ImageBytes.detectAtStart(plain) != nil {
                return plain
            }
        }
        if let embedded = ImageBytes.locateEmbedded(in: bytes) {
            return embedded.data
        }
        return nil
    }

    private func fetch(_ urlString: String) async -> Data? {
        guard let url = URL(string: urlString) else { return nil }
        do {
            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    /// 与 export-wechat-emoji 对齐：复制时优先拿远端原图（保留动画），再落成缓存文件，
    /// 以 file URL 写入粘贴板（WeChat 聊天窗口只接受文件 URL）。
    func cachedImageFile(for item: EmoticonItem, cacheRoot: URL?, localKey: Data?) async -> URL? {
        var data = await remoteData(for: item)
        if data == nil {
            let full = await fullData(for: item, cacheRoot: cacheRoot, localKey: localKey)
            data = full.flatMap { ImageBytes.isRenderable($0) ? $0 : nil }
        }
        if data == nil {
            data = await thumbnailData(for: item, cacheRoot: cacheRoot, localKey: localKey)
        }
        guard let data, let format = ImageBytes.detectAtStart(data), format != "wxgf" else { return nil }

        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ImWeChatInspector/emoji-files", isDirectory: true)
        let target = folder.appendingPathComponent("\(item.md5).\(format)")
        if FileManager.default.fileExists(atPath: target.path) {
            return target
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
            return target
        } catch {
            return nil
        }
    }

    /// 与 export-wechat-emoji 对齐：导出只落地 gif/png/jpg/webp，
    /// 优先远端原图（保留动态 GIF），失败再退回本地可渲染缓存，绝不导出 wxgf。
    func exportableData(
        for item: EmoticonItem,
        cacheRoot: URL?,
        localKey: Data?
    ) async -> (data: Data, ext: String)? {
        var candidates: [Data] = []
        if let remote = await remoteData(for: item) {
            candidates.append(remote)
        }
        if let full = await fullData(for: item, cacheRoot: cacheRoot, localKey: localKey) {
            candidates.append(full)
        }
        if let thumb = await thumbnailData(for: item, cacheRoot: cacheRoot, localKey: localKey) {
            candidates.append(thumb)
        }

        let exportable: Set<String> = ["gif", "png", "jpg", "webp"]
        for data in candidates {
            guard let format = ImageBytes.detectAtStart(data), exportable.contains(format) else { continue }
            return (data, format)
        }
        return nil
    }
}
