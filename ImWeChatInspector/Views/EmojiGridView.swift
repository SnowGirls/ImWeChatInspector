import SwiftUI
import AppKit

private let forceEmojiHover = ProcessInfo.processInfo.arguments.contains("--emoji-hover")

struct EmojiGridView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject private var navigation = NavigationState.shared

    @State private var items: [EmoticonItem] = []
    @State private var loading = false
    @State private var errorText: String?
    @State private var selected = Set<String>()
    @State private var searchText = ""
    @State private var exporting = false
    @State private var exportProgress = 0
    @State private var exportTotal = 0
    @State private var exportSucceeded = 0
    @State private var exportFailed = 0
    @State private var exportSummary: EmojiExport.Summary?
    @State private var toast: String?
    @State private var toastToken = 0

    private var packages: [(id: String, name: String)] {
        var seen = Set<String>()
        var result: [(String, String)] = []
        for item in items {
            guard let id = item.packageID, let name = item.packageName, seen.insert(id).inserted else { continue }
            result.append((id, name))
        }
        return result
    }

    private var reloadToken: String {
        (model.emoticonDatabase?.id ?? "none") + "#\(model.dataRevision)"
    }

    private var filtered: [EmoticonItem] {
        items.filter { item in
            let matchesPackage: Bool
            switch navigation.emojiFilter {
            case "__all__":
                matchesPackage = true
            case "__mine__":
                matchesPackage = item.origin == .favorite
            case "__chat__":
                matchesPackage = item.origin == .chat
            default:
                matchesPackage = item.packageID == navigation.emojiFilter
            }
            guard matchesPackage else { return false }
            let query = searchText.trimmingCharacters(in: .whitespaces)
            guard !query.isEmpty else { return true }
            return item.displayName.localizedCaseInsensitiveContains(query)
                || item.md5.localizedCaseInsensitiveContains(query)
                || (item.packageName ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let errorText {
                banner(errorText)
            } else if model.emoticonAccessDenied, !items.isEmpty {
                accessBanner
            } else if let keyStatus = model.emoticonKeyStatus, !items.isEmpty {
                banner(keyStatus)
            }
            content
            if exporting || exportSummary != nil {
                Divider()
                exportStatusBar
            }
        }
        .task(id: reloadToken) {
            if model.emoticonLocalKey == nil {
                model.resolveEmoticonLocalKey()
            }
            load()
        }
        .overlay(alignment: .topTrailing) {
            if let toast {
                Text(toast)
                    .font(.system(size: 11))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(12)
            }
        }
    }

    @ViewBuilder
    private var exportStatusBar: some View {
        HStack(spacing: 10) {
            if exporting {
                ProgressView(value: Double(exportProgress), total: Double(max(exportTotal, 1)))
                    .progressViewStyle(.linear)
                    .frame(width: 220)
                Text("正在导出 \(exportProgress) / \(exportTotal)")
                Text("成功 \(exportSucceeded) · 失败 \(exportFailed)")
                    .foregroundStyle(.secondary)
            } else if let summary = exportSummary {
                Image(systemName: summary.failed == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(summary.failed == 0 ? Color.green : Color.orange)
                Text(
                    "导出完成：成功 \(summary.succeeded) 个"
                        + (summary.failed > 0 ? "，失败 \(summary.failed) 个" : "")
                        + " · \(summary.folder.lastPathComponent)"
                )
                Button("打开导出文件夹") {
                    NSWorkspace.shared.open(summary.folder)
                }
                .controlSize(.small)
                Button("关闭") {
                    exportSummary = nil
                }
                .controlSize(.small)
            }
            Spacer()
        }
        .font(.system(size: 11))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Text("\(filtered.count) / \(items.count) 个")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)

            Picker("", selection: $navigation.emojiFilter) {
                Text("全部").tag("__all__")
                Text("我的表情").tag("__mine__")
                Text("聊天表情").tag("__chat__")
                ForEach(packages, id: \.id) { package in
                    Text(package.name).tag(package.id)
                }
            }
            .labelsHidden()
            .frame(width: 190)
            .disabled(loading)

            TextField("搜索表情", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 170)

            Spacer()

            if loading {
                ProgressView().controlSize(.small)
            }

            Button("全选") {
                selected.formUnion(filtered.map(\.id))
            }
            .controlSize(.small)
            .disabled(filtered.isEmpty)

            Button("清除选择") {
                selected.removeAll()
            }
            .controlSize(.small)
            .disabled(selected.isEmpty)

            Button {
                exportSelected()
            } label: {
                Label(exporting ? "导出中…" : "导出\(selected.isEmpty ? "" : " \(selected.count)")", systemImage: "square.and.arrow.down")
            }
            .controlSize(.small)
            .disabled(selected.isEmpty || exporting)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var content: some View {
        if loading && items.isEmpty {
            centered {
                ProgressView()
                Text("正在读取表情库…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        } else if items.isEmpty {
            centered {
                Image(systemName: "face.smiling")
                    .font(.system(size: 30))
                    .foregroundStyle(.tertiary)
                Text(errorText == nil ? "表情库为空" : "表情库不可用")
                    .font(.system(size: 12, weight: .medium))
                Text("先完成一键抓取；表情图片优先取本地缓存，缺失时从WeChat服务器按原链接下载。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
        } else if filtered.isEmpty {
            centered {
                Text("没有匹配的表情")
                    .foregroundStyle(.secondary)
            }
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 104), spacing: 12)], spacing: 14) {
                    ForEach(filtered) { item in
                        EmojiCell(
                            item: item,
                            cacheRoot: model.emoticonCacheRoot,
                            localKey: model.emoticonLocalKey,
                            isSelected: selected.contains(item.id),
                            forceHover: forceEmojiHover,
                            onToast: showToast
                        )
                        .onTapGesture {
                            if selected.contains(item.id) {
                                selected.remove(item.id)
                            } else {
                                selected.insert(item.id)
                            }
                        }
                        .contextMenu {
                            Button("导出此表情") {
                                export(items: [item])
                            }
                            if let packageName = item.packageName {
                                Text(packageName)
                            } else {
                                Text("我的表情")
                            }
                        }
                        .help("\(item.displayName)\n\(item.md5)")
                    }
                }
                .padding(16)
            }
        }
    }

    private func centered<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 10) {
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var accessBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield.fill")
                .foregroundStyle(.orange)
            Text(WorkspaceModel.accessDeniedMessage)
                .font(.system(size: 11))
                .textSelection(.enabled)
            Spacer()
            Button("在 Finder 中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
            }
            .controlSize(.small)
            Button("打开设置") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                    NSWorkspace.shared.open(url)
                }
            }
            .controlSize(.small)
            Button("重试") {
                model.resolveEmoticonLocalKey(force: true)
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12))
    }

    private func banner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.system(size: 11))
                .textSelection(.enabled)
            Spacer()
        }
        .padding(10)
        .background(Color.orange.opacity(0.12))
    }

    private func showToast(_ message: String) {
        toast = message
        toastToken &+= 1
        let token = toastToken
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard token == toastToken else { return }
            toast = nil
        }
    }

    private func load() {
        let databases = model.databases
        let database = model.emoticonDatabase
        loading = true
        errorText = nil
        Task.detached(priority: .userInitiated) {
            var loaded: [EmoticonItem] = []
            var libraryError: Error?
            if let database {
                do {
                    loaded = try EmoticonCatalog.load(from: database)
                } catch {
                    libraryError = error
                }
            }
            // emoticon.db 优先：聊天表情只补它没有的 md5。
            let chat = ChatEmoticonCatalog.scan(from: databases, excluding: Set(loaded.map(\.md5)))
            // 收藏/表情包表内没有时间字段，用它们出现在聊天里的时间补全，便于统一按时间排序。
            loaded = loaded.map { item in item.withTimestamp(chat.times[item.md5]) }
            loaded += chat.items
            loaded = EmoticonItem.sortedNewestFirst(loaded)

            await MainActor.run {
                self.items = loaded
                self.loading = false
                if let libraryError {
                    self.errorText = libraryError.localizedDescription
                } else if loaded.isEmpty {
                    self.errorText = "表情库里没有自定义表情、已安装表情包或聊天表情"
                } else {
                    self.errorText = nil
                }
            }
            if libraryError == nil, let database {
                await self.attachStickerHubURLs(to: loaded, databaseID: database.id)
            }
        }
    }

    /// 本地商店表情只有 md5，没有链接；用 StickerHub（与 export-wechat-emoji 相同）补全。
    private func attachStickerHubURLs(to loaded: [EmoticonItem], databaseID: String) async {
        let packageIDs = Array(Set(loaded.compactMap(\.packageID)))
        guard !packageIDs.isEmpty else { return }

        await withTaskGroup(of: (String, [String: StickerHubMember]?).self) { group in
            for packageID in packageIDs {
                group.addTask {
                    (packageID, await StickerHubService.shared.members(for: packageID))
                }
            }
            for await (packageID, members) in group {
                guard let members, !members.isEmpty else { continue }
                await MainActor.run {
                    guard model.emoticonDatabase?.id == databaseID else { return }
                    items = items.map { item in
                        guard item.packageID == packageID, let member = members[item.md5] else {
                            return item
                        }
                        return item.addingURLs(member.rankedURLs)
                    }
                }
            }
        }
    }

    private func exportSelected() {
        export(items: items.filter { selected.contains($0.id) })
    }

    private func export(items targets: [EmoticonItem]) {
        guard !targets.isEmpty, !exporting else { return }

        exporting = true
        exportSummary = nil
        exportProgress = 0
        exportTotal = targets.count
        exportSucceeded = 0
        exportFailed = 0

        let cacheRoot = model.emoticonCacheRoot
        let localKey = model.emoticonLocalKey
        let dbKey = model.dataRoot.flatMap { KeysInfo.emoticonDBKey(dataRoot: $0) }

        Task {
            guard let downloads = EmojiExport.downloadsDirectory() else {
                await MainActor.run {
                    self.exporting = false
                    self.toast = "导出失败：找不到下载目录"
                }
                return
            }

            do {
                let summary = try await EmojiExport.run(
                    items: targets,
                    cacheRoot: cacheRoot,
                    localKey: localKey,
                    downloads: downloads,
                    dbKey: dbKey
                ) { progress in
                    exportProgress = progress.processed
                    exportTotal = progress.total
                    exportSucceeded = progress.succeeded
                    exportFailed = progress.failed
                }
                await MainActor.run {
                    self.exporting = false
                    self.exportSummary = summary
                }
            } catch {
                await MainActor.run {
                    self.exporting = false
                    self.toast = "导出失败：\(error.localizedDescription)"
                }
            }
        }
    }
}

