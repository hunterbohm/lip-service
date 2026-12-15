import DictationCore
import SwiftUI

/// The centre stays empty. Only the two outer buttons in hands-free mode accept clicks.
struct NotchRecording: View {
    let housing: CGSize
    let indicator: Indicator
    let meter: VoiceMeter?
    let words: String
    var handsFree = false
    var finishing = false
    var agent: BarAgent?
    var onEvent: (BarEvent) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var expanded = false

    private var wing: CGFloat { max(54, indicator.dimensions.width + 22) }
    private var extra: CGFloat { handsFree ? 30 : 0 }
    var width: CGFloat { housing.width + 2 * (wing + extra) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if handsFree { control(stop: false) }
                Group {
                    if finishing {
                        if still { Image(systemName: "ellipsis") } else { Spinner() }
                    } else if let agent {
                        AgentAvatar(initial: agent.initial, size: 22)
                    } else {
                        Image(systemName: "mic.fill").font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color(hex: 0xFF7062))
                    }
                }
                .frame(width: wing)
                Color.clear.frame(width: housing.width)
                IndicatorView(indicator: indicator, meter: meter, finishing: finishing, embedded: true)
                    .frame(width: wing)
                if handsFree { control(stop: true) }
            }
            .foregroundStyle(.white)
            .frame(width: width, height: housing.height)
            .background(Color.black)
            .mask {
                IslandShape(topCurve: TalkIsland.earCurve, topRadius: 0, bottomRadius: TalkIsland.notchRadius)
                    .frame(width: expanded || still ? width : housing.width)
            }
            .onAppear { withAnimation(still ? nil : islandSpring) { expanded = true } }
            if indicator.showLiveWords { LiveWords(words: words, edge: .top) }
        }
    }

    private func control(stop: Bool) -> some View {
        Button { onEvent(stop ? .stop : .cancel) } label: {
            Image(systemName: stop ? "stop.fill" : "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(stop ? Color.black : .white)
                .frame(width: 22, height: 22)
                .background(stop ? Color.white : Color.white.opacity(0.2), in: Circle())
                .frame(width: 30, height: housing.height).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(stop ? "Stop and insert" : "Cancel recording")
        .offset(x: stop ? -10 : 10)
    }
}
