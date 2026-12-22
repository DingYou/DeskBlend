import CoreGraphics
@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import DeskBlend

@Suite struct ProbeTests {
    @Test func controlGuidanceUsesThePrivacyPaneForEachSystem() {
        #expect(ControlAccess.deviceControl.detail.contains("设备控制和数据访问"))
        #expect(ControlAccess.allApplications.detail.contains("系统与App保护覆盖"))
        #expect(ControlAccess.allApplications.detail.contains("控制整台Mac和所有App"))
    }

    @Test func earlierSystemsUseDeviceControlWithoutTargetOptions() {
        for prompt in [false, true] {
            let options = ControlAccess.deviceControl.options(prompt: prompt)
            #expect(options.count == 1)
            #expect(options[kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String] as? Bool == prompt)
        }
    }

    @Test func runtimeSelectsTheStrongestAvailableAccessibilityCheck() {
        let policy = ControlAccess.current
        for prompt in [false, true] {
            let options = policy.options(prompt: prompt)
            #expect(options[kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String] as? Bool == prompt)
            if #available(macOS 27.3, *) {
                #expect(policy == .allApplications)
                #expect(options.count == 2)
                let target = options[kAXTrustedCheckOptionTargetBundleIdentifier as String] as? String
                #expect(target == kAXTrustedCheckTargetAllApplications as String)
            } else {
                #expect(policy == .deviceControl)
                #expect(options.count == 1)
            }
        }
    }

    @Test func staleInputGrantsOnlyListChecksThatHaveNotTakenEffect() {
        var p = Permissions(listen: false, post: false, targets: true, secure: false)
        #expect(p.missing == ["输入监听", "事件投递"])
        #expect(!p.ready)
        p.listen = true
        #expect(p.missing == ["事件投递"])
        p.post = true
        #expect(p.missing.isEmpty)
        #expect(p.ready)
        p.secure = true
        #expect(p.missing.isEmpty)
        #expect(!p.ready)
        p.secure = false
        p.targets = false
        #expect(p.missing == [ControlAccess.current.rawValue])
        #expect(!p.ready)
    }

    @Test func needsEveryPermission() {
        var p = Permissions(listen: true, post: true, targets: true, secure: false)
        #expect(p.ready)
        p.targets = false
        #expect(!p.ready)
        p.targets = true
        p.secure = true
        #expect(!p.ready)
    }

    @Test func probeClosesAndCanRestart() {
        var p = GestureProbe()
        p.start(now: 7)
        #expect(p.isActive)
        p.advance(now: 28, allowed: true)
        #expect(!p.isActive)
        p.start(now: 30)
        p.advance(now: 31, allowed: false)
        #expect(!p.isActive)
        p.start(now: 33)
        p.record(.init(type: 30, subtype: 23, phase: 1, fields: [123: 1]))
        p.record(.init(type: 30, subtype: 23, phase: 8, fields: [123: 1]))
        #expect(p.latest == .spaces)
        #expect(p.cancelled == 1)
        p.stop()
        #expect(!p.isActive)
        p.start(now: 42)
        #expect(p.cancelled == 0)
    }

    @Test(arguments: [1, 2, 3]) func dockPayload(axis: Int) throws {
        #expect(GestureAdapter.available)
        for phase: UInt8 in [1, 2, 4, 8] {
            let g = GestureFrame(type: 30, subtype: 23, phase: phase,
                                 fields: [123: Double(axis), 124: -0.375, 129: -2.5, 130: 0.5, 136: 1])
            let event = try #require(GestureAdapter.rebuild(g, at: CGPoint(x: 60, y: -5)))
            let read = try #require(GestureAdapter.capture(event))
            #expect(read.phase == phase)
            #expect(read.type == 30)
            #expect(read.fields[124] == -0.375)
            #expect(read.hid?.kind == 23)
            #expect(read.hid?.phase == phase)
            #expect(read.hid?.values[1] == Double(axis))
            let direction = axis == 1 ? 1.0 : -1.0
            #expect(read.hid?.values[2] == -0.375 * direction)
            if phase == 4 {
                #expect(read.hid?.children.first?.kind == 9)
                #expect(read.hid?.children.first?.values[0] == -2.5 * direction)
                #expect(read.hid?.children.first?.values[1] == 0.5 * direction)
            }
        }
    }

    @Test func preserveAttachedDockDirectionAndAvoidReversingTwice() throws {
        var frame = GestureFrame(type: 30, subtype: 23, phase: 2, fields: [123: 3, 124: 0.5])
        #expect(frame.fallbackHID?.values[2] == 0.5)
        frame.fields[136] = 1
        #expect(frame.fallbackHID?.values[2] == -0.5)
        frame.hid = .init(kind: 23, phase: 2, values: [0, 3, 0.375, 0, 0, 3])
        let output = try #require(GestureAdapter.rebuild(frame, at: .zero))
        let sent = try #require(GestureAdapter.capture(output))
        #expect(sent.hid?.values[2] == 0.375)
        #expect(sent.fields[124] == 0.5)
    }

    @Test func gestureClasses() throws {
        let samples: [(GestureFrame, GestureKind)] = [
            (.init(type: 29, subtype: 8, phase: 2, fields: [113: -0.25]), .magnify),
            (.init(type: 29, subtype: 5, phase: 2, fields: [114: 7.25]), .rotate),
            (.init(type: 29, subtype: 22, phase: 0), .smartZoom),
            (.init(type: 31, subtype: 27, phase: 2, fields: [124: 0.25]), .edge),
            (.init(type: 29, subtype: 32, phase: 2, fields: [143: 2, 147: 0.5, 148: 0.75]), .pressure),
            (.init(type: 29, subtype: 16, phase: 4, fields: [115: 1]), .navigation)
        ]
        for (sample, expected) in samples {
            let event = try #require(GestureAdapter.rebuild(sample, at: .zero))
            let frame = try #require(GestureAdapter.capture(event))
            #expect(frame.kind == expected)
            #expect(frame.phase == sample.phase)
            for (key, value) in sample.fields {
                #expect(frame.fields[key] == value)
            }
        }
    }

    @Test func rejectsForeignFieldsAndInvalidNumbers() {
        #expect(!GestureFrame(type: 10, subtype: 23, phase: 1).valid)
        #expect(!GestureFrame(type: 29, subtype: 3, phase: 0).valid)
        #expect(!GestureFrame(type: 30, subtype: 23, phase: 1, fields: [123: 1, 40: 1]).valid)
        #expect(!GestureFrame(type: 30, subtype: 23, phase: 1, fields: [123: 1, 124: .nan]).valid)
        #expect(!GestureFrame(type: 29, subtype: 8, phase: 1, fields: [113: .infinity]).valid)
    }
}