private struct EmojiCell: View {
    let item: EmoticonItem
    let cacheRoot: URL?
    let localKey: Data?
    let isSelected: Bool
    let forceHover: Bool
    let onToast: (String) -> Void

    @State private var image: NSImage?
    @State private var failed = false
    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        VStack(spacing: 5) {
            ZStack {
                RoundedRectangle(cornerRadius: 9)
                    .fill(.quaternary.opacity(0.28))

                if let image {
                    EmojiImageView(image: image)
                        .frame(width: 86, height: 86)
                        .clipped()
                } else if failed {
                    VStack(spacing: 3) {
                        Image(systemName: "questionmark.square.dashed")
                            .foregroundStyle(.tertiary)
                        Text("无预览")
                            .font(.system(size: 8))
                            .foregroundStyle(.tertiary)
                    }
                } else {
                    ProgressView().controlSize(.mini)
                }

                if isSelected {
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                    VStack {
                        HStack {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.white, Color.accentColor)
                        }
                        Spacer()
                    }
                    .padding(4)
                }

                if hovering || forceHover {
                    VStack {
                        Spacer()
                        HStack(spacing: 4) {
                            Spacer()
                            hoverButton(
                                icon: copied ? .checkmark : .copy,
                                help: copied ? "已复制" : "复制图片"
                            ) {
                                copyImage()
                            }
                            hoverButton(
                                icon: .openInNew,
                                help: "打开图片链接"
                            ) {
                                openImageLink()
                            }
                        }
                    }
                    .padding(4)
                }
            }
            .frame(width: 96, height: 96)
            .onHover { hovering in
                self.hovering = hovering
                if !hovering {
                    NSCursor.arrow.set()
                }
            }

