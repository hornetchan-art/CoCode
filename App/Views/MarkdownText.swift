import SwiftUI
import UIKit

/// Light Markdown: inline styles via AttributedString, fenced code blocks as
/// monospaced panels with a copy button.
struct MarkdownText: View {
    let text: String

    private enum Part: Hashable {
        case prose(String)
        case code(language: String, body: String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                switch part {
                case let .prose(text):
                    Text(Self.attributed(text))
                        .font(Theme.text(15.5))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                case let .code(language, body):
                    CodeBlock(language: language, code: body)
                }
            }
        }
    }

    private var parts: [Part] {
        var result: [Part] = []
        var prose: [Substring] = []
        var code: [Substring] = []
        var language = ""
        var inCode = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                if inCode {
                    result.append(.code(language: language, body: code.joined(separator: "\n")))
                    code = []
                } else {
                    let joined = prose.joined(separator: "\n").trimmingCharacters(in: .newlines)
                    if !joined.isEmpty { result.append(.prose(joined)) }
                    prose = []
                    language = line.trimmingCharacters(in: .whitespaces).dropFirst(3).trimmingCharacters(in: .whitespaces)
                }
                inCode.toggle()
            } else if inCode {
                code.append(line)
            } else {
                prose.append(line)
            }
        }
        if inCode { result.append(.code(language: language, body: code.joined(separator: "\n"))) }
        let rest = prose.joined(separator: "\n").trimmingCharacters(in: .newlines)
        if !rest.isEmpty { result.append(.prose(rest)) }
        return result
    }

    static func attributed(_ text: String) -> AttributedString {
        // Headings and list markers stay as typed; inline bold, italics, code and links render.
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

struct CodeBlock: View {
    let language: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language).font(Theme.text(11.5)).foregroundStyle(Theme.haze)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    Task { try? await Task.sleep(nanoseconds: 1_500_000_000); copied = false }
                } label: {
                    Label(copied ? L.t("已复制", "Copied") : L.t("复制", "Copy"), systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(Theme.text(11.5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.haze)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(Theme.mono(13))
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.25)))
    }
}

/// A base64 image (screenshots), tap to enlarge.
struct Base64Image: View {
    let data: String
    var maxHeight: CGFloat = 220
    @State private var expanded = false

    var body: some View {
        if let image = Data(base64Encoded: data).flatMap(UIImage.init(data:)) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: maxHeight)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .onTapGesture { expanded = true }
                .sheet(isPresented: $expanded) {
                    ScrollView([.horizontal, .vertical]) {
                        Image(uiImage: image).resizable().scaledToFit()
                    }
                    .background(Color.black.ignoresSafeArea())
                    .presentationDragIndicator(.visible)
                }
        }
    }
}
