import CoreGraphics
import Foundation
import IOKit

struct Backlight: Equatable, Sendable {
    let current: Int
    let maximum: Int
    var valid: Bool { (1...65535).contains(maximum) && (0...maximum).contains(current) }
}

/// Confined to the owning display's output queue.
struct BrightnessPort {
    enum Write {
        case sent
        case identity
        case cancelled
        case failed(Int32)
    }

    let path: UInt64
    let read: () -> Result<Backlight, BrightnessIssue>
    let write: (Int, () -> Bool) -> Write
}

struct BrightnessAccess: Sendable {
    let open: @Sendable (ColorScreen, [ColorScreen]) -> Result<BrightnessPort, BrightnessIssue>
    static let system = BrightnessAccess(open: DDCBrightness.open)
}

/// One feature only, MCCS luminance (0x10). No power, input or colour commands.
enum DDCBrightness {
    static func request(_ level: UInt16?) -> [UInt8] {
        var bytes: [UInt8] = [0x82, 1, 0x10]
        if let level { bytes = [0x84, 3, 0x10, UInt8(level >> 8), UInt8(truncatingIfNeeded: level)] }
        bytes.append(bytes.reduce(0x6e ^ 0x51, ^))
        return bytes
    }

    static func decode(_ data: [UInt8]) -> Backlight? {
        guard data.count >= 11, data[0] == 0x6e, data[1] == 0x88 || data[1] == 0x51,
              data[2] == 2, data[3] == 0, data[4] == 0x10, data[5] == 0,
              data[2...10].reduce(0x50 ^ 0x6e ^ 0x88, ^) == 0 else { return nil }
        let reading = Backlight(current: Int(data[8]) * 256 + Int(data[9]), maximum: Int(data[6]) * 256 + Int(data[7]))
        return reading.valid ? reading : nil
    }

    // An Apple Silicon display's framebuffer and its AV proxy can live on
    // different registry branches. The framebuffer name is also the prefix
    // of the proxy's "interface-name". Never pair by enumeration order.
    struct Identity: Equatable {
        let hardware: PanelID?
        var location: String?
        var serial: String?

        func compatible(with other: Self) -> Bool {
            if let location, let other = other.location, location != other { return false }
            if let serial, let other = other.serial, serial != other { return false }
            guard let a = hardware, let b = other.hardware else { return true }
            return a.vendor == b.vendor && a.product == b.product &&
                (a.serial == 0 || b.serial == 0 || a.serial == b.serial)
        }

        // A partial match is unsafe if a different screen or endpoint owns
        // one of the other identifiers that we could not compare directly.
        func claimedElsewhere(than peer: Self, in candidates: [Self]) -> Bool {
            if let location, peer.location == nil, candidates.contains(where: { $0.location == location }) { return true }
            if let serial, peer.serial == nil, candidates.contains(where: { $0.serial == serial }) { return true }
            if let hardware, hardware.serial != 0, peer.hardware?.serial != hardware.serial,
               candidates.contains(where: { $0.hardware == hardware }) { return true }
            return false
        }
    }

    static func match(_ screen: Identity, screens: [Identity], ports: [Identity]) -> Int? {
        guard let hardware = screen.hardware, screens.contains(screen) else { return nil }
        func unique(_ key: (Identity) -> Bool) -> Int? {
            guard screens.filter(key).count == 1 else { return nil }
            let indices = ports.indices.filter { key(ports[$0]) }
            guard indices.count == 1, let index = indices.first, screen.compatible(with: ports[index]),
                  !ports[index].claimedElsewhere(than: screen, in: screens),
                  !screen.claimedElsewhere(than: ports[index], in: ports) else { return nil }
            return index
        }
        if let path = screen.location, let index = unique({ $0.location == path }) { return index }
        if let serial = screen.serial, let index = unique({ $0.serial == serial }) { return index }
        let model = screens.compactMap(\.hardware).filter { $0.vendor == hardware.vendor && $0.product == hardware.product }
        if model.count > 1 && model.contains(where: { $0.serial == 0 }) { return nil }
        return unique { $0.hardware == hardware }
    }

