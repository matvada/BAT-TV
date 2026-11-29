import AVFoundation
import Combine
import CoreBluetooth
import CoreMedia
import Foundation
import HaishinKit
import SwiftUI
import Vision

// BAT TV experimental OM6 support. Independent from match BLE and broadcast graphics.
// The OM6 protocol below is UNOFFICIAL: it must be validated on the physical unit.
// No DJI SDK, DJI Mimo, private iOS APIs, or imported proprietary code is used.
struct OsmoCandidate: Identifiable, Equatable {
    let id: UUID
    let name: String
    let alreadyConnected: Bool
}

@MainActor
final class OsmoBetaController: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published private(set) var status = "OM6 beta · non collegato"
    @Published private(set) var connected = false
    @Published private(set) var playersSeen = 0
    @Published private(set) var candidates: [OsmoCandidate] = []
    @Published private(set) var bleSeenCount = 0
    @Published private(set) var diagnosticNames: [String] = []
    @Published var automatic = false {
        didSet {
            if !automatic { stopMotion() }
            status = automatic ? "Segui giocatori · sperimentale" : (connected ? "OM6 collegato" : "OM6 non collegato")
        }
    }
    @Published var invertPan = false

    private var central: CBCentralManager!
    private var device: CBPeripheral?
    private var scannedPeripherals: [UUID: CBPeripheral] = [:]
    private var knownGimbalUUID: UUID? {
        guard let value = UserDefaults.standard.string(forKey: "bat.om6.ble.lastPeripheral") else { return nil }
        return UUID(uuidString: value)
    }
    private var scanTimer: Timer?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private let serviceUUID = CBUUID(string: "FFF0")
    private let writeUUID = CBUUID(string: "FFF5")
    private let notifyUUID = CBUUID(string: "FFF4")
    private var sequence: UInt16 = 0
    private var lastTrackingAt = 0.0
    private var lastWriteAt = 0.0
    private var lastSpeed: Int16 = 0
    private var nudgeTimer: Timer?
    private var watchdog: Timer?
    private var pendingScan = false

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.automatic else { return }
                if ProcessInfo.processInfo.systemUptime - self.lastTrackingAt > 0.8 {
                    self.stopMotion()
                }
            }
        }
    }

    func scan() {
        switch central.state {
        case .unknown, .resetting:
            pendingScan = true
            status = "Bluetooth in avvio: riprovo automaticamente…"
            return
        case .poweredOn:
            break
        case .poweredOff:
            status = "Bluetooth spento nelle Impostazioni iPhone"
            return
        case .unauthorized:
            status = "Bluetooth negato: autorizza BAT TV OM6 Beta in Privacy e sicurezza"
            return
        default:
            status = "Bluetooth non disponibile"
            return
        }
        pendingScan = false
        central.stopScan()
        scanTimer?.invalidate()
        scannedPeripherals.removeAll()
        candidates.removeAll()
        diagnosticNames.removeAll()
        bleSeenCount = 0

        // Devices connected to iOS are not guaranteed to advertise again.
        // Discover the system-connected FFF0 devices before starting an advertisement scan.
        for peripheral in central.retrieveConnectedPeripherals(withServices: [serviceUUID]) {
            addCandidate(peripheral, advertisedName: peripheral.name, alreadyConnected: true, trustedByService: true)
        }
        if let knownGimbalUUID {
            for peripheral in central.retrievePeripherals(withIdentifiers: [knownGimbalUUID]) {
                addCandidate(peripheral, advertisedName: peripheral.name,
                             alreadyConnected: peripheral.state == .connected, trustedByService: true)
            }
        }
        status = candidates.isEmpty ? "Cerco OM6 via Bluetooth…" :
            "OM6 trovato tra i dispositivi già conosciuti: selezionalo"
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        scanTimer = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.central.stopScan()
                if !self.connected {
                    self.status = self.candidates.isEmpty
                        ? "Nessun OM6 BLE rilevato. Chiudi DJI Mimo, riaccendi OM6 e riprova."
                        : "Seleziona un OM6 nell'elenco per collegarlo."
                }
            }
        }
    }

    private func addCandidate(_ peripheral: CBPeripheral, advertisedName: String?,
                              alreadyConnected: Bool, trustedByService: Bool = false) {
        let displayName = (advertisedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = displayName.lowercased().replacingOccurrences(of: " ", with: "")
        let looksLikeOsmo = normalized.hasPrefix("om6") || normalized.hasPrefix("djiom6")
            || normalized.contains("osmomobile6")
        guard looksLikeOsmo || trustedByService else { return }
        let name = displayName.isEmpty ? "Dispositivo BLE con servizio FFF0" : displayName
        scannedPeripherals[peripheral.identifier] = peripheral
        let candidate = OsmoCandidate(id: peripheral.identifier, name: name,
                                      alreadyConnected: alreadyConnected)
        if let index = candidates.firstIndex(where: { $0.id == peripheral.identifier }) {
            candidates[index] = candidate
        } else {
            candidates.append(candidate)
        }
        status = "OM6 individuato: selezionalo nell'elenco"
    }

    func connect(to candidateId: UUID) {
        guard let peripheral = scannedPeripherals[candidateId] else { return }
        emergencyStop()
        central.stopScan()
        scanTimer?.invalidate()
        if let device, device.identifier != peripheral.identifier {
            central.cancelPeripheralConnection(device)
        }
        device = peripheral
        writeCharacteristic = nil
        notifyCharacteristic = nil
        connected = false
        peripheral.delegate = self
        status = "Collego " + (peripheral.name ?? "OM6") + "…"
        // Also valid for a peripheral already connected to iOS but not to this app.
        central.connect(peripheral, options: nil)
    }

    func disconnect() {
        automatic = false
        stopMotion()
        central.stopScan()
        scanTimer?.invalidate()
        if let device { central.cancelPeripheralConnection(device) }
        self.device = nil
        connected = false
        writeCharacteristic = nil
        notifyCharacteristic = nil
        status = "OM6 scollegato"
    }

    func nudge(_ direction: Int) {
        guard connected, !automatic else { return }
        nudgeTimer?.invalidate()
        let sign = invertPan ? -1 : 1
        sendPan(Int16(direction * sign * 6), force: true)
        nudgeTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.stopMotion() }
        }
    }

    func emergencyStop() {
        automatic = false
        nudgeTimer?.invalidate()
        stopMotion()
    }

    // Receives only derived center coordinates: no recording, no frame upload, no BLE images.
    func receivePeople(centerX: Double?, count: Int) {
        playersSeen = count
        guard automatic, connected else { return }
        lastTrackingAt = ProcessInfo.processInfo.systemUptime
        guard let x = centerX else {
            stopMotion()
            return
        }
        let displacement = x - 0.5
        let speed: Int16
        if abs(displacement) < 0.11 {
            speed = 0
        } else {
            let signed = (displacement * 25.0).rounded()
            let limited = max(-9.0, min(9.0, signed))
            speed = Int16(limited) * (invertPan ? -1 : 1)
        }
        sendPan(speed)
    }

    private func stopMotion() { sendPan(0, force: true) }

    private func sendPan(_ speed: Int16, force: Bool = false) {
        guard connected, let device, let writeCharacteristic else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || speed != lastSpeed || now - lastWriteAt > 0.45 else { return }
        lastSpeed = speed
        lastWriteAt = now

        // Experimental OM DUML gimbal speed command: yaw, roll, pitch (LE Int16), mode, time.
        // Commands are clamped and never sent until the user explicitly connects the OM6.
        let v = UInt16(bitPattern: speed)
        let payload: [UInt8] = [
            UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8),
            0, 0, 0, 0,
            0x80, 0
        ]
        let packet = makePacket(cmdSet: 0x04, cmdID: 0x0C, payload: payload)
        let writeType: CBCharacteristicWriteType = writeCharacteristic.properties.contains(.writeWithoutResponse)
            ? .withoutResponse : .withResponse
        // Observed OM BLE framing expects chunks no larger than 20 bytes (21-byte packet).
        for start in stride(from: 0, to: packet.count, by: 20) {
            let end = min(start + 20, packet.count)
            device.writeValue(packet.subdata(in: start..<end), for: writeCharacteristic, type: writeType)
        }
    }

    private func makePacket(cmdSet: UInt8, cmdID: UInt8, payload: [UInt8]) -> Data {
        let length = 13 + payload.count
        var bytes: [UInt8] = [
            0x55, UInt8(length & 0xFF),
            UInt8((length >> 8) & 0x03) | 0x04
        ]
        bytes.append(Self.crc8(bytes))
        bytes += [0x02, 0x04, UInt8(truncatingIfNeeded: sequence),
                  UInt8(truncatingIfNeeded: sequence >> 8), 0x00, cmdSet, cmdID]
        sequence &+= 1
        bytes += payload
        let checksum = Self.crc16(bytes)
        bytes += [UInt8(truncatingIfNeeded: checksum), UInt8(truncatingIfNeeded: checksum >> 8)]
        return Data(bytes)
    }

    // Original bitwise CRC implementations of the publicly documented DUML framing.
    private static func crc8(_ data: [UInt8]) -> UInt8 {
        var crc: UInt8 = 0x77
        for byte in data {
            crc ^= byte
            for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0x8C : (crc >> 1) }
        }
        return crc
    }

    private static func crc16(_ data: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0x3692
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0x8408 : (crc >> 1) }
        }
        return crc
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn, pendingScan { scan() }
        if central.state == .poweredOff || central.state == .unauthorized {
            automatic = false
            connected = false
            status = "Attiva e autorizza Bluetooth"
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        bleSeenCount += 1
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name ?? ""
        if !name.isEmpty && !diagnosticNames.contains(name) && diagnosticNames.count < 8 {
            diagnosticNames.append(name)
        }
        addCandidate(peripheral, advertisedName: name, alreadyConnected: false)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        status = "OM6 BLE collegato: controllo servizi…"
        peripheral.delegate = self
        peripheral.discoverServices([serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connected = false
        status = "Collegamento OM6 fallito: " + (error?.localizedDescription ?? "errore")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        automatic = false
        connected = false
        device = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        status = "OM6 disconnesso"
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == serviceUUID }) else {
            status = "Servizio OM6 FFF0 non disponibile"
            return
        }
        peripheral.discoverCharacteristics([writeUUID, notifyUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil else { status = "Caratteristiche BLE non leggibili"; return }
        writeCharacteristic = service.characteristics?.first(where: { $0.uuid == writeUUID })
        notifyCharacteristic = service.characteristics?.first(where: { $0.uuid == notifyUUID })
        guard let writeCharacteristic,
              writeCharacteristic.properties.contains(.write) || writeCharacteristic.properties.contains(.writeWithoutResponse) else {
            status = "OM6 rilevato, ma FFF5 non scrivibile"
            return
        }
        if let notifyCharacteristic { peripheral.setNotifyValue(true, for: notifyCharacteristic) }
        sequence = 0
        connected = true
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: "bat.om6.ble.lastPeripheral")
        status = "OM6 collegato · prova rotazione"
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error { status = "Scrittura BLE: " + error.localizedDescription }
    }
}

