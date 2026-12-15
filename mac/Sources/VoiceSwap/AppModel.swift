import AppKit
import AVFoundation
import CoreAudio
import Foundation
import VoiceSwapDSP

/// Everything the window shows, plus starting/stopping the audio engine.
final class AppModel: ObservableObject {
    @Published var settings = Settings.load() {
        didSet { settingsChanged(from: oldValue) }
    }
    @Published private(set) var devices: [AudioDevice] = []
    @Published var knob: [Double] = [0, 0] { didSet { applyKnobs() } }   // -1...1 per person

    @Published private(set) var running = false
    @Published private(set) var status = "Press Start when the headsets are on."
    @Published private(set) var statusIsError = false
    @Published private(set) var latencyText = ""
    @Published private(set) var micDb: [Double] = [-120, -120]
    @Published private(set) var gateOpen: [Bool] = [true, true]
    @Published var midiLearn: Int?
    /// Operator mode shows setup controls; guest mode shows only the waves. ⌘, toggles, Esc returns to guests.
    @Published var operatorMode = false
    private var lastBrakeDb = [0.0, 0.0]

    private var engine: OpaquePointer?
    private var io: OpaquePointer?
    private var aggregate: AudioDeviceID = 0
    private var watcher: DeviceWatcher?
    private var timer: Timer?
    private var lastTouch = Date()
    private var waitingForDevices = false
    private var restartWork: DispatchWorkItem?

