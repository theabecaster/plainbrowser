import BrowserCore
import CoreBluetooth
import Foundation
import MessagesCore

/// People Nearby over Bluetooth LE (docs/research/nearby.md): this phone advertises Plain's
/// service with its token as the local name and scans for the service, both only while the
/// Passport's nearby view is open and the app is in front. No background mode: iOS stops a
/// foreground advertisement when the app leaves, and the view stops everything first anyway.
///
/// After Breaker's link layer (the owner's own app, decisions 2026-12-06): CoreBluetooth is
/// confined to one serial queue, the managers never show the system's Bluetooth-off alert, the
/// advertisement carries nothing that names a person, and a phone whose advertisement came
/// without its local name is read once over GATT, bounded in count and in time.
public final class BluetoothNearbyTransport: NSObject, NearbyTransport, @unchecked Sendable {
    /// Plain's People Nearby service, and its one readable characteristic (the token, for a
    /// scanner that did not get the local name from the scan response).
    static var serviceID: CBUUID { CBUUID(string: "B951E97D-9FCC-406A-B538-B2AC55DDE397") }
    static var tokenID: CBUUID { CBUUID(string: "625D66DB-32C2-473A-9DEB-845F1B732806") }

    // Everything below is confined to `queue`.
    private let queue = DispatchQueue(label: "dev.abrahamgonzalez.plainbrowser.nearby", qos: .userInitiated)
    private var central: CBCentralManager?
    private var server: CBPeripheralManager?
    private var events: (@MainActor @Sendable (NearbyTransportEvent) -> Void)?
    private var broadcast: String?
    private var advertised: String?
    private var wantsScan = false
    private var serviceAdded = false
    private var lastRadio: NearbyRadio?
    /// GATT reads under way: the peer, the signal it was heard at, and the attempt (a late
    /// timeout or callback from an earlier attempt ends nothing).
    private var reads: [UUID: (peripheral: CBPeripheral, rssi: Int, attempt: Int)] = [:]
    private var attempts = 0
    private var lastRead: [UUID: TimeInterval] = [:]
    /// What a GATT read last gave per peer, so its later advertisements count as heard between
    /// reads (a name cut short by the advertisement's size is never trusted).
    private var readTokens: [UUID: (broadcast: String, at: TimeInterval)] = [:]

    override public init() { super.init() }

    public var authorization: NearbyAuthorization {
        switch CBManager.authorization {
        case .allowedAlways: .allowed
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .notDetermined
        }
    }

    public func start(_ events: @escaping @MainActor @Sendable (NearbyTransportEvent) -> Void) {
        queue.async { [self] in
            self.events = events
            guard central == nil else { return }
            lastRadio = nil
            central = CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            server = CBPeripheralManager(delegate: self, queue: queue, options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
        }
    }

    public func advertise(_ broadcast: String?) {
        queue.async { [self] in
            self.broadcast = broadcast
            applyAdvertising()
        }
    }

    public func scan(_ on: Bool) {
        queue.async { [self] in
            wantsScan = on
            applyScanning()
        }
    }

    public func stop() {
        queue.async { [self] in
            central?.stopScan()
            for read in reads.values { central?.cancelPeripheralConnection(read.peripheral) }
            reads.removeAll()
            lastRead.removeAll()
            readTokens.removeAll()
            server?.stopAdvertising()
            server?.removeAllServices()
            central?.delegate = nil
            server?.delegate = nil
            central = nil
            server = nil
            events = nil
            broadcast = nil
            advertised = nil
            wantsScan = false
            serviceAdded = false
            lastRadio = nil
        }
    }

    // MARK: On the queue

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func emit(_ event: NearbyTransportEvent) {
        guard let events else { return }
        // In order, on the main actor.
        DispatchQueue.main.async { MainActor.assumeIsolated { events(event) } }
    }

    private func report(_ state: CBManagerState) {
        let radio: NearbyRadio? = switch state {
        case .poweredOn: .ready
        case .poweredOff: .off
        case .unauthorized: .unauthorized
        case .unsupported: .unsupported
        default: nil
        }
        guard let radio, radio != lastRadio else { return }
        lastRadio = radio
        emit(.radio(radio))
    }

    private func applyScanning() {
        guard let central, central.state == .poweredOn else { return }
        if wantsScan, !central.isScanning {
            // Duplicates on: a rotated token and the signal's changes keep arriving while the
            // view is open. The session pauses the scan on a duty cycle.
            central.scanForPeripherals(withServices: [Self.serviceID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        } else if !wantsScan, central.isScanning {
            central.stopScan()
        }
    }

    private func applyAdvertising() {
        guard let server, server.state == .poweredOn, serviceAdded else { return }
        guard broadcast != advertised || (broadcast != nil && !server.isAdvertising) else { return }
        if server.isAdvertising { server.stopAdvertising() }
        advertised = broadcast
        guard let broadcast else { return }
        // The service id and the token: iOS puts the name in the scan response, which a
        // scanning iPhone in front reads with the advertisement.
        server.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Self.serviceID], CBAdvertisementDataLocalNameKey: broadcast])
    }

