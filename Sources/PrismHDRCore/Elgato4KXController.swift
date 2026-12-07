import Foundation
import CElgatoUSB
import os

// talks to the 4k x's realtek rtd2801 over uvc xu4, straight thru IOKit ep0 control transfers
//
// this is an actor w/ its own serial dispatch queue as the executor, and every method that touches usb
// is synchronous on purpose: a full at round trip is SET, SET, then poll GET w/ short sleeps, and if
// that were async the actor could interleave two commands mid-transaction (actor reentrancy) and the
// card would hand one caller the other caller's reply. blocking a dedicated queue is the right call here

// MARK: - snapshot types

// one physical card *enumeration*: a replug (or a second card) gets a new registry entry id, so a
// baseline / restore can never land on the wrong device
public struct USBDeviceIdentity: Sendable, Hashable, CustomStringConvertible {
    public var registryEntryID: UInt64
    public var locationID: UInt32
    public var serial: String

    public init(registryEntryID: UInt64, locationID: UInt32, serial: String) {
        self.registryEntryID = registryEntryID
        self.locationID = locationID
        self.serial = serial
    }

    public var description: String {
        String(format: "usb loc 0x%08X", locationID) + (serial.isEmpty ? "" : " sn \(serial)")
    }
}

public struct ElgatoDeviceInfo: Sendable, Equatable {
    public var vendorID: UInt16
    public var productID: UInt16
    public var bcdDevice: UInt16
    public var locationID: UInt32
    public var speed: UInt32
    public var serial: String
    public var productName: String
    public var registryEntryID: UInt64

    public init(vendorID: UInt16, productID: UInt16, bcdDevice: UInt16, locationID: UInt32, speed: UInt32,
                serial: String, productName: String, registryEntryID: UInt64 = 0) {
        self.vendorID = vendorID
        self.productID = productID
        self.bcdDevice = bcdDevice
        self.locationID = locationID
        self.speed = speed
        self.serial = serial
        self.productName = productName
        self.registryEntryID = registryEntryID
    }

    public var identity: USBDeviceIdentity {
        USBDeviceIdentity(registryEntryID: registryEntryID, locationID: locationID, serial: serial)
    }

    public var speedLabel: String {
        switch speed {
        case 0: "low speed"
        case 1: "full speed"
        case 2: "high speed (usb 2)"
        case 3: "superspeed (5 gbps)"
        case 4: "superspeed+ (10 gbps)"
        case 5: "superspeed+ (20 gbps)"
        default: "speed \(speed)"
        }
    }
}

public struct ElgatoRawPackets: Sendable, Equatable {
    public var timing: [UInt8] = []
    public var drm: [UInt8] = []
    public var avi: [UInt8] = []
    public var spd: [UInt8] = []
    public var vtem: [UInt8] = []
    public var colorRange: [UInt8] = []

    public init() {}
}

public struct ElgatoSnapshot: Sendable, Equatable {
    public var device: ElgatoDeviceInfo?
    public var firmware: String?
    public var signal: HDMISignalState = .unknown
    public var cardToneMappingEnabled: Bool?
    public var hdr2sdrEngaged: Bool?
    public var raw = ElgatoRawPackets()
    public var errors: [String] = []
    public var timestamp = Date()

    public init() {}
}

// what a hdr2sdr write actually did. requested / applied / verified are separate on purpose: a SET the
// card acked isn't proof it took, only a readback that agrees twice is
public struct ToneMappingWriteResult: Sendable, Equatable {
    public var requested: Bool
    // the SET went out + the card acked it
    public var applied = false
    // verified readback after the write (two reads agree), nil == couldn't confirm
    public var readBack: Bool?
    // the card's own setting before we ever wrote to this enumeration
    public var baseline: Bool?
    public var identity: USBDeviceIdentity?
    public var error: ATProtocolError?

    public init(requested: Bool) {
        self.requested = requested
    }

    public var verified: Bool { readBack == requested }
}

public enum ToneMappingRestoreOutcome: Sendable, Equatable {
    case notNeeded
    case restored
    // the card that had the baseline is gone (unplugged / replugged), nothing to put back
    case deviceGone
    // the write went out but no readback confirmed it, still pending
    case unconfirmed(String)
    case failed(String)

