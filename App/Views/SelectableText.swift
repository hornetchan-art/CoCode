import SwiftUI
import UIKit

/// Text you can select part of by dragging the handles, then copy, look up or share.
/// SwiftUI's `.textSelection(.enabled)` on iOS only offers Copy for the whole text.
/// A UITextView doesn't follow SwiftUI's font or foreground style, so both are passed in.
struct SelectableText: UIViewRepresentable {
    let text: NSAttributedString

    init(_ string: String, size: CGFloat = 15.5, weight: UIFont.Weight = .regular, mono: Bool = false,
         color: Color = Theme.ink, lineSpacing: CGFloat = 0)
    {
        let font = mono ? UIFont.monospacedSystemFont(ofSize: size, weight: weight) : UIFont.systemFont(ofSize: size, weight: weight)
        text = Self.styled(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: UIColor(color)]),
                           lineSpacing: lineSpacing)
    }

    /// Inline Markdown (bold, italics, `code`, links), parsed as MarkdownText does.
    init(markdown: String, size: CGFloat = 15.5, color: Color = Theme.ink, lineSpacing: CGFloat = 3) {
        let parsed = MarkdownText.attributed(markdown)
        let out = NSMutableAttributedString()
        let ink = UIColor(color)
        for run in parsed.runs {
            let intent = run.inlinePresentationIntent ?? []
            var font = intent.contains(.code)
                ? UIFont.monospacedSystemFont(ofSize: size * 0.92, weight: .regular)
                : UIFont.systemFont(ofSize: size)
            var traits: UIFontDescriptor.SymbolicTraits = []
            if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
            if intent.contains(.emphasized) { traits.insert(.traitItalic) }
            if !traits.isEmpty,
               let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits))
            {
                font = UIFont(descriptor: descriptor, size: font.pointSize)
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
            if intent.contains(.code) { attributes[.backgroundColor] = UIColor(Theme.wash) }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attributes[.link] = link }
            out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        text = Self.styled(out, lineSpacing: lineSpacing)
    }

    private static func styled(_ string: NSAttributedString, lineSpacing: CGFloat) -> NSAttributedString {
        guard lineSpacing > 0, string.length > 0 else { return string }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        let out = NSMutableAttributedString(attributedString: string)
        out.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: out.length))
        return out
    }

    func makeUIView(context _: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.linkTextAttributes = [.foregroundColor: UIColor(Theme.ink), .underlineStyle: NSUnderlineStyle.single.rawValue]
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context _: Context) {
        if view.attributedText != text { view.attributedText = text }
    }

    /// Wraps to the offered width and is only as wide as its longest line, so it also fits in bubbles.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context _: Context) -> CGSize? {
        let width = proposal.width ?? .greatestFiniteMagnitude
        let fit = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: min(ceil(fit.width), width), height: ceil(fit.height))
    }
}