// Read-only video analysis of the *same* HaishinKit capture used by the broadcast.
// Deliberately limited to <= 3 observations/s. A missing target makes the controller stop.
// This is a center-of-people heuristic, NOT DJI ActiveTrack nor ball tracking.
final class OsmoBetaVisionTap: MediaMixerOutput, @unchecked Sendable {
    // HaishinKit 2.2.x MediaMixerOutput track contract.
    let videoTrackId: UInt8? = 0
    let audioTrackId: UInt8? = nil
    func selectTrack(_ id: UInt8?, mediaType: CMFormatDescription.MediaType) async {}
    private let visionQueue = DispatchQueue(label: "it.battv.om6.vision", qos: .utility)
    private let mutex = NSLock()
    private var enabled = false
    private var lastSample = 0.0
    @MainActor var onPeople: ((Double?, Int) -> Void)?

    func setEnabled(_ value: Bool) {
        mutex.lock()
        enabled = value
        mutex.unlock()
    }

    nonisolated func mixer(_ mixer: MediaMixer, didOutput sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        mutex.lock()
        let now = ProcessInfo.processInfo.systemUptime
        let shouldAnalyze = enabled && now - lastSample >= 0.35
        if shouldAnalyze { lastSample = now }
        mutex.unlock()
        guard shouldAnalyze else { return }
        visionQueue.async { [weak self] in
            let request = VNDetectHumanRectanglesRequest()
            let handler = VNImageRequestHandler(cmSampleBuffer: sampleBuffer, options: [:])
            do { try handler.perform([request]) } catch { return }
            let people = (request.results ?? []).filter { $0.confidence >= 0.45 }
            let center: Double? = people.isEmpty ? nil :
                people.map { Double($0.boundingBox.midX) }.reduce(0, +) / Double(people.count)
            DispatchQueue.main.async { [weak self] in
                self?.onPeople?(center, people.count)
            }
        }
    }