    private func read(_ peripheral: CBPeripheral, rssi: Int) {
        let id = peripheral.identifier
        guard reads[id] == nil, reads.count < FixedChoices.nearbyReadsAtOnce,
              now - (lastRead[id] ?? -.infinity) >= FixedChoices.nearbyReadRetry
        else { return }
        lastRead[id] = now
        if lastRead.count > 256, let oldest = lastRead.min(by: { $0.value < $1.value }) { lastRead[oldest.key] = nil }
        attempts += 1
        let attempt = attempts
        reads[id] = (peripheral, rssi, attempt)
        peripheral.delegate = self
        central?.connect(peripheral, options: nil)
        // A read that does not finish in 5 seconds is given up.
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in self?.finishRead(id, attempt: attempt) }
    }

    /// Ends a read: this attempt's only, when `attempt` is given.
    private func finishRead(_ id: UUID, attempt: Int? = nil) {
        guard let read = reads[id], attempt == nil || read.attempt == attempt else { return }
        reads[id] = nil
        read.peripheral.delegate = nil
        central?.cancelPeripheralConnection(read.peripheral)
    }
}

extension BluetoothNearbyTransport: CBCentralManagerDelegate, CBPeripheralManagerDelegate, CBPeripheralDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        report(central.state)
        if central.state != .poweredOn {
            reads.removeAll()
        }
        applyScanning()
    }

    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral === server else { return }
        guard peripheral.state == .poweredOn else {
            serviceAdded = false
            advertised = nil
            return
        }
        guard !serviceAdded else { return applyAdvertising() }
        let token = CBMutableCharacteristic(type: Self.tokenID, properties: [.read], value: nil, permissions: [.readable])
        let service = CBMutableService(type: Self.serviceID, primary: true)
        service.characteristics = [token]
        peripheral.removeAllServices()
        peripheral.add(service)
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: (any Error)?) {
        guard peripheral === server else { return }
        serviceAdded = error == nil
        if error != nil { emit(.radio(.unsupported)) }
        applyAdvertising()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard peripheral === server else { return }
        guard request.characteristic.uuid == Self.tokenID, let value = advertised.map({ Data($0.utf8) }) else {
            return peripheral.respond(to: request, withResult: .attributeNotFound)
        }
        guard request.offset <= value.count else { return peripheral.respond(to: request, withResult: .invalidOffset) }
        request.value = value.subdata(in: request.offset..<value.count)
        peripheral.respond(to: request, withResult: .success)
    }

    public func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        guard central === self.central else { return }
        let rssi = RSSI.intValue
        // 127: no reading.
        guard rssi < 0, rssi >= FixedChoices.nearbySignalFloor else { return }
        let id = peripheral.identifier
        // The name is used only when it is a whole token: a 128-bit service id leaves little
        // room in the advertisement, and iOS may cut the name. Anything else is read over GATT.
        if let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String, NearbyCard.token(fromBroadcast: name) != nil {
            emit(.heard(peer: id, broadcast: name, rssi: rssi))
            return
        }
        if let known = readTokens[id], now - known.at < FixedChoices.nearbyReadRetry * 2 {
            emit(.heard(peer: id, broadcast: known.broadcast, rssi: rssi))
        }
        // Read again once in a while: the peer's token rotates.
        read(peripheral, rssi: rssi)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central, reads[peripheral.identifier]?.peripheral === peripheral else { return }
        peripheral.discoverServices([Self.serviceID])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        guard central === self.central, reads[peripheral.identifier]?.peripheral === peripheral else { return }
        finishRead(peripheral.identifier)
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) {
        guard central === self.central, reads[peripheral.identifier]?.peripheral === peripheral else { return }
        finishRead(peripheral.identifier)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard reads[peripheral.identifier]?.peripheral === peripheral,
              let service = peripheral.services?.first(where: { $0.uuid == Self.serviceID })
        else { return finishRead(peripheral.identifier) }
        peripheral.discoverCharacteristics([Self.tokenID], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
        guard reads[peripheral.identifier]?.peripheral === peripheral,
              let token = service.characteristics?.first(where: { $0.uuid == Self.tokenID })
        else { return finishRead(peripheral.identifier) }
        peripheral.readValue(for: token)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        let id = peripheral.identifier
        guard let read = reads[id], read.peripheral === peripheral else { return }
        defer { finishRead(id, attempt: read.attempt) }
        guard error == nil, characteristic.uuid == Self.tokenID,
              let value = characteristic.value, value.count <= 64, let name = String(data: value, encoding: .utf8),
              NearbyCard.token(fromBroadcast: name) != nil
        else { return }
        readTokens[id] = (name, now)
        if readTokens.count > 256, let oldest = readTokens.min(by: { $0.value.at < $1.value.at }) { readTokens[oldest.key] = nil }
        emit(.heard(peer: id, broadcast: name, rssi: read.rssi))
    }
}
