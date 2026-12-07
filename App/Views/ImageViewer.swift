import SwiftUI
import UIKit

/// Full-screen image: pinch or double-tap to zoom, drag to pan, share or save.
struct ImageViewer: View {
    let image: UIImage
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .scaleEffect(scale)
                .offset(offset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    MagnifyGesture()
                        .onChanged { scale = min(8, max(1, lastScale * $0.magnification)) }
                        .onEnded { _ in
                            lastScale = scale
                            if scale == 1 { reset() }
                        }
                        .simultaneously(with: DragGesture()
                            .onChanged { value in
                                guard scale > 1 else { return }
                                offset = CGSize(width: lastOffset.width + value.translation.width,
                                                height: lastOffset.height + value.translation.height)
                            }
                            .onEnded { value in
                                if scale > 1 {
                                    lastOffset = offset
                                } else if value.translation.height > 120 {
                                    dismiss()
                                }
                            })
                )
                .onTapGesture(count: 2) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        if scale > 1 { reset() } else { scale = 2.5; lastScale = 2.5 }
                    }
                }
            HStack(spacing: 14) {
                ShareLink(item: Image(uiImage: image), preview: SharePreview(L.t("图片", "Image"), image: Image(uiImage: image))) {
                    Image(systemName: "square.and.arrow.up")
                }
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .accessibilityLabel(L.t("关闭", "Close"))
            }
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white)
            .padding(12)
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .statusBarHidden()
    }

    private func reset() {
        scale = 1; lastScale = 1; offset = .zero; lastOffset = .zero
    }
}

extension View {
    /// Tapping opens the image full screen.
    func opensImage(_ image: UIImage?) -> some View {
        modifier(OpensImage(image: image))
    }
}

private struct OpensImage: ViewModifier {
    let image: UIImage?
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .onTapGesture { if image != nil { shown = true } }
            .fullScreenCover(isPresented: $shown) {
                if let image { ImageViewer(image: image) }
            }
    }
}

/// An image file on the server (a task's attachment), loaded on demand, tap to enlarge.
struct RemoteImageThumb: View {
    let path: String
    @EnvironmentObject private var tasks: TaskCenter
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: failed ? "photo.badge.exclamationmark" : "photo")
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .frame(width: 120, height: 120)
        .background(RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.12)))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .opensImage(image)
        .task(id: path) {
            guard image == nil else { return }
            do {
                let file = try await tasks.readFile(path, maxBytes: TaskAttachment.maxBytes)
                image = UIImage(data: file.data)
                failed = image == nil
            } catch {
                failed = true
            }
        }
    }

    static func isImage(_ path: String) -> Bool {
        ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp"].contains((path as NSString).pathExtension.lowercased())
    }
}