    init() {
        refreshDevices()
        watcher = DeviceWatcher { [weak self] in self?.devicesChanged() }
        startMIDI()
        operatorMode = !settings.autoStart
        if settings.autoStart { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.start() } }
    }

    // MARK: Devices

    var inputs: [AudioDevice] { devices.filter { $0.inputChannels > 0 } }
    var outputs: [AudioDevice] { devices.filter { $0.outputChannels > 0 } }
    func device(_ uid: String?) -> AudioDevice? { devices.first { $0.uid == uid } }

    func refreshDevices() {
        devices = CA.listDevices()
        autoAssign()
    }

    /// First run: pick devices. Two identical headsets -> A gets #1, B gets #2, each with its own headphones.
    /// Saved choices are kept even when unplugged, so the same headset goes back to the same person.
    private func autoAssign() {
        var s = settings
        let ins = inputs
        guard !ins.isEmpty else { return }
        let twins = Dictionary(grouping: ins, by: \.name).values
            .map { $0.sorted { $0.displayName < $1.displayName } }
            .first { Set($0.map(\.physicalKey)).count >= 2 }
        let defaultIn = CA.defaultDevice(input: true).flatMap { id in ins.first { $0.id == id } } ?? ins[0]
        if s.micA == nil { s.micA = MicChoice(uid: (twins?[0] ?? defaultIn).uid) }
        if s.micB == nil {
            let pick = twins?.first { $0.uid != s.micA?.uid } ?? defaultIn
            s.micB = MicChoice(uid: pick.uid)
        }
        if s.outA == nil { s.outA = headphones(for: s.micA) ?? defaultOutput() }
        if s.outB == nil { s.outB = headphones(for: s.micB) ?? defaultOutput() }
        if s != settings { settings = s }
    }

    /// The headphones that belong to the same headset as this mic.
    func headphones(for mic: MicChoice?) -> OutChoice? {
        guard let mic, let m = device(mic.uid) else { return nil }
        let match = outputs.first { $0.physicalKey == m.physicalKey }
        return match.map { OutChoice(uid: $0.uid, left: 0, right: min(1, $0.outputChannels - 1)) }
    }

    private func defaultOutput() -> OutChoice? {
        let outs = outputs
        guard let d = CA.defaultDevice(output: ()).flatMap({ id in outs.first { $0.id == id } }) ?? outs.first else { return nil }
        return OutChoice(uid: d.uid, left: 0, right: min(1, d.outputChannels - 1))
    }

    func setMic(_ who: Int, uid: String) {
        var s = settings
        let mic = MicChoice(uid: uid, channel: 0)
        if who == 0 { s.micA = mic } else { s.micB = mic }
        if let hp = headphones(for: mic) { if who == 0 { s.outA = hp } else { s.outB = hp } }
        settings = s
    }

    func swapPeople() {
        var s = settings
        (s.micA, s.micB) = (s.micB, s.micA)
        (s.outA, s.outB) = (s.outB, s.outA)
        (s.trimA, s.trimB) = (s.trimB, s.trimA)
        (s.headphoneVolumeA, s.headphoneVolumeB) = (s.headphoneVolumeB, s.headphoneVolumeA)
        (s.boostA, s.boostB) = (s.boostB, s.boostA)
        settings = s
    }

    /// Problems that would stop each person from getting their own mic and headphones.
    var warnings: [String] {
        var w: [String] = []
        let s = settings
        for (label, uid) in [("A's mic", s.micA?.uid), ("A's headphones", s.outA?.uid)] + (s.experience == .duo ? [("B's mic", s.micB?.uid), ("B's headphones", s.outB?.uid)] : []) {
            if let uid, device(uid) == nil { w.append("\(label) is not connected.") }
        }
        guard s.experience == .duo else { return w }
        if let a = s.micA, a == s.micB { w.append("Both people are on the same mic.") }
        if let a = s.outA, let b = s.outB, a.uid == b.uid, a.left == b.left || a.right == b.right {
            w.append("Both people are on the same headphones.")
        }
        for (who, mic, out) in [("A", s.micA, s.outA), ("B", s.micB, s.outB)] {
            if let hp = headphones(for: mic), let out, hp.uid != out.uid, device(out.uid)?.isUSB == true {
                w.append("Person \(who)'s mic and headphones are on different headsets.")
            }
        }
        return w
    }

    private func devicesChanged() {
        refreshDevices()
        if running, !usedDevicesPresent() {
            stop()
            waitingForDevices = true
            setStatus("A headset was unplugged. Plug it back in and audio will restart.", error: true)
        } else if waitingForDevices, usedDevicesPresent() {
            waitingForDevices = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.start() }   // let the device settle
        }
    }

    private func usedDevicesPresent() -> Bool {
        let s = settings
        let uids = [s.micA?.uid, s.outA?.uid] + (s.experience == .duo ? [s.micB?.uid, s.outB?.uid] : [])
        return uids.allSatisfy { $0.map { device($0) != nil } ?? false }
    }

    // MARK: Start / stop

    func toggle() { running ? stop() : start() }

    func start() {
        guard !running else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                DispatchQueue.main.async {
                    if ok { self.start() } else { self.setStatus("Microphone access was denied. Allow it in System Settings → Privacy & Security → Microphone.", error: true) }
                }
            }
            return
        default:
            setStatus("Microphone access is off. Turn on Voice Swap in System Settings → Privacy & Security → Microphone.", error: true)
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
            return
        }
        do { try startAudio() } catch {
            stopAudio()
            setStatus(error.localizedDescription, error: true)
        }
    }

    private struct Plan { var mic: [(AudioDevice, Int)?]; var out: [(AudioDevice, Int, Int)?] }

    private func makePlan() throws -> Plan {
        let s = settings, solo = s.experience == .solo
        func mic(_ c: MicChoice?, _ who: String) throws -> (AudioDevice, Int) {
            guard let c, let d = device(c.uid) else { throw CoreAudioError.message("\(who) mic is not connected. Check Setup.") }
            return (d, min(c.channel, d.inputChannels - 1))
        }
        func out(_ c: OutChoice?, _ who: String) throws -> (AudioDevice, Int, Int) {
            guard let c, let d = device(c.uid) else { throw CoreAudioError.message("\(who) headphones are not connected. Check Setup.") }
            return (d, min(c.left, d.outputChannels - 1), min(c.right, d.outputChannels - 1))
        }
        return Plan(mic: [try mic(s.micA, solo ? "Your" : "Person A's"), solo ? nil : try mic(s.micB, "Person B's")],
                    out: [try out(s.outA, solo ? "Your" : "Person A's"), solo ? nil : try out(s.outB, "Person B's")])
    }

    private func startAudio() throws {
        let plan = try makePlan()
        applyHeadphoneVolume(0); applyHeadphoneVolume(1)
        // Every device involved, clock (person A's headphones) first, each listed once.
        var order: [AudioDevice] = []
        for d in [plan.out[0]?.0, plan.mic[0]?.0, plan.mic[1]?.0, plan.out[1]?.0].compactMap({ $0 })
            where !order.contains(where: { $0.uid == d.uid }) { order.append(d) }

        // All devices must run at one sample rate: 48 kHz if they all support it, else 44.1 kHz.
        let rate = [48000.0, 44100.0].first { r in
            order.allSatisfy { d in CA.availableRates(d.id).contains { $0.mMinimum <= r && r <= $0.mMaximum } }
        } ?? CA.sampleRate(order[0].id)
        for d in order { CA.setSampleRate(d.id, rate) }

        aggregate = try CA.createAggregate(subdeviceUIDs: order.map(\.uid), clockUID: order[0].uid)
        // Channels of the combined device come in sub-device order.
        var inOff: [String: Int] = [:], outOff: [String: Int] = [:]
        var nIn = 0, nOut = 0
        for d in order { inOff[d.uid] = nIn; outOff[d.uid] = nOut; nIn += d.inputChannels; nOut += d.outputChannels }
        var ready = false
        for _ in 0..<60 {   // the combined device takes a moment to appear
            if CA.channels(aggregate, input: true) == nIn && CA.channels(aggregate, input: false) == nOut { ready = true; break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard ready else { throw CoreAudioError.message("The audio devices could not be combined. Try unplugging and replugging the headsets.") }

        let sr = CA.sampleRate(aggregate)
        engine = vs_create(sr > 0 ? sr : rate)
        func micCh(_ i: Int) -> Int32 { plan.mic[i].map { Int32(inOff[$0.0.uid]! + $0.1) } ?? -1 }
        func outCh(_ i: Int, _ right: Bool) -> Int32 { plan.out[i].map { Int32(outOff[$0.0.uid]! + (right ? $0.2 : $0.1)) } ?? -1 }
        vs_set_routing(engine, micCh(0), micCh(1), outCh(0, false), outCh(0, true), outCh(1, false), outCh(1, true))
        applyAll()

        var err = [CChar](repeating: 0, count: 256)
        io = vs_io_start(aggregate, engine, 1, Int32(nIn), Int32(nOut), Int32(settings.bufferFrames), &err, Int32(err.count))
        guard io != nil else { throw CoreAudioError.message("Audio could not start: \(String(cString: err)).") }

        running = true
        let ms = CA.roundTripMs(aggregate, bufferFrames: settings.bufferFrames)
        latencyText = String(format: "Mic-to-ear delay ≈ %.0f ms + 5–15 ms while a voice is shifted · %.0f kHz · %d-sample buffer",
                             ms, rate / 1000, Int(CA.scalar(aggregate, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, UInt32(0)) ?? 0))
        if settings.experience == .solo {
            setStatus("Running · mic: \(plan.mic[0]!.0.displayName)")
        } else {
            setStatus("Running · A: \(plan.mic[0]!.0.displayName) · B: \(plan.mic[1]!.0.displayName)")
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
    }

    func stop() {
        stopAudio()
        waitingForDevices = false
        setStatus("Stopped.")
    }

    private func stopAudio() {
        timer?.invalidate(); timer = nil
        if let io { vs_io_stop(io) }
        io = nil
        if let engine { vs_destroy(engine) }
        engine = nil
        if aggregate != 0 { CA.destroyAggregate(aggregate); aggregate = 0 }
        running = false
        latencyText = ""
        micDb = [-120, -120]
    }

    private func restartSoon() {
        restartWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            self.stopAudio(); self.start()
        }
        restartWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    // MARK: Parameters

    private func settingsChanged(from old: Settings) {
        settings.save()
        if old.headphoneVolumeA != settings.headphoneVolumeA || old.outA != settings.outA { applyHeadphoneVolume(0) }
        if old.headphoneVolumeB != settings.headphoneVolumeB || old.outB != settings.outB { applyHeadphoneVolume(1) }
        if running && old.routingSignature != settings.routingSignature { restartSoon() }
        if old.range != settings.range { applyKnobs() }
        applyAll()
    }

    private func applyAll() {
        guard let engine else { return }
        let s = settings
        vs_set_mode(engine, s.experience == .solo ? 1 : 0, s.shiftMode == .both ? 1 : 0)
        vs_set_levels(engine, Float(s.selfLevel), Float(s.otherLevel), Float(s.trimA), Float(s.trimB))
        vs_set_noise(engine, s.rumble ? 1 : 0, Float(s.gateDb <= -70 ? -100 : s.gateDb))
        vs_set_grain(engine, Float(s.grainMs))
        vs_set_feedback_guard(engine, Float(s.feedbackGuardHz))
        vs_set_howl_brake(engine, s.howlBrake ? 1 : 0)
        vs_set_boost(engine, 0, Float(pow(10, s.boostA / 20)))
        vs_set_boost(engine, 1, Float(pow(10, s.boostB / 20)))
        applyKnobs()
    }

    // MARK: Headphone volume (the macOS volume of each headset)

    private func headphoneTarget(_ who: Int) -> (AudioDevice, [Int])? {
        guard let out = who == 0 ? settings.outA : settings.outB, let d = device(out.uid) else { return nil }
        return (d, [out.left, out.right])
    }

    /// The headphones' volume as macOS has it right now, or nil if they have no volume control.
    func headphoneVolume(_ who: Int) -> Double? {
        guard let (d, ch) = headphoneTarget(who) else { return nil }
        return CA.outputVolume(d.id, channels: ch)
    }

    func setHeadphoneVolume(_ who: Int, _ v: Double) {
        if who == 0 { settings.headphoneVolumeA = v } else { settings.headphoneVolumeB = v }
    }

    /// Puts the saved volume on the headset, so the exhibit always comes up at the same loudness.
    private func applyHeadphoneVolume(_ who: Int) {
        guard let v = who == 0 ? settings.headphoneVolumeA : settings.headphoneVolumeB,
              let (d, ch) = headphoneTarget(who) else { return }
        CA.setOutputVolume(d.id, v, channels: ch)
        objectWillChange.send()
    }

    private func applyKnobs() {
        guard let engine else { return }
        for w in 0..<2 { vs_set_semitones(engine, Int32(w), Float(knob[w] * settings.range)) }
    }

    func setKnob(_ who: Int, _ value: Double, touched: Bool = true) {
        knob[who] = max(-1, min(1, value))
        if touched { lastTouch = Date() }
    }

    func semitones(_ who: Int) -> Double { knob[who] * settings.range }

    func beep(_ who: Int) {
        guard let engine else { setStatus("Press Start first, then Beep.", error: true); return }
        vs_beep(engine, Int32(who))
    }

    private func tick() {
        guard let engine else { return }
        micDb = [Double(vs_meter_db(engine, 0)), Double(vs_meter_db(engine, 1))]
        gateOpen = [vs_gate_open(engine, 0) != 0, vs_gate_open(engine, 1) != 0]
        // Tell the operator (not the guests) when the howl brake has had to step in.
        let braked = (0..<2).map { Double(vs_howl_brake_db(engine, Int32($0))) }
        for w in 0..<2 where braked[w] < -2.5 && lastBrakeDb[w] >= -2.5 {
            let who = settings.experience == .solo ? "your" : "Person \(w == 0 ? "A" : "B")'s"
            setStatus("Feedback in \(who) headphones: turned them down \(Int(-braked[w].rounded())) dB. Lower Own voice level or Headphone volume.")
        }
        lastBrakeDb = braked
        if settings.idleReset > 0, Date().timeIntervalSince(lastTouch) > settings.idleReset {
            for w in 0..<2 where knob[w] != 0 { setKnob(w, abs(knob[w]) < 0.005 ? 0 : knob[w] * 0.97, touched: false) }
        }
    }

    private func setStatus(_ text: String, error: Bool = false) {
        status = text; statusIsError = error
    }

    // MARK: MIDI

    private func startMIDI() {
        let cb: vs_midi_cc_cb = { ctx, ch, cc, val in
            guard let ctx else { return }
            let model = Unmanaged<AppModel>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async { model.handleCC(channel: Int(ch), controller: Int(cc), value: Int(val)) }
        }
        vs_midi_start(cb, Unmanaged.passUnretained(self).toOpaque())
    }

    func handleCC(channel: Int, controller: Int, value: Int) {
        let map = MIDIMap(channel: channel, controller: controller)
        if let who = midiLearn {
            if who == 0 { settings.midiA = map } else { settings.midiB = map }
            midiLearn = nil
            setStatus("Person \(who == 0 ? "A" : "B") now uses MIDI controller \(controller) on channel \(channel + 1).")
        }
        let v = Double(value) / 127 * 2 - 1
        if settings.midiA == map { setKnob(0, v) }
        if settings.midiB == map { setKnob(1, v) }
    }

    // MARK: Keyboard

    func handleKey(_ chars: String) -> Bool {
        let step = 0.5 / settings.range
        switch chars.lowercased() {
        case "z": setKnob(0, knob[0] - step)
        case "x": setKnob(0, knob[0] + step)
        case "n": setKnob(1, knob[1] - step)
        case "m": setKnob(1, knob[1] + step)
        case " ": toggle()
        default: return false
        }
        return true
    }
}

extension CA {
    static func defaultDevice(output: Void) -> AudioDeviceID? { defaultDevice(input: false) }
}
