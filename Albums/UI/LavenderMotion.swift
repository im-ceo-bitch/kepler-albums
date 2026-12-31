import SwiftUI
import UIKit

struct WelcomeFlower: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var turns = 0
    @State private var tapped = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        let artwork = AlbumsLiveIcon(size: 110, pulse: turns)
            .background(.white, in: shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75) }
            .contentShape(shape)
        if reduceMotion {
            artwork.accessibilityHidden(true)
        } else {
            Button {
                tapped.toggle()
                turns += 1
            } label: { artwork }
            .buttonStyle(CoverButtonStyle())
            .accessibilityLabel(L("Spin the flower", "Вращать цветок"))
            .sensoryFeedback(.selection, trigger: tapped)
            .task {
                guard turns == 0 else { return }
                do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                if turns == 0 { turns = 1 }
            }
        }
    }
}

/// Tab labels must be images. Keep the native iOS bar, hit testing and
/// accessibility, with a short bounded sequence drawn from the original petals.
@MainActor
enum FlowerTabArtwork {
    static let template = makeTemplate()
    private static let base = AlbumsLavenderRenderer.render(pixels: 180)
    private static var frames = [Int: UIImage]()

    private static func renderer() -> UIGraphicsImageRenderer {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = false
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: CGSize(width: 26, height: 26), format: format)
    }

    private static func makeTemplate() -> UIImage {
        renderer().image { output in
            let context = output.cgContext
            context.translateBy(x: 13, y: 13)
            context.setStrokeColor(UIColor.black.cgColor)
            context.setLineWidth(1.45)
            for _ in 0..<8 {
                let rect = CGRect(x: -2.55, y: -11.7, width: 5.1, height: 8.8)
                context.addPath(UIBezierPath(roundedRect: rect, cornerRadius: 2.55).cgPath)
                context.strokePath()
                context.rotate(by: .pi / 4)
            }
        }.withRenderingMode(.alwaysTemplate)
    }

    static func frame(_ i: Int) -> UIImage {
        if let existing = frames[i] { return existing }
        guard let base else { return template }
        let result = renderer().image { output in
            let context = output.cgContext
            context.translateBy(x: 13, y: 13)
            context.rotate(by: CGFloat(FlowerMotion.angle(frame: i)))
            context.interpolationQuality = .high
            UIImage(cgImage: base).draw(in: CGRect(x: -16, y: -16, width: 32, height: 32))
        }.withRenderingMode(.alwaysOriginal)
        frames[i] = result
        return result
    }
}

/// Leave the system progress meter and text in place. The check only appears
/// after the writer confirms an uninterrupted batch without rejected items.
struct ImportFlower: View {
    var completed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var settled = false
    @State private var coast = false

    var body: some View {
        ZStack {
            AlbumsLiveIcon(size: 60, isSpinning: !completed)
                .rotationEffect(.degrees(coast ? 18 : 0))
                .scaleEffect(settled ? 0.76 : 1)
                .opacity(settled ? 0 : 1)
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(Style.accent)
                .opacity(settled ? 1 : 0)
                .scaleEffect(settled || reduced ? 1 : 0.8)
        }
        .frame(maxWidth: .infinity)
        .accessibilityHidden(true)
        .task(id: completed) {
            guard completed else { coast = false; settled = false; return }
            if reduced { settled = true; return }
            withAnimation(.easeOut(duration: 0.34)) { coast = true }
            do { try await Task.sleep(for: .milliseconds(230)) } catch { return }
            withAnimation(.snappy(duration: 0.24)) { settled = true }
        }
        .sensoryFeedback(.success, trigger: settled) { _, now in now }
    }
}
