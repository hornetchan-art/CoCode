import UIKit

/// A photo or file the user attaches to a task message. Uploaded to the server
/// just before sending; Claude Code gets images as images and other files by path.
struct TaskAttachment: Identifiable {
    let id = UUID()
    var name: String
    var data: Data
    var thumbnail: UIImage?

    /// Photos are downscaled to 1568 px on the long side (what Claude reads) and sent as JPEG.
    init?(image: UIImage, name: String? = nil) {
        let longest = max(image.size.width, image.size.height)
        let scale = min(1, 1568 / max(1, longest))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let resized = UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        guard let jpeg = resized.jpegData(compressionQuality: 0.8) else { return nil }
        self.name = name ?? "photo-\(Int(Date().timeIntervalSince1970)).jpg"
        data = jpeg
        thumbnail = resized
    }

    /// A file from the Files app. Large files are refused; SSH uploads of them are slow.
    init(fileURL url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard data.count <= Self.maxBytes else {
            throw SSHError.remote(L.t("\(url.lastPathComponent) 太大了（上限 20 MB）。", "\(url.lastPathComponent) is too large (20 MB at most)."))
        }
        name = url.lastPathComponent
        self.data = data
        thumbnail = UIImage(data: data)
    }

    static let maxBytes = 20 * 1024 * 1024
}
