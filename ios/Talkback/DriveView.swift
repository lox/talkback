import SwiftUI

/// Full-screen Drive view from the approved mockup: show, title and speakers,
/// one big Talk button with the episode progress ring, and play/pause.
/// No other text while driving. The screen stays awake while it's open.
struct DriveView: View {
    @Bindable var talk: TalkController
    @Environment(\.dismiss) private var dismiss

    private var player: PodcastPlayer { talk.player }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(Color(white: 0.56))
                        .frame(width: 52, height: 52)
                        .background(Circle().fill(Color(white: 0.11)))
                }
                .accessibilityLabel("Leave Drive view")
                .disabled(talk.inConversation)

                VStack(alignment: .leading, spacing: 4) {
                    Text(player.episode?.show ?? "No episode")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color(white: 0.56))
                    Text(player.episode?.title ?? "Pick an episode first")
                        .font(.system(size: 28, weight: .bold))
                        .lineLimit(2)
                    Text(player.episode?.speakers ?? "")
                        .font(.system(size: 20))
                        .foregroundStyle(Color(white: 0.68))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.top, 20)

                Spacer()
                TalkButton(talk: talk)
                    .frame(maxWidth: .infinity)
                Spacer()

                Button { talk.playPause() } label: {
                    Image(systemName: playIcon)
                        .font(.system(size: 44))
                        .foregroundStyle(.white)
                        .frame(width: 112, height: 112)
                        .background(Circle().fill(Color(white: 0.11)))
                }
                .accessibilityLabel(playLabel)
                .frame(maxWidth: .infinity)
                .disabled(player.episode == nil || talk.phase == .resuming)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(false)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            talk.location.start()
            talk.startWarming()
            SpikeLog.shared.event("drive view opened")
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            talk.location.stop()
            talk.stopWarming()
            SpikeLog.shared.event("drive view closed")
        }
    }

    private var playIcon: String {
        if talk.inConversation { return "play.fill" }
        return player.isPlaying ? "pause.fill" : "play.fill"
    }

    private var playLabel: String {
        if talk.inConversation { return "Drop question and resume" }
        return player.isPlaying ? "Pause" : "Play"
    }
}

private struct TalkButton: View {
    let talk: TalkController

    private static let idle = Color(red: 0x2C / 255, green: 0x2C / 255, blue: 0x2E / 255)
    private static let listen = Color(red: 0x0A / 255, green: 0x84 / 255, blue: 1)
    private static let answer = Color(red: 0x5E / 255, green: 0x5C / 255, blue: 0xE6 / 255)

    var body: some View {
        let phase = talk.phase
        let qa = [.connecting, .listening, .thinking, .answering].contains(phase)
        let fill = phase == .answering ? Self.answer : qa ? Self.listen : Self.idle
        let haloScale = phase == .listening ? 1 + CGFloat(talk.level) * 0.16
            : phase == .answering ? 1.06 : 1

        ZStack {
            if qa {
                Circle()
                    .fill((phase == .answering ? Self.answer : Self.listen).opacity(0.32))
                    .frame(width: 260, height: 260)
                    .scaleEffect(haloScale)
                    .animation(.easeOut(duration: 0.12), value: talk.level)
            } else {
                Circle().stroke(Color(white: 0.11), lineWidth: 5)
                    .frame(width: 290, height: 290)
                Circle().trim(from: 0, to: talk.player.progress)
                    .stroke(Color(white: 0.56), style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 290, height: 290)
            }
            Button { talk.talk() } label: {
                ZStack {
                    Circle().fill(fill)
                    icon(phase)
                    if phase == .connecting || phase == .thinking {
                        Spinner().frame(width: 262, height: 262)
                    }
                }
                .frame(width: 250, height: 250)
            }
            .buttonStyle(PressScale())
            .accessibilityLabel(label(phase))
            .disabled(talk.player.episode == nil)
            .animation(.easeOut(duration: 0.25), value: phase)
        }
        .frame(width: 300, height: 300)
    }

    @ViewBuilder private func icon(_ phase: TalkController.Phase) -> some View {
        switch phase {
        case .answering:
            Image(systemName: "waveform").font(.system(size: 110, weight: .semibold)).foregroundStyle(.white)
                .symbolEffect(.variableColor.iterative, options: .repeating)
        case .resuming:
            Image(systemName: "gobackward.5").font(.system(size: 110)).foregroundStyle(.white)
        default:
            Image(systemName: "mic.fill").font(.system(size: 100)).foregroundStyle(.white)
        }
    }

    private func label(_ phase: TalkController.Phase) -> String {
        switch phase {
        case .idle: "Talk"
        case .connecting: "Connecting"
        case .listening: "Finish question"
        case .thinking: "Thinking"
        case .answering: "Interrupt"
        case .resuming: "Resuming"
        }
    }
}

private struct Spinner: View {
    @State private var on = false
    var body: some View {
        Circle().trim(from: 0, to: 0.22)
            .stroke(.white.opacity(0.9), style: StrokeStyle(lineWidth: 5, lineCap: .round))
            .rotationEffect(.degrees(on ? 360 : 0))
            .animation(.linear(duration: 0.8).repeatForever(autoreverses: false), value: on)
            .onAppear { on = true }
    }
}

private struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}
