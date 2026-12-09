import SwiftUI

/// Aproximação, na tela, da legenda que será desenhada na exportação.
struct CaptionPreview: View {
    let clip: Clip

    var body: some View {
        GeometryReader { g in
            let k = g.size.width / 1080
            let fontSize = [48.0, 64.0, 84.0][clip.sizeIndex] * k
            let style = clip.style
            let text = style == .outline ? clip.caption.uppercased() : clip.caption

            Text(text)
                .font(.system(size: fontSize, weight: .bold))
                .multilineTextAlignment(.center)
                .foregroundStyle(textColor(style))
                .shadow(color: shadowColor(style), radius: 4 * k * 3)
                .padding(.horizontal, 24 * k)
                .padding(.vertical, (style == .strip ? 36 : 20) * k)
                .frame(maxWidth: style == .strip ? .infinity : nil)
                .background(boxColor(style), in: RoundedRectangle(cornerRadius: style == .strip ? 0 : 24 * k))
                .padding(.horizontal, style == .strip ? 0 : 80 * k)
                .padding(.top, 220 * k)
                .padding(.bottom, 260 * k)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        }
        .allowsHitTesting(false)
    }

    private var alignment: Alignment {
        switch clip.captionPosition {
        case 0: return .top
        case 1: return .center
        default: return .bottom
        }
    }

    private func textColor(_ s: CaptionStyle) -> Color {
        switch s {
        case .outline: return Color(red: 1, green: 0.9, blue: 0.2)
        case .highlight: return .black
        default: return .white
        }
    }

    private func boxColor(_ s: CaptionStyle) -> Color {
        switch s {
        case .box: return .black.opacity(0.4)
        case .strip: return Color(red: 0.9, green: 0.2, blue: 0.2)
        case .highlight: return Color(red: 1, green: 0.85, blue: 0.1)
        default: return .clear
        }
    }

    private func shadowColor(_ s: CaptionStyle) -> Color {
        (s == .outline || s == .shadow) ? .black.opacity(0.9) : .clear
    }
}
