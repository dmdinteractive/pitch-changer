import Foundation

enum Experience: String, Codable, CaseIterable { case duo, solo }
enum ShiftMode: String, Codable, CaseIterable { case both, listener }

/// A mic: device (by its stable Core Audio UID) and which of its input channels.
struct MicChoice: Codable, Hashable { var uid: String; var channel: Int = 0 }
/// Headphones: device and the output channels for the left and right ear.
struct OutChoice: Codable, Hashable { var uid: String; var left: Int = 0; var right: Int = 1 }
struct MIDIMap: Codable, Hashable { var channel: Int; var controller: Int }

struct Settings: Codable, Equatable {
    var experience = Experience.duo
    var micA: MicChoice?
    var micB: MicChoice?
    var outA: OutChoice?
    var outB: OutChoice?

    var range = 12.0              // knob range, ± semitones
    var shiftMode = ShiftMode.both
    var selfLevel = 0.8
    var otherLevel = 1.0
    var trimA = 1.0
    var trimB = 1.0
    /// macOS volume of each person's headphones, 0...1; nil = leave it as macOS has it.
    var headphoneVolumeA: Double?
    var headphoneVolumeB: Double?
    /// Digital boost on what each person hears, in dB (0...12).
    var boostA = 0.0
    var boostB = 0.0
    var grainMs = 40.0

    var rumble = true
    var gateDb = -70.0            // -70 = off
    var feedbackGuardHz = 8.0     // shifts mics up a few Hz so headsets can't howl; 0 = off
    var howlBrake = true          // turns screeching headphones down

    var bufferFrames = 64
    var idleReset = 0.0           // seconds, 0 = off
    var autoStart = false

    // Defaults match the controller mapping saved in the web version.
    var midiA: MIDIMap? = MIDIMap(channel: 2, controller: 19)
    var midiB: MIDIMap? = MIDIMap(channel: 2, controller: 20)

    /// Settings that need the audio to restart when they change.
    var routingSignature: String {
        "\(experience)|\(String(describing: micA))|\(String(describing: micB))|\(String(describing: outA))|\(String(describing: outB))|\(bufferFrames)"
    }

    private static let key = "settings.v1"

    static func load() -> Settings {
        // Saved values over the defaults, so settings added in a newer version don't wipe the old ones.
        guard let data = UserDefaults.standard.data(forKey: key),
              let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let defaultsData = try? JSONEncoder().encode(Settings()),
              var merged = try? JSONSerialization.jsonObject(with: defaultsData) as? [String: Any] else { return Settings() }
        merged.merge(saved) { _, new in new }
        guard let mergedData = try? JSONSerialization.data(withJSONObject: merged),
              let s = try? JSONDecoder().decode(Settings.self, from: mergedData) else { return Settings() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Settings.key) }
    }
}
