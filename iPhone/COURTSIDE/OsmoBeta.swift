import AVFoundation
import Combine
import CoreBluetooth
import CoreML
import CoreMedia
import Foundation
import HaishinKit
import SwiftUI
import Vision

// BAT TV experimental OM6 support. Independent from match BLE and broadcast graphics.
// The OM6 protocol below is UNOFFICIAL: it must be validated on the physical unit.
// No DJI SDK, DJI Mimo, private iOS APIs, or imported proprietary code is used.
enum OsmoTrackingMode: String, CaseIterable, Identifiable {
    case people = "Giocatori"
    case selected = "Area selezionata"
    case ball = "Pallone AI"

    var id: String { rawValue }
}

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
    @Published var trackingMode: OsmoTrackingMode = .people {
        didSet {
            guard trackingMode != oldValue else { return }
            emergencyStop()
            trackedBox = nil
            trackingNote = "Seleziona un soggetto o attiva il rilevamento"
        }
    }
    @Published private(set) var trackedBox: CGRect?
    @Published private(set) var trackingNote = "Nessun soggetto selezionato"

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

    // Accepts only on-device Vision rectangle coordinates (origin bottom-left).
    // No camera data is transmitted via Bluetooth.
    func receiveObject(box: CGRect?, confidence: Float, note: String) {
        guard trackingMode != .people else { return }
        trackedBox = box
        trackingNote = note
        guard automatic, connected else { return }
        guard let box, confidence >= 0.24 else {
            targetSpeed = 0
            smoothedCenter = nil
            return
        }
        receivePeople(centerX: Double(box.midX), count: 1)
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

// On-device Vision subject tracker + Core ML COCO class "sports ball" detector.
// Core ML weights: Apple's YOLOv3TinyInt8LUT, downloaded during CI and baked in IPA.
// Inference NEVER changes the live stream; only local camera controls receive boxes.
// This is not DJI ActiveTrack and is not trained specifically on BAT matches.
final class OsmoBetaVisionTap: MediaMixerOutput, @unchecked Sendable {
    let videoTrackId: UInt8? = 0
    let audioTrackId: UInt8? = nil
    func selectTrack(_ id: UInt8?, mediaType: CMFormatDescription.MediaType) async {}

    private let visionQueue = DispatchQueue(label: "it.battv.om6.vision", qos: .userInitiated)
    private let mutex = NSLock()
    private var enabled = false
    private var analyzing = false
    private var generation = 0
    private var samplingMode: OsmoTrackingMode = .people
    private var lastSample = 0.0

    // All mutable tracker/model state below is confined to visionQueue.
    private var mode: OsmoTrackingMode = .people
    private var selection: CGRect?
    private let sequence = VNSequenceRequestHandler()
    private var objectRequest: VNTrackObjectRequest?
    private var detectorRequest: VNCoreMLRequest?
    private var detectorAttempted = false
    private var detectorError: String?
    private var lastDetectAt = 0.0
    private var lastKnownBox: CGRect?
    private var lastReliableAt = 0.0

    @MainActor var onPeople: ((Double?, Int) -> Void)?
    @MainActor var onTarget: ((CGRect?, Float, String) -> Void)?

    func setEnabled(_ value: Bool) {
        mutex.lock()
        if enabled != value { generation += 1 }
        enabled = value
        mutex.unlock()
    }

    func setMode(_ next: OsmoTrackingMode) {
        mutex.lock()
        generation += 1
        samplingMode = next
        mutex.unlock()
        visionQueue.async { [weak self] in
            guard let self else { return }
            self.mode = next
            self.objectRequest = nil
            self.lastKnownBox = nil
            self.selection = nil
            self.lastDetectAt = 0
            self.lastReliableAt = 0
            self.emitTarget(nil, confidence: 0, note: next == .selected ?
                "Disegna un rettangolo sull'anteprima" : "Cerco il pallone nell'immagine…")
        }
    }

    func select(_ rawRect: CGRect) {
        // Input rect is normalized to the camera image, with Vision's bottom-left origin.
        let x = max(0, min(1, rawRect.minX))
        let y = max(0, min(1, rawRect.minY))
        let rect = CGRect(x: x, y: y,
                          width: max(0, min(1 - x, rawRect.width)),
                          height: max(0, min(1 - y, rawRect.height)))
        guard rect.width >= 0.025 && rect.height >= 0.025 else { return }
        mutex.lock()
        generation += 1
        mutex.unlock()
        visionQueue.async { [weak self] in
            guard let self else { return }
            self.mode = .selected
            self.selection = rect
            self.objectRequest = nil
            self.lastKnownBox = rect
            self.lastReliableAt = 0
            self.emitTarget(rect, confidence: 1, note: "Area selezionata · inizializzo tracking")
        }
    }

    // A trained ball detector is loaded once from the bundled .mlmodelc.
    // The "sports ball" COCO label covers various sporting balls.
    private func loadBallModelIfNeeded() -> VNCoreMLRequest? {
        if let detectorRequest { return detectorRequest }
        if detectorAttempted { return nil }
        detectorAttempted = true
        do {
            guard let url = Bundle.main.url(forResource: "YOLOv3TinyInt8LUT", withExtension: "mlmodelc")
            else {
                detectorError = "Modello Core ML non incluso nella beta"
                return nil
            }
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .all
            let model = try MLModel(contentsOf: url, configuration: configuration)
            let visionModel = try VNCoreMLModel(for: model)
            let request = VNCoreMLRequest(model: visionModel)
            request.imageCropAndScaleOption = .scaleFit
            detectorRequest = request
            return request
        } catch {
            detectorError = "Caricamento modello pallone: \(error.localizedDescription)"
            return nil
        }
    }

    private func emitTarget(_ box: CGRect?, confidence: Float, note: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onTarget?(box, confidence, note)
        }
    }

    private func track(on pixel: CVPixelBuffer) -> VNDetectedObjectObservation? {
        guard let objectRequest else { return nil }
        do {
            try sequence.perform([objectRequest], on: pixel, orientation: .up)
            guard let found = objectRequest.results?.first as? VNDetectedObjectObservation,
                  found.confidence >= 0.28 else {
                self.objectRequest = nil
                return nil
            }
            objectRequest.inputObservation = found
            return found
        } catch {
            self.objectRequest = nil
            return nil
        }
    }

    private func armTracker(_ rect: CGRect) {
        let request = VNTrackObjectRequest(detectedObjectObservation:
            VNDetectedObjectObservation(boundingBox: rect))
        request.trackingLevel = .accurate
        objectRequest = request
    }

    private func detectBall(on pixel: CVPixelBuffer) -> (CGRect, Float)? {
        guard let request = loadBallModelIfNeeded() else { return nil }
        do {
            try VNImageRequestHandler(cvPixelBuffer: pixel, orientation: .up, options: [:])
                .perform([request])
            let candidates: [(CGRect, Float)] = (request.results ?? [])
                .compactMap { $0 as? VNRecognizedObjectObservation }
                .compactMap { object in
                    guard let label = object.labels.first(where: {
                        $0.identifier.lowercased().replacingOccurrences(of: " ", with: "")
                            .contains("sportsball")
                    }), label.confidence >= 0.19 else { return nil }
                    // Ignore impossible shapes and detections dominated by an entire player.
                    let box = object.boundingBox
                    guard box.width > 0.007, box.height > 0.007,
                          box.width < 0.35, box.height < 0.45 else { return nil }
                    return (box, label.confidence)
                }
            // Prefer continuation near previous ball instead of switching targets.
            let previous = lastKnownBox
            return candidates.max(by: { a, b in
                func merit(_ candidate: (CGRect, Float)) -> Double {
                    let distance = previous.map {
                        hypot(Double(candidate.0.midX - $0.midX),
                              Double(candidate.0.midY - $0.midY))
                    } ?? 0
                    return Double(candidate.1) - min(0.35, distance * 0.50)
                }
                return merit(a) < merit(b)
            })
        } catch {
            detectorError = "Rilevamento pallone: \(error.localizedDescription)"
            return nil
        }
    }

    private func process(_ sample: CMSampleBuffer, generation wanted: Int) {
        guard let pixel = CMSampleBufferGetImageBuffer(sample) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        switch mode {
        case .people:
            let request = VNDetectHumanRectanglesRequest()
            let handler = VNImageRequestHandler(cvPixelBuffer: pixel, orientation: .up, options: [:])
            do { try handler.perform([request]) } catch { return }
            let people = (request.results ?? []).filter { $0.confidence >= 0.45 }
            let x: Double? = people.isEmpty ? nil :
                people.map { Double($0.boundingBox.midX) }.reduce(0, +) / Double(people.count)
            DispatchQueue.main.async { [weak self] in
                self?.onPeople?(x, people.count)
            }

        case .selected:
            if objectRequest == nil {
                if let selection { armTracker(selection); self.selection = nil }
                else { emitTarget(nil, confidence: 0, note: "Seleziona un'area nell'anteprima"); return }
            }
            if let found = track(on: pixel) {
                lastReliableAt = now
                lastKnownBox = found.boundingBox
                emitTarget(found.boundingBox, confidence: found.confidence,
                           note: "Oggetto selezionato · tracking")
            } else {
                emitTarget(nil, confidence: 0, note: "Oggetto perso · seleziona di nuovo")
            }

        case .ball:
            if now - lastDetectAt > 0.55 || objectRequest == nil {
                lastDetectAt = now
                if let (rect, confidence) = detectBall(on: pixel) {
                    armTracker(rect)
                    lastKnownBox = rect
                    lastReliableAt = now
                    emitTarget(rect, confidence: confidence, note: "Pallone rilevato · AI")
                    return
                }
            }
            if let found = track(on: pixel) {
                lastKnownBox = found.boundingBox
                lastReliableAt = now
                emitTarget(found.boundingBox, confidence: found.confidence,
                           note: "Pallone · tracking Vision")
            } else {
                // Do NOT blindly move to a new unverified position.
                emitTarget(nil, confidence: 0,
                           note: detectorError ?? "Pallone non visibile · motori fermi")
            }
        }
        _ = wanted
    }

    nonisolated func mixer(_ mixer: MediaMixer, didOutput sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        mutex.lock()
        let now = ProcessInfo.processInfo.systemUptime
        // Faster optical tracking, less frequent people detection.
        let interval: TimeInterval = samplingMode == .people ? 0.24 : 0.11
        let analyze = enabled && !analyzing && now - lastSample >= interval
        if analyze {
            lastSample = now
            analyzing = true
        }
        let serial = generation
        mutex.unlock()
        guard analyze else { return }
        visionQueue.async { [weak self] in
            guard let self else { return }
            self.mutex.lock()
            let active = self.enabled && self.generation == serial
            self.mutex.unlock()
            if active { self.process(sampleBuffer, generation: serial) }
            self.mutex.lock()
            self.analyzing = false
            self.mutex.unlock()
        }
    }

    nonisolated func mixer(_ mixer: MediaMixer, didOutput buffer: AVAudioPCMBuffer, when: AVAudioTime) {}
}

