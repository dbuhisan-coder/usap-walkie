import SwiftUI
import UIKit

@main
struct UsapApp: App {
    var body: some Scene {
        WindowGroup { RootView() }
    }
}

/// The background color is the status: yellow ready, red talking, green listening.
private enum Ink {
    static let yellow = Color(red: 1, green: 0.776, blue: 0.161)
    static let ink = Color(red: 0.102, green: 0.09, blue: 0.063)
    static let red = Color(red: 0.761, green: 0.165, blue: 0.071)
    static let green = Color(red: 0.039, green: 0.42, blue: 0.314)
}

struct RootView: View {
    @StateObject private var radio = Radio()
    @Environment(\.scenePhase) private var phase

    private var back: Color {
        guard radio.screen == .talk else { return Ink.yellow }
        return radio.talking ? Ink.red : radio.listening ? Ink.green : Ink.yellow
    }

    var body: some View {
        ZStack {
            back.ignoresSafeArea()
            Group {
                switch radio.screen {
                case .home: HomeView(radio: radio)
                case .talk: TalkView(radio: radio, back: back)
                default: WaitingView(radio: radio)
                }
            }
            .frame(maxWidth: 520)
        }
        .animation(.easeOut(duration: 0.14), value: back)
        .preferredColorScheme(back == Ink.yellow ? .light : .dark)
        .tint(Ink.ink)
        .onChange(of: phase) { p in
            if p != .active { radio.endTalk() }
        }
    }
}

private struct HomeView: View {
    @ObservedObject var radio: Radio
    @FocusState private var naming: Bool

    init(radio: Radio) { self.radio = radio }

    var body: some View {
        GeometryReader { g in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Usap").font(.system(size: 56, weight: .black)).accessibilityAddTraits(.isHeader)
                    Text("Talk phone to phone over Bluetooth. No signal, no load, no Wi-Fi.")
                        .font(.body).padding(.top, 4)
                    if let notice = radio.notice {
                        Text(notice)
                            .foregroundColor(Ink.yellow)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .background(Ink.ink, in: RoundedRectangle(cornerRadius: 14))
                            .padding(.top, 24)
                        if radio.offerSettings {
                            Button("Open Settings") {
                                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                            }
                            .buttonStyle(Action(solid: false)).padding(.top, 12)
                        }
                    }
                    Spacer(minLength: 32)
                    Text("Your Name").font(.subheadline.weight(.heavy))
                    TextField("Your Name", text: $radio.name)
                        .font(.title2).focused($naming).submitLabel(.done)
                        .textInputAutocapitalization(.words).disableAutocorrection(true)
                        .frame(minHeight: 48)
                    Rectangle().fill(Ink.ink).frame(height: 2)
                    Text("One phone starts. The other joins.").font(.body).padding(.top, 28)
                    Button("Start A Channel") { go(true) }
                        .buttonStyle(Action(solid: true)).padding(.top, 14)
                    Button("Join A Channel") { go(false) }
                        .buttonStyle(Action(solid: false)).padding(.top, 12)
                }
                .foregroundColor(Ink.ink)
                .padding(24)
                .frame(minHeight: g.size.height)
            }
        }
    }

    private func go(_ asHost: Bool) {
        naming = false
        radio.begin(asHost: asHost)
    }
}

private struct WaitingView: View {
    @ObservedObject var radio: Radio

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(radio.title).font(.largeTitle.weight(.black)).accessibilityAddTraits(.isHeader)
            Text(radio.hint).font(.body).padding(.top, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(radio.phones) { f in
                        Button(f.name) { radio.join(f) }
                            .buttonStyle(Action(solid: true))
                            .accessibilityLabel("Join \(f.name)")
                    }
                    ProgressView().controlSize(.large).tint(Ink.ink).padding(.top, 16)
                }
                .padding(.top, 20)
            }
            Button("Cancel") { radio.goHome() }.buttonStyle(Action(solid: false))
        }
        .foregroundColor(Ink.ink)
        .padding(24)
    }
}

private struct TalkView: View {
    @ObservedObject var radio: Radio
    let back: Color
    @GestureState private var holding = false

    init(radio: Radio, back: Color) {
        self.radio = radio
        self.back = back
    }

    private func barHeight(_ i: Int, _ disc: CGFloat) -> CGFloat {
        let shape: [CGFloat] = [0.45, 0.8, 1, 0.7, 0.4]
        return disc * (0.1 + 0.4 * radio.level * shape[i])
    }

    private var fore: Color { radio.talking || radio.listening ? .white : Ink.ink }
    private var status: String {
        if radio.micBusy { return "The microphone is in use by another app." }
        if radio.talking { return "You are talking. Let go to listen." }
        return radio.listening ? "Talking to you now" : "Hold the button to talk"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(radio.peer).font(.largeTitle.weight(.black)).accessibilityAddTraits(.isHeader)
            Text(status).font(.title3).padding(.top, 4)
            GeometryReader { g in
                let full = min(g.size.width, g.size.height), disc = full * 0.82
                ZStack {
                    Circle().fill(fore.opacity(0.27))
                        .frame(width: disc + (full - disc) * radio.level, height: disc + (full - disc) * radio.level)
                        .animation(.easeOut(duration: 0.1), value: radio.level)
                    Circle().fill(fore).frame(width: disc, height: disc).scaleEffect(radio.talking ? 0.96 : 1)
                    if radio.listening {
                        HStack(spacing: disc * 0.05) {
                            ForEach(0..<5, id: \.self) { i in
                                Capsule().frame(width: disc * 0.055, height: barHeight(i, disc))
                            }
                        }
                        .foregroundColor(back)
                        .animation(.easeOut(duration: 0.1), value: radio.level)
                    } else {
                        Image(systemName: "mic.fill").font(.system(size: disc * 0.38, weight: .semibold)).foregroundColor(back)
                    }
                }
                .contentShape(Circle())
                .gesture(DragGesture(minimumDistance: 0).updating($holding) { _, state, _ in state = true })
                .accessibilityElement()
                .accessibilityLabel(radio.talking ? "Stop talking" : "Talk")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { if radio.talking { radio.endTalk() } else { radio.beginTalk() } }
                .frame(width: g.size.width, height: g.size.height)
            }
            .padding(.vertical, 16)
            Button("Leave Channel") { radio.goHome() }.buttonStyle(Action(solid: false, line: fore))
        }
        .foregroundColor(fore)
        .padding(24)
        // Unlike a gesture's end event, this also fires when iOS cancels the touch.
        .onChange(of: holding) { down in
            if down { radio.beginTalk() } else { radio.endTalk() }
        }
    }
}

private struct Action: ButtonStyle {
    let solid: Bool
    var line = Ink.ink

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.title3.weight(.semibold))
            .multilineTextAlignment(.center)
            .foregroundColor(solid ? Ink.yellow : line)
            .frame(maxWidth: .infinity, minHeight: 60)
            .padding(.horizontal, 12)
            .background {
                if solid { RoundedRectangle(cornerRadius: 14).fill(Ink.ink) }
                else { RoundedRectangle(cornerRadius: 14).strokeBorder(line, lineWidth: 2) }
            }
            .contentShape(RoundedRectangle(cornerRadius: 14))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}
