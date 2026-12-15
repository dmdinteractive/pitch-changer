import SwiftUI

// MARK: - Root

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Group {
            if model.operatorMode { OperatorView() } else { GuestView() }
        }
        .background(Theme.paper)
        .preferredColorScheme(.light)
        .tint(Theme.teal)
        .frame(minWidth: 960, minHeight: 600)
    }
}

// MARK: - Guest mode: no buttons, just the waves

struct GuestView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 32)
            Stations()
            Spacer(minLength: 32)
            VStack(spacing: 10) {
                Rectangle().fill(Theme.ink).frame(height: 1).frame(maxWidth: 660)
                Text(footer)
                    .font(Theme.type(14))
                    .foregroundStyle(model.statusIsError ? Theme.ink : Theme.grey)
            }
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.paper)
    }

    private var footer: String {
        if model.statusIsError { return model.status }
        if !model.running { return "Not running · press ⌘, for setup" }
        return "Palace of Delights · Voice Swap"
    }
}

/// One or two stations side by side, divided by a hairline, like panels of a diagram.
struct Stations: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            GuestStation(who: 0).frame(maxWidth: .infinity)
            if model.settings.experience == .duo {
                Rectangle().fill(Theme.ink).frame(width: 1).frame(maxHeight: 340)
                GuestStation(who: 1).frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 40)
    }
}

struct GuestStation: View {
    @EnvironmentObject var model: AppModel
    let who: Int

    private var solo: Bool { model.settings.experience == .solo }

    var body: some View {
        // The voice this slider changes: the other person's (solo: your own).
        let voice = solo ? 0 : 1 - who
        VStack(spacing: 22) {
            BoxedTitle(text: solo ? "You" : (who == 0 ? "Person A" : "Person B"))
            ChirpSlider(value: Binding(get: { model.knob[who] }, set: { model.setKnob(who, $0) }),
                        range: model.settings.range,
                        level: level(model.micDb[voice]))
                .frame(maxWidth: 620).frame(height: 190)
            Text(solo ? "Fig. 1. The pitch of your voice."
                      : "Fig. \(who + 1). The pitch of Person \(who == 0 ? "B" : "A")'s voice.")
                .font(Theme.type(15))
                .foregroundStyle(Theme.ink)
        }
        .padding(.horizontal, 28)
    }

    private func level(_ db: Double) -> Double { max(0, min(1, (db + 55) / 40)) }
}

// MARK: - The sine-wave slider

/// A pitch slider drawn as a sine wave whose frequency rises from left to right in proportion to
/// the pitch itself, so the picture of the wave and the sound of the voice match.
/// Drag anywhere on it; a MIDI knob or the keyboard moves it too.
struct ChirpSlider: View {
    @Binding var value: Double   // -1 = lowest, 0 = natural, +1 = highest
    var range: Double            // semitones at each end
    var level: Double = 0        // 0...1, loudness of the voice being changed