            Text(item.displayName)
                .font(.system(size: 9))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 96)
                .foregroundStyle(isSelected ? .primary : .secondary)
        }
        .contentShape(Rectangle())
        .help(tooltip)
        .task(id: taskID) {
            failed = false
            var decoded: NSImage?
            let local = await EmojiImageLoader.shared.localPreviewData(
                for: item,
                cacheRoot: cacheRoot,
                localKey: localKey
            )
            if let local, let localImage = NSImage(data: local) {
                decoded = localImage
                await MainActor.run { image = localImage }
            }
            // 与 export-wechat-emoji 对齐：远端原图可保留动态 GIF，本地 wxgf 只能作为兜底。
            if let remote = await EmojiImageLoader.shared.remoteData(for: item),
               let remoteImage = NSImage(data: remote) {
                decoded = remoteImage
                await MainActor.run { image = remoteImage }
            }
            let finalImage = decoded
            await MainActor.run {
                failed = finalImage == nil
            }
        }
    }

    private var tooltip: String {
        var lines = [item.displayName]
        if let stamp = item.timestampText { lines.append("时间：\(stamp)") }
        if let packageName = item.packageName { lines.append("来源：\(packageName)") }
        lines.append("md5：\(item.md5)")
        return lines.joined(separator: "\n")
    }

    private enum HoverIcon {
        case copy
        case openInNew
        case checkmark
    }

    private func hoverButton(icon: HoverIcon, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(Color(red: 24.0 / 255.0, green: 28.0 / 255.0, blue: 31.0 / 255.0).opacity(0.76))
                switch icon {
                case .copy:
                    MaterialIconShape(kind: .copy)
                        .fill(Color.white)
                        .frame(width: 12, height: 12)
                case .openInNew:
                    MaterialIconShape(kind: .openInNew)
                        .fill(Color.white)
                        .frame(width: 12, height: 12)
                case .checkmark:
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 26, height: 26)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .pointerCursor()
    }

    private func copyImage() {
        Task {
            guard let fileURL = await EmojiImageLoader.shared.cachedImageFile(
                for: item,
                cacheRoot: cacheRoot,
                localKey: localKey
            ) else {
                onToast("无法复制：没有可用的图片文件")
                return
            }

            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            guard pasteboard.writeObjects([fileURL as NSURL]) else {
                onToast("复制失败：粘贴板不接受该图片")
                return
            }

            copied = true
            onToast("已复制图片，可直接粘贴到聊天窗口")
            try? await Task.sleep(nanoseconds: 900_000_000)
            copied = false
        }
    }

    private func openImageLink() {
        if let raw = item.urls.first, let url = URL(string: raw) {
            NSWorkspace.shared.open(url)
            return
        }
        Task {
            guard let fileURL = await EmojiImageLoader.shared.cachedImageFile(
                for: item,
                cacheRoot: cacheRoot,
                localKey: localKey
            ) else {
                onToast("没有可用的图片或链接")
                return
            }
            NSWorkspace.shared.open(fileURL)
        }
    }

    private var taskID: String {
        item.id + "|" + (localKey?.base64EncodedString() ?? "none")
            + "|" + (item.urls.first ?? "")
    }
}

