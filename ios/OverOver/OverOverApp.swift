import CoreText
import SwiftUI
import UIKit

@main
struct OverOverApp: App {
    init() {
        for name in ["Fredoka-Medium", "Fredoka-Bold"] {
            if let url = Bundle.main.url(forResource: name, withExtension: "ttf") {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
    }

    var body: some Scene {
        WindowGroup { RootView() }
    }
}

/// The look: bright toy colors, one thick dark outline, chunky buttons. Same values in android Toy.java.
/// The background color is the status: yellow ready, coral talking, teal listening, sky while getting back together.
private enum Toy {
    static let ink = Color(red: 0.106, green: 0.137, blue: 0.251)
    static let yellow = Color(red: 1, green: 0.851, blue: 0.353)
    static let pink = Color(red: 1, green: 0.616, blue: 0.753)
    static let coral = Color(red: 1, green: 0.42, blue: 0.506)
    static let teal = Color(red: 0.337, green: 0.773, blue: 0.698)
    static let sky = Color(red: 0.541, green: 0.863, blue: 0.941)

    static func medium(_ size: CGFloat) -> Font { .custom("Fredoka-Medium", size: size, relativeTo: .body) }
    static func bold(_ size: CGFloat) -> Font { .custom("Fredoka-Bold", size: size, relativeTo: .title) }
}

struct RootView: View {
    @StateObject private var radio = Radio()
    @Environment(\.scenePhase) private var phase

    private var back: Color {
        guard radio.screen == .talk, !radio.lost else { return Toy.sky }
        return radio.talking ? Toy.coral : radio.listening ? Toy.teal : Toy.yellow
    }

    var body: some View {
        ZStack {
            back.ignoresSafeArea()
            Group {
                switch radio.screen {
                case .home: HomeView(radio: radio)
                case .talk: TalkView(radio: radio)
                default: WaitingView(radio: radio)
                }
            }
            .frame(maxWidth: 520)
        }
        .animation(.easeOut(duration: 0.14), value: back)
        .preferredColorScheme(.light)
        .tint(Toy.ink)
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
                    Image("Hero").resizable().scaledToFit().frame(maxWidth: .infinity).frame(height: 170)
                        .accessibilityHidden(true)
                    Text("Over Over").font(Toy.bold(50)).accessibilityAddTraits(.isHeader)
                    Text("Talk phone to phone over Bluetooth and Wi-Fi. No signal, no load, no internet.")
                        .font(Toy.medium(17)).padding(.top, 2)
                    if let notice = radio.notice {
                        Text(notice)
                            .font(Toy.medium(17))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .background(Card(color: Toy.yellow))
                            .padding(.top, 16)
                        if radio.offerSettings {
                            Button("Open Settings") {
                                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                            }
                            .buttonStyle(Block(color: .white)).padding(.top, 12)
                        }
                    }
                    Spacer(minLength: 18)
                    Text("Your Name").font(Toy.bold(15))
                    TextField("Your Name", text: $radio.name)
                        .font(Toy.medium(20)).focused($naming).submitLabel(.done)
                        .textInputAutocapitalization(.words).disableAutocorrection(true)
                        .frame(minHeight: 32).padding(.horizontal, 16).padding(.vertical, 10)
                        .background(Card(color: .white)).padding(.top, 6)
                    Text("Turn on Bluetooth and Wi-Fi. One phone starts, the other joins.").font(Toy.medium(17)).padding(.top, 18)
                    Button("Start A Channel") { go(true) }
                        .buttonStyle(Block(color: Toy.pink)).padding(.top, 8)
                    Button("Join A Channel") { go(false) }
                        .buttonStyle(Block(color: Toy.yellow)).padding(.top, 10)
                }
                .foregroundColor(Toy.ink)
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

    private var title: String {
        switch radio.screen {
        case .starting: return "Waiting For The Other Phone"
        case .joining: return "Looking For A Channel"
        default: return "Connecting"
        }
    }

    private var hint: String {
        switch radio.screen {
        case .starting: return "On the other phone, open Over Over and tap Join A Channel. It will see “\(radio.myName)”."
        case .joining: return "On the other phone, open Over Over and tap Start A Channel."
        default: return "Joining \(radio.peer)."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(Toy.bold(34)).accessibilityAddTraits(.isHeader)
            Text(hint).font(Toy.medium(18)).padding(.top, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(radio.phones) { f in
                        Button(f.name) { radio.join(f) }
                            .buttonStyle(Block(color: Toy.yellow))
                            .accessibilityLabel("Join \(f.name)")
                    }
                    ProgressView().controlSize(.large).tint(Toy.ink).padding(.top, 16)
                }
                .padding(.top, 20)
                .padding(.horizontal, 2)
            }
            Button("Cancel") { radio.leave() }.buttonStyle(Block(color: .white))
        }
        .foregroundColor(Toy.ink)
        .padding(24)
    }
}

private struct TalkView: View {
    @ObservedObject var radio: Radio
    @GestureState private var holding = false
    @State private var sure = false