// UI safety invariant: the entire panel must fit inside the available safe-area
// viewport. The header (Close and STOP) is outside the scrolling content.
struct OsmoBetaPanel: View {
    @ObservedObject var controller: OsmoBetaController
    @Binding var expanded: Bool
    @Binding var selecting: Bool
    let cameraReady: Bool
    let availableWidth: CGFloat
    let availableHeight: CGFloat

    var body: some View {
        let panelSize = OsmoViewportLayout.panelSize(
            availableWidth: availableWidth, availableHeight: availableHeight, expanded: expanded)
        let headerHeight = OsmoViewportLayout.headerHeight(availableHeight: panelSize.height)

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("OM6 β").font(.headline).lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 4)
                Button("STOP") { controller.emergencyStop() }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .accessibilityIdentifier("om6-emergency-stop")
                Button(expanded ? "Chiudi ×" : "Apri") {
                    expanded.toggle()
                }
                .buttonStyle(.borderedProminent)
                .tint(.purple)
                .accessibilityIdentifier("om6-close-open")
            }
            .padding(.horizontal, 8)
            .frame(height: headerHeight)
            .accessibilityIdentifier("om6-fixed-header")

            if expanded {
                Divider()
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 9) {
                        Text("Tracking locale · sperimentale").font(.caption.bold())
                        Text(controller.status).font(.caption2)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 6) {
                            Button("Cerca OM6") { controller.scan() }
                            Button("Scollega") { controller.disconnect() }
                        }
                        .buttonStyle(.bordered)
                        if !controller.candidates.isEmpty {
                            ForEach(controller.candidates) { candidate in
                                Button {
                                    controller.connect(to: candidate.id)
                                } label: {
                                    Text("Collega \(candidate.name)\(candidate.alreadyConnected ? " (già collegato)" : "")")
                                        .lineLimit(3)
                                        .frame(maxWidth: .infinity, alignment: .leading)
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
                        HStack(spacing: 8) {
                            Button("◀ prova") { controller.nudge(-1) }
                                .disabled(!controller.connected || controller.automatic)
                            Button("prova ▶") { controller.nudge(1) }
                                .disabled(!controller.connected || controller.automatic)
                        }
                        .buttonStyle(.bordered)

                        Picker("Soggetto", selection: $controller.trackingMode) {
                            ForEach(OsmoTrackingMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)
                        .font(.caption)
                        if controller.trackingMode == .selected {
                            Button("Disegna rettangolo sull'anteprima") {
                                controller.emergencyStop()
                                selecting = true
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!controller.connected || !cameraReady)
                        }
                        if controller.trackingMode == .ball {
                            Text("YOLOv3 Tiny · sports ball · offline").font(.caption2)
                        }
                        Toggle("Inseguimento attivo", isOn: $controller.automatic)
                            .disabled(!controller.connected || !cameraReady ||
                                      (controller.trackingMode == .selected && controller.trackedBox == nil))
                            .font(.caption)
                        Text(controller.trackingNote).font(.caption2)
                            .fixedSize(horizontal: false, vertical: true)
                        Toggle("Inverti rotazione", isOn: $controller.invertPan)
                            .font(.caption)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Velocità: \(controller.followGain, specifier: "%.2f")×")
                                .font(.caption2)
                            Slider(value: $controller.followGain, in: 0.75...2.0, step: 0.25)
                        }
                        Text("Persone rilevate: \(controller.playersSeen)").font(.caption2)
                        Text("Beta di prova. Il pallone può scomparire o essere confuso. STOP è sempre disponibile. Non usare durante partite ufficiali.")
                            .font(.caption2)
                            .foregroundStyle(.yellow)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.visible)
                .accessibilityIdentifier("om6-scroll-content")
            }
        }
        .frame(width: panelSize.width, height: panelSize.height, alignment: .top)
        .background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .foregroundStyle(.white)
        .accessibilityIdentifier("om6-bounded-panel")
    }
}