    private typealias DisplayInfo = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
    private static let displayInfo: DisplayInfo? = {
        guard let lib = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY | RTLD_LOCAL),
              let symbol = dlsym(lib, "CoreDisplay_DisplayCreateInfoDictionary") else { return nil }
        return unsafeBitCast(symbol, to: DisplayInfo.self)
    }()

    static func displayRoute(_ path: String) -> String? {
        // Either an IODisplayLocation (…/dispext0@…/IOMobileFramebufferShim)
        // or the DCP endpoint's name (dispext0:dcpav-service-epic:0).
        for part in path.split(separator: "/").reversed() {
            let name = part.prefix { $0 != "@" && $0 != ":" }
            if name.wholeMatch(of: /disp(ext)?[0-9]+/) != nil { return String(name) }
        }
        return nil
    }

    private static func serialNumber(_ value: String?) -> String? {
        guard let serial = value?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              !serial.isEmpty, serial.contains(where: { $0 != "0" }) else { return nil }
        return serial
    }

    static func identity(_ screen: ColorScreen) -> Identity {
        var identity = Identity(hardware: screen.hardware)
        guard let info = displayInfo?(screen.displayID)?.takeRetainedValue() as? [String: Any],
              let path = info["IODisplayLocation"] as? String else { return identity }
        identity.location = displayRoute(path)
        let framebuffer = IORegistryEntryCopyFromPath(kIOMainPortDefault, path as CFString)
        guard framebuffer != IO_OBJECT_NULL else { return identity }
        defer { IOObjectRelease(framebuffer) }
        let attributes = IORegistryEntryCreateCFProperty(framebuffer, "DisplayAttributes" as CFString, nil, 0)?
            .takeRetainedValue() as? [String: Any]
        let product = attributes?["ProductAttributes"] as? [String: Any]
        identity.serial = serialNumber(product?["AlphanumericSerialNumber"] as? String)
        return identity
    }

    static func edidIdentity(_ bytes: [UInt8]) -> Identity? {
        guard bytes.count == 128, bytes.starts(with: [0, 255, 255, 255, 255, 255, 255, 0]),
              bytes[18] == 1, bytes.reduce(0, &+) == 0 else { return nil }
        let panel = PanelID(vendor: (UInt32(bytes[8]) << 8) | UInt32(bytes[9]),
                            product: UInt32(bytes[10]) | (UInt32(bytes[11]) << 8),
                            serial: bytes[12...15].reversed().reduce(0) { ($0 << 8) | UInt32($1) })
        var result = Identity(hardware: panel)
        for start in stride(from: 54, through: 108, by: 18) {
            guard bytes[start...].starts(with: [0, 0, 0, 0xff, 0]) else { continue }
            let text = bytes[(start + 5)..<(start + 18)].prefix { $0 >= 32 && $0 < 127 }
            result.serial = serialNumber(String(bytes: text, encoding: .ascii))
            break
        }
        return result
    }

    // Opening one display can query EDIDs on both ports. Keep these reads
    // out of the interval between another queue's Get VCP request and reply.
    private static let bus = NSLock()

    static func readReply(current: () -> Bool, exchange: (UInt32, UInt32) -> [UInt8]?) -> Result<Backlight, BrightnessIssue> {
        var failure = BrightnessIssue.noResponse
        for attempt in 0..<4 {
            guard current() else { return .failure(.identity) }
            guard let bytes = exchange(attempt.isMultiple(of: 2) ? 0x51 : 0, attempt < 2 ? 50_000 : 80_000)
            else { continue }
            if let value = decode(bytes) { return .success(value) }
            if bytes.contains(where: { $0 != 0 }) { failure = .invalidResponse }
        }
        return .failure(failure)
    }

    private typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias CopyEDID = @convention(c) (CFTypeRef, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn
    private typealias Transfer = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private struct API: Sendable {
        let create: Create
        let edid: CopyEDID?
        let read: Transfer
        let write: Transfer

        init?() {
            guard let image = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_LOCAL)
            else { return nil }
            defer { dlclose(image) } // The application already links IOKit.
            guard let make = dlsym(image, "IOAVServiceCreateWithService"),
                  let get = dlsym(image, "IOAVServiceReadI2C"),
                  let set = dlsym(image, "IOAVServiceWriteI2C") else { return nil }
            create = unsafeBitCast(make, to: Create.self)
            edid = dlsym(image, "IOAVServiceCopyEDID").map { unsafeBitCast($0, to: CopyEDID.self) }
            read = unsafeBitCast(get, to: Transfer.self)
            write = unsafeBitCast(set, to: Transfer.self)
        }
    }
    private static let api = API()

    private struct Sink {
        let av: CFTypeRef
        let path: UInt64
        let identity: Identity
        let api: API

        init?(_ entry: io_service_t, api: API) {
            var id: UInt64 = 0
            guard IORegistryEntryCreateCFProperty(entry, "Location" as CFString, nil, 0)?.takeRetainedValue()
                    as? String == "External",
                  IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS,
                  let service = api.create(nil, entry)?.takeRetainedValue() else { return nil }
            self.api = api
            path = id
            av = service
            var info = Self.identify(service, api: api) ?? Identity(hardware: nil)
            var endpoint: io_registry_entry_t = 0
            if IORegistryEntryGetParentEntry(entry, kIOServicePlane, &endpoint) == KERN_SUCCESS {
                defer { IOObjectRelease(endpoint) }
                let name = IORegistryEntryCreateCFProperty(endpoint, "interface-name" as CFString, nil, 0)?
                    .takeRetainedValue() as? String
                info.location = name.flatMap(displayRoute)
                if info.location == nil {
                    var buffer = [CChar](repeating: 0, count: MemoryLayout<io_name_t>.size)
                    if IORegistryEntryGetName(endpoint, &buffer) == KERN_SUCCESS {
                        info.location = buffer.withUnsafeBufferPointer { displayRoute(String(cString: $0.baseAddress!)) }
                    }
                }
            }
            identity = info
        }

        static func identify(_ service: CFTypeRef, api: API) -> Identity? {
            var copy: Unmanaged<CFData>?
            if let get = api.edid, get(service, &copy) == KERN_SUCCESS, let data = copy?.takeRetainedValue(),
               let result = edidIdentity(Array((data as Data).prefix(128))) { return result }
            var bytes = [UInt8](repeating: 0, count: 128)
            guard api.read(service, 0x50, 0, &bytes, 128) == KERN_SUCCESS else { return nil }
            return edidIdentity(bytes)
        }

        func sameRoute(_ screen: ColorScreen, expected: Identity) -> Bool {
            guard screen.isCurrent, DDCBrightness.identity(screen) == expected,
                  let match = IORegistryEntryIDMatching(path) else { return false }
            let proxy = IOServiceGetMatchingService(kIOMainPortDefault, match)
            guard proxy != IO_OBJECT_NULL else { return false }
            IOObjectRelease(proxy)
            return true
        }

        func current(_ screen: ColorScreen, expected: Identity) -> Bool {
            guard sameRoute(screen, expected: expected) else { return false }
            if identity.hardware == nil { return identity.location != nil && identity.location == expected.location }
            guard let live = Self.identify(av, api: api) else { return false }
            return live.hardware == identity.hardware && live.serial == identity.serial
        }

        func send(_ value: UInt16?) -> IOReturn {
            var data = request(value)
            let count = UInt32(data.count)
            return api.write(av, 0x37, 0x51, &data, count)
        }

        func read(_ screen: ColorScreen, expected: Identity) -> Result<Backlight, BrightnessIssue> {
            readReply(current: { bus.withLock { current(screen, expected: expected) } }) { address, delay in
                bus.withLock {
                    // Some panels miss a single Get VCP during wake. Repeat
                    // only the query here. Set VCP retries require verified reads.
                    if delay > 50_000 {
                        _ = send(nil)
                        usleep(10_000)
                    }
                    guard send(nil) == KERN_SUCCESS else { return nil }
                    usleep(delay)
                    var bytes = [UInt8](repeating: 0, count: address == 0 ? 11 : 12)
                    let size = UInt32(bytes.count)
                    return api.read(av, 0x37, address, &bytes, size) == KERN_SUCCESS ? bytes : nil
                }
            }
        }
    }

    // The P2422HE can ignore isolated Sets even when IOKit reports success.
    // Keep the pair under the bus lock, without a Get or EDID read in between.
    static func sendLevel(_ value: UInt16, to screen: ColorScreen, allowed: () -> Bool,
                          sameRoute: () -> Bool, send: (UInt16) -> IOReturn) -> BrightnessPort.Write {
        let count = screen.isDellP2422HE ? 2 : 1
        for index in 0..<count {
            usleep(10_000)
            if index > 0, !sameRoute() { return .identity }
            // A cancelled second Set still leaves the first one to verify.
            guard allowed() else { return index == 0 ? .cancelled : .sent }
            let status = send(value)
            guard status == KERN_SUCCESS else { return .failed(status) }
        }
        return .sent
    }

    static func open(_ screen: ColorScreen, attached: [ColorScreen]) -> Result<BrightnessPort, BrightnessIssue> {
        guard let api else { return .failure(.unavailable) }
        guard screen.isCurrent, attached.filter({ $0.id == screen.id }).count == 1 else { return .failure(.identity) }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator)
                == KERN_SUCCESS else { return .failure(.unavailable) }
        defer { IOObjectRelease(iterator) }
        var sinks: [Sink] = []
        while true {
            let entry = IOIteratorNext(iterator)
            if entry == IO_OBJECT_NULL { break }
            defer { IOObjectRelease(entry) }
            if let sink = bus.withLock({ Sink(entry, api: api) }) { sinks.append(sink) }
        }
        guard !sinks.isEmpty else { return .failure(.unavailable) }
        let expected = identity(screen)
        guard let index = match(expected, screens: attached.map(identity), ports: sinks.map(\.identity)) else {
            return .failure(.identity)
        }
        let sink = sinks[index]
        return .success(BrightnessPort(path: sink.path, read: { sink.read(screen, expected: expected) },
                                       write: { target, allowed in
            let result: BrightnessPort.Write = bus.withLock {
                guard let value = UInt16(exactly: target), sink.current(screen, expected: expected)
                else { return .identity }
                return sendLevel(value, to: screen, allowed: allowed,
                                 sameRoute: { sink.sameRoute(screen, expected: expected) }) { sink.send($0) }
            }
            // Let the other panel use the bus while this one settles.
            switch result {
            case .sent, .failed: usleep(50_000)
            case .identity, .cancelled: break
            }
            return result
        }))
    }
}
