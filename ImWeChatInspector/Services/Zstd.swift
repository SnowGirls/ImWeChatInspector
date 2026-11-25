import Foundation
import Darwin

/// WeChat 4.x 的消息内容是 zstd 帧（WCDB_CT_message_content = 4），
/// macOS 不内置 libzstd，这里运行时按需 dlopen：优先 App 内置副本，其次 Homebrew。
enum Zstd {
    private typealias GetFrameContentSize = @convention(c) (UnsafeRawPointer?, Int) -> UInt64
    private typealias Decompress = @convention(c) (UnsafeMutableRawPointer?, Int, UnsafeRawPointer?, Int) -> Int
    private typealias IsError = @convention(c) (Int) -> UInt32

    private struct Functions {
        let getFrameContentSize: GetFrameContentSize
        let decompress: Decompress
        let isError: IsError
    }

    private struct Resolved {
        let functions: Functions
        let path: String
    }

    static var isAvailable: Bool { resolved != nil }
    static var loadedPath: String? { resolved?.path }

    private static let resolved: Resolved? = resolve()

    static func isZstd(_ data: Data) -> Bool {
        data.count >= 4 && data.prefix(4).elementsEqual([0x28, 0xB5, 0x2F, 0xFD] as [UInt8])
    }

    /// 解压单个 zstd 帧；非 zstd 数据或缺少 libzstd 时返回 nil。
    static func decompress(_ data: Data) -> Data? {
        guard let functions = resolved?.functions, data.count > 4 else { return nil }

        let size = data.withUnsafeBytes {
            functions.getFrameContentSize($0.baseAddress, $0.count)
        }
        // ZSTD_CONTENTSIZE_UNKNOWN / ZSTD_CONTENTSIZE_ERROR
        guard size != UInt64.max, size != UInt64.max &- 1, size > 0, size <= (64 << 20) else {
            return nil
        }

        var output = Data(count: Int(size))
        let written = output.withUnsafeMutableBytes { outBuffer in
            data.withUnsafeBytes { inBuffer in
                functions.decompress(outBuffer.baseAddress, outBuffer.count, inBuffer.baseAddress, inBuffer.count)
            }
        }
        guard written >= 0, functions.isError(written) == 0 else { return nil }
        output.count = written
        return output
    }

    private static func resolve() -> Resolved? {
        for path in candidatePaths() {
            guard let handle = dlopen(path, RTLD_NOW) else { continue }
            guard let sizeSymbol = dlsym(handle, "ZSTD_getFrameContentSize"),
                  let decompressSymbol = dlsym(handle, "ZSTD_decompress"),
                  let errorSymbol = dlsym(handle, "ZSTD_isError")
            else {
                dlclose(handle)
                continue
            }
            return Resolved(
                functions: Functions(
                    getFrameContentSize: unsafeBitCast(sizeSymbol, to: GetFrameContentSize.self),
                    decompress: unsafeBitCast(decompressSymbol, to: Decompress.self),
                    isError: unsafeBitCast(errorSymbol, to: IsError.self)
                ),
                path: path
            )
        }
        return nil
    }

    private static func candidatePaths() -> [String] {
        var paths: [String] = []
        if let frameworks = Bundle.main.privateFrameworksURL {
            paths.append(frameworks.appendingPathComponent("libzstd.1.dylib").path)
            paths.append(frameworks.appendingPathComponent("libzstd.dylib").path)
        }
        if let resources = Bundle.main.resourceURL {
            paths.append(resources.appendingPathComponent("libzstd.1.dylib").path)
            paths.append(resources.appendingPathComponent("libzstd.dylib").path)
        }
        paths += [
            "/opt/homebrew/opt/zstd/lib/libzstd.1.dylib",
            "/opt/homebrew/lib/libzstd.1.dylib",
            "/usr/local/opt/zstd/lib/libzstd.1.dylib",
            "/usr/local/lib/libzstd.1.dylib",
            "libzstd.1.dylib",
            "libzstd.dylib",
        ]
        return paths
    }
}
