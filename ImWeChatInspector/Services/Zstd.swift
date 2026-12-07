import Foundation
import Darwin

/// WeChat 4.x 的消息内容是 zstd 帧（WCDB_CT_message_content = 4），
/// macOS 不内置 libzstd，这里运行时按需 dlopen：优先 App 内置副本，其次 Homebrew。
enum Zstd {
    private typealias GetFrameContentSize = @convention(c) (UnsafeRawPointer?, Int) -> UInt64
    private typealias Decompress = @convention(c) (UnsafeMutableRawPointer?, Int, UnsafeRawPointer?, Int) -> Int
    private typealias IsError = @convention(c) (Int) -> UInt32
    private typealias CreateDCtx = @convention(c) () -> OpaquePointer?
    private typealias FreeDCtx = @convention(c) (OpaquePointer?) -> Int
    private typealias DecompressStream = @convention(c) (
        OpaquePointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?
    ) -> Int

    /// 与 libzstd 的 ZSTD_inBuffer / ZSTD_outBuffer 内存布局一致。
    private struct ZSTDInBuffer {
        let src: UnsafeRawPointer?
        var size: Int
        var pos: Int
    }

    private struct ZSTDOutBuffer {
        let dst: UnsafeMutableRawPointer?
        var size: Int
        var pos: Int
    }

    private struct Functions {
        let getFrameContentSize: GetFrameContentSize
        let decompress: Decompress
        let isError: IsError
        let createDCtx: CreateDCtx
        let freeDCtx: FreeDCtx
        let decompressStream: DecompressStream
    }

    private static let maxOutputSize = 64 << 20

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
        guard size != UInt64.max, size != UInt64.max &- 1, size > 0, size <= UInt64(maxOutputSize) else {
            // 桌面端自己发的消息帧内嵌原始大小，走上面的快速路径；
            // 收到的/移动端发来的帧不内嵌大小，只能流式解压。
            return streamDecompress(data, functions: functions)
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

    private static func streamDecompress(_ data: Data, functions: Functions) -> Data? {
        guard let ctx = functions.createDCtx() else { return nil }
        defer { _ = functions.freeDCtx(ctx) }

        var output = Data()
        var scratch = Data()
        var inPos = 0
        var lastInPos = -1
        var lastOutPos = -1

        while true {
            if output.count > maxOutputSize { return nil }
            scratch = Data(count: 1 << 20)
            var outPos = 0
            var frameDone = false
            var failed = false

            scratch.withUnsafeMutableBytes { scratchBuffer in
                data.withUnsafeBytes { inBufferRaw in
                    var outBuffer = ZSTDOutBuffer(
                        dst: scratchBuffer.baseAddress, size: scratchBuffer.count, pos: 0
                    )
                    var inBuffer = ZSTDInBuffer(
                        src: inBufferRaw.baseAddress, size: inBufferRaw.count, pos: inPos
                    )
                    let ret = withUnsafeMutableBytes(of: &outBuffer) { outPtr in
                        withUnsafeMutableBytes(of: &inBuffer) { inPtr in
                            functions.decompressStream(ctx, outPtr.baseAddress, inPtr.baseAddress)
                        }
                    }
                    inPos = inBuffer.pos
                    outPos = outBuffer.pos
                    if ret == 0 {
                        frameDone = true
                    } else if functions.isError(ret) != 0 {
                        failed = true
                    }
                }
            }

            if failed { return nil }
            if outPos > 0 { output.append(scratch.prefix(outPos)) }
            if frameDone { return output }
            if inPos == lastInPos, outPos == lastOutPos { return nil }
            lastInPos = inPos
            lastOutPos = outPos
        }
    }

    private static func resolve() -> Resolved? {
        for path in candidatePaths() {
            guard let handle = dlopen(path, RTLD_NOW) else { continue }
            guard let sizeSymbol = dlsym(handle, "ZSTD_getFrameContentSize"),
                  let decompressSymbol = dlsym(handle, "ZSTD_decompress"),
                  let errorSymbol = dlsym(handle, "ZSTD_isError"),
                  let ctxSymbol = dlsym(handle, "ZSTD_createDCtx"),
                  let freeCtxSymbol = dlsym(handle, "ZSTD_freeDCtx"),
                  let streamSymbol = dlsym(handle, "ZSTD_decompressStream")
            else {
                dlclose(handle)
                continue
            }
            return Resolved(
                functions: Functions(
                    getFrameContentSize: unsafeBitCast(sizeSymbol, to: GetFrameContentSize.self),
                    decompress: unsafeBitCast(decompressSymbol, to: Decompress.self),
                    isError: unsafeBitCast(errorSymbol, to: IsError.self),
                    createDCtx: unsafeBitCast(ctxSymbol, to: CreateDCtx.self),
                    freeDCtx: unsafeBitCast(freeCtxSymbol, to: FreeDCtx.self),
                    decompressStream: unsafeBitCast(streamSymbol, to: DecompressStream.self)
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
