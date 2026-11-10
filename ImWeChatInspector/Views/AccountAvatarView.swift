import SwiftUI
import AppKit

struct AccountAvatarView: View {
    let imageData: Data?
    let urlString: String?
    var size: CGFloat = 22

    @State private var image: NSImage?

    private var taskID: String {
        if let imageData { return "local-\(imageData.hashValue)" }
        return urlString ?? "none"
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Circle()
                    .fill(.quaternary.opacity(0.5))
                    .overlay {
                        Image(systemName: "person.crop.circle.fill")
                            .resizable()
                            .scaledToFit()
                            .foregroundStyle(.secondary)
                            .padding(size * 0.1)
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: taskID) {
            if let imageData, let local = NSImage(data: imageData) {
                image = local
                return
            }
            image = nil
            guard
                let urlString,
                let url = URL(string: urlString),
                let (data, response) = try? await URLSession.shared.data(from: url),
                (response as? HTTPURLResponse).map({ $0.statusCode < 400 }) ?? true
            else { return }
            guard !Task.isCancelled, let loaded = NSImage(data: data) else { return }
            image = loaded
        }
    }
}
