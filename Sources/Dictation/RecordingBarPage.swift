import DictationCore
import SwiftUI

struct RecordingBarPage: View {
    let preferences: Preferences
    private var settings: DictationCore.Settings { preferences.current.settings }
    private var edge: BarEdge { settings.barEdge }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Recording Bar").font(.system(size: 22, weight: .semibold))
                    Spacer()
                    Text("Sample preview").font(.system(size: 13)).foregroundStyle(Theme.secondary)
                }
                preview
                HStack(spacing: 8) {
                    ForEach(IndicatorStyle.allCases, id: \.self) { style in
                        styleButton(style)
                    }
                }
                HStack(spacing: 24) {
                    choices("Size", options: IndicatorSize.allCases, selection: preferences.binding(\.indicatorSize))
                    choices("Screen edge", options: BarEdge.allCases, selection: preferences.binding(\.barEdge))
                }
                Divider()
                HStack(spacing: 20) {
                    CheckRow(title: "Grow from the notch", isOn: preferences.binding(\.useNotch))
                    CheckRow(title: "Show live words", isOn: preferences.binding(\.showLiveWords))
                    CheckRow(title: "Hide bar when idle", isOn: preferences.binding(\.hideBarWhenIdle))
                }
                Text(settings.useNotch ? "On displays without a free notch, the bar uses your selected screen edge." :
                         "Changes save automatically. You can also drag the bar while you dictate.")
                    .font(.system(size: 13)).foregroundStyle(Theme.secondary)
            }
            .page()
        }
    }

    private func choices<T: RawRepresentable & Hashable>(_ title: String, options: [T], selection: Binding<T>) -> some View where T.RawValue == String {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 14, weight: .medium))
            Picker(title, selection: selection) {
                ForEach(options, id: \.self) { option in Text(option.rawValue.capitalized).tag(option) }
            }
            .labelsHidden().pickerStyle(.segmented)
        }
        .frame(maxWidth: .infinity)
    }

    private func styleButton(_ style: IndicatorStyle) -> some View {
        let selected = settings.indicatorStyle == style
        return Button {
            preferences.change { $0.indicatorStyle = style }
        } label: {
            VStack(spacing: 8) {
                IndicatorView(indicator: Indicator(style: style, size: .small), meter: nil, finishing: false)
                    .frame(height: 24).accessibilityHidden(true)
                Text(style.rawValue).font(.system(size: 13, weight: .medium))
            }
            .frame(maxWidth: .infinity).padding(.vertical, 12)
            .background(selected ? Theme.blue.opacity(0.18) : Theme.tile, in: RoundedRectangle(cornerRadius: Theme.radius))
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.blue, lineWidth: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var preview: some View {
        let indicator = Indicator(style: settings.indicatorStyle, size: settings.indicatorSize, showLiveWords: settings.showLiveWords, useNotch: settings.useNotch)
        let alignment: Alignment = switch edge {
        case .left: .leading
        case .right: .trailing
        case .bottom: .bottom
        case .top: .top
        }
        return ZStack(alignment: alignment) {
            Landscape()
            if indicator.useNotch {
                NotchRecording(housing: CGSize(width: 185, height: 32), indicator: indicator, meter: nil,
                               words: "Can we move the call to Friday?")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                VStack(alignment: alignment.horizontal, spacing: 0) {
                    IndicatorView(indicator: indicator, meter: nil, finishing: false)
                    if indicator.showLiveWords { LiveWords(words: "Can we move the call to Friday?", edge: edge) }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
                .padding(.top, edge == .top && indicator.style == .ember ? 0 : 12)
            }
        }
        .frame(height: 152)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
    }
}

private struct Landscape: View {
    var body: some View {
        Canvas { context, size in
            let w = Double(size.width), h = Double(size.height)
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(
                Gradient(colors: [Color(hex: 0x809BC8), Color(hex: 0xFFE1CB)]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: h * 0.72)))
            context.fill(Path(ellipseIn: CGRect(x: w * 0.71, y: h * 0.18, width: 34, height: 34)), with: .color(Color(hex: 0xFFF1D9)))
            for (i, color) in [UInt32(0x9996B1), 0x727E9B, 0x475C7E, 0x243B57].enumerated() {
                let n = Double(i)
                var ridge = Path()
                ridge.move(to: CGPoint(x: 0, y: h))
                for x in stride(from: 0.0, through: Double(w) + 2, by: 2) {
                    let t = x / w
                    let slope = sin(7 * t + n * 2) * 0.11 + cos(19 * t + n) * 0.05
                    let y = h * (0.47 + 0.135 * n + slope) + sin(x / 9 + n) * 2 + cos(x / 2)
                    ridge.addLine(to: CGPoint(x: x, y: y))
                }
                ridge.addLine(to: CGPoint(x: w, y: h))
                ridge.closeSubpath()
                context.fill(ridge, with: .color(Color(hex: color)))
            }
        }
        .accessibilityHidden(true)
    }
}
