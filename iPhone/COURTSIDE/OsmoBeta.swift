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
            if automatic && connected {
                lastTargetAt = ProcessInfo.processInfo.systemUptime
                targetSpeed = 0
                startControlLoop()
                status = "Segui giocatori · beta"
            } else {
                endControlLoop()
                status = connected ? "OM6 collegato" : "OM6 non collegato"
            }
        }
    }
    @Published var invertPan = false {
        didSet {
            targetSpeed = 0
            smoothedCenter = nil
            sendPan(0, force: true)
        }
    }
    // Speed can be tuned from 0.75x to 2x during private tests; default is
    // deliberately faster than the first beta's 6-9 DUML units.
    @Published var followGain: Double = 1.25

    private var central: CBCentralManager!
    private var device: CBPeripheral?
    private var scannedPeripherals: [UUID: CBPeripheral] = [:]
    private var connectingId: UUID?
    private var connectionTimer: Timer?
    private var scanTimer: Timer?
    private var fallbackServiceDiscovery = false
    private var scanGeneration = 0
    private var pendingScan = false
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private let serviceUUID = CBUUID(string: "FFF0")
    private let writeUUID = CBUUID(string: "FFF5")
    private let notifyUUID = CBUUID(string: "FFF4")
    private var sequence: UInt16 = 0
    private var lastWriteAt = 0.0
    private var lastSpeed: Int16 = 0
    private var nudgeTimer: Timer?
    private var controlTimer: Timer?
    private var lastTargetAt = 0.0
    private var desiredSpeed = 0.0
    private var targetSpeed = 0.0
    private var smoothedCenter: Double?
    private var lastPeopleAt = 0.0

    // A DUML frame may be 21 bytes. Never interleave its 20+1 byte fragments.
    // Keep at most one latest unsent motor frame to avoid BLE command backlog.
    private var activeFrame: Data?
    private var activeOffset = 0
    private var latestFrame: Data?
    private var awaitingWriteResponse = false

    private var knownGimbalUUID: UUID? {
        guard let value = UserDefaults.standard.string(forKey: "bat.om6.ble.lastPeripheral") else { return nil }
        return UUID(uuidString: value)
    }

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    private func addCandidate(_ peripheral: CBPeripheral, advertisedName: String?,
                              alreadyConnected: Bool, trustedByService: Bool = false) {
        let display = (advertisedName ?? peripheral.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = display.lowercased().filter { $0.isLetter || $0.isNumber }
        let isOsmo = normalized.hasPrefix("om6") || normalized.hasPrefix("djiom6")
            || normalized.hasPrefix("omse") || normalized.contains("osmomobile6")
        guard isOsmo || trustedByService || peripheral.identifier == knownGimbalUUID else { return }
        let title = display.isEmpty ? "OM6 BLE (" + peripheral.identifier.uuidString.prefix(8) + ")" : display
        scannedPeripherals[peripheral.identifier] = peripheral
        let candidate = OsmoCandidate(id: peripheral.identifier, name: String(title),
                                      alreadyConnected: alreadyConnected)
        if let position = candidates.firstIndex(where: { $0.id == candidate.id }) {
            candidates[position] = candidate
        } else {
            candidates.append(candidate)
        }
        status = "OM6 disponibile · scegli Collega"
    }

    func scan() {
        switch central.state {
        case .unknown, .resetting:
            pendingScan = true
            status = "Bluetooth in avvio; riprovo automaticamente…"
            return
        case .poweredOn: break
        case .poweredOff:
            status = "Bluetooth iPhone disattivato"
            return
        case .unauthorized:
            status = "Autorizza BAT TV OM6 Beta in Impostazioni → Privacy → Bluetooth"
            return
        default:
            status = "Bluetooth non disponibile"
            return
        }

        pendingScan = false
        if connected {
            status = "OM6 già collegato all'app"
            return
        }
        scanGeneration += 1
        central.stopScan()
        scanTimer?.invalidate()
        connectionTimer?.invalidate()
        scannedPeripherals.removeAll()
        candidates.removeAll()
        diagnosticNames.removeAll()
        bleSeenCount = 0
        connectingId = nil

        // First recover GATT peripherals that iOS already knows (paired devices
        // often stop advertising), then also scan for a new advertising OM6.
        let systemConnected = central.retrieveConnectedPeripherals(withServices: [serviceUUID])
        for peripheral in systemConnected {
            addCandidate(peripheral, advertisedName: peripheral.name, alreadyConnected: true,
                         trustedByService: true)
        }
        if let knownGimbalUUID {
            for peripheral in central.retrievePeripherals(withIdentifiers: [knownGimbalUUID]) {
                addCandidate(peripheral, advertisedName: peripheral.name,
                             alreadyConnected: peripheral.state == .connected, trustedByService: true)
            }
        }

        // If a known device is present, reconnect immediately without forcing
        // the user to delete the pairing in iOS Settings.
        if let knownGimbalUUID, scannedPeripherals[knownGimbalUUID] != nil {
            connect(to: knownGimbalUUID)
            return
        }
        if candidates.count == 1, let candidate = candidates.first, candidate.alreadyConnected {
            connect(to: candidate.id)
            return
        }

        status = candidates.isEmpty ? "Cerco OM6 via BLE…" : "OM6 già noto: tocca Collega"
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        let generation = scanGeneration
        scanTimer = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.scanGeneration == generation else { return }
                self.central.stopScan()
                if !self.connected && self.connectingId == nil {
                    self.status = self.candidates.isEmpty
                        ? "OM6 non pubblicizza BLE: chiudi DJI Mimo, poi riaccendi OM6 e riprova"
                        : "Seleziona OM6 dall'elenco. Non serve cancellare l'abbinamento."
                }
            }
        }
    }

    func connect(to candidateId: UUID) {
        guard central.state == .poweredOn,
              let peripheral = scannedPeripherals[candidateId] else { return }
        if connected && device?.identifier == candidateId { return }
        emergencyStop()
        central.stopScan()
        scanTimer?.invalidate()
        connectionTimer?.invalidate()
        if let previous = device, previous.identifier != candidateId {
            central.cancelPeripheralConnection(previous)
        }
        connectingId = candidateId
        device = peripheral
        peripheral.delegate = self
        connected = false
        writeCharacteristic = nil
        notifyCharacteristic = nil
        fallbackServiceDiscovery = false
        resetTransport()
        status = "Ricollego " + (peripheral.name ?? "OM6") + "…"
        central.connect(peripheral, options: nil)
        let expected = candidateId
        connectionTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.connectingId == expected, !self.connected else { return }
                self.connectingId = nil
                self.device = nil
                self.central.cancelPeripheralConnection(peripheral)
                if self.knownGimbalUUID == expected {
                    // Drop only the app's stale BLE cache, not the iOS pairing.
                    UserDefaults.standard.removeObject(forKey: "bat.om6.ble.lastPeripheral")
                }
                self.status = "Connessione salvata scaduta: cerco OM6 via radio senza eliminare l'abbinamento…"
                self.central.scanForPeripherals(withServices: nil,
                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
                self.scanTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
                    Task { @MainActor in
                        guard let self else { return }
                        self.central.stopScan()
                        if !self.connected {
                            self.status = "OM6 non raggiungibile via BLE. Chiudi DJI Mimo e riaccendi OM6."
                        }
                    }
                }
            }
        }
    }

    func disconnect() {
        emergencyStop()
        scanGeneration += 1
        central.stopScan()
        scanTimer?.invalidate()
        connectionTimer?.invalidate()
        connectingId = nil
        if let device { central.cancelPeripheralConnection(device) }
        device = nil
        connected = false
        writeCharacteristic = nil
        notifyCharacteristic = nil
        resetTransport()
        status = "OM6 scollegato"
    }

    private func resetTransport() {
        activeFrame = nil
        latestFrame = nil
        activeOffset = 0
        awaitingWriteResponse = false
        lastSpeed = 0
        sequence = 0
    }

    // Manual rotation is a continuous short pulse, not a series of tiny nudges.
    func nudge(_ direction: Int) {
        guard connected, !automatic else { return }
        nudgeTimer?.invalidate()
        let sign = invertPan ? -1 : 1
        sendPan(Int16(direction * sign * 30), force: true)
        nudgeTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.sendPan(0, force: true) }
        }
    }

    func emergencyStop() {
        if automatic { automatic = false } else { endControlLoop() }
        nudgeTimer?.invalidate()
        sendPan(0, force: true)
    }

    private func startControlLoop() {
        controlTimer?.invalidate()
        targetSpeed = 0
        desiredSpeed = 0
        smoothedCenter = nil
        // ~15 Hz motor updates, decoupled from ~4 Hz Vision inference. Every
        // frame renews velocity; bounded slew avoids speed steps.
        controlTimer = Timer.scheduledTimer(withTimeInterval: 0.067, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.controlTick() }
        }
    }

    private func endControlLoop() {
        controlTimer?.invalidate()
        controlTimer = nil
        targetSpeed = 0
        desiredSpeed = 0
        sendPan(0, force: true)
    }

    // Receives only derived center coordinates: never sends any camera frame to BLE.
    func receivePeople(centerX: Double?, count: Int) {
        playersSeen = count
        guard automatic, connected else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lastTargetAt = now
        guard let x = centerX else {
            // A single missed detection should not jerk the motor to a halt.
            if now - lastPeopleAt > 0.55 { targetSpeed = 0 }
            return
        }
        lastPeopleAt = now
        let center = min(1.0, max(0.0, x))
        let filtered = (smoothedCenter ?? center) * 0.52 + center * 0.48
        smoothedCenter = filtered
        let displacement = filtered - 0.5
        let error = abs(displacement)
        if error < 0.085 {
            targetSpeed = 0
        } else {
            let raw = max(11.0, (error - 0.085) * 115 * followGain)
            targetSpeed = min(62, raw) * (displacement < 0 ? -1.0 : 1.0)
                * (invertPan ? -1.0 : 1.0)
        }
    }

    private func controlTick() {
        guard connected, automatic else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // A stale camera stream must never command an unchecked motor movement.
        if now - lastTargetAt > 0.7 { targetSpeed = 0 }
        let delta = max(-8.0, min(8.0, targetSpeed - desiredSpeed))
        desiredSpeed += delta
        if abs(desiredSpeed) < 2 { desiredSpeed = 0 }
        let value = Int16(desiredSpeed.rounded())
        // Keep a continuous command stream during motion; send a single zero
        // when stopped rather than flooding BLE with useless packets.
        if value != 0 || lastSpeed != 0 {
            sendPan(value, force: true)
        }
    }

    private func sendPan(_ speed: Int16, force: Bool = false) {
        guard connected, let writeCharacteristic else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || speed != lastSpeed || now - lastWriteAt > 0.45 else { return }
        lastSpeed = speed
        lastWriteAt = now
        let value = UInt16(bitPattern: speed)
        let payload: [UInt8] = [
            UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8),
            0, 0, 0, 0, 0x80, 0
        ]
        let frame = makePacket(cmdSet: 0x04, cmdID: 0x0C, payload: payload)
        // Do not mix the two halves of different DUML frames, and never keep
        // a queue of old targets after the person moves across the frame.
        latestFrame = frame
        if !awaitingWriteResponse { drainMotorWrites() }
        _ = writeCharacteristic // explicit connected characteristic guard above
    }

    private func drainMotorWrites() {
        guard connected, let peripheral = device, let characteristic = writeCharacteristic else { return }
        let withResponse = !characteristic.properties.contains(.writeWithoutResponse)
        if awaitingWriteResponse { return }
        while true {
            if activeFrame == nil {
                guard let newFrame = latestFrame else { return }
                latestFrame = nil
                activeFrame = newFrame
                activeOffset = 0
            }
            guard let frame = activeFrame else { return }
            if activeOffset >= frame.count {
                activeFrame = nil
                continue
            }
            if !withResponse && !peripheral.canSendWriteWithoutResponse { return }
            let end = min(activeOffset + 20, frame.count)
            let chunk = frame.subdata(in: activeOffset..<end)
            activeOffset = end
            if withResponse {
                awaitingWriteResponse = true
                peripheral.writeValue(chunk, for: characteristic, type: .withResponse)
                return
            }
            peripheral.writeValue(chunk, for: characteristic, type: .withoutResponse)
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
        let crc = Self.crc16(bytes)
        bytes += [UInt8(truncatingIfNeeded: crc), UInt8(truncatingIfNeeded: crc >> 8)]
        return Data(bytes)
    }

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
            emergencyStop()
            connected = false
            connectingId = nil
            resetTransport()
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
        let hasService = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?
            .contains(serviceUUID) == true
        addCandidate(peripheral, advertisedName: name, alreadyConnected: false, trustedByService: hasService)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral.identifier == connectingId else { return }
        peripheral.delegate = self
        status = "OM6 collegato a BLE · verifico il servizio FFF0…"
        peripheral.discoverServices([serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == connectingId else { return }
        connectingId = nil
        connectionTimer?.invalidate()
        connected = false
        status = "OM6 non raggiungibile: " + (error?.localizedDescription ?? "errore BLE")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == device?.identifier else { return }
        emergencyStop()
        connectingId = nil
        connectionTimer?.invalidate()
        connected = false
        device = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        resetTransport()
        status = "OM6 disconnesso · tocca Cerca OM6 per ricollegare"
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral.identifier == device?.identifier else { return }
        if let service = peripheral.services?.first(where: { $0.uuid == serviceUUID }) {
            peripheral.discoverCharacteristics([writeUUID, notifyUUID], for: service)
        } else if !fallbackServiceDiscovery {
            // A paired device sometimes exposes the service only in an
            // unfiltered discovery. Do not lose the saved peripheral pairing.
            fallbackServiceDiscovery = true
            peripheral.discoverServices(nil)
        } else {
            connectionTimer?.invalidate()
            connectingId = nil
            status = "OM6 collegato, ma servizio FFF0 non disponibile (forse occupato da DJI Mimo)"
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral.identifier == device?.identifier else { return }
        guard error == nil else {
            status = "Servizio BLE senza caratteristiche: " + (error?.localizedDescription ?? "errore")
            return
        }
        writeCharacteristic = service.characteristics?.first(where: { $0.uuid == writeUUID })
        notifyCharacteristic = service.characteristics?.first(where: { $0.uuid == notifyUUID })
        guard let writeCharacteristic,
              writeCharacteristic.properties.contains(.write) ||
              writeCharacteristic.properties.contains(.writeWithoutResponse) else {
            status = "OM6 trovato, ma FFF5 non scrivibile"
            return
        }
        if let notifyCharacteristic { peripheral.setNotifyValue(true, for: notifyCharacteristic) }
        connectionTimer?.invalidate()
        connectingId = nil
        resetTransport()
        connected = true
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: "bat.om6.ble.lastPeripheral")
        status = "OM6 collegato · controllo fluido pronto"
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == device?.identifier else { return }
        awaitingWriteResponse = false
        if let error {
            activeFrame = nil
            activeOffset = 0
            status = "Scrittura BLE non riuscita: " + error.localizedDescription
        }
        drainMotorWrites()
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard peripheral.identifier == device?.identifier else { return }
        drainMotorWrites()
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
    private var analyzing = false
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
        let shouldAnalyze = enabled && !analyzing && now - lastSample >= 0.24
        if shouldAnalyze {
            lastSample = now
            analyzing = true
        }
        mutex.unlock()
        guard shouldAnalyze else { return }
        visionQueue.async { [weak self] in
            defer {
                self?.mutex.lock()
                self?.analyzing = false
                self?.mutex.unlock()
            }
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
                HStack {
                    Text("Velocità: \(controller.followGain, specifier: "%.2f")×")
                        .font(.caption2)
                    Slider(value: $controller.followGain, in: 0.75...2.0, step: 0.25)
                }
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