private enum OsmoPreviewGeometry {
    // MTHKView uses .resizeAspect and BAT TV locks Camera to landscape.
    static func videoRect(in size: CGSize) -> CGRect {
        let scale = min(size.width / 16.0, size.height / 9.0)
        let width = scale * 16.0
        let height = scale * 9.0
        return CGRect(x: (size.width - width) / 2.0,
                      y: (size.height - height) / 2.0,
                      width: width, height: height)
    }

    static func viewRect(for visionBox: CGRect, in size: CGSize) -> CGRect {
        let v = videoRect(in: size)
        return CGRect(x: v.minX + visionBox.minX * v.width,
                      y: v.minY + (1 - visionBox.maxY) * v.height,
                      width: visionBox.width * v.width,
                      height: visionBox.height * v.height)
    }

    static func visionRect(from a: CGPoint, to b: CGPoint, in size: CGSize) -> CGRect? {
        let v = videoRect(in: size)
        let x1 = max(v.minX, min(v.maxX, a.x))
        let x2 = max(v.minX, min(v.maxX, b.x))
        let y1 = max(v.minY, min(v.maxY, a.y))
        let y2 = max(v.minY, min(v.maxY, b.y))
        let left = min(x1, x2), right = max(x1, x2)
        let top = min(y1, y2), bottom = max(y1, y2)
        guard right - left > 22, bottom - top > 22 else { return nil }
        return CGRect(x: (left - v.minX) / v.width,
                      y: 1 - (bottom - v.minY) / v.height,
                      width: (right - left) / v.width,
                      height: (bottom - top) / v.height)
    }
}