    init(radio: Radio) { self.radio = radio }

    private var status: String {
        if radio.lost { return radio.trouble ?? "Reconnecting by itself. Move closer to \(radio.peer)." }
        if radio.micBusy { return "The microphone is in use by another app." }
        if radio.talking { return "You are talking. Let go to listen." }
        return radio.listening ? "Talking to you now" : "Hold the button to talk"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(radio.peer).font(Toy.bold(38)).accessibilityAddTraits(.isHeader)
            Text(status).font(Toy.medium(20)).padding(.top, 2)
            HStack(spacing: 8) {
                Sign(name: "Bluetooth", live: radio.bluetooth != nil, otherwise: "Looking")
                Sign(name: "Wi-Fi", live: radio.wifi != nil, otherwise: radio.hasWifi ? "Not Shared" : "Off")
            }
            .padding(.top, 14)
            GeometryReader { g in
                let side = min(g.size.width, g.size.height)
                Group {
                    if radio.lost { AwayFace() }
                    else { Face(level: radio.level, talking: radio.talking, listening: radio.listening, away: false) }
                }
                    .frame(width: side, height: side)
                    .animation(.easeOut(duration: 0.1), value: radio.level)
                    .contentShape(Circle())
                    .gesture(DragGesture(minimumDistance: 0).updating($holding) { _, state, _ in state = true })
                    .accessibilityElement()
                    .accessibilityLabel(radio.talking ? "Stop talking" : "Talk")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { if radio.talking { radio.endTalk() } else { radio.beginTalk() } }
                    .frame(width: g.size.width, height: g.size.height)
            }
            .padding(.vertical, 16)
            // One stray tap in a pocket must not end the conversation.
            Button(sure ? "Tap Again To Leave" : "Leave Channel") {
                if sure {
                    radio.leave()
                } else {
                    sure = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { sure = false }
                }
            }
            .buttonStyle(Block(color: .white))
        }
        .foregroundColor(Toy.ink)
        .padding(24)
        // Unlike a gesture's end event, this also fires when iOS cancels the touch.
        .onChange(of: holding) { down in
            if down { radio.beginTalk() } else { radio.endTalk() }
        }
    }
}

/// While the other phone is away the ring breathes slowly, to show that the app is still looking.
private struct AwayFace: View {
    @State private var ring: CGFloat = 0

    var body: some View {
        Face(level: ring, talking: false, listening: false, away: true)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) { ring = 1 }
            }
    }
}

/// The talk button: a round toy face whose mouth and ring follow the voice level.
/// Drawn on a grid where the face has a radius of 100. The Android app and demo use the same numbers.
private struct Face: View, Animatable {
    var level: CGFloat
    let talking: Bool
    let listening: Bool
    let away: Bool

    var animatableData: CGFloat {
        get { level }
        set { level = newValue }
    }

