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
            let e = vs_create(sr)!; defer { vs_destroy(e) }; vs_set_howl_brake(e, 0)   // steady test tones would look like a howl
            vs_set_routing(e, 0, -1, 0, 1, -1, -1); vs_set_mode(e, 1, 1)
            vs_set_levels(e, 1, 1, 1, 1); vs_set_noise(e, 0, -100); vs_set_semitones(e, 0, Float(st))
            let out = run(e, seconds: 3) { c, i in c == 0 ? Float(0.3 * sin(2 * .pi * 220 * Double(i) / sr)) : 0 }
            let want = 220 * pow(2, st / 12), got = freq(out[0], from: 1)
            let cents = 1200 * log2(got / want)
            check(abs(cents) < 10, String(format: "pitch %+.0f st: want %.1f Hz, got %.1f Hz (%.1f cents)", st, want, got, cents))
        }

        // 2. Routing: A's knob at +12 shifts B's voice; who hears what in both modes.
        for both in [1, 0] {
            let e = vs_create(sr)!; defer { vs_destroy(e) }; vs_set_howl_brake(e, 0)   // steady test tones would look like a howl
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
            let e = vs_create(sr)!; defer { vs_destroy(e) }; vs_set_howl_brake(e, 0)   // steady test tones would look like a howl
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
            let e = vs_create(sr)!; defer { vs_destroy(e) }; vs_set_howl_brake(e, 0)   // steady test tones would look like a howl
            vs_set_routing(e, 0, -1, 0, 1, -1, -1); vs_set_mode(e, 1, 1); vs_set_levels(e, 1, 1, 1, 1); vs_set_noise(e, 1, -100)
            let out = run(e, seconds: 1) { c, i in c == 0 ? Float(0.3 * sin(2 * .pi * f * Double(i) / sr)) : 0 }
            let level = db(rms(out[0], 0.5, 1) / (0.3 / 2.0.squareRoot()))
            check(want ? level > -1 : level < -8, String(format: "rumble filter at %.0f Hz: %.1f dB", f, level))
        }

        // 5. Boost: +12 dB on Person B only makes B's headphones 4x louder; A's stay the same.
        do {
            let e = vs_create(sr)!; defer { vs_destroy(e) }; vs_set_howl_brake(e, 0)   // steady test tones would look like a howl
            vs_set_routing(e, 0, 1, 0, 0, 1, 1); vs_set_mode(e, 0, 1); vs_set_levels(e, 0, 1, 1, 1); vs_set_noise(e, 0, -100)
            vs_set_boost(e, 1, 4)
            let out = run(e, seconds: 1) { c, i in Float(0.05 * sin(2 * .pi * (c == 0 ? 220 : 330) * Double(i) / sr)) }
            let a = db(rms(out[0], 0.5, 1) / (0.05 / 2.0.squareRoot())), b = db(rms(out[1], 0.5, 1) / (0.05 / 2.0.squareRoot()))
            check(abs(a) < 0.5 && abs(b - 12) < 0.5, String(format: "boost: A %+.1f dB, B %+.1f dB (want 0 and +12)", a, b))
        }

        // 6. Loud voice with full boost stays under full scale.
        do {
            let e = vs_create(sr)!; defer { vs_destroy(e) }; vs_set_howl_brake(e, 0)   // steady test tones would look like a howl
            vs_set_routing(e, 0, 1, 0, 0, 1, 1); vs_set_mode(e, 0, 1); vs_set_levels(e, 1, 1, 1, 1); vs_set_noise(e, 0, -100)
            vs_set_boost(e, 0, 4)
            let out = run(e, seconds: 1) { c, i in Float(0.5 * sin(2 * .pi * 200 * Double(i) / sr)) }
            let peak = out[0].map { abs($0) }.max() ?? 0
            check(peak <= 0.951, String(format: "limiter keeps a boosted shout under full scale (peak %.2f)", peak))
        }

        // 7. Feedback guard: shifts a 1000 Hz tone up to 1008 Hz, with almost nothing left at 992 Hz.
        func level(_ x: [Float], _ f: Double, from: Double) -> Double {   // Goertzel level of one frequency
            let i0 = Int(from * sr), n = x.count - i0, w = 2 * .pi * f / sr
            var s1 = 0.0, s2 = 0.0
            for k in 0..<n { let s0 = Double(x[i0 + k]) + 2 * cos(w) * s1 - s2; s2 = s1; s1 = s0 }
            return sqrt(max(0, s1 * s1 + s2 * s2 - 2 * cos(w) * s1 * s2)) / Double(n) * 2
        }
        do {
            let e = vs_create(sr)!; defer { vs_destroy(e) }; vs_set_howl_brake(e, 0)   // steady test tones would look like a howl
            vs_set_routing(e, 0, -1, 0, 1, -1, -1); vs_set_mode(e, 1, 1); vs_set_levels(e, 1, 1, 1, 1); vs_set_noise(e, 0, -100)
            vs_set_feedback_guard(e, 8)
            let out = run(e, seconds: 2) { c, i in c == 0 ? Float(0.3 * sin(2 * .pi * 1000 * Double(i) / sr)) : 0 }
            let up = db(level(out[0], 1008, from: 1) / 0.3), down = db(level(out[0], 992, from: 1) / 0.3), orig = db(level(out[0], 1000, from: 1) / 0.3)
            check(abs(up) < 0.5 && down < -35 && orig < -35,
                  String(format: "feedback guard moves 1000 Hz to 1008 Hz (1008: %.1f dB, 992: %.1f dB, 1000: %.1f dB)", up, down, orig))
        }

        // 8. A howling headset: each person's headphones leak back into their own mic (and the other's),
        //    peaking at 2.5 kHz, 10 ms round trip, loud enough to howl at natural pitch. A short sound starts it.
        func howl(guardHz: Float, leakGain: Double = 0.45, brake: Bool = false, seed: UInt64 = 1) -> Double {
            let e = vs_create(sr)!; defer { vs_destroy(e) }
            vs_set_routing(e, 0, 1, 0, 1, 2, 3); vs_set_mode(e, 0, 1); vs_set_levels(e, 1.6, 1.2, 1, 1); vs_set_noise(e, 1, -100)
            vs_set_feedback_guard(e, guardHz); vs_set_howl_brake(e, brake ? 1 : 0)
            let block = 64, total = Int(6 * sr), delay = Int(0.010 * sr)
            // Leak path: band-pass at 2.5 kHz (Q 4), as an ear cup heard by a boom mic.
            let w0 = 2 * .pi * 2500 / sr, alpha = sin(w0) / (2 * 4)
            let b0 = alpha / (1 + alpha), a1 = -2 * cos(w0) / (1 + alpha), a2 = (1 - alpha) / (1 + alpha)
            var z = [[Double]](repeating: [0, 0, 0, 0], count: 2)      // x1 x2 y1 y2 per person
            func leak(_ p: Int, _ x: Double) -> Double {
                let y = b0 * x - b0 * z[p][1] - a1 * z[p][2] - a2 * z[p][3]
                z[p][1] = z[p][0]; z[p][0] = x; z[p][3] = z[p][2]; z[p][2] = y
                return y
            }
            var ring = [[Float]](repeating: [Float](repeating: 0, count: total + delay), count: 2)   // each person's headphones
            let inBufs = (0..<2).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: block) }
            let outBufs = (0..<4).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: block) }
            defer { inBufs.forEach { $0.deallocate() }; outBufs.forEach { $0.deallocate() } }
            let inPtrs: [UnsafePointer<Float>?] = inBufs.map { UnsafePointer($0) }
            let outPtrs: [UnsafeMutablePointer<Float>?] = outBufs
            var rng = seed &* 6364136223846793005 &+ 1442695040888963407
            func noise() -> Double { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return Double(Int64(bitPattern: rng >> 1) % 2000) / 10000 - 0.1 }
            for pos in stride(from: 0, to: total, by: block) {
                for k in 0..<block {
                    let i = pos + k
                    let kick = i < Int(0.1 * sr) ? noise() : 0
                    for p in 0..<2 {
                        // Own ear cups leak strongly into a person's mic; the other person's barely.
                        let back = leakGain * Double(ring[p][i]) + 0.05 * Double(ring[1 - p][i])
                        inBufs[p][k] = Float(kick + leak(p, back))
                    }
                }
                vs_process(e, inPtrs, 2, outPtrs, 4, Int32(block))
                for k in 0..<block { ring[0][pos + k + delay] = outBufs[0][k]; ring[1][pos + k + delay] = outBufs[2][k] }
            }
            let tail = ring[0][(total - Int(0.5 * sr))..<total]
            return db(sqrt(tail.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(tail.count)))
        }
        if CommandLine.arguments.contains("--howlseeds") {
            for seed in UInt64(1)...8 {
                print(String(format: "seed %d: leak 0.50 guard+brake %.1f dB, leak 0.70 guard+brake %.1f dB, leak 0.50 brake only %.1f dB",
                             seed, howl(guardHz: 8, leakGain: 0.5, brake: true, seed: seed), howl(guardHz: 8, leakGain: 0.7, brake: true, seed: seed),
                             howl(guardHz: 0, leakGain: 0.5, brake: true, seed: seed)))
            }
        }
        if CommandLine.arguments.contains("--howlsweep") {
            for g in stride(from: 0.25, through: 0.5, by: 0.025) {
                print(String(format: "leak %.2f (loop gain %.2f): guard off %.1f dB, 4 Hz %.1f dB, 8 Hz %.1f dB, 12 Hz %.1f dB",
                             g, g * 2.8, howl(guardHz: 0, leakGain: g), howl(guardHz: 4, leakGain: g), howl(guardHz: 8, leakGain: g), howl(guardHz: 12, leakGain: g)))
            }
        }
        do {
            // Just past the edge: the guard alone is enough.
            let off = howl(guardHz: 0, leakGain: 0.36), on = howl(guardHz: 8, leakGain: 0.36)
            check(off > -20, String(format: "headsets just past the edge howl with no protection (%.1f dB after 6 s)", off))
            check(on < -60, String(format: "feedback guard alone stops that howl (%.1f dB after 6 s)", on))
            // Well past the edge (loop gain 1.4): the guard can't, the brake does.
            let far = howl(guardHz: 8, leakGain: 0.5), braked = howl(guardHz: 8, leakGain: 0.5, brake: true)
            check(far > -20, String(format: "headsets far past the edge still howl with only the guard (%.1f dB)", far))
            check(braked < -40, String(format: "howl brake stops it (%.1f dB after 6 s)", braked))
        }

        // 9. The howl brake leaves voices and the beep alone: a loud sung note (buzzy) and a test beep.
        do {
            let e = vs_create(sr)!; defer { vs_destroy(e) }
            vs_set_routing(e, 0, -1, 0, 1, -1, -1); vs_set_mode(e, 1, 1); vs_set_levels(e, 1, 1, 1, 1); vs_set_noise(e, 0, -100)
            var minDb: Float = 0
            // Sung "aah" at 180 Hz with vibrato: first 12 harmonics, falling 6 dB per octave, peaks near full scale.
            var phase = 0.0
            for chunk in 0..<30 {
                _ = run(e, seconds: 0.1) { c, i in
                    guard c == 0 else { return 0 }
                    let t = Double(chunk) * 0.1 + Double(i) / sr
                    if i == 0 && chunk == 0 { phase = 0 }
                    let f = 180 * (1 + 0.01 * sin(2 * .pi * 5.5 * t))
                    phase += 2 * .pi * f / sr
                    var v = 0.0
                    for h in 1...12 { v += sin(Double(h) * phase) / Double(h) }
                    return Float(0.35 * v)
                }
                minDb = min(minDb, vs_howl_brake_db(e, 0))
            }
            vs_beep(e, 0)
            for _ in 0..<10 { _ = run(e, seconds: 0.1) { _, _ in 0 }; minDb = min(minDb, vs_howl_brake_db(e, 0)) }
            check(minDb > -0.5, String(format: "howl brake ignores a loud sung note and the beep (lowest %.1f dB)", minDb))
        }

        // 10. Speed: how much of real time the engine uses for two people.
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