    var severity: Int {
        switch self {
        case .notNeeded: 0
        case .deviceGone: 1
        case .restored: 2
        case .unconfirmed: 3
        case .failed: 4
        }
    }
}

// lock protected switches the main thread flips *without* waiting for the usb queue: a quit that starts
// mid poll pulls the poll's deadline in right away, instead of queueing behind it
public final class ControllerGate: Sendable {
    private struct State {
        var pollingSuspended = false
        var mutationsSuspended = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public var pollingSuspended: Bool { state.withLock { $0.pollingSuspended } }
    public var mutationsSuspended: Bool { state.withLock { $0.mutationsSuspended } }

    public func beginShutdown() {
        state.withLock {
            $0.pollingSuspended = true
            $0.mutationsSuspended = true
        }
    }

    public func setMutationsSuspended(_ suspended: Bool) {
        state.withLock { $0.mutationsSuspended = suspended }
    }

    // expires the instant the gate closes, so an in flight transaction bails at its next check
    public func pollDeadline() -> ATDeadline {
        ATDeadline { [self] in self.pollingSuspended ? ContinuousClock.now : nil }
    }

    public func mutationDeadline() -> ATDeadline {
        ATDeadline { [self] in self.mutationsSuspended ? ContinuousClock.now : nil }
    }
}

// MARK: - IOKit transport

// owns the c device handle, closing it when the last reference goes away. lives entirely inside the
// controller actor (it's deliberately not Sendable)
final class USBDeviceHandle {
    let pointer: OpaquePointer

    init(pointer: OpaquePointer) {
        self.pointer = pointer
    }

    deinit {
        celgato_usb_device_close(pointer)
    }
}

final class IOKitUVCTransport: UVCExtensionUnitTransport {
    private let device: USBDeviceHandle
    private let timeoutMilliseconds: UInt32
    // the current transaction's cutoff, clamps every single transfer's own timeout
    var deadline: ATDeadline = .none

    init(device: USBDeviceHandle, timeoutMilliseconds: UInt32 = 500) {
        self.device = device
        self.timeoutMilliseconds = timeoutMilliseconds
    }

    private var handle: OpaquePointer { device.pointer }

    private func transferTimeout() throws(ATProtocolError) -> UInt32 {
        guard let remaining = deadline.remaining else { return timeoutMilliseconds }
        let milliseconds = remaining / .milliseconds(1)
        guard milliseconds >= 1 else { throw .deadlineExceeded }
        return UInt32(min(Double(timeoutMilliseconds), milliseconds.rounded(.up)))
    }

    func setCurrent(selector: UInt8, data: [UInt8]) throws(ATProtocolError) {
        let timeout = try transferTimeout()
        var buffer = data
        var transferred: UInt32 = 0
        let status = buffer.withUnsafeMutableBytes { raw in
            celgato_usb_control_request(handle,
                                        UVCRequest.setCurRequestType,
                                        UVCRequest.setCur,
                                        UVCRequest.wValue(selector: selector),
                                        UVCRequest.wIndex,
                                        raw.baseAddress,
                                        UInt16(clamping: raw.count),
                                        &transferred,
                                        timeout)
        }
        if status == Self.kIOReturnUnderrun {
            throw .shortTransfer(expected: data.count, actual: Int(transferred))
        }
        guard status == 0 else {
            throw .transport(code: status, stage: "SET_CUR cs=\(selector)")
        }
    }

    func getCurrent(selector: UInt8, length: Int) throws(ATProtocolError) -> [UInt8] {
        let timeout = try transferTimeout()
        // wLength is 16 bit, never ask for more than the card's mailbox can hold anyway
        let bounded = min(max(length, 0), Int(UInt16.max))
        var buffer = [UInt8](repeating: 0, count: bounded)
        var transferred: UInt32 = 0
        let status = buffer.withUnsafeMutableBytes { raw in
            celgato_usb_control_request(handle,
                                        UVCRequest.getCurRequestType,
                                        UVCRequest.getCur,
                                        UVCRequest.wValue(selector: selector),
                                        UVCRequest.wIndex,
                                        raw.baseAddress,
                                        UInt16(clamping: raw.count),
                                        &transferred,
                                        timeout)
        }
        guard status == 0 else {
            throw .transport(code: status, stage: "GET_CUR cs=\(selector)")
        }
        return Array(buffer.prefix(min(Int(transferred), bounded)))
    }

