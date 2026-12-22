// Sensor access adapted from SaintD1smas/TrueTone (d28cb18), MIT.
// Copyright (c) 2026 Dmitry (SaintD1smas). See Resources/TrueTone-LICENSE.txt.
import Foundation
import IOKit

protocol AmbientDevice: AnyObject {
    func read() -> AmbientLight?
}

/// Keep the client and its services alive together. Only ask for the ALS
/// product and type 12, never subscribe to keyboard or pointer events.
private final class AmbientSensor: AmbientDevice {
    private typealias Create = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
    private typealias Match = @convention(c) (UnsafeRawPointer, CFDictionary?) -> Void
    private typealias Services = @convention(c) (UnsafeRawPointer) -> Unmanaged<CFArray>?
    private typealias Event = @convention(c) (UnsafeRawPointer, Int32, UInt32, UInt64) -> UnsafeMutableRawPointer?
    private typealias GetFloat = @convention(c) (UnsafeRawPointer, UInt32) -> Double

    private let client: AnyObject
    private let services: CFArray
    private let index: Int
    private let copyEvent: Event
    private let getFloat: GetFloat

    init?() {
        // IOKit is linked by the desktop target. A missing private symbol
        // disables just this sensor, including on future versions of macOS.
        guard let library = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_LOCAL)
        else { return nil }
        defer { dlclose(library) }
        func symbol<T>(_ name: String, _ type: T.Type) -> T? {
            dlsym(library, name).map { unsafeBitCast($0, to: type) }
        }
        guard let create = symbol("IOHIDEventSystemClientCreate", Create.self),
              let match = symbol("IOHIDEventSystemClientSetMatching", Match.self),
              let list = symbol("IOHIDEventSystemClientCopyServices", Services.self),
              let event = symbol("IOHIDServiceClientCopyEvent", Event.self),
              let value = symbol("IOHIDEventGetFloatValue", GetFloat.self),
              let raw = create(kCFAllocatorDefault) else { return nil }
        client = Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue()
        match(raw, ["Product": "als"] as CFDictionary)
        guard let array = list(raw)?.takeRetainedValue() else { return nil }
        guard let found = (0..<CFArrayGetCount(array)).first(where: { i in
            guard let service = CFArrayGetValueAtIndex(array, i), let sample = event(service, 12, 0, 0) else { return false }
            Unmanaged<AnyObject>.fromOpaque(sample).release()
            return true
        }) else { return nil }
        services = array
        index = found
        copyEvent = event
        getFloat = value
    }

    func read() -> AmbientLight? {
        guard let service = CFArrayGetValueAtIndex(services, index),
              let event = copyEvent(service, 12, 0, 0) else { return nil }
        defer { Unmanaged<AnyObject>.fromOpaque(event).release() }
        return .init(lux: getFloat(event, 0xC0000), cct: getFloat(event, 0xC000A))
    }
}

struct SensorPoll: Sendable {
    let hasSensor: Bool
    let sample: AmbientSample
}

/// Sensor discovery and potentially blocking HID reads never run on the
/// main actor or the network queue. Scope the filter to a single desktop.
actor AmbientSampler {
    private let lidClosed: @Sendable () -> Bool
    private let open: @Sendable () -> (any AmbientDevice)?
    private var device: (any AmbientDevice)?
    private var session: UUID?
    private var filter = AmbientFilter()
    private var failures = 0
    private var hadSensor = false

    init(lidClosed: @escaping @Sendable () -> Bool = AmbientSampler.clamshell,
         open: @escaping @Sendable () -> (any AmbientDevice)? = { AmbientSensor() }) {
        self.lidClosed = lidClosed
        self.open = open
    }

    static func clamshell() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool == true
    }

    func close(session id: UUID) {
        guard session == id else { return }
        session = nil
        device = nil
        filter = AmbientFilter()
        hadSensor = false
        failures = 0
    }

    func poll(session id: UUID) -> SensorPoll {
        if let session, session != id { close(session: session) }
        session = id
        if lidClosed() {
            device = nil
            filter = AmbientFilter()
            return .init(hasSensor: hadSensor, sample: .lidClosed)
        }
        if device == nil { device = open() }
        let sample = device?.read().map { filter.accept($0) } ?? .unavailable
        if sample == .unavailable {
            failures += 1
            if failures >= 2 {
                device = nil
                filter = AmbientFilter()
                failures = 0
            }
        } else {
            failures = 0
            if sample.light != nil { hadSensor = true }
        }
        return .init(hasSensor: hadSensor, sample: sample)
    }
}
