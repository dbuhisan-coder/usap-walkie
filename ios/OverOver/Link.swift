import CoreBluetooth
import Foundation

/// What both phones agree on. Keep in step with android/src/ph/overover/Ble.java.
enum Ble {
    static let service = CBUUID(string: "5B1E0A10-7C2F-4E63-9D57-A3C0B4D8E201")
    /// Read-only, uint16 LE L2CAP channel number to open, then the 8-byte id of our own channel.
    static let psm = CBUUID(string: "5B1E0A11-7C2F-4E63-9D57-A3C0B4D8E201")

    static func fitName(_ s: String) -> String {
        var s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.utf8.count > 20 { s.removeLast() }
        return s
    }

    static func problem(_ state: CBManagerState) -> String? {
        switch state {
        case .poweredOff: return "Turn on Bluetooth to use the walkie-talkie."
        case .unauthorized: return "Over Over needs Bluetooth. Allow it in Settings, under Apps, Over Over."
        case .unsupported: return "This iPhone does not have the Bluetooth this app needs."
        default: return nil
        }
    }
}

/// "Start A Channel": advertises, tells the other phone which channel number to open, waits for it.
/// One instance lives as long as the app, so phones that joined before still recognize it.
final class Host: NSObject, CBPeripheralManagerDelegate {
    var onOpened: ((CBL2CAPChannel) -> Void)?
    var onFailed: ((String) -> Void)?

    private var manager: CBPeripheralManager?
    private var name = ""
    private var channelId: [UInt8] = []
    private var waiting = false
    private var serviceAdded = false
    private var channelNumber: CBL2CAPPSM?

    func start(name: String, channelId: [UInt8]) {
        self.name = name
        self.channelId = channelId
        waiting = true
        if let m = manager { peripheralManagerDidUpdateState(m) }
        else { manager = CBPeripheralManager(delegate: self, queue: .main, options: [CBPeripheralManagerOptionShowPowerAlertKey: false]) }
    }

    func stop() {
        waiting = false
        manager?.stopAdvertising()
    }

    private func fail(_ message: String) {
        guard waiting else { return }
        stop()
        onFailed?(message)
    }

    func peripheralManagerDidUpdateState(_ m: CBPeripheralManager) {
        if m.state != .poweredOn {
            channelNumber = nil
            serviceAdded = false
            if let p = Ble.problem(m.state) { fail(p) }
            return
        }
        guard waiting else { return }
        if channelNumber == nil { m.publishL2CAPChannel(withEncryption: false) }
        else { advertise() }
    }

    func peripheralManager(_ m: CBPeripheralManager, didPublishL2CAPChannel psm: CBL2CAPPSM, error: Error?) {
        guard error == nil else {
            fail("Could not start the channel. Turn Bluetooth off and on, then try again.")
            return
        }
        channelNumber = psm
        if serviceAdded {
            advertise()
            return
        }
        let service = CBMutableService(type: Ble.service, primary: true)
        service.characteristics = [
            CBMutableCharacteristic(type: Ble.psm, properties: .read, value: nil, permissions: .readable)
        ]
        m.add(service)
    }

    func peripheralManager(_ m: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil else {
            fail("Could not start the channel. Turn Bluetooth off and on, then try again.")
            return
        }
        serviceAdded = true
        advertise()
    }

    private func advertise() {
        guard waiting, let m = manager, !m.isAdvertising else { return }
        m.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [Ble.service],
            CBAdvertisementDataLocalNameKey: name
        ])
    }

    func peripheralManager(_ m: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard let psm = channelNumber, request.characteristic.uuid == Ble.psm else {
            m.respond(to: request, withResult: .attributeNotFound)
            return
        }
        let bytes = Data([UInt8(psm & 255), UInt8(psm >> 8)] + channelId)
        guard request.offset <= bytes.count else {
            m.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = Data(bytes.dropFirst(request.offset))
        m.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ m: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard let channel = channel, error == nil else { return }
        guard waiting else {
            // The channel is for two and someone is already in it.
            channel.inputStream.close()
            channel.outputStream.close()
            return
        }
        stop()
        onOpened?(channel)
    }
}

