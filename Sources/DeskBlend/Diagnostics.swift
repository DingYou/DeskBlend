import AppKit
import Foundation

enum Diagnostics {
    /// Safe even before consent. No TCC prompts, event taps, network sockets,
    /// event posting, device identity or saved pairing data are involved.
    @MainActor static func run() -> Bool {
        print("DeskBlend  \(ProcessInfo.processInfo.operatingSystemVersionString)")
        if Bundle.main.object(forInfoDictionaryKey: "DeskBlendPersonal") as? Bool == true {
            do {
                try PersonalAdministration.verifyEmbedded()
                print("Embedded login helper and running app identities OK")
            } catch {
                print("Embedded login component check failed")
                return false
            }
        }
        let p = Permissions.current()
        print("Input monitoring \(p.listen) · post \(p.post) · \(ControlAccess.current.rawValue) \(p.targets) · secure \(p.secure)")
        let links = LinkProbe.snapshot()
        for (name, kind) in links.direct.sorted(by: { $0.key < $1.key }) {
            print("\(name)  \(kind.rawValue)  \(links.addresses.values.contains(name) ? "IP" : "—")")
        }
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        for id in ids.prefix(Int(count)) {
            print("Display  \(CGDisplayBounds(id))  \(CGDisplayRotation(id))°")
        }
        let test = GestureFrame(type: 30, subtype: 23, phase: 2, fields: [123: 2, 124: -0.5])
        guard let event = GestureAdapter.rebuild(test, at: .zero),
              let data = event.data, let restored = CGEvent(withDataAllocator: nil, data: data),
              let frame = GestureAdapter.capture(restored),
              frame.fields[124] == -0.5, frame.hid?.kind == 23,
              frame.hid?.phase == 2, frame.hid?.values[2] == 0.5 else {
            print("HID round trip failed")
            return false
        }
        print("Dock HID round trip OK · no events posted")
        return count > 0
    }
}
