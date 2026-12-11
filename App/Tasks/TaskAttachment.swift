import UIKit

/// A photo or file the user attaches to a task message. Uploaded to the server
/// just before sending; Claude Code gets images as images and other files by path.
struct TaskAttachment: Identifiable {
    let id = UUID()
    var name: String
    var data: Data
    var thumbnail: UIImage?

    init(name: String, data: Data) {
        self.name = name
        self.data = data
    }

    /// Photos are downscaled to 1568 px on the long side (what Claude reads) and sent as JPEG.
    init?(image: UIImage, name: String? = nil) {
        let resized = Self.downscaled(image)
        guard let jpeg = resized.jpegData(compressionQuality: 0.8) else { return nil }
        self.name = name ?? "photo-\(Int(Date().timeIntervalSince1970)).jpg"
        data = jpeg
        thumbnail = resized
    }

    /// At most `longest` pixels on the long side. The renderer is pinned to scale 1:
    /// its default is the screen's (3x on most iPhones), which tripled the pixel size.
    static func downscaled(_ image: UIImage, longest: CGFloat = 1568) -> UIImage {
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let factor = min(1, longest / max(1, max(pixels.width, pixels.height)))
        let size = CGSize(width: (pixels.width * factor).rounded(), height: (pixels.height * factor).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// A file from the Files app. Large files are refused; SSH uploads of them are slow.
    init(fileURL url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard data.count <= Self.maxBytes else {
            throw SSHError.remote(L.t("\(url.lastPathComponent) 太大了（上限 20 MB）。", "\(url.lastPathComponent) is too large (20 MB at most)."))
        }
        let ext = url.pathExtension.lowercased()
        if ["jpg", "jpeg", "heic", "heif", "png"].contains(ext), let image = UIImage(data: data) {
            // Photos from Files get the same downscale and JPEG as ones from the library.
            let resized = Self.downscaled(image)
            if let jpeg = resized.jpegData(compressionQuality: 0.8), jpeg.count < data.count {
                name = url.deletingPathExtension().lastPathComponent + ".jpg"
                self.data = jpeg
                thumbnail = resized
                return
            }
        }
        name = url.lastPathComponent
        self.data = data
        thumbnail = UIImage(data: data).map { Self.downscaled($0, longest: 400) }
    }

    var isPDF: Bool { name.lowercased().hasSuffix(".pdf") }

    static let maxBytes = 20 * 1024 * 1024
}
