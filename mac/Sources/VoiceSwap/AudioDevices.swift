import CoreAudio
import Foundation

/// One Core Audio device as the app shows it.
struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let inputChannels: Int
    let outputChannels: Int
    let isUSB: Bool
    /// Shared by a headset's mic and headphones (macOS lists them as two devices).
    let physicalKey: String
    /// Name with a number when several identical devices are plugged in ("Logi USB Headset #2").
    var displayName: String
}

enum CoreAudioError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}

/// Thin helpers over the Core Audio C API.
enum CA {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let aggregatePrefix = "com.dmdinteractive.voiceswap.aggregate"

    static func addr(_ sel: AudioObjectPropertySelector,
                     _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func scalar<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector,
                          _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ initial: T) -> T? {
        var a = addr(sel, scope)
        var v = initial
        var size = UInt32(MemoryLayout<T>.size)
        let s = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0) }
        return s == noErr ? v : nil
    }

    static func string(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = addr(sel)
        var v: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let s = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0) }
        guard s == noErr, let v else { return nil }
        return v.takeRetainedValue() as String
    }

    static func array<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, of: T.Type) -> [T] {
        var a = addr(sel, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { ptr.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, ptr) == noErr else { return [] }
        let typed = ptr.bindMemory(to: T.self, capacity: count)
        return Array(UnsafeBufferPointer(start: typed, count: count))
    }

    static func channels(_ id: AudioObjectID, input: Bool) -> Int {
        var a = addr(kAudioDevicePropertyStreamConfiguration,
                     input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func deviceIDs() -> [AudioDeviceID] { array(system, kAudioHardwarePropertyDevices, of: AudioDeviceID.self) }

    static func defaultDevice(input: Bool) -> AudioDeviceID? {
        scalar(system, input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
               kAudioObjectPropertyScopeGlobal, AudioDeviceID(0))
    }

    static func sampleRate(_ id: AudioDeviceID) -> Double {
        scalar(id, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, Float64(0)) ?? 0
    }

    static func availableRates(_ id: AudioDeviceID) -> [AudioValueRange] {
        array(id, kAudioDevicePropertyAvailableNominalSampleRates, of: AudioValueRange.self)
    }

    static func setSampleRate(_ id: AudioDeviceID, _ rate: Double) {
        guard sampleRate(id) != rate else { return }
        var a = addr(kAudioDevicePropertyNominalSampleRate)
        var r = Float64(rate)
        AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float64>.size), &r)
        // The change is asynchronous: give the device a moment.
        for _ in 0..<40 where sampleRate(id) != rate { Thread.sleep(forTimeInterval: 0.025) }
    }

    /// All usable devices, with identical ones numbered by USB position.
    /// Output volume elements: the main one if the device has it, otherwise one per channel.
    private static func volumeElements(_ id: AudioDeviceID, channels only: [Int]? = nil) -> [UInt32] {
        func has(_ el: UInt32) -> Bool {
            var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                               mScope: kAudioDevicePropertyScopeOutput, mElement: el)
            var settable: DarwinBoolean = false
            return AudioObjectHasProperty(id, &a) && AudioObjectIsPropertySettable(id, &a, &settable) == noErr && settable.boolValue
        }
        if has(kAudioObjectPropertyElementMain) { return [kAudioObjectPropertyElementMain] }
        let all = (1...UInt32(max(1, channels(id, input: false)))).filter(has)
        guard let only else { return all }
        // Per-channel controls: just this person's ears, so two people sharing one device keep their own volume.
        let mine = all.filter { only.contains(Int($0) - 1) }
        return mine.isEmpty ? all : mine
    }

    /// The device's macOS output volume, 0...1, or nil if it has no volume control.
    static func outputVolume(_ id: AudioDeviceID, channels: [Int]? = nil) -> Double? {
        let els = volumeElements(id, channels: channels)
        guard !els.isEmpty else { return nil }
        let vals: [Double] = els.compactMap { el in
            var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                               mScope: kAudioDevicePropertyScopeOutput, mElement: el)
            var v: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? Double(v) : nil
        }
        return vals.max()
    }

    /// Sets the macOS output volume on every channel and unmutes the device.
    static func setOutputVolume(_ id: AudioDeviceID, _ volume: Double, channels: [Int]? = nil) {
        var v = Float32(max(0, min(1, volume)))
        for el in volumeElements(id, channels: channels) {
            var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                               mScope: kAudioDevicePropertyScopeOutput, mElement: el)
            AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
        }
        var m = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                           mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var zero: UInt32 = 0
        if AudioObjectHasProperty(id, &m) { AudioObjectSetPropertyData(id, &m, 0, nil, UInt32(MemoryLayout<UInt32>.size), &zero) }
    }

    static func listDevices() -> [AudioDevice] {
        var list: [AudioDevice] = []
        for id in deviceIDs() {
            guard let uid = string(id, kAudioDevicePropertyDeviceUID), !uid.hasPrefix(aggregatePrefix) else { continue }
            let name = string(id, kAudioObjectPropertyName) ?? "Audio device"
            let ins = channels(id, input: true), outs = channels(id, input: false)
            guard ins + outs > 0 else { continue }
            let transport = scalar(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, UInt32(0)) ?? 0
            let isUSB = transport == kAudioDeviceTransportTypeUSB
            // USB UIDs look like "AppleUSBAudioEngine:Maker:Name:<location>:<n>"; the part before the last ":"
            // identifies the physical device, shared by its input and output halves.
            var key = uid
            if isUSB, let r = uid.range(of: ":", options: .backwards) { key = String(uid[..<r.lowerBound]) }
            list.append(AudioDevice(id: id, uid: uid, name: name, inputChannels: ins, outputChannels: outs,
                                    isUSB: isUSB, physicalKey: key, displayName: name))
        }
        let keysByName = Dictionary(grouping: list, by: \.name).mapValues { Array(Set($0.map(\.physicalKey))).sorted() }
        for i in list.indices {
            let keys = keysByName[list[i].name] ?? []
            if keys.count > 1, let n = keys.firstIndex(of: list[i].physicalKey) {
                list[i].displayName = "\(list[i].name) #\(n + 1)"
            }
        }
        return list.sorted { ($0.displayName, $0.uid) < ($1.displayName, $1.uid) }
    }

    // MARK: Aggregate device

    /// Creates a private aggregate device (visible only to this app) that combines the given devices on one
    /// clock. Devices other than `clockUID` get drift correction, so separate USB headsets stay in sync.
    static func createAggregate(subdeviceUIDs: [String], clockUID: String) throws -> AudioDeviceID {
        let subs: [[String: Any]] = subdeviceUIDs.map {
            [kAudioSubDeviceUIDKey: $0, kAudioSubDeviceDriftCompensationKey: $0 == clockUID ? 0 : 1]
        }
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Voice Swap",
            kAudioAggregateDeviceUIDKey: "\(aggregatePrefix).\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceSubDeviceListKey: subs,
            kAudioAggregateDeviceMainSubDeviceKey: clockUID,
            kAudioAggregateDeviceClockDeviceKey: clockUID,
        ]
        var id = AudioDeviceID(0)
        let s = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &id)
        guard s == noErr, id != 0 else { throw CoreAudioError.message("Could not combine the audio devices (error \(s)).") }
        return id
    }

    static func destroyAggregate(_ id: AudioDeviceID) {
        AudioHardwareDestroyAggregateDevice(id)
    }

    /// Estimated mic-to-ear delay of a device, in ms (driver latency + safety offsets + buffers).
    static func roundTripMs(_ id: AudioDeviceID, bufferFrames: Int) -> Double {
        let sr = sampleRate(id)
        guard sr > 0 else { return 0 }
        func v(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> Double {
            Double(scalar(id, sel, scope, UInt32(0)) ?? 0)
        }
        let buf = Double(scalar(id, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, UInt32(bufferFrames)) ?? UInt32(bufferFrames))
        let frames = v(kAudioDevicePropertyLatency, kAudioDevicePropertyScopeInput)
            + v(kAudioDevicePropertySafetyOffset, kAudioDevicePropertyScopeInput)
            + v(kAudioDevicePropertyLatency, kAudioDevicePropertyScopeOutput)
            + v(kAudioDevicePropertySafetyOffset, kAudioDevicePropertyScopeOutput)
            + 2 * buf
        return frames / sr * 1000
    }
}

/// Calls `onChange` (on the main queue) whenever devices are plugged in or removed.
final class DeviceWatcher {
    private let block: AudioObjectPropertyListenerBlock
    private var a = CA.addr(kAudioHardwarePropertyDevices)

    init(onChange: @escaping () -> Void) {
        block = { _, _ in onChange() }
        AudioObjectAddPropertyListenerBlock(CA.system, &a, DispatchQueue.main, block)
    }

    deinit { AudioObjectRemovePropertyListenerBlock(CA.system, &a, DispatchQueue.main, block) }
}
