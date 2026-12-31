import Foundation

// CI has the signing identity, while the build machine only needs its public
// fingerprint. Replace just the reserved __dblogin plist before signing the
// installer and outer app. Never load or execute code from the input archive.
let args = CommandLine.arguments
guard args.count == 8, let offset = Int(args[2]), let size = Int(args[3]),
      offset > 0, (1...32 << 20).contains(size) else { throw CocoaError(.fileReadCorruptFile) }
let helper = URL(fileURLWithPath: args[1])
let file = try FileHandle(forUpdating: helper)
defer { try? file.close() }
try file.seek(toOffset: UInt64(offset))
guard let original = try file.read(upToCount: size), original.count == size,
      var fields = try PropertyListSerialization.propertyList(from: original, format: nil) as? [String: Any],
      fields["daemonPin"] is String, fields["agentPin"] is String,
      fields["service"] is Data, fields["agent"] is Data, fields["metadata"] is Data, fields["seal"] is Data else {
    throw CocoaError(.fileReadCorruptFile)
}
let contents = URL(fileURLWithPath: args[6]).appendingPathComponent("Contents")
fields["service"] = try Data(contentsOf: URL(fileURLWithPath: args[4]))
fields["daemonPin"] = args[5]
fields["agent"] = try Data(contentsOf: contents.appendingPathComponent("MacOS/DeskBlendLogin"))
fields["metadata"] = try Data(contentsOf: contents.appendingPathComponent("Info.plist"))
fields["seal"] = try Data(contentsOf: contents.appendingPathComponent("_CodeSignature/CodeResources"))
fields["agentPin"] = args[7]
var payload = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
guard payload.count <= size else { throw CocoaError(.fileWriteOutOfSpace) }
payload.append(Data(repeating: 0x20, count: size - payload.count))
try file.seek(toOffset: UInt64(offset))
try file.write(contentsOf: payload)
try file.seek(toOffset: UInt64(offset))
guard try file.read(upToCount: size) == payload else { throw CocoaError(.fileWriteUnknown) }
