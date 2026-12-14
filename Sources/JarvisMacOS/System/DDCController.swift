import AppKit
import Foundation
import IOKit
import CoreGraphics
import CDDCShim

// MARK: - VCP Feature Codes (VESA MCCS v2.2)

/// DDC/CI VCP (Virtual Control Panel) feature codes.
/// These are industry-standard codes defined by the VESA MCCS specification —
/// they are NOT Apple-specific and will remain stable regardless of macOS changes.
enum VCPCode: UInt8 {
    case brightness = 0x10   // 0–100 (monitor's backlight)
    case contrast   = 0x12   // 0–100
    case volume     = 0x62   // 0–100 (built-in speaker volume)
}

// MARK: - DDC/CI Wire Protocol Constants

/// 7-bit I2C device address for DDC/CI on Apple Silicon.
/// 0x37 = DisplayPort / HDMI display address (standard per DDC/CI spec).
private let kDDCChipAddress: UInt8  = 0x37
/// Data register address for the DDC/CI protocol.
private let kDDCDataAddress: UInt8  = 0x51
/// Host address used in DDC packet checksum calculations.
private let kDDCHostAddress: UInt8  = 0x51
/// Reply source address in get-VCP responses.
private let kDDCReplyAddress: UInt8 = 0x6E

// MARK: - Display topology generation

/// Bumped whenever macOS reconfigures displays or wakes. DDC service handles
/// (IOAVService) die across sleep, cable reconnects and mode changes; using a
/// dead one fails with MACH_SEND_INVALID_DEST (0x10000003). Every DDCController
/// compares its cache against this generation and rebuilds when it moves.
enum DisplayTopology {
    private static let lock = NSLock()
    private static var value = 0
    private static var installed = false

    static var generation: Int {
        installIfNeeded()
        lock.lock(); defer { lock.unlock() }
        return value
    }

    static func bump() {
        lock.lock(); value &+= 1; lock.unlock()
    }

    private static func installIfNeeded() {
        lock.lock()
        guard !installed else { lock.unlock(); return }
        installed = true
        lock.unlock()
        // CoreGraphics delivers reconfiguration callbacks on the main run loop.
        if Thread.isMainThread { register() } else { DispatchQueue.main.async(execute: register) }
    }

    private static func register() {
        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            // Ignore the "about to change" pass; act once the change has happened.
            if !flags.contains(.beginConfigurationFlag) { DisplayTopology.bump() }
        }, nil)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            center.addObserver(forName: name, object: nil, queue: nil) { _ in DisplayTopology.bump() }
        }
    }
}

// MARK: - DDCController

/// Performs DDC/CI read/write operations on external monitors via the
/// IOAVService SPI — the correct mechanism on Apple Silicon (M1/M2/M3/M4),
/// the same route BetterDisplay and MonitorControl use.
///
/// Discovery walks the IORegistry in tree order. Each external framebuffer
/// publishes `DisplayAttributes` (EDID vendor/product/serial) just before its
/// `DCPAVServiceProxy`, so the pair is matched to a CGDirectDisplayID by EDID.
///
/// Handles are rebuilt after any display reconfiguration or wake, and once
/// more after an I2C failure, so a stale handle never leaves controls dead.
final class DDCController {

    var onLog: ((String) -> Void)?

    // MARK: - Cached service map

    /// displayID → IOAVService (opaque CFTypeRef). Rebuilt when the topology changes.
    private var serviceCache: [CGDirectDisplayID: IOAVService] = [:]
    private var cacheGeneration: Int?
    private let lock = NSRecursiveLock()

    // MARK: - Public convenience API

    func setBrightness(displayID: CGDirectDisplayID, percent: Int) -> Bool {
        write(displayID: displayID, vcpCode: VCPCode.brightness.rawValue,
              value: UInt16(DisplaySafety.brightness(percent)))
    }

    func getBrightness(displayID: CGDirectDisplayID) -> (current: Int, max: Int)? {
        guard let r = read(displayID: displayID, vcpCode: VCPCode.brightness.rawValue) else { return nil }
        return (Int(r.current), Int(r.max))
    }

    func setContrast(displayID: CGDirectDisplayID, percent: Int) -> Bool {
        write(displayID: displayID, vcpCode: VCPCode.contrast.rawValue,
              value: UInt16(DisplaySafety.contrast(percent)))
    }

    func getContrast(displayID: CGDirectDisplayID) -> (current: Int, max: Int)? {
        guard let r = read(displayID: displayID, vcpCode: VCPCode.contrast.rawValue) else { return nil }
        return (Int(r.current), Int(r.max))
    }

    func setVolume(displayID: CGDirectDisplayID, percent: Int) -> Bool {
        write(displayID: displayID, vcpCode: VCPCode.volume.rawValue,
              value: UInt16(clamp(percent, 0, 100)))
    }

    func getVolume(displayID: CGDirectDisplayID) -> (current: Int, max: Int)? {
        guard let r = read(displayID: displayID, vcpCode: VCPCode.volume.rawValue) else { return nil }
        return (Int(r.current), Int(r.max))
    }

