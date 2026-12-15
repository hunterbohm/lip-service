import DictationCore
import SwiftUI

struct Indicator {
    var style: IndicatorStyle = .matrix
    var size: IndicatorSize = .tiny
    var showLiveWords = true
    var useNotch = false
    var captionHeight: CGFloat { showLiveWords ? 32 : 0 }

    var base: CGSize {
        switch style {
        case .matrix: CGSize(width: 56, height: 20)
        case .reed: CGSize(width: 46, height: 20)
        case .ember: CGSize(width: 50, height: 18)
        case .pearl: CGSize(width: 40, height: 20)
        }
    }

    var dimensions: CGSize {
        let scale = switch size { case .tiny: 0.78; case .small: 1.0; case .regular: 1.25 }
        return CGSize(width: (base.width * 1.15 * scale).rounded(), height: (base.height * scale).rounded())
    }
}

struct IndicatorView: View {
    let indicator: Indicator
    /// A nil meter animates the settings sample without opening an audio input.
    let meter: VoiceMeter?
    let finishing: Bool
    var embedded = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        Ticker(frozenAt: meter?.frozenAt, still: still) { time in
            let voice = meter?.reading(at: time)
            Canvas { context, size in
                context.scaleBy(x: size.width / indicator.base.width, y: size.height / indicator.base.height)
                draw(in: &context, voice: voice, time: time)
            }
        }
        .frame(width: indicator.dimensions.width, height: indicator.dimensions.height)
        .accessibilityLabel(meter == nil ? "Animation preview" : finishing ? "Transcribing" : "Listening")
    }

    private func draw(in context: inout GraphicsContext, voice: VoiceReading?, time: Double) {
        let w = indicator.base.width, h = indicator.base.height
        let coral = Color(red: 1, green: 0.43, blue: 0.38)
        if !embedded {
            let shell = UnevenRoundedRectangle(topLeadingRadius: indicator.style == .ember ? 0 : h / 2,
                                               bottomLeadingRadius: h / 2, bottomTrailingRadius: h / 2,
                                               topTrailingRadius: indicator.style == .ember ? 0 : h / 2)
                .path(in: CGRect(origin: .zero, size: indicator.base))
            context.fill(shell, with: .color(Color(white: 0.08).opacity(0.98)))
            context.stroke(shell, with: .color(.white.opacity(0.22)), lineWidth: 1)
        }
        func sweep(_ x: Double) -> Double {
            pow((1 + cos(time * 8 - x * 0.56)) / 2, 4)
        }
        func level(_ distance: Double) -> Double {
            if still { return 0.36 }
            let delay = distance * 0.055
            if let voice { return min(1, sqrt(voice.level(delay: delay))) }
            let phase = time - delay
            return 0.5 + 0.3 * sin(phase * 10) + 0.2 * sin(phase * 17)
        }

        switch indicator.style {
        case .matrix:
            for column in 0..<11 {
                let x = Double(column)
                let amplitude = level(abs(x - 5))
                for row in -2...2 {
                    let y = Double(row)
                    let strength = finishing ? sweep(x) / (1 + abs(y)) :
                        (row == 0 ? 0.42 + 0.58 * amplitude : min(1, max(0, 3 * amplitude - abs(y) + 0.2)))
                    let color: Color = abs(row) == 2 && !finishing ? coral : .white
                    let dot = CGRect(x: 6.8 + x * 4, y: 8.8 + y * 3.2, width: 2.4, height: 2.4)
                    context.fill(Path(ellipseIn: dot), with: .color(color.opacity(0.15 + 0.85 * strength)))
                }
            }
        case .reed, .ember:
            let ember = indicator.style == .ember
            let ink: Color = ember ? (finishing ? .cyan : coral) : .white
            if ember { context.addFilter(.shadow(color: ink.opacity(0.8), radius: 2)) }
            for i in 0..<9 {
                let x = Double(i), distance = abs(x - 4)
                let rise = level(distance) * (1 - distance * 0.15)
                let height = finishing ? 2.5 + 4 * sweep(x) : 2.5 + 11 * rise
                let rect = CGRect(x: w / 2 + (x - 4) * 4 - 1.25, y: (h - height) / 2, width: 2.5, height: height)
                let alpha = finishing ? 0.35 + 0.65 * sweep(x) : 1 - distance * 0.075
                context.fill(Path(roundedRect: rect, cornerRadius: 1.25), with: .color(ink.opacity(alpha)))
            }
        case .pearl:
            let ink: Color = finishing ? .cyan : Color(red: 1, green: 0.8, blue: 0.88)
            context.addFilter(.shadow(color: ink.opacity(0.6), radius: 2))
            context.drawLayer { layer in
                layer.addFilter(.alphaThreshold(min: 0.4, color: ink))
                layer.addFilter(.blur(radius: 1.2))
                for i in 0..<5 {
                    let x = Double(i)
                    let pressure = finishing ? sweep(x * 2) : level(4 - x)
                    let radius = 2 + pressure * 2.6
                    let y = h / 2 + sin(time * 9 - x) * pressure * 1.5
                    let rect = CGRect(x: 8 + x * 6 - radius, y: y - radius, width: 2 * radius, height: 2 * radius)
                    layer.fill(Path(ellipseIn: rect), with: .color(.white))
                }
            }
        }
    }
}
