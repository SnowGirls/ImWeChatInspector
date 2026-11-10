import Foundation

struct StickerHubMember {
    let memberIndex: Int?
    let md5: String
    let previewURL: String?
    let downloadURL: String?

    /// 与 export-wechat-emoji 对齐：打开/复制/预览都优先用完整资源链接
    /// （downloadUrl 通常能保留动态 GIF），预览图只作兜底。
    var rankedURLs: [String] {
        EmoticonURLs.ranked(from: [downloadURL ?? "", previewURL ?? ""])
    }
}

/// 表情包成员链接来自 StickerHub（与 export-wechat-emoji 相同的第三方接口）。
/// 本地数据库的商店表情只存 md5 与缓存偏移，没有 URL，需要它补全。
actor StickerHubService {
    static let shared = StickerHubService()

    private let baseURL = "https://stickerhub.lius.me"
    private var cachedAlbums: [String: [String: StickerHubMember]] = [:]
    private var inflight: [String: Task<[String: StickerHubMember]?, Never>] = [:]
    private let session: URLSession

    private struct Payload: Decodable {
        struct Member: Decodable {
            let memberIndex: Int?
            let md5: String
            let previewUrl: String?
            let downloadUrl: String?
        }

        let schemaVersion: Int
        let productId: String
        let members: [Member]
    }

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        configuration.httpAdditionalHeaders = ["Accept": "application/json"]
        session = URLSession(configuration: configuration)
    }

    func members(for productID: String) async -> [String: StickerHubMember]? {
        guard Self.isValidProductID(productID) else { return nil }
        if let cached = cachedAlbums[productID] { return cached }
        if let task = inflight[productID] { return await task.value }

        let task = Task<[String: StickerHubMember]?, Never> {
            await Self.fetch(baseURL: self.baseURL, productID: productID, session: self.session)
        }
        inflight[productID] = task
        let result = await task.value
        inflight[productID] = nil
        if let result { cachedAlbums[productID] = result }
        return result
    }

    private static func fetch(
        baseURL: String,
        productID: String,
        session: URLSession
    ) async -> [String: StickerHubMember]? {
        guard let url = URL(string: "\(baseURL)/api/integrations/wxemoticon/albums/\(productID)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.setValue(
            "wxemoticon/\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")",
            forHTTPHeaderField: "User-Agent"
        )

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
                  payload.schemaVersion == 1,
                  payload.productId == productID
            else { return nil }

            var members: [String: StickerHubMember] = [:]
            for member in payload.members {
                let md5 = member.md5.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard md5.count == 32, md5.allSatisfy(\.isHexDigit) else { return nil }
                guard isHTTPS(member.previewUrl) || isHTTPS(member.downloadUrl) else { return nil }
                members[md5] = StickerHubMember(
                    memberIndex: member.memberIndex,
                    md5: md5,
                    previewURL: isHTTPS(member.previewUrl) ? member.previewUrl : nil,
                    downloadURL: isHTTPS(member.downloadUrl) ? member.downloadUrl : nil
                )
            }
            return members
        } catch {
            return nil
        }
    }

    private static func isHTTPS(_ value: String?) -> Bool {
        guard let value, let url = URL(string: value) else { return false }
        return url.scheme == "https" && url.host != nil
    }

    /// 与参考实现一致：只接受 com.tencent.xin.emoticon. 前缀的商店包 ID。
    private static func isValidProductID(_ value: String) -> Bool {
        let prefix = "com.tencent.xin.emoticon."
        guard value.count > prefix.count, value.count <= 512, value.hasPrefix(prefix) else {
            return false
        }
        return value.unicodeScalars.allSatisfy { scalar in
            guard scalar.isASCII else { return false }
            return CharacterSet.alphanumerics.contains(scalar)
                || scalar == "." || scalar == "_" || scalar == "-"
        }
    }
}
