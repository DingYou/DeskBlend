// EDID chromaticity decoding adapted from SaintD1smas/TrueTone (d28cb18), MIT.
// Copyright (c) 2026 Dmitry (SaintD1smas). See Resources/TrueTone-LICENSE.txt.
import AppKit
import IOKit
import IOKit.graphics

struct PanelID: Equatable, Sendable {
    let vendor: UInt32
    let product: UInt32
    let serial: UInt32

    static func hardware(_ display: CGDirectDisplayID) -> Self {
        .init(vendor: CGDisplayVendorNumber(display), product: CGDisplayModelNumber(display),
              serial: CGDisplaySerialNumber(display))
    }
}

struct ColorScreen: Equatable, Identifiable, Sendable {
    let id: String
    let displayID: CGDirectDisplayID
    let hardware: PanelID
    let name: String
    let rotation: Int
    let extendedRange: Bool
    var vertical: Bool { rotation % 180 != 0 }
    var label: String { name + (vertical ? " · 竖屏" : " · 横屏") }
    var isDellP2422HE: Bool {
        guard hardware.vendor == 0x10ac else { return false }
        return name.uppercased().components(separatedBy: CharacterSet.alphanumerics.inverted).contains("P2422HE")
    }

    private static func uuid(_ display: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    /// Recheck at the I/O boundary. Quartz can recycle a numeric ID on hotplug.
    var isCurrent: Bool {
        displayID != kCGNullDirectDisplay && CGDisplayIsActive(displayID) != 0 &&
        CGDisplayIsBuiltin(displayID) == 0 && CGDisplayIsInMirrorSet(displayID) == 0 &&
        CGDisplayIsAsleep(displayID) == 0 && Self.uuid(displayID) == id && .hardware(displayID) == hardware
    }

    @MainActor static func current() -> [ColorScreen] {
        let candidates: [ColorScreen] = NSScreen.screens.compactMap { screen in
            guard let display = screen.cgDirectDisplayID, let key = uuid(display),
                  CGDisplayIsBuiltin(display) == 0, CGDisplayScreenSize(display).width > 0 else { return nil }
            let hardware = PanelID.hardware(display)
            // Exclude generic/unknown device identifiers and mirror sets.
            guard (1...0x7fff).contains(hardware.vendor), hardware.product != 0 else { return nil }
            let panel = ColorScreen(id: key, displayID: display, hardware: hardware, name: screen.localizedName,
                                    rotation: Int(CGDisplayRotation(display).rounded()) % 360,
                                    extendedRange: screen.maximumExtendedDynamicRangeColorComponentValue > 1 ||
                                        screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1)
            return panel.isCurrent ? panel : nil
        }
        // Never transfer one panel's calibration to another with the same UUID.
        let groups = Dictionary(grouping: candidates, by: \.id)
        return candidates.filter { groups[$0.id]?.count == 1 }
    }
}

struct PanelEDID: Sendable {
    let hardware: PanelID
    let profile: PanelProfile

    init?(_ data: Data) {
        let e = [UInt8](data.prefix(128))
        guard e.count == 128, e.prefix(8).elementsEqual([0, 255, 255, 255, 255, 255, 255, 0]),
              e[18] == 1, e.reduce(0, &+) == 0 else { return nil }
        hardware = .init(vendor: UInt32(e[8]) << 8 | UInt32(e[9]),
                         product: UInt32(e[10]) | UInt32(e[11]) << 8,
                         serial: e[12...15].reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        func coord(_ high: Int, _ low: Int, _ shift: Int) -> Double {
            Double((Int(e[high]) << 2) | ((Int(e[low]) >> shift) & 3)) / 1024
        }
        guard let result = PanelProfile(
            rx: coord(27, 25, 6), ry: coord(28, 25, 4),
            gx: coord(29, 25, 2), gy: coord(30, 25, 0),
            bx: coord(31, 26, 6), by: coord(32, 26, 4),
            wx: coord(33, 26, 2), wy: coord(34, 26, 0)) else { return nil }
        profile = result
    }

    static func match(_ hardware: PanelID, in panels: [Self], attached: [PanelID] = []) -> PanelProfile? {
        func compatible(_ other: PanelID) -> Bool {
            other.vendor == hardware.vendor && other.product == hardware.product &&
                (hardware.serial == 0 || other.serial == hardware.serial)
        }
        // The registry may expose just one of two identical Dell displays.
        guard attached.filter(compatible).count <= 1 else { return nil }
        let matches = panels.filter { compatible($0.hardware) }
        return matches.count == 1 ? matches[0].profile : nil
    }

    /// Public IOKit paths vary between framebuffer and Apple Silicon drivers.
    /// This runs once per configuration, outside the input/UI thread.
    static func inventory() -> [Self] {
        var blocks = Set<Data>()
        for kind in ["IODisplayConnect", "IOMobileFramebuffer", "DCPAVServiceProxy", "IOFramebuffer"] {
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kind), &iterator) == KERN_SUCCESS
            else { continue }
            defer { IOObjectRelease(iterator) }
            while true {
                let service = IOIteratorNext(iterator)
                guard service != IO_OBJECT_NULL else { break }
                defer { IOObjectRelease(service) }
                if kind == "IODisplayConnect",
                   let info = IODisplayCreateInfoDictionary(service, 0)?.takeRetainedValue() as? [String: Any],
                   let data = info[kIODisplayEDIDKey] as? Data { blocks.insert(data) }
                for key in [kIODisplayEDIDKey, "EDID"] {
                    if let data = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? Data { blocks.insert(data) }
                }
            }
        }
        return blocks.compactMap(PanelEDID.init)
    }
}
