import CoreAudio
import Foundation
import VoiceSwapDSP

/// Checks that can run from the command line, for development.
enum SelfTest {
    // MARK: Audio processing (no devices)

    static func dsp() -> Int32 {
        var failures = 0
        func check(_ ok: Bool, _ msg: String) { print((ok ? "PASS " : "FAIL ") + msg); if !ok { failures += 1 } }
        let sr = 48000.0

        /// Runs the engine on generated input, `seconds` long, in 64-sample callbacks like the real device.
        func run(_ e: OpaquePointer, seconds: Double, numIn: Int = 2, numOut: Int = 4,
                 input: (Int, Int) -> Float) -> [[Float]] {
            let total = Int(seconds * sr), block = 64
            var out = [[Float]](repeating: [Float](repeating: 0, count: total), count: numOut)
            let inBufs = (0..<numIn).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: block) }
            let outBufs = (0..<numOut).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: block) }
            defer { inBufs.forEach { $0.deallocate() }; outBufs.forEach { $0.deallocate() } }
            let inPtrs: [UnsafePointer<Float>?] = inBufs.map { UnsafePointer($0) }
            let outPtrs: [UnsafeMutablePointer<Float>?] = outBufs
            var pos = 0
            while pos < total {
                let n = min(block, total - pos)
                for c in 0..<numIn { for k in 0..<n { inBufs[c][k] = input(c, pos + k) } }
                vs_process(e, inPtrs, Int32(numIn), outPtrs, Int32(numOut), Int32(n))
                for c in 0..<numOut { for k in 0..<n { out[c][pos + k] = outBufs[c][k] } }
                pos += n
            }
            return out
        }
        func tone(_ x: [Float], _ f: Double, from: Double) -> Double {   // amplitude of one frequency (Goertzel)
            let start = Int(from * sr)
            var re = 0.0, im = 0.0
            for i in start..<x.count { let p = 2 * Double.pi * f * Double(i) / sr; re += Double(x[i]) * cos(p); im += Double(x[i]) * sin(p) }
            return 2 * hypot(re, im) / Double(x.count - start)
        }
        func freq(_ x: [Float], from: Double) -> Double {   // zero-crossing frequency
            let start = Int(from * sr); var zc = 0
            for i in (start + 1)..<x.count where x[i - 1] < 0 && x[i] >= 0 { zc += 1 }
            return Double(zc) / (Double(x.count - start) / sr)
        }
        func rms(_ x: [Float], _ a: Double, _ b: Double) -> Double {
            let i0 = Int(a * sr), i1 = Int(b * sr)
            return sqrt(x[i0..<i1].reduce(0.0) { $0 + Double($1) * Double($1) } / Double(i1 - i0))
        }
        let db = { (x: Double) in 20 * log10(x + 1e-12) }

        // 1. Pitch accuracy (solo: knob A shifts your own voice).
        for st in [-12.0, -5, 3, 7, 12] {
            let e = vs_create(sr)!; defer { vs_destroy(e) }
            vs_set_routing(e, 0, -1, 0, 1, -1, -1); vs_set_mode(e, 1, 1)
            vs_set_levels(e, 1, 1, 1, 1); vs_set_noise(e, 0, -100); vs_set_semitones(e, 0, Float(st))
            let out = run(e, seconds: 3) { c, i in c == 0 ? Float(0.3 * sin(2 * .pi * 220 * Double(i) / sr)) : 0 }
            let want = 220 * pow(2, st / 12), got = freq(out[0], from: 1)
            let cents = 1200 * log2(got / want)
            check(abs(cents) < 10, String(format: "pitch %+.0f st: want %.1f Hz, got %.1f Hz (%.1f cents)", st, want, got, cents))
        }

        // 2. Routing: A's knob at +12 shifts B's voice; who hears what in both modes.
        for both in [1, 0] {
            let e = vs_create(sr)!; defer { vs_destroy(e) }
            vs_set_routing(e, 0, 1, 0, 1, 2, 3); vs_set_mode(e, 0, Int32(both))
            vs_set_levels(e, 1, 1, 1, 1); vs_set_noise(e, 0, -100)
            vs_set_semitones(e, 0, 12); vs_set_semitones(e, 1, 0)
            let out = run(e, seconds: 2) { c, i in Float(0.2 * sin(2 * .pi * (c == 0 ? 200 : 300) * Double(i) / sr)) }
            let a = (tone(out[0], 200, from: 1), tone(out[0], 300, from: 1), tone(out[0], 600, from: 1))
            let b = (tone(out[2], 200, from: 1), tone(out[2], 300, from: 1), tone(out[2], 600, from: 1))
            let name = both == 1 ? "both hear the change" : "only the knob holder"
            check(a.0 > 0.1 && a.1 < 0.02 && a.2 > 0.1, String(format: "[%@] A hears own voice (%.2f) + B shifted up (%.2f), not B unshifted (%.2f)", name, a.0, a.2, a.1))
            if both == 1 {
                check(b.0 > 0.1 && b.1 < 0.02 && b.2 > 0.1, String(format: "[%@] B hears A (%.2f) + own voice shifted (%.2f), not own unshifted (%.2f)", name, b.0, b.2, b.1))
            } else {
                check(b.0 > 0.1 && b.1 > 0.1 && b.2 < 0.02, String(format: "[%@] B hears A (%.2f) + own voice natural (%.2f), not shifted (%.2f)", name, b.0, b.1, b.2))
            }
            check(rms(out[1], 1, 2) > 0.05 && rms(out[3], 1, 2) > 0.05, "[\(name)] both ears of both headphones get sound")
        }

        // 3. Noise gate at -40 dB: background hiss muted, speech passes.
        do {
            let e = vs_create(sr)!; defer { vs_destroy(e) }
            vs_set_routing(e, 0, -1, 0, 1, -1, -1); vs_set_mode(e, 1, 1)
            vs_set_levels(e, 1, 1, 1, 1); vs_set_noise(e, 0, -40)
            var seed: UInt32 = 1
            let out = run(e, seconds: 3) { c, i in
                guard c == 0 else { return 0 }
                seed = seed &* 1664525 &+ 1013904223
                let hiss = (Float(seed >> 8) / Float(1 << 24) * 2 - 1) * 0.0055
                return hiss + (i >= Int(sr) && i < Int(2 * sr) ? Float(0.25 * sin(2 * .pi * 200 * Double(i) / sr)) : 0)
            }
            let hiss = db(rms(out[0], 0.5, 0.95)), speech = db(rms(out[0], 1.1, 1.9))
            check(hiss < -75, String(format: "gate mutes -50 dB hiss (out %.1f dB)", hiss))
            check(speech > -17, String(format: "gate passes speech (out %.1f dB)", speech))
        }

        // 4. Rumble filter: 50 Hz hum cut, 300 Hz voice kept.
        for (f, want) in [(50.0, false), (300.0, true)] {
            let e = vs_create(sr)!; defer { vs_destroy(e) }
            vs_set_routing(e, 0, -1, 0, 1, -1, -1); vs_set_mode(e, 1, 1); vs_set_levels(e, 1, 1, 1, 1); vs_set_noise(e, 1, -100)
            let out = run(e, seconds: 1) { c, i in c == 0 ? Float(0.3 * sin(2 * .pi * f * Double(i) / sr)) : 0 }
            let level = db(rms(out[0], 0.5, 1) / (0.3 / 2.0.squareRoot()))
            check(want ? level > -1 : level < -8, String(format: "rumble filter at %.0f Hz: %.1f dB", f, level))
        }

        // 5. Boost: +12 dB on Person B only makes B's headphones 4x louder; A's stay the same.
        do {
            let e = vs_create(sr)!; defer { vs_destroy(e) }
            vs_set_routing(e, 0, 1, 0, 0, 1, 1); vs_set_mode(e, 0, 1); vs_set_levels(e, 0, 1, 1, 1); vs_set_noise(e, 0, -100)
            vs_set_boost(e, 1, 4)
            let out = run(e, seconds: 1) { c, i in Float(0.05 * sin(2 * .pi * (c == 0 ? 220 : 330) * Double(i) / sr)) }
            let a = db(rms(out[0], 0.5, 1) / (0.05 / 2.0.squareRoot())), b = db(rms(out[1], 0.5, 1) / (0.05 / 2.0.squareRoot()))
            check(abs(a) < 0.5 && abs(b - 12) < 0.5, String(format: "boost: A %+.1f dB, B %+.1f dB (want 0 and +12)", a, b))
        }

        // 6. Loud voice with full boost stays under full scale.
        do {
            let e = vs_create(sr)!; defer { vs_destroy(e) }
            vs_set_routing(e, 0, 1, 0, 0, 1, 1); vs_set_mode(e, 0, 1); vs_set_levels(e, 1, 1, 1, 1); vs_set_noise(e, 0, -100)
            vs_set_boost(e, 0, 4)
            let out = run(e, seconds: 1) { c, i in Float(0.5 * sin(2 * .pi * 200 * Double(i) / sr)) }
            let peak = out[0].map { abs($0) }.max() ?? 0
            check(peak <= 0.951, String(format: "limiter keeps a boosted shout under full scale (peak %.2f)", peak))
        }

        // 7. Speed: how much of real time the engine uses for two people.
        do {
            let e = vs_create(sr)!; defer { vs_destroy(e) }
            vs_set_routing(e, 0, 1, 0, 1, 2, 3); vs_set_mode(e, 0, 1); vs_set_semitones(e, 0, 7); vs_set_semitones(e, 1, -5)
            let t0 = Date()
            _ = run(e, seconds: 10) { c, i in Float(0.2 * sin(2 * .pi * (c == 0 ? 180 : 240) * Double(i) / sr)) }
            let used = Date().timeIntervalSince(t0) / 10 * 100
            check(used < 20, String(format: "engine uses %.1f%% of real time for two people (includes test overhead)", used))
        }

        print(failures == 0 ? "All DSP checks passed." : "\(failures) DSP check(s) failed.")
        return failures == 0 ? 0 : 1
    }

    // MARK: Real devices (silent)

    static func devices() -> Int32 {
        let list = CA.listDevices()
        print("Devices:")
        for d in list {
            print("  \(d.displayName) — in \(d.inputChannels), out \(d.outputChannels)\(d.isUSB ? ", USB" : "") — \(d.uid)")
        }
        let ins = list.filter { $0.inputChannels > 0 }
        guard let twins = Dictionary(grouping: ins, by: \.name).values
                .map({ $0.sorted { $0.displayName < $1.displayName } })
                .first(where: { Set($0.map(\.physicalKey)).count >= 2 }) else {
            print("No pair of identical headsets found; nothing else to test."); return 1
        }
        let micA = twins[0], micB = twins[1]
        func hp(_ m: AudioDevice) -> AudioDevice? { list.first { $0.outputChannels > 0 && $0.physicalKey == m.physicalKey } }
        guard let outA = hp(micA), let outB = hp(micB) else { print("Could not match headphones to mics."); return 1 }
        print("Assignment: A = \(micA.displayName) (mic) + \(outA.displayName) (headphones); B = \(micB.displayName) + \(outB.displayName)")

        let order = [outA, micA, micB, outB]
        for d in order { CA.setSampleRate(d.id, 48000) }
        let agg: AudioDeviceID
        do { agg = try CA.createAggregate(subdeviceUIDs: order.map(\.uid), clockUID: outA.uid) } catch {
            print("FAIL creating the combined device: \(error.localizedDescription)"); return 1
        }
        defer { CA.destroyAggregate(agg) }
        let wantIn = order.reduce(0) { $0 + $1.inputChannels }, wantOut = order.reduce(0) { $0 + $1.outputChannels }
        var nIn = 0, nOut = 0
        for _ in 0..<60 {
            nIn = CA.channels(agg, input: true); nOut = CA.channels(agg, input: false)
            if nIn == wantIn && nOut == wantOut { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        print("Combined device: \(nIn) inputs (want \(wantIn)), \(nOut) outputs (want \(wantOut)), \(CA.sampleRate(agg)) Hz")
        guard nIn == wantIn && nOut == wantOut else { print("FAIL channel counts"); return 1 }

        // Output only (mics stay closed, so no microphone permission is needed); the engine outputs silence.
        let e = vs_create(CA.sampleRate(agg))!
        defer { vs_destroy(e) }
        var err = [CChar](repeating: 0, count: 256)
        guard let io = vs_io_start(agg, e, 0, Int32(nIn), Int32(nOut), 64, &err, Int32(err.count)) else {
            print("FAIL starting audio: \(String(cString: err))"); return 1
        }
        Thread.sleep(forTimeInterval: 1.0)
        let calls = vs_io_callbacks(io), frames = vs_io_last_frames(io)
        let buf = CA.scalar(agg, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, UInt32(0)) ?? 0
        vs_io_stop(io)
        let expected = 48000.0 / Double(max(frames, 1))
        print("Audio ran: \(calls) callbacks in 1 s of \(frames) frames (expected ≈ \(Int(expected))); device buffer \(buf) frames")
        print(String(format: "Estimated mic-to-ear delay: %.1f ms (plus 5–15 ms while a voice is shifted)", CA.roundTripMs(agg, bufferFrames: 64)))
        let ok = Double(calls) > expected * 0.8
        print(ok ? "PASS real-device audio path" : "FAIL too few callbacks")
        return ok ? 0 : 1
    }
}