    private let inset: CGFloat = 18
    @State private var smoothedLevel = 0.0

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { g in
                TimelineView(.animation) { timeline in
                    Canvas { ctx, size in draw(ctx, size, t: timeline.date.timeIntervalSinceReferenceDate) }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { d in
                    let u = (d.location.x - inset) / max(1, g.size.width - 2 * inset)
                    var v = Double(max(0, min(1, u))) * 2 - 1
                    if abs(v) < 0.03 { v = 0 }   // gentle detent at natural pitch
                    value = v
                })
            }
            ZStack {
                HStack { Text("low"); Spacer(); Text("high") }
                Text("natural")
            }
            .font(Theme.type(13))
            .foregroundStyle(Theme.grey)
            .padding(.horizontal, inset - 6)
        }
        .onChange(of: level) { _, new in
            smoothedLevel += (new - smoothedLevel) * (new > smoothedLevel ? 0.5 : 0.08)
        }
    }

    /// The real pitch ratio from left end to right end, kept within what reads well on screen.
    private var ratio: Double { min(8, max(2.5, pow(2, 2 * range / 12))) }

    private func draw(_ ctx: GraphicsContext, _ size: CGSize, t: Double) {
        let w = size.width - 2 * inset, mid = size.height / 2
        guard w > 10 else { return }
        let r = ratio, lnr = log(r)
        let cycles = 9.0                              // total waves across the slider
        let f0 = cycles * lnr / (r - 1)               // waves per width at the left end
        let drift = t * 2 * .pi * 0.3                 // slow movement so the wave feels alive
        let amp = (mid - 12) * (0.55 + 0.45 * smoothedLevel)
        func y(_ u: Double) -> CGFloat { mid - amp * CGFloat(sin(2 * .pi * f0 * (pow(r, u) - 1) / lnr - drift)) }
        func x(_ u: Double) -> CGFloat { inset + CGFloat(u) * w }
        func wave(_ a: Double, _ b: Double) -> Path {
            var p = Path()
            let steps = max(2, Int(Double(w) * abs(b - a) / 1.5))
            for i in 0...steps {
                let u = a + (b - a) * Double(i) / Double(steps)
                i == 0 ? p.move(to: CGPoint(x: x(u), y: y(u))) : p.addLine(to: CGPoint(x: x(u), y: y(u)))
            }
            return p
        }

        let thumb = (max(-1, min(1, value)) + 1) / 2
        // Whole range, faint.
        ctx.stroke(wave(0, 1), with: .color(Theme.ink.opacity(0.22)), lineWidth: 1.5)
        // From natural to the current setting, in teal.
        if abs(thumb - 0.5) > 0.002 {
            ctx.stroke(wave(min(0.5, thumb), max(0.5, thumb)), with: .color(Theme.teal),
                       style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
        }
        // Natural-pitch ticks, top and bottom.
        var ticks = Path()
        ticks.move(to: CGPoint(x: x(0.5), y: 0)); ticks.addLine(to: CGPoint(x: x(0.5), y: 9))
        ticks.move(to: CGPoint(x: x(0.5), y: size.height - 9)); ticks.addLine(to: CGPoint(x: x(0.5), y: size.height))
        ctx.stroke(ticks, with: .color(Theme.ink), lineWidth: 1.5)
        // The marker: a hairline across the wave and a dot riding on it.
        var line = Path()
        line.move(to: CGPoint(x: x(thumb), y: 4)); line.addLine(to: CGPoint(x: x(thumb), y: size.height - 4))
        ctx.stroke(line, with: .color(Theme.ink), lineWidth: 1.5)
        let p = CGPoint(x: x(thumb), y: y(thumb))
        ctx.fill(Path(ellipseIn: CGRect(x: p.x - 7, y: p.y - 7, width: 14, height: 14)), with: .color(Theme.ink))
        ctx.fill(Path(ellipseIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)), with: .color(Theme.paper))
    }
}

// MARK: - Operator mode (⌘, to open, Esc to close)

struct OperatorView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                BoxedTitle(text: "Voice Swap · Setup", size: 20)
                Picker("", selection: $model.settings.experience) {
                    Text("Two people").tag(Experience.duo)
                    Text("Solo").tag(Experience.solo)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 190)
                Spacer()
                Text(model.status)
                    .font(Theme.type(13))
                    .foregroundStyle(model.statusIsError ? Theme.ink : Theme.grey)
                    .lineLimit(2).multilineTextAlignment(.trailing)
                Button("Center") { model.setKnob(0, 0); model.setKnob(1, 0) }.buttonStyle(InkButtonStyle())
                Button(model.running ? "Stop" : "Start") { model.toggle() }.buttonStyle(InkButtonStyle(filled: true))
                Button("Guest mode") { model.operatorMode = false }.buttonStyle(InkButtonStyle())
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
            Rectangle().fill(Theme.ink).frame(height: 1)
            HStack(spacing: 0) {
                Stations().frame(maxWidth: .infinity, maxHeight: .infinity)
                Rectangle().fill(Theme.ink).frame(width: 1)
                SetupView().frame(width: 430)
            }
            Rectangle().fill(Theme.ink).frame(height: 1)
            Text(model.latencyText.isEmpty
                 ? "Keys: Z / X = Person A down / up · N / M = Person B down / up · Space = start / stop · Esc = guest mode"
                 : model.latencyText)
                .font(Theme.type(12)).foregroundStyle(Theme.grey)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24).padding(.vertical, 8)
        }
        .background(Theme.paper)
    }
}

/// Mic level, -60...0 dB, in ink. The mark is the noise-gate threshold; the fill fades while the gate is closed.
struct MeterView: View {
    let db: Double, gateDb: Double, gateOpen: Bool

    var body: some View {
        GeometryReader { g in
            let frac = max(0, min(1, (db + 60) / 60))
            ZStack(alignment: .leading) {
                Rectangle().fill(Theme.teal.opacity(gateOpen ? 1 : 0.35)).frame(width: g.size.width * frac)
                if gateDb > -70 {
                    Rectangle().fill(Theme.ink).frame(width: 2)
                        .offset(x: g.size.width * max(0, min(1, (gateDb + 60) / 60)))
                }
            }
            .frame(width: g.size.width, height: g.size.height, alignment: .leading)
            .overlay(Rectangle().stroke(Theme.ink, lineWidth: 1))
        }
        .frame(height: 10)
    }
}
