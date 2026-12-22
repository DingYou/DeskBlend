import Foundation
import Network
import IOKit
import SystemConfiguration

package enum LinkKind: String, Codable, Sendable, CaseIterable {
    case thunderbolt = "雷雳直连"
    case usb = "USB 直连"
    case ethernet = "以太网"
    case wifi = "Wi-Fi"
    case loopback = "本机回环"

    package var isDirect: Bool { self == .thunderbolt || self == .usb }
    package var rank: Int {
        switch self {
        case .thunderbolt: 0
        case .usb: 1
        case .ethernet: 2
        case .wifi: 3
        case .loopback: 4
        }
    }
    package var icon: String {
        switch self {
        case .thunderbolt: "bolt.fill"
        case .usb: "cable.connector"
        case .ethernet: "network"
        case .wifi: "wifi"
        case .loopback: "arrow.triangle.2.circlepath"
        }
    }
}

package enum LinkMode: String, CaseIterable, Sendable, Codable {
    case auto = "自动选择"
    case direct = "仅有线直连"
    case lan = "仅局域网"
    package func allows(_ kind: LinkKind) -> Bool {
        switch self {
        case .auto: true
        case .direct: kind.isDirect
        case .lan: kind == .wifi || kind == .ethernet
        }
    }
}

package struct Route: Equatable, Hashable, Sendable {
    package let kind: LinkKind
    package let name: String
    package init(kind: LinkKind, name: String) { self.kind = kind; self.name = name }
}

package struct LinkProbe: Sendable {
    package let direct: [String: LinkKind]
    package let addresses: [String: String]
    package init(direct: [String: LinkKind], addresses: [String: String]) {
        self.direct = direct
        self.addresses = addresses
    }

    /// A Thunderbolt bridge must consist solely of Thunderbolt IP ports.
    /// Never infer direct USB from an ethernet adapter's name or an en index.
    package static func identify(controllers: [String: [String]], bridges: [String: [String]],
                         macUSBHosts: Set<String> = []) -> [String: LinkKind] {
        var result: [String: LinkKind] = [:]
        for (name, drivers) in controllers where name.hasPrefix("en") {
            if drivers.contains(where: { $0.hasPrefix("AppleThunderboltIP") }) {
                result[name] = .thunderbolt
            } else if drivers.contains(where: { $0.hasPrefix("AppleUSBDeviceNCM") }) || macUSBHosts.contains(name) {
                result[name] = .usb
            }
        }
        for (name, members) in bridges where !members.isEmpty {
            if members.allSatisfy({ result[$0] == .thunderbolt }) { result[name] = .thunderbolt }
        }
        return result
    }

    package static func snapshot() -> Self {
        var controllers: [String: [String]] = [:]
        var macUSBHosts: Set<String> = []
        var iterator: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOEthernetInterface"), &iterator) == KERN_SUCCESS {
            defer { IOObjectRelease(iterator) }
            while true {
                var entry = IOIteratorNext(iterator)
                guard entry != 0 else { break }
                defer { IOObjectRelease(entry) }
                guard let name = IORegistryEntryCreateCFProperty(entry, "BSD Name" as CFString, nil, 0)?
                    .takeRetainedValue() as? String, name.hasPrefix("en") else { continue }
                for _ in 0..<7 {
                    var parent: io_registry_entry_t = 0
                    guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { break }
                    IOObjectRelease(entry)
                    entry = parent
                    if let driver = IOObjectCopyClass(entry)?.takeRetainedValue() as String? {
                        controllers[name, default: []].append(driver)
                    }
                    // A generic USB-NCM dongle is still ordinary Ethernet.
                    // Check the USB device ancestor of the host-side Mac port.
                    if IOObjectConformsTo(entry, "IOUSBHostDevice") != 0 {
                        func property(_ key: String) -> AnyObject? {
                            IORegistryEntryCreateCFProperty(entry, key as CFString, nil, 0)?.takeRetainedValue()
                        }
                        if (property("idVendor") as? NSNumber)?.intValue == 0x05ac,
                           (property("idProduct") as? NSNumber)?.intValue == 0x1905
                               || (property("USB Product Name") as? String) == "Mac" {
                            macUSBHosts.insert(name)
                        }
                        break
                    }
                }
            }
        }
        var bridges: [String: [String]] = [:]
        if let prefs = SCPreferencesCreate(nil, "DeskBlend" as CFString, nil),
           let virtual = SCPreferencesGetValue(prefs, "VirtualNetworkInterfaces" as CFString) as? [String: Any],
           let table = virtual["Bridge"] as? [String: [String: Any]] {
            for (name, config) in table { bridges[name] = config["Interfaces"] as? [String] }
        }
        var addresses: [String: String] = [:]
        var first: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&first) == 0, let head = first {
            defer { freeifaddrs(head) }
            var ptr: UnsafeMutablePointer<ifaddrs>? = head
            while let info = ptr?.pointee {
                ptr = info.ifa_next
                guard let addr = info.ifa_addr, [AF_INET, AF_INET6].contains(Int32(addr.pointee.sa_family)) else { continue }
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let host = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
                    addresses[host.components(separatedBy: "%")[0]] = String(cString: info.ifa_name)
                }
            }
        }
        return Self(direct: identify(controllers: controllers, bridges: bridges, macUSBHosts: macUSBHosts), addresses: addresses)
    }

    package func route(_ interface: NWInterface) -> Route? {
        let name = interface.name
        if let kind = direct[name] { return Route(kind: kind, name: name) }
        switch interface.type {
        case .wifi where !name.hasPrefix("awdl") && !name.hasPrefix("llw"):
            return Route(kind: .wifi, name: name)
        case .wiredEthernet where name.hasPrefix("en"):
            return Route(kind: .ethernet, name: name)
        case .loopback: return Route(kind: .loopback, name: name)
        default: return nil
        }
    }

    /// Check the actual socket, not the advertisement. An accepted connection
    /// has no requiredInterface, so bind it back to its local socket address.
    package func resolve(_ path: NWPath, required: NWInterface?) -> Route? {
        guard path.status == .satisfied else { return nil }
        var local: String?
        if case .hostPort(let address, _) = path.localEndpoint {
            switch address {
            case .ipv4(let ip): local = ip.interface?.name
            case .ipv6(let ip): local = ip.interface?.name
            case .name(_, let interface): local = interface?.name
            @unknown default: break
            }
            if local == nil { local = addresses[String(describing: address).components(separatedBy: "%")[0]] }
        }
        if let required {
            guard local == required.name || (local == nil && path.availableInterfaces.contains(required)) else { return nil }
            return route(required)
        }
        if let local {
            if let kind = direct[local] { return .init(kind: kind, name: local) }
            if local == "lo0" { return .init(kind: .loopback, name: local) }
            if let interface = path.availableInterfaces.first(where: { $0.name == local }) { return route(interface) }
            if local.hasPrefix("en"), path.usesInterfaceType(.wifi) { return .init(kind: .wifi, name: local) }
            if local.hasPrefix("en"), path.usesInterfaceType(.wiredEthernet) { return .init(kind: .ethernet, name: local) }
            return nil
        }
        let candidates = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
        return candidates.count == 1 ? route(candidates[0]) : nil
    }
}
