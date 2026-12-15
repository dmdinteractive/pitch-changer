import SwiftUI

let colorA = Color(red: 1.0, green: 0.54, blue: 0.24)
let colorB = Color(red: 0.24, green: 0.78, blue: 1.0)
let panelColor = Color(red: 0.094, green: 0.106, blue: 0.133)
let appBackground = Color(red: 0.059, green: 0.067, blue: 0.082)

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var showSetup = true

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            HStack(spacing: 0) {
                stations.padding(20)
                if showSetup {
                    Divider()
                    SetupView().frame(width: 400)
                }
            }
            Divider()
            footer
        }
        .background(appBackground)
        .preferredColorScheme(.dark)
        .frame(minWidth: 960, minHeight: 640)
    }

    private var topBar: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Voice Swap").font(.title2.bold())
                Text(model.settings.experience == .solo ? "The knob changes the pitch of your own voice"
                                                        : "Each knob changes the pitch of the other person's voice")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("", selection: $model.settings.experience) {
                Text("Two people").tag(Experience.duo)
                Text("Solo").tag(Experience.solo)
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 200)
            Spacer()
            Text(model.status)
                .font(.callout)
                .foregroundStyle(model.statusIsError ? Color.red : (model.running ? Color.green : Color.secondary))
                .lineLimit(2).multilineTextAlignment(.trailing)
            Button(showSetup ? "Hide Setup" : "Setup") { withAnimation { showSetup.toggle() } }
            Button(model.running ? "Stop" : "Start") { model.toggle() }
                .buttonStyle(.borderedProminent)
                .tint(model.running ? .red : .blue)
                .keyboardShortcut(.space, modifiers: [])
                .controlSize(.large)
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    private var stations: some View {
        HStack(spacing: 20) {
            StationView(who: 0)
            if model.settings.experience == .duo { StationView(who: 1) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack {
            Text(model.latencyText.isEmpty ? "Keys: Z / X = Person A down / up · N / M = Person B down / up · Space = Start / Stop"
                                           : model.latencyText)
            Spacer()
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 20).padding(.vertical, 8)
    }
}

struct StationView: View {
    @EnvironmentObject var model: AppModel
    let who: Int

    var solo: Bool { model.settings.experience == .solo }
    var color: Color { who == 0 ? colorA : colorB }

    var body: some View {
        VStack(spacing: 14) {
            Text(solo ? "You" : (who == 0 ? "Person A" : "Person B"))
                .font(.system(size: 28, weight: .bold)).foregroundStyle(color)
            MeterView(db: model.micDb[who], gateDb: model.settings.gateDb, gateOpen: model.gateOpen[who], color: color)
                .frame(maxWidth: 320).frame(height: 10)
            Text(solo ? "Your mic" : "\(who == 0 ? "A" : "B")'s mic").font(.caption).foregroundStyle(.secondary)
            KnobView(value: Binding(get: { model.knob[who] }, set: { model.setKnob(who, $0) }), color: color)
                .frame(width: 240, height: 240)
            Text(String(format: "%@%.1f st", model.semitones(who) > 0.05 ? "+" : "", model.semitones(who)))
                .font(.system(size: 34, weight: .bold).monospacedDigit())
            Text(solo ? "Changes the pitch of **your own** voice"
                      : "Changes the pitch of **Person \(who == 0 ? "B" : "A")'s** voice")
                .foregroundStyle(.secondary)
            HStack {
                Button("Center") { model.setKnob(who, 0) }
                Button(model.midiLearn == who ? "Turn a MIDI knob…" : "Map MIDI knob") {
                    model.midiLearn = model.midiLearn == who ? nil : who
                }
                .tint(model.midiLearn == who ? .orange : nil)
                .buttonStyle(.bordered)
                Button("Beep") { model.beep(who) }.disabled(!model.running)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(panelColor, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// Mic level, -60...0 dB. White mark = noise-gate threshold; dimmed while the gate is closed.
struct MeterView: View {
    let db: Double, gateDb: Double, gateOpen: Bool, color: Color

    var body: some View {
        GeometryReader { g in
            let frac = max(0, min(1, (db + 60) / 60))
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.4))
                RoundedRectangle(cornerRadius: 5).fill(color.opacity(gateOpen ? 1 : 0.35))
                    .frame(width: g.size.width * frac)
                if gateDb > -70 {
                    Rectangle().fill(Color.white).frame(width: 2)
                        .offset(x: g.size.width * max(0, min(1, (gateDb + 60) / 60)))
                }
            }
        }
    }
}

/// A rotary knob: drag up/down, double-click to center.
struct KnobView: View {
    @Binding var value: Double   // -1...1
    let color: Color
    @State private var dragStart: Double?

    private let sweep = 135.0

    var body: some View {
        GeometryReader { g in
            let size = min(g.size.width, g.size.height)
            let r = size / 2 - 14
            ZStack {
                ArcShape(from: -sweep, to: sweep, radius: r)
                    .stroke(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 14, lineCap: .round))
                ArcShape(from: min(0, value * sweep), to: max(0, value * sweep), radius: r)
                    .stroke(color, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                    .opacity(abs(value) < 0.004 ? 0 : 1)
                Circle().fill(Color(white: 0.16)).overlay(Circle().stroke(Color(white: 0.27), lineWidth: 2))
                    .frame(width: r * 1.45, height: r * 1.45)
                Capsule().fill(Color.white).frame(width: 6, height: r * 0.55)
                    .offset(y: -r * 0.36)
                    .rotationEffect(.degrees(value * sweep))
                Text("low").font(.caption).foregroundStyle(.secondary).offset(x: -r * 0.78, y: r * 0.95)
                Text("high").font(.caption).foregroundStyle(.secondary).offset(x: r * 0.78, y: r * 0.95)
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { d in
                    if dragStart == nil { dragStart = value }
                    value = max(-1, min(1, dragStart! - d.translation.height / 160))
                }
                .onEnded { _ in dragStart = nil })
            .simultaneousGesture(TapGesture(count: 2).onEnded { value = 0 })
        }
    }
}

struct ArcShape: Shape {
    let from: Double, to: Double, radius: Double
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: radius,
                 startAngle: .degrees(from - 90), endAngle: .degrees(to - 90), clockwise: false)
        return p
    }
}