/// Camera-only outline. This view is never part of HaishinKit mixer or RTMP output.
struct OsmoTargetOutline: View {
    let box: CGRect?
    var body: some View {
        GeometryReader { geo in
            if let box {
                let rect = OsmoPreviewGeometry.viewRect(for: box, in: geo.size)
                Rectangle()
                    .stroke(Color.yellow, lineWidth: 3)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .shadow(color: .black, radius: 3)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Drag the bounding rectangle over the live preview, as in DJI Mimo.
/// The selection is translated from view-top-left into Vision-bottom-left coordinates.
struct OsmoSelectionOverlay: View {
    let onSelect: (CGRect) -> Void
    let onCancel: () -> Void
    @State private var start: CGPoint?
    @State private var end: CGPoint?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topTrailing) {
                Color.black.opacity(0.25)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 8)
                            .onChanged { value in
                                if start == nil { start = value.startLocation }
                                end = value.location
                            }
                            .onEnded { value in
                                let a = start ?? value.startLocation
                                start = nil
                                end = nil
                                if let rectangle = OsmoPreviewGeometry.visionRect(
                                    from: a, to: value.location, in: geo.size) {
                                    onSelect(rectangle)
                                }
                            }
                    )
                if let a = start, let b = end {
                    let rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                                      width: abs(a.x-b.x), height: abs(a.y-b.y))
                    Rectangle()
                        .stroke(Color.yellow, lineWidth: 3)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .allowsHitTesting(false)
                }
                VStack(alignment: .trailing, spacing: 10) {
                    Button("Annulla selezione") { onCancel() }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    Text("Disegna un rettangolo attorno a un oggetto visibile")
                        .font(.caption.bold())
                        .padding(8)
                        .background(.black.opacity(0.8), in: Capsule())
                    Spacer()
                }
                .padding(16)
            }
        }
    }
}