/// NSImageView 才支持 GIF 逐帧播放；SwiftUI 的 Image 只会显示首帧。
private struct EmojiImageView: NSViewRepresentable {
    let image: NSImage

    func makeNSView(context: Context) -> NSImageView {
        let view = EmojiAnimatedImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.animates = true
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        if view.image !== image {
            view.image = image
        }
        view.animates = true
    }
}

private final class EmojiAnimatedImageView: NSImageView {
    /// 让 SwiftUI 的 frame 决定尺寸，而不是图片的原始像素尺寸。
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}

/// Material Icons 的 content_copy / open_in_new（与 export-wechat-emoji 使用的图标一致）。
private struct MaterialIconShape: Shape {
    enum Kind {
        case copy
        case openInNew
    }

    let kind: Kind

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 24
        let originX = rect.midX - 12 * scale
        let originY = rect.midY - 12 * scale
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: originX + x * scale, y: originY + y * scale)
        }

        var path = Path()
        switch kind {
        case .copy:
            path.move(to: point(16, 1))
            path.addLine(to: point(4, 1))
            path.addCurve(to: point(2, 3), control1: point(2.9, 1), control2: point(2, 1.9))
            path.addLine(to: point(2, 17))
            path.addLine(to: point(4, 17))
            path.addLine(to: point(4, 3))
            path.addLine(to: point(16, 3))
            path.closeSubpath()

            path.move(to: point(19, 5))
            path.addLine(to: point(8, 5))
            path.addCurve(to: point(6, 7), control1: point(6.9, 5), control2: point(6, 5.9))
            path.addLine(to: point(6, 21))
            path.addCurve(to: point(8, 23), control1: point(6, 22.1), control2: point(6.9, 23))
            path.addLine(to: point(19, 23))
            path.addCurve(to: point(21, 21), control1: point(20.1, 23), control2: point(21, 22.1))
            path.addLine(to: point(21, 7))
            path.addCurve(to: point(19, 5), control1: point(21, 6.1), control2: point(20.1, 5))
            path.closeSubpath()

            path.move(to: point(19, 21))
            path.addLine(to: point(8, 21))
            path.addLine(to: point(8, 7))
            path.addLine(to: point(19, 7))
            path.addLine(to: point(19, 21))
            path.closeSubpath()

        case .openInNew:
            path.move(to: point(19, 19))
            path.addLine(to: point(5, 19))
            path.addLine(to: point(5, 5))
            path.addLine(to: point(12, 5))
            path.addLine(to: point(12, 3))
            path.addLine(to: point(5, 3))
            path.addCurve(to: point(3, 5), control1: point(3.89, 3), control2: point(3, 3.9))
            path.addLine(to: point(3, 19))
            path.addCurve(to: point(5, 21), control1: point(3, 20.1), control2: point(3.89, 21))
            path.addLine(to: point(19, 21))
            path.addCurve(to: point(21, 19), control1: point(20.1, 21), control2: point(21, 20.1))
            path.addLine(to: point(21, 12))
            path.addLine(to: point(19, 12))
            path.addLine(to: point(19, 19))
            path.closeSubpath()

            path.move(to: point(14, 3))
            path.addLine(to: point(14, 5))
            path.addLine(to: point(17.59, 5))
            path.addLine(to: point(7.76, 14.83))
            path.addLine(to: point(9.17, 16.24))
            path.addLine(to: point(19, 6.41))
            path.addLine(to: point(19, 10))
            path.addLine(to: point(21, 10))
            path.addLine(to: point(21, 3))
            path.addLine(to: point(14, 3))
            path.closeSubpath()
        }
        return path
    }
}

private struct PointerCursorModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.onHover { hovering in
            if hovering {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }
}

private extension View {
    func pointerCursor() -> some View {
        modifier(PointerCursorModifier())
    }
}
