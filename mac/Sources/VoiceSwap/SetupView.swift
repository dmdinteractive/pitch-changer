import SwiftUI

struct SetupView: View {
    @EnvironmentObject var model: AppModel

    var solo: Bool { model.settings.experience == .solo }

    var body: some View {
        Form {
            personSection(0)
            if !solo { personSection(1) }

            if !model.warnings.isEmpty || !solo {
                Section {
                    ForEach(model.warnings, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.ink) }
                    if !solo { Button("Swap A ⇄ B") { model.swapPeople() }.buttonStyle(InkButtonStyle()) }
                } footer: {
                    Text("Identical headsets are numbered by the USB port they're plugged into, and a headset's mic and headphones share a number. Picking a mic also picks that headset's headphones. While running, talk into a headset to see its mic level move, and use Beep to hear which headphones play. Headphone volume is the headset's own macOS volume; the app puts it back to this level whenever audio starts. Use Extra boost only if 100% is still too quiet: a limiter stops loud voices from clipping, but a big boost squashes shouts.")
                }
            }

            Section("Sound") {
                slider("Knob range", $model.settings.range, 1...24, step: 1) { "±\(Int($0)) st" }
                if !solo {
                    Picker("Who hears the change", selection: $model.settings.shiftMode) {
                        Text("Both people").tag(ShiftMode.both)
                        Text("Only the knob holder").tag(ShiftMode.listener)
                    }
                }
                slider(solo ? "Voice level" : "Own voice level", $model.settings.selfLevel, 0...2) { "\(Int($0 * 100))%" }
                if !solo { slider("Other voice level", $model.settings.otherLevel, 0...2) { "\(Int($0 * 100))%" } }
                slider("Shifter grain", $model.settings.grainMs, 15...100, step: 1) { "\(Int($0)) ms" }
            }

            Section {
                Toggle("Rumble filter (cuts below 100 Hz)", isOn: $model.settings.rumble)
                slider("Noise gate", $model.settings.gateDb, -70...(-15), step: 1) { $0 <= -70 ? "off" : "\(Int($0)) dB" }
                Picker("Feedback guard", selection: $model.settings.feedbackGuardHz) {
                    Text("Off").tag(0.0)
                    Text("Gentle (4 Hz)").tag(4.0)
                    Text("Normal (8 Hz)").tag(8.0)
                    Text("Strong (12 Hz)").tag(12.0)
                }
                Toggle("Howl brake (turns screeching headphones down)", isOn: $model.settings.howlBrake)
            } header: { Text("Background noise and feedback") } footer: {
                Text("The noise gate mutes a mic while nobody is talking into it. Raise it until the black mark on the mic level sits just above the room noise but below speech. The feedback guard stops the headsets from screeching when their mics pick up their own ear cups: it nudges every voice up a few hertz, which you can't hear in speech but which stops sound looping round. If a headset still screeches, turn down Own voice level or the headphone volume.")
            }

            Section {
                Picker("Audio buffer", selection: $model.settings.bufferFrames) {
                    ForEach([32, 64, 128, 256], id: \.self) { Text("\($0) samples").tag($0) }
                }
                slider("Auto-center knobs after", $model.settings.idleReset, 0...120, step: 5) { $0 == 0 ? "off" : "\(Int($0)) s" }
                Toggle("Start audio when the app opens", isOn: $model.settings.autoStart)
                LabeledContent("MIDI knobs", value: midiText)
            } header: { Text("Exhibit") } footer: {
                Text("A smaller buffer means less delay; raise it if you hear crackles. For an unattended exhibit, turn on auto-start (the app then opens in guest mode) and use View → Enter Full Screen.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Theme.paper)
        .font(Theme.type(13))
    }

    private var midiText: String {
        func t(_ m: MIDIMap?) -> String { m.map { "CC \($0.controller) ch \($0.channel + 1)" } ?? "none" }
        return solo ? t(model.settings.midiA) : "A: \(t(model.settings.midiA)) · B: \(t(model.settings.midiB))"
    }

    @ViewBuilder
    private func personSection(_ who: Int) -> some View {
        let micBinding = Binding<String>(
            get: { (who == 0 ? model.settings.micA : model.settings.micB)?.uid ?? "" },
            set: { model.setMic(who, uid: $0) })
        let mic = who == 0 ? model.settings.micA : model.settings.micB
        let micDev = model.device(mic?.uid)
        let out = who == 0 ? model.settings.outA : model.settings.outB
        let outDev = model.device(out?.uid)

        Section(solo ? "You" : "Person \(who == 0 ? "A" : "B")") {
            Picker("Mic", selection: micBinding) {
                if mic != nil && micDev == nil { Text("Not connected").tag(mic!.uid) }
                ForEach(model.inputs) { Text($0.displayName).tag($0.uid) }
            }
            if let d = micDev, d.inputChannels > 1 {
                Picker("Mic input", selection: micChannel(who)) {
                    ForEach(0..<d.inputChannels, id: \.self) { Text("Input \($0 + 1)").tag($0) }
                }
            }
            Picker("Headphones", selection: outUID(who)) {
                if out != nil && outDev == nil { Text("Not connected").tag(out!.uid) }
                ForEach(model.outputs) { Text($0.displayName).tag($0.uid) }
            }
            if let d = outDev {
                Picker("Channels", selection: outChannels(who)) {
                    ForEach(channelOptions(d.outputChannels), id: \.self) { o in Text(o.label).tag(o.pair) }
                }
            }
            if let current = model.headphoneVolume(who) {
                slider("Headphone volume",
                       Binding(get: { (who == 0 ? model.settings.headphoneVolumeA : model.settings.headphoneVolumeB) ?? current },
                               set: { model.setHeadphoneVolume(who, $0) }),
                       0...1) { "\(Int(($0 * 100).rounded()))%" }
            }
            slider("Extra boost", who == 0 ? $model.settings.boostA : $model.settings.boostB, 0...12, step: 1) {
                $0 == 0 ? "off" : "+\(Int($0)) dB"
            }
            slider("Mic trim", who == 0 ? $model.settings.trimA : $model.settings.trimB, 0...4) { String(format: "%.2f×", $0) }
            LabeledContent("Mic level") {
                MeterView(db: model.micDb[who], gateDb: model.settings.gateDb, gateOpen: model.gateOpen[who])
            }
            HStack {
                Button("Beep") { model.beep(who) }.buttonStyle(InkButtonStyle()).disabled(!model.running)
                Button(model.midiLearn == who ? "Turn a MIDI knob…" : "Map MIDI knob") {
                    model.midiLearn = model.midiLearn == who ? nil : who
                }
                .buttonStyle(InkButtonStyle(filled: model.midiLearn == who))
            }
        }
    }

    private struct ChannelOption: Hashable { let pair: [Int]; let label: String }

    private func channelOptions(_ n: Int) -> [ChannelOption] {
        if n == 1 { return [ChannelOption(pair: [0, 0], label: "Mono")] }
        var o: [ChannelOption] = []
        if n == 2 {
            o.append(ChannelOption(pair: [0, 1], label: "Both ears"))
        } else {
            for c in stride(from: 0, to: n - 1, by: 2) { o.append(ChannelOption(pair: [c, c + 1], label: "Outputs \(c + 1)–\(c + 2)")) }
        }
        for c in 0..<n {
            o.append(ChannelOption(pair: [c, c], label: n == 2 ? (c == 0 ? "Left ear only" : "Right ear only") : "Output \(c + 1) only"))
        }
        return o
    }

    private func micChannel(_ who: Int) -> Binding<Int> {
        Binding(get: { (who == 0 ? model.settings.micA : model.settings.micB)?.channel ?? 0 },
                set: { ch in
                    if who == 0 { model.settings.micA?.channel = ch } else { model.settings.micB?.channel = ch }
                })
    }

    private func outUID(_ who: Int) -> Binding<String> {
        Binding(get: { (who == 0 ? model.settings.outA : model.settings.outB)?.uid ?? "" },
                set: { uid in
                    let n = model.device(uid)?.outputChannels ?? 2
                    let o = OutChoice(uid: uid, left: 0, right: min(1, n - 1))
                    if who == 0 { model.settings.outA = o } else { model.settings.outB = o }
                })
    }

    private func outChannels(_ who: Int) -> Binding<[Int]> {
        Binding(get: { let o = who == 0 ? model.settings.outA : model.settings.outB; return [o?.left ?? 0, o?.right ?? 1] },
                set: { p in
                    if who == 0 { model.settings.outA?.left = p[0]; model.settings.outA?.right = p[1] }
                    else { model.settings.outB?.left = p[0]; model.settings.outB?.right = p[1] }
                })
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, step: Double? = nil,
                        format: @escaping (Double) -> String) -> some View {
        LabeledContent(title) {
            HStack {
                if let step { Slider(value: value, in: range, step: step) } else { Slider(value: value, in: range) }
                Text(format(value.wrappedValue)).monospacedDigit().foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
            }
        }
    }
}
