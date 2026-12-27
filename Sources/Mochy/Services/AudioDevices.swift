import CoreAudio
import Foundation

struct AudioConnectionEvent: Equatable {
    let name: String
    let symbol: String
    let isAirPods: Bool
    let connected: Bool
}

/// Watches Bluetooth audio output/input devices via CoreAudio (requiring no Bluetooth TCC prompt)
/// so Mochy triggers AirPods/pods connect and disconnect notifications reliably.
@MainActor
final class AudioDeviceMonitor: NSObject, ObservableObject {
    @Published private(set) var connectedName: String?
    @Published private(set) var isAirPods = false
    @Published private(set) var symbol = "dot.radiowaves.right"
    /// Briefly true after a device joins, so the dock chip can show a green pop.
    @Published private(set) var showGlow = false
    @Published var announce: String?

    var onAudioConnectionChange: ((AudioConnectionEvent) -> Void)?

    private struct AudioInfo: Equatable {
        let name: String
        let symbol: String
        let isAirPods: Bool
    }

    private var devicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var devicesListener: AudioObjectPropertyListenerBlock?
    private var started = false
    private var connectedAudio: [String: AudioInfo] = [:]
    private var glowToken = 0

    func start() {
        guard !started else { return }
        started = true
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                self?.syncDevices(announce: true)
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddress,
            .main,
            block
        )
        if status == noErr {
            devicesListener = block
        }
        syncDevices(announce: false)
    }

    func stop() {
        if let devicesListener {
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &devicesAddress,
                .main,
                devicesListener
            )
            self.devicesListener = nil
        }
        started = false
        connectedAudio.removeAll()
        connectedName = nil
        isAirPods = false
        symbol = "dot.radiowaves.right"
        showGlow = false
    }

    private func syncDevices(announce: Bool) {
        let current = Self.readConnectedBluetoothAudio()

        if announce {
            // Newly connected Bluetooth audio devices (grouped by base UID across input/output).
            for (key, info) in current where connectedAudio[key] == nil {
                triggerConnectVisuals(for: info)
                onAudioConnectionChange?(AudioConnectionEvent(
                    name: info.name,
                    symbol: info.symbol,
                    isAirPods: info.isAirPods,
                    connected: true
                ))
            }

            // Disconnected Bluetooth audio devices.
            for (key, oldInfo) in connectedAudio where current[key] == nil {
                onAudioConnectionChange?(AudioConnectionEvent(
                    name: oldInfo.name,
                    symbol: oldInfo.symbol,
                    isAirPods: oldInfo.isAirPods,
                    connected: false
                ))
            }
        }

        connectedAudio = current
        if let first = current.values.sorted(by: { $0.name < $1.name }).first {
            connectedName = first.name
            isAirPods = first.isAirPods
            symbol = first.symbol
        } else {
            connectedName = nil
            isAirPods = false
            symbol = "dot.radiowaves.right"
            showGlow = false
        }
    }

    private func triggerConnectVisuals(for info: AudioInfo) {
        announce = info.name
        showGlow = true
        glowToken += 1
        let token = glowToken
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if self.glowToken == token { self.showGlow = false }
        }
    }

    private static func readConnectedBluetoothAudio() -> [String: AudioInfo] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0
        else { return [:] }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return [:]
        }

        var result: [String: AudioInfo] = [:]
        for id in ids {
            guard isBluetoothTransport(deviceID: id) else { continue }
            let rawName = readStringProperty(deviceID: id, selector: kAudioObjectPropertyName)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (rawName?.isEmpty == false) ? rawName! : "Bluetooth Audio"
            let rawUID = readStringProperty(deviceID: id, selector: kAudioDevicePropertyDeviceUID) ?? name
            let key = canonicalKey(uid: rawUID, fallbackName: name)
            if result[key] != nil { continue }

            let sym = symbol(forName: name)
            let airPods = isPodName(name)
            result[key] = AudioInfo(name: name, symbol: sym, isAirPods: airPods)
        }
        return result
    }

    private static func isBluetoothTransport(deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr else {
            return false
        }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func readStringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfValue: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &cfValue) { ptr in
            AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, ptr)
        }
        guard status == noErr else { return nil }
        return cfValue?.takeRetainedValue() as String?
    }

    private static func canonicalKey(uid: String, fallbackName: String) -> String {
        var base = uid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in [":output", ":input"] where base.hasSuffix(suffix) {
            base.removeLast(suffix.count)
            break
        }
        return base.isEmpty ? fallbackName.lowercased() : base
    }

    private static func isPodName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("airpods")
            || lower.contains("pods")
            || lower.contains("buds")
            || lower.contains("earbud")
            || lower.contains("earphone")
    }

    private static func symbol(forName name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("airpods") && lower.contains("max") { return "airpodsmax" }
        if isPodName(name) { return "airpodspro" }
        return "headphones"
    }
}