    // MARK: - External display list

    /// All currently connected external (non-built-in) display IDs.
    static func externalDisplayIDs() -> [CGDirectDisplayID] {
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &displayIDs, &count)
        return displayIDs.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
    }

    // MARK: - Packets

    static func setPacket(vcpCode: UInt8, value: UInt16) -> [UInt8] {
        // IOAVServiceWriteI2C sends dataAddress (0x51) as the sub-address, so the
        // payload starts at the length byte. Checksum per DDC/CI: 0x6E ^ 0x51 ^ bytes.
        withChecksum([0x84, 0x03, vcpCode, UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }

    static func getPacket(vcpCode: UInt8) -> [UInt8] {
        withChecksum([0x82, 0x01, vcpCode])
    }

    private static func withChecksum(_ bytes: [UInt8]) -> [UInt8] {
        var checksum: UInt8 = 0x6E ^ kDDCDataAddress
        for b in bytes { checksum ^= b }
        return bytes + [checksum]
    }

    /// Parses a Get VCP Feature reply. Returns nil for null/busy/unsupported replies.
    static func parseReply(_ reply: [UInt8], vcpCode: UInt8) -> (current: UInt16, max: UInt16)? {
        guard reply.count >= 8 else { return nil }
        for i in 0...(reply.count - 8) where reply[i] == 0x02 && reply[i + 1] == 0x00 && reply[i + 2] == vcpCode {
            let maxValue = (UInt16(reply[i + 4]) << 8) | UInt16(reply[i + 5])
            let current = (UInt16(reply[i + 6]) << 8) | UInt16(reply[i + 7])
            guard maxValue > 0 else { return nil }
            return (current, maxValue)
        }
        return nil
    }

    // MARK: - DDC Write (set VCP value)

    /// Writes a VCP value to the display via DDC/CI. Returns true on success.
    func write(displayID: CGDirectDisplayID, vcpCode: UInt8, value requested: UInt16) -> Bool {
        let value = DisplaySafety.safeVCPValue(vcpCode, requested)
        let packet = Self.setPacket(vcpCode: vcpCode, value: value)
        let ok = withService(displayID) { service in
            var lastError: IOReturn = kIOReturnSuccess
            for attempt in 0..<3 {
                if attempt > 0 { usleep(20_000) }
                var bytes = packet
                lastError = bytes.withUnsafeMutableBytes {
                    IOAVServiceWriteI2C(service, UInt32(kDDCChipAddress), UInt32(kDDCDataAddress), $0.baseAddress!, UInt32($0.count))
                }
                if lastError == kIOReturnSuccess { return true }
            }
            emit("[DDC] Write VCP 0x\(String(vcpCode, radix: 16)) failed on display \(displayID): 0x\(String(UInt32(bitPattern: lastError), radix: 16))")
            return false
        }
        if ok {
            emit("[DDC] Write VCP 0x\(String(vcpCode, radix: 16)) = \(value) on display \(displayID): OK")
            // Give the monitor's controller time to apply the value before the next command.
            usleep(20_000)
        }
        return ok
    }

    // MARK: - DDC Read (get VCP value)

    /// Reads the current and maximum value for a VCP code from the display.
    /// Returns nil if the display doesn't respond or DDC is unsupported.
    func read(displayID: CGDirectDisplayID, vcpCode: UInt8) -> (current: UInt16, max: UInt16)? {
        var result: (current: UInt16, max: UInt16)?
        var lastReply: [UInt8] = []
        let transportOK = withService(displayID) { service in
            var anyTransport = false
            // Monitors sometimes answer with a null message while busy; ask again.
            for attempt in 0..<3 {
                if attempt > 0 { usleep(40_000) }
                var request = Self.getPacket(vcpCode: vcpCode)
                let w = request.withUnsafeMutableBytes {
                    IOAVServiceWriteI2C(service, UInt32(kDDCChipAddress), UInt32(kDDCDataAddress), $0.baseAddress!, UInt32($0.count))
                }
                guard w == kIOReturnSuccess else { continue }
                // DDC/CI §7.6: wait ≥40 ms before reading the reply.
                usleep(50_000)
                var reply = [UInt8](repeating: 0, count: 12)
                let r = reply.withUnsafeMutableBytes {
                    IOAVServiceReadI2C(service, UInt32(kDDCChipAddress), UInt32(kDDCDataAddress), $0.baseAddress!, UInt32($0.count))
                }
                guard r == kIOReturnSuccess else { continue }
                anyTransport = true
                lastReply = reply
                if let parsed = Self.parseReply(reply, vcpCode: vcpCode) { result = parsed; return true }
            }
            return anyTransport
        }
        if let result {
            emit("[DDC] Read VCP 0x\(String(vcpCode, radix: 16)): current=\(result.current) max=\(result.max) on display \(displayID)")
        } else if transportOK {
            emit("[DDC] Read reply malformed for VCP 0x\(String(vcpCode, radix: 16)): \(lastReply.map { String(format: "%02X", $0) }.joined(separator: " "))")
        } else {
            emit("[DDC] Read VCP 0x\(String(vcpCode, radix: 16)) got no answer from display \(displayID)")
        }
        return result
    }

    // MARK: - Service Discovery

    /// Forces the next operation to rediscover DDC services.
    func invalidateCache() {
        lock.lock(); defer { lock.unlock() }
        serviceCache.removeAll()
        cacheGeneration = nil
    }

    /// Runs `body` with this display's service. If it fails, rediscovers the
    /// services once (the handle may have died across sleep or a reconnect)
    /// and tries again.
    private func withService(_ displayID: CGDirectDisplayID, _ body: (IOAVService) -> Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let generation = DisplayTopology.generation
        var fresh = false
        if cacheGeneration != generation {
            buildServiceCache(generation: generation)
            fresh = true
        }
        if let service = serviceCache[displayID], body(service) { return true }
        guard !fresh else {
            if serviceCache[displayID] == nil { emit("[DDC] No DDC service for display \(displayID)") }
            return false
        }
        emit("[DDC] Display \(displayID) did not respond; reconnecting to its DDC service")
        buildServiceCache(generation: generation)
        guard let service = serviceCache[displayID] else {
            emit("[DDC] No DDC service for display \(displayID)")
            return false
        }
        return body(service)
    }

    private struct DiscoveredService {
        let service: IOAVService
        let vendor: UInt32?
        let product: UInt32?
        let serial: UInt32?
        let name: String
    }

    private func buildServiceCache(generation: Int) {
        cacheGeneration = generation
        serviceCache.removeAll()

        var discovered = discoverServices()
        let externals = Self.externalDisplayIDs()
        emit("[DDC] Discovered \(discovered.count) external DDC service(s) for \(externals.count) external display(s)")

        // First pass: exact EDID match (vendor + product, plus serial when both report one).
        var unmatched: [CGDirectDisplayID] = []
        for displayID in externals {
            let vendor = CGDisplayVendorNumber(displayID), product = CGDisplayModelNumber(displayID)
            let serial = CGDisplaySerialNumber(displayID)
            let candidates = discovered.indices.filter {
                discovered[$0].vendor == vendor && discovered[$0].product == product
            }
            let best = candidates.first {
                serial != 0 && discovered[$0].serial == serial
            } ?? (candidates.count == 1 ? candidates.first : nil)
            if let index = best {
                let match = discovered.remove(at: index)
                serviceCache[displayID] = match.service
                emit("[DDC] Matched display \(displayID) → \(match.name) by EDID")
            } else {
                unmatched.append(displayID)
            }
        }
        // Fallback: pair the rest in registry order (identical twin monitors, odd adapters).
        for displayID in unmatched where !discovered.isEmpty {
            let match = discovered.removeFirst()
            serviceCache[displayID] = match.service
            emit("[DDC] Matched display \(displayID) → \(match.name) by order")
        }
    }

    /// Walks the IOService plane in tree order, pairing each framebuffer's
    /// `DisplayAttributes` with the next external `DCPAVServiceProxy`.
    private func discoverServices() -> [DiscoveredService] {
        guard let root = Optional(IORegistryGetRootEntry(kIOMainPortDefault)), root != 0 else { return [] }
        defer { IOObjectRelease(root) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(root, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else {
            emit("[DDC] Could not walk the IORegistry")
            return []
        }
        defer { IOObjectRelease(iterator) }

        var results: [DiscoveredService] = []
        var pending: [String: Any]?
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            defer { IOObjectRelease(entry); entry = IOIteratorNext(iterator) }
            if let attributes = ioProperty(entry, key: "DisplayAttributes") as? [String: Any] {
                pending = attributes["ProductAttributes"] as? [String: Any]
                continue
            }
            guard IOObjectConformsTo(entry, "DCPAVServiceProxy") != 0,
                  (ioProperty(entry, key: "Location") as? String) == "External",
                  let unmanaged = IOAVServiceCreateWithService(kCFAllocatorDefault, entry) else { continue }
            let attrs = pending
            pending = nil
            func number(_ key: String) -> UInt32? { (attrs?[key] as? NSNumber)?.uint32Value }
            results.append(DiscoveredService(
                service: unmanaged.takeRetainedValue(),
                vendor: number("LegacyManufacturerID"), product: number("ProductID"),
                serial: number("SerialNumber"), name: attrs?["ProductName"] as? String ?? "external display"))
        }
        return results
    }

    // MARK: - IORegistry helpers

    private func ioProperty(_ entry: io_service_t, key: String) -> AnyObject? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    // MARK: - Misc

    private func clamp(_ value: Int, _ lo: Int, _ hi: Int) -> Int {
        min(max(value, lo), hi)
    }

    private func emit(_ message: String) {
        onLog?(message) ?? { print(message) }()
    }
}
