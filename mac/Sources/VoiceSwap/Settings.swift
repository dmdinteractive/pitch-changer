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
    var grainMs = 40.0

    var rumble = true
    var gateDb = -70.0            // -70 = off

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
        guard let data = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Settings.key) }
    }
}