    var body: some View {
        Canvas { context, size in
            var c = context
            let unit = min(size.width, size.height) / 2 * 0.8 / 100
            c.translateBy(x: size.width / 2, y: size.height / 2)
            c.scaleBy(x: unit, y: unit)
            if level > 0.01 {
                c.fill(oval(0, 0, 100 + 24 * level, 100 + 24 * level), with: .color(.white.opacity(0.45)))
            }
            c.fill(oval(0, 7, 96, 96), with: .color(Toy.ink))
            c.translateBy(x: 0, y: talking ? 4 : -5)
            let skin: Color = talking ? Toy.yellow : listening ? Toy.sky : away ? .white : Toy.pink
            c.fill(oval(0, 0, 96, 96), with: .color(skin))
            c.stroke(oval(0, 0, 92.5, 92.5), with: .color(Toy.ink), lineWidth: 7)
            var shine = Path()
            shine.addArc(center: .zero, radius: 76, startAngle: .degrees(200), endAngle: .degrees(238), clockwise: false)
            c.stroke(shine, with: .color(.white.opacity(0.85)), style: StrokeStyle(lineWidth: 7, lineCap: .round))
            let blush: Color = talking || listening ? Toy.pink : Toy.coral
            c.fill(oval(-57, 14, 14, 9), with: .color(blush))
            c.fill(oval(57, 14, 14, 9), with: .color(blush))
            let line = StrokeStyle(lineWidth: 8, lineCap: .round)
            if listening {
                c.stroke(curve(-46, -10, -34, -28, -22, -10), with: .color(Toy.ink), style: line)
                c.stroke(curve(22, -10, 34, -28, 46, -10), with: .color(Toy.ink), style: line)
            } else {
                c.fill(oval(-34, -14, 11, 11), with: .color(Toy.ink))
                c.fill(oval(34, -14, 11, 11), with: .color(Toy.ink))
                c.fill(oval(-30, -18, 3.6, 3.6), with: .color(.white))
                c.fill(oval(38, -18, 3.6, 3.6), with: .color(.white))
            }
            if talking {
                let h = 9 + 22 * level
                c.fill(oval(0, 30, 21, h), with: .color(Toy.ink))
                c.fill(oval(0, 30 + h * 0.5, 11, h * 0.36), with: .color(Toy.coral))
            } else if away {
                c.stroke(curve(-14, 30, 0, 18, 14, 30), with: .color(Toy.ink), style: line)
            } else {
                c.stroke(curve(-20, 14, 0, 40, 20, 14), with: .color(Toy.ink), style: line)
            }
        }
    }

    private func oval(_ x: CGFloat, _ y: CGFloat, _ rx: CGFloat, _ ry: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2))
    }

    private func curve(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: x0, y: y0))
        p.addQuadCurve(to: CGPoint(x: x2, y: y2), control: CGPoint(x: x1, y: y1))
        return p
    }
}

/// Shows which links are carrying the voice right now.
private struct Sign: View {
    let name: String
    let live: Bool
    let otherwise: String

    var body: some View {
        VStack(spacing: 0) {
            Text(name)
            Text(live ? "Connected" : otherwise)
        }
        .font(Toy.medium(15))
        .frame(maxWidth: .infinity, minHeight: 52)
        .background(Card(color: live ? .white : .clear))
        .accessibilityElement(children: .combine)
    }
}

private struct Card: View {
    let color: Color

    var body: some View {
        RoundedRectangle(cornerRadius: 20).fill(color)
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Toy.ink, lineWidth: 3))
    }
}

/// A block with a dark lower edge; pressing sinks it onto that edge.
private struct Block: ButtonStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Toy.bold(20))
            .multilineTextAlignment(.center)
            .foregroundColor(Toy.ink)
            .frame(maxWidth: .infinity, minHeight: 60)
            .padding(.horizontal, 12)
            .background(Card(color: color))
            .offset(y: configuration.isPressed ? 4 : 0)
            .background(RoundedRectangle(cornerRadius: 20).fill(Toy.ink).offset(y: 6))
            .padding(.bottom, 6)
            .contentShape(Rectangle())
    }
}