/// "Join A Channel": finds phones that started one, then opens a voice link to the chosen phone.
final class Joiner: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    struct Found: Identifiable {
        let peripheral: CBPeripheral
        var name: String
        var seen: Date
        var id: UUID { peripheral.identifier }
    }

    var onList: (([Found]) -> Void)?
    var onOpened: ((CBL2CAPChannel) -> Void)?
    /// The phone we connected to runs a different channel.
    var onStranger: (() -> Void)?
    var onFailed: ((String) -> Void)?

    private var expect: [UInt8]?
    private var manager: CBCentralManager?
    private var phones: [Found] = []
    private var searching = false
    private var target: CBPeripheral?
    private var opened = false
    private var timer: Timer?
    private var attempt = 0

    func start() {
        searching = true
        phones = []
        if let m = manager { centralManagerDidUpdateState(m) }
        else { manager = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false]) }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.prune() }
    }

    /// Also hangs up the radio link of a running conversation.
    func stop() {
        searching = false
        timer?.invalidate()
        attempt += 1
        if manager?.state == .poweredOn {
            manager?.stopScan()
            if let p = target { manager?.cancelPeripheralConnection(p) }
        }
        target = nil
        opened = false
    }

    private func fail(_ message: String) {
        stop()
        onFailed?(message)
    }

    private func prune() {
        guard searching else { return }
        let fresh = phones.filter { Date().timeIntervalSince($0.seen) < 10 }
        // Repeated even without news, so a channel that skipped a phone can look at it again.
        let changed = fresh.count != phones.count
        phones = fresh
        if changed || !phones.isEmpty { onList?(phones) }
    }

    func centralManagerDidUpdateState(_ m: CBCentralManager) {
        guard searching || (target != nil && !opened) else { return }
        if m.state == .poweredOn {
            if searching {
                m.scanForPeripherals(withServices: [Ble.service], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            }
        } else if let p = Ble.problem(m.state) {
            fail(p)
        }
    }

    func centralManager(_ m: CBCentralManager, didDiscover p: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        guard searching else { return }
        var name: String?
        // Android phones carry their name after a 2-byte company id; iPhones use the ordinary name field.
        if let d = ad[CBAdvertisementDataManufacturerDataKey] as? Data, d.count > 2, d.prefix(2) == Data([0xFF, 0xFF]) {
            name = String(decoding: d.dropFirst(2), as: UTF8.self)
        }
        name = name ?? ad[CBAdvertisementDataLocalNameKey] as? String
        if let i = phones.firstIndex(where: { $0.id == p.identifier }) {
            phones[i].seen = Date()
            guard let n = name, n != phones[i].name else { return }
            phones[i].name = n
        } else {
            phones.append(Found(peripheral: p, name: name ?? "Phone", seen: Date()))
        }
        onList?(phones)
    }

    /// expect: the only channel to accept, or nil for any.
    func connect(_ found: Found, expect: [UInt8]?) {
        guard searching, let m = manager else { return }
        self.expect = expect
        searching = false
        m.stopScan()
        target = found.peripheral
        opened = false
        found.peripheral.delegate = self
        m.connect(found.peripheral)
        attempt += 1
        let mine = attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self = self, self.attempt == mine, !self.opened else { return }
            self.fail("Could not connect. Move closer and try again.")
        }
    }

    func centralManager(_ m: CBCentralManager, didConnect p: CBPeripheral) {
        guard p === target else { return }
        p.discoverServices([Ble.service])
    }

    func centralManager(_ m: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        if p === target { fail("Could not connect. Move closer and try again.") }
    }

    func centralManager(_ m: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        // Once the voice link is open, Session notices a lost connection by itself.
        if p === target, !opened { fail("Could not connect. Move closer and try again.") }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard p === target else { return }
        guard let s = p.services?.first(where: { $0.uuid == Ble.service }) else {
            fail("That channel has closed. Search again.")
            return
        }
        p.discoverCharacteristics([Ble.psm], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard p === target else { return }
        guard let c = service.characteristics?.first(where: { $0.uuid == Ble.psm }) else {
            fail("That channel has closed. Search again.")
            return
        }
        p.readValue(for: c)
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard p === target, !opened else { return }
        guard error == nil, let v = c.value, v.count >= 2 else {
            fail("That channel has closed. Search again.")
            return
        }
        let b = [UInt8](v)
        if let want = expect, Array(b.dropFirst(2)) != want {
            stop()
            onStranger?()
            return
        }
        p.openL2CAPChannel(CBL2CAPPSM(UInt16(b[0]) | UInt16(b[1]) << 8))
    }

    func peripheral(_ p: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard p === target else { return }
        guard let channel = channel, error == nil else {
            fail("Could not connect. Someone else may have joined first.")
            return
        }
        opened = true
        onOpened?(channel)
    }
}