    static let kIOReturnUnderrun = Int32(bitPattern: 0xE00002E8)
}

// MARK: - controller

public actor Elgato4KXController {
    public static let vendorID: UInt16 = 0x0FD9
    // 0x009b = 4k x rev.2 (verified). older / newer revs can be appended here, matching stays graceful
    public static let knownProductIDs: [UInt16] = [0x009B]
    static let kIOReturnNoDevice = Int32(bitPattern: 0xE00002C0)
    // a single mutation (baseline double read + write + verify) never takes longer than this
    public static let mutationBudget: Duration = .seconds(3)

    private struct BaselineRecord {
        var value: Bool
        // a write went (or may have gone) out since the baseline was taken
        var written = false
    }

    private let queue: DispatchSerialQueue
    private let productIDs: [UInt16]
    private var handle: USBDeviceHandle?
    private var transport: IOKitUVCTransport?
    private var deviceInfo: ElgatoDeviceInfo?
    private var cachedFirmware: String?
    private let transaction: ATTransaction
    // 0 == any card (lowest usb location wins)
    private var preferredLocationID: UInt32 = 0
    private var baselines: [USBDeviceIdentity: BaselineRecord] = [:]

    public nonisolated let gate = ControllerGate()

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    public init(productIDs: [UInt16] = Elgato4KXController.knownProductIDs, transaction: ATTransaction = ATTransaction()) {
        self.queue = DispatchSerialQueue(label: "com.prismhdr.elgato-usb", qos: .userInitiated)
        self.productIDs = productIDs
        self.transaction = transaction
    }

    // MARK: connection

    public var isConnected: Bool { handle != nil }

    public var connectedDevice: ElgatoDeviceInfo? { deviceInfo }

    public func isDevicePresent() -> Bool {
        productIDs.withUnsafeBufferPointer { pids in
            celgato_usb_device_is_present(Self.vendorID, pids.baseAddress!, pids.count, preferredLocationID)
        }
    }

    // pins the controller to the card at one usb location (the one the capture session is using)
    public func setPreferredLocation(_ locationID: UInt32?) {
        let location = locationID ?? 0
        guard location != preferredLocationID else { return }
        preferredLocationID = location
        if let deviceInfo, location != 0, deviceInfo.locationID != location {
            disconnect()
        }
    }

    @discardableResult
    public func connect() throws(ATProtocolError) -> ElgatoDeviceInfo {
        if let deviceInfo, handle != nil {
            // same enumeration still there? a replug can reuse the port but never the registry id
            if celgato_usb_registry_entry_is_present(deviceInfo.registryEntryID) {
                return deviceInfo
            }
            disconnect()
        }
        return try open(locationID: preferredLocationID)
    }

    private func open(locationID: UInt32) throws(ATProtocolError) -> ElgatoDeviceInfo {
        var opened: OpaquePointer?
        let status = productIDs.withUnsafeBufferPointer { pids in
            celgato_usb_device_open(Self.vendorID, pids.baseAddress!, pids.count, locationID, &opened)
        }
        guard status == 0, let opened else {
            if status == Self.kIOReturnNoDevice {
                throw .deviceNotFound
            }
            throw .transport(code: status, stage: "open")
        }
        var raw = celgato_usb_device_info()
        celgato_usb_device_get_info(opened, &raw)
        let info = ElgatoDeviceInfo(vendorID: raw.vendor_id,
                                    productID: raw.product_id,
                                    bcdDevice: raw.bcd_device,
                                    locationID: raw.location_id,
                                    speed: raw.speed,
                                    serial: Self.string(from: raw.serial),
                                    productName: Self.string(from: raw.product_name),
                                    registryEntryID: raw.registry_entry_id)
        let device = USBDeviceHandle(pointer: opened)
        handle = device
        transport = IOKitUVCTransport(device: device)
        deviceInfo = info
        cachedFirmware = nil
        pruneBaselines()
        return info
    }

    public func disconnect() {
        // dropping both refs runs USBDeviceHandle.deinit -> celgato_usb_device_close
        transport = nil
        handle = nil
        deviceInfo = nil
        cachedFirmware = nil
    }

    // the card went away: close + forget baselines of enumerations that no longer exist (a replugged
    // card boots w/ its own default again, restoring an old baseline onto it would be a guess)
    public func deviceDetached() {
        disconnect()
        pruneBaselines()
    }

    private func pruneBaselines() {
        for identity in baselines.keys where !celgato_usb_registry_entry_is_present(identity.registryEntryID) {
            baselines[identity] = nil
        }
    }

    // MARK: raw commands

    // runs one at command and hands back the payload. transport failures drop the connection so the
    // next poll reopens cleanly (the card was probably unplugged or re-enumerated)
    public func execute(_ command: ATCommandID, arguments: [UInt8] = [], deadline: ATDeadline = .none) throws(ATProtocolError) -> [UInt8] {
        try executeRaw(command, arguments: arguments, deadline: deadline).payload
    }

    // same as execute but hands back the whole validated response (header + lrc), for diagnostics
    public func executeRaw(_ command: ATCommandID, arguments: [UInt8] = [], deadline: ATDeadline = .none) throws(ATProtocolError) -> ATResponse {
        if deadline.isExpired { throw .deadlineExceeded }
        if transport == nil {
            try connect()
        }
        guard let transport else { throw .notConnected }
        transport.deadline = deadline
        defer { transport.deadline = .none }
        do throws(ATProtocolError) {
            return try transaction.perform(command, arguments: arguments, on: transport, deadline: deadline)
        } catch {
            if case .transport = error {
                disconnect()
            }
            throw error
        }
    }

    // MARK: high level reads

    public func readFirmware(deadline: ATDeadline = .none) throws(ATProtocolError) -> String? {
        if let cachedFirmware { return cachedFirmware }
        let payload = try execute(.getSystemInfo, deadline: deadline)
        cachedFirmware = HDMIInfoFrameParser.parseSystemInfo(payload)
        return cachedFirmware
    }

    // AT_Get_HDR2SDR_OnOff_Status: payload[0] 0 = raw hdr passthrough, 1 = card tone maps to sdr
    public func readCardToneMappingEnabled(deadline: ATDeadline = .none) throws(ATProtocolError) -> Bool {
        let payload = try execute(.getHDR2SDROnOffStatus, deadline: deadline)
        guard let flag = HDMIInfoFrameParser.parseFlag(payload) else { throw .invalidResponseLength(payload.count) }
        return flag
    }

    // two reads in a row that agree. elgato studio's own polling can hand us a stray reply, one read
    // isn't enough to base a restore (or a "it worked" toast) on
    public func readVerifiedToneMapping(deadline: ATDeadline = .none) throws(ATProtocolError) -> Bool {
        let first = try readCardToneMappingEnabled(deadline: deadline)
        let second = try readCardToneMappingEnabled(deadline: deadline)
        guard first == second else { throw .mismatchedResponse }
        return first
    }

    // MARK: baseline + writes

    public func baseline(for identity: USBDeviceIdentity) -> Bool? {
        baselines[identity]?.value
    }

    public var hasPendingRestore: Bool {
        baselines.values.contains { $0.written }
    }

    // read only: record the card's setting the first time we see an enumeration. callers skip this
    // while elgato studio is running (its replies can't be trusted)
    @discardableResult
    public func captureBaselineIfNeeded(expectedIdentity: USBDeviceIdentity?) throws(ATProtocolError) -> Bool {
        if gate.pollingSuspended { throw .shuttingDown }
        let info = try connect()
        if let expectedIdentity, expectedIdentity != info.identity { throw .identityMismatch }
        if let known = baselines[info.identity] { return known.value }
        let value = try readVerifiedToneMapping(deadline: gate.pollDeadline().capped(by: .at(.now + Self.mutationBudget)))
        baselines[info.identity] = BaselineRecord(value: value)
        return value
    }

    // baseline capture + the write + its verification happen in one actor turn, so nothing (a poll, a
    // second toggle) can slip in between "what was it" and "change it". a failed baseline read blocks the
    // write: we'd have nothing trustworthy to restore on quit
    public func applyToneMapping(_ enabled: Bool,
                                 expectedIdentity: USBDeviceIdentity?,
                                 captureBaseline: Bool) -> ToneMappingWriteResult {
        var result = ToneMappingWriteResult(requested: enabled)
        guard !gate.mutationsSuspended else {
            result.error = .shuttingDown
            return result
        }
        let deadline = gate.mutationDeadline().capped(by: .at(.now + Self.mutationBudget))
        let info: ElgatoDeviceInfo
        do throws(ATProtocolError) {
            info = try connect()
        } catch {
            result.error = error
            return result
        }
        let identity = info.identity
        result.identity = identity
        if let expectedIdentity, expectedIdentity != identity {
            result.error = .identityMismatch
            return result
        }

        if captureBaseline, baselines[identity] == nil {
            do throws(ATProtocolError) {
                baselines[identity] = BaselineRecord(value: try readVerifiedToneMapping(deadline: deadline))
            } catch {
                result.error = error
                return result
            }
        }
        result.baseline = baselines[identity]?.value

        // marked before the SET: a timed out write may still have landed, so quit has to check
        baselines[identity]?.written = true
        do throws(ATProtocolError) {
            _ = try execute(.setHDR2SDROnOff, arguments: [enabled ? 1 : 0], deadline: deadline)
            result.applied = true
        } catch {
            result.error = error
        }
        do throws(ATProtocolError) {
            result.readBack = try readVerifiedToneMapping(deadline: deadline)
        } catch {
            if result.error == nil { result.error = error }
        }
        if let baseline = result.baseline, result.readBack == baseline {
            // back where the card started (or the write never took), nothing left to restore
            baselines[identity]?.written = false
        }
        return result
    }

    public func setNV12HDR(enabled: Bool, expectedIdentity: USBDeviceIdentity?) throws(ATProtocolError) {
        guard !gate.mutationsSuspended else { throw .shuttingDown }
        let info = try connect()
        if let expectedIdentity, expectedIdentity != info.identity { throw .identityMismatch }
        _ = try execute(.setHDRNV12OnOff, arguments: [enabled ? 1 : 0],
                        deadline: gate.mutationDeadline().capped(by: .at(.now + Self.mutationBudget)))
    }

    // MARK: restore

    // puts every card we changed back to its baseline, all within one monotonic deadline. a restore only
    // counts once a verified readback agrees, until then it stays pending
    public func restoreBaselines(until instant: ContinuousClock.Instant) -> ToneMappingRestoreOutcome {
        let pending = baselines.filter { $0.value.written }
        guard !pending.isEmpty else { return .notNeeded }
        let deadline = ATDeadline.at(instant)
        var outcome = ToneMappingRestoreOutcome.notNeeded
        for (identity, record) in pending.sorted(by: { $0.key.locationID < $1.key.locationID }) {
            let single = restore(identity, to: record.value, deadline: deadline)
            if single.severity > outcome.severity { outcome = single }
        }
        return outcome
    }

    private func restore(_ identity: USBDeviceIdentity, to value: Bool, deadline: ATDeadline) -> ToneMappingRestoreOutcome {
        guard celgato_usb_registry_entry_is_present(identity.registryEntryID) else {
            baselines[identity] = nil
            return .deviceGone
        }
        do throws(ATProtocolError) {
            if deviceInfo?.identity != identity {
                disconnect()
                let info = try open(locationID: identity.locationID)
                guard info.identity == identity else {
                    disconnect()
                    baselines[identity] = nil
                    return .deviceGone
                }
            }
        } catch {
            return .failed(error.description)
        }

        // already there (the user flipped it back, or the write never took): no write at all
        if let current = try? readVerifiedToneMapping(deadline: deadline), current == value {
            baselines[identity]?.written = false
            return .restored
        }
        do throws(ATProtocolError) {
            _ = try execute(.setHDR2SDROnOff, arguments: [value ? 1 : 0], deadline: deadline)
        } catch {
            return .failed(error.description)
        }
        do throws(ATProtocolError) {
            let readBack = try readVerifiedToneMapping(deadline: deadline)
            guard readBack == value else {
                return .unconfirmed("card still reads hdr2sdr \(readBack ? "on" : "off")")
            }
            baselines[identity]?.written = false
            return .restored
        } catch {
            return .unconfirmed(error.description)
        }
    }

    // MARK: polling

    // one full poll. every query is independent so a single flaky command (say elgato studio nacking
    // one of them) only blanks that field instead of the whole snapshot. the gate's deadline cuts it
    // short the moment a quit starts
    public func readSnapshot() -> ElgatoSnapshot {
        var snapshot = ElgatoSnapshot()
        let deadline = gate.pollDeadline()
        guard !deadline.isExpired else {
            snapshot.errors.append(ATProtocolError.shuttingDown.description)
            return snapshot
        }
        do throws(ATProtocolError) {
            snapshot.device = try connect()
        } catch {
            snapshot.errors.append(error.description)
            return snapshot
        }

        // closures can't infer typed throws yet, so this one takes plain `throws` and unwraps after
        func attempt<T>(_ label: String, _ body: () throws -> T?) -> T? {
            guard handle != nil, !deadline.isExpired else { return nil }
            do {
                return try body()
            } catch {
                let reason = (error as? ATProtocolError)?.description ?? String(describing: error)
                snapshot.errors.append("\(label): \(reason)")
                return nil
            }
        }

        snapshot.firmware = attempt("system info") { try readFirmware(deadline: deadline) }
        snapshot.signal.cableConnected = attempt("cable") { try HDMIInfoFrameParser.parseFlag(execute(.getCableConnect, deadline: deadline)) }
        snapshot.cardToneMappingEnabled = attempt("hdr2sdr setting") { try readCardToneMappingEnabled(deadline: deadline) }

        // no cable == nothing else worth asking, keeps the bus quiet while the console is unplugged
        if snapshot.signal.cableConnected != false {
            snapshot.signal.videoStable = attempt("video stable") { try HDMIInfoFrameParser.parseFlag(execute(.getVideoStable, deadline: deadline)) }
            if let timing = attempt("timing", { try execute(.getRawTimingInfo, deadline: deadline) }) {
                snapshot.raw.timing = timing
                snapshot.signal.timing = HDMIInfoFrameParser.parseTiming(timing)
            }
            if let drm = attempt("drm infoframe", { try execute(.getHDRMetadata, deadline: deadline) }) {
                snapshot.raw.drm = drm
                snapshot.signal.hdr = HDMIInfoFrameParser.parseDRM(drm)
            }
            if let avi = attempt("avi infoframe", { try execute(.getAVIInfoFrame, deadline: deadline) }) {
                snapshot.raw.avi = avi
                snapshot.signal.avi = HDMIInfoFrameParser.parseAVI(avi)
            }
            if let spd = attempt("spd infoframe", { try execute(.getSPD, deadline: deadline) }) {
                snapshot.raw.spd = spd
                snapshot.signal.spd = HDMIInfoFrameParser.parseSPD(spd)
            }
            if let vtem = attempt("vtem", { try execute(.getVTEM, deadline: deadline) }) {
                snapshot.raw.vtem = vtem
                snapshot.signal.vtem = HDMIInfoFrameParser.parseVTEM(vtem)
            }
            snapshot.hdr2sdrEngaged = attempt("hdr2sdr status") { try HDMIInfoFrameParser.parseFlag(execute(.getHDR2SDRStatus, deadline: deadline)) }
            if let range = attempt("color range", { try execute(.getColorRangeSetting, arguments: [0x01], deadline: deadline) }) {
                snapshot.raw.colorRange = range
            }
        }
        snapshot.timestamp = Date()
        return snapshot
    }

    // MARK: sync escape hatch

    // for callers that can't await (the cli probe, applicationWillTerminate). runs `body` on the usb queue
    // and waits at most `timeout`: a wedged card can't hang the caller, the work just finishes (or times
    // out on its own deadline) in the background. nil == timed out. never call it from the usb queue
    public nonisolated func performBlocking<T: Sendable>(timeout: Duration,
                                                         _ body: @escaping @Sendable (isolated Elgato4KXController) -> T) -> T? {
        dispatchPrecondition(condition: .notOnQueue(queue))
        let box = OSAllocatedUnfairLock<T?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        queue.async {
            let value = self.assumeIsolated { controller in body(controller) }
            box.withLock { $0 = value }
            done.signal()
        }
        let (seconds, attoseconds) = timeout.components
        let wait = DispatchTime.now() + .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
        guard done.wait(timeout: wait) == .success else { return nil }
        return box.withLock { $0 }
    }

    // MARK: helpers

    private static func string<T>(from tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
}