    nonisolated func mixer(_ mixer: MediaMixer, didOutput buffer: AVAudioPCMBuffer, when: AVAudioTime) {}
}

struct OsmoBetaPanel: View {
    @ObservedObject var controller: OsmoBetaController
    @Binding var expanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button(expanded ? "OM6 β ×" : "OM6 β") { expanded.toggle() }
                .buttonStyle(.borderedProminent)
                .tint(.purple)
            if expanded {
                Text("Tracking locale · sperimentale")
                    .font(.caption.bold())
                Text(controller.status).font(.caption2).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Cerca OM6") { controller.scan() }
                    Button("Scollega") { controller.disconnect() }
                }.buttonStyle(.bordered)
                if !controller.candidates.isEmpty {
                    ForEach(controller.candidates) { candidate in
                        Button("Collega \(candidate.name)\(candidate.alreadyConnected ? " (già collegato)" : "")") {
                            controller.connect(to: candidate.id)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(controller.connected)
                    }
                }
                Text("Dispositivi BLE visti: \(controller.bleSeenCount)")
                    .font(.caption2)
                if !controller.diagnosticNames.isEmpty {
                    Text("Nomi rilevati: " + controller.diagnosticNames.joined(separator: ", "))
                        .font(.caption2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("◀ prova") { controller.nudge(-1) }
                        .disabled(!controller.connected || controller.automatic)
                    Button("STOP") { controller.emergencyStop() }
                        .tint(.red).buttonStyle(.borderedProminent)
                    Button("prova ▶") { controller.nudge(1) }
                        .disabled(!controller.connected || controller.automatic)
                }.buttonStyle(.bordered)
                Toggle("Segui gruppo giocatori", isOn: $controller.automatic)
                    .disabled(!controller.connected)
                    .font(.caption)
                Toggle("Inverti rotazione", isOn: $controller.invertPan)
                    .font(.caption)
                Text("Persone rilevate: \(controller.playersSeen)")
                    .font(.caption2)
                Text("Solo test in palestra, NON durante una diretta ufficiale. Nessun pallone identificato. STOP sempre disponibile.")
                    .font(.caption2)
                    .foregroundStyle(.yellow)
            }
        }
        .padding(9)
        .frame(width: expanded ? 292 : nil, alignment: .leading)
        .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
        .foregroundStyle(.white)
    }
}
