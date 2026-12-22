// Explicit, one-time setup for personal builds. Never run during packaging.
import Foundation
import Security

let label = "DeskBlend Local Code Signing"
let path = NSHomeDirectory() + "/Library/Keychains/login.keychain-db"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func check(_ code: OSStatus, _ operation: String) {
    if code != errSecSuccess { fail("\(operation)失败（\(code)）。") }
}

guard CommandLine.arguments.dropFirst() == ["--create"], getuid() != 0, getuid() == geteuid() else {
    fail("仅由当前用户按需执行 swift Scripts/LocalSigning.swift --create")
}
var keychain: SecKeychain?
check(SecKeychainOpen(path, &keychain), "打开登录钥匙串")
guard let login = keychain else { fail("未找到登录钥匙串。") }
let query: [String: Any] = [kSecClass as String: kSecClassCertificate, kSecAttrLabel as String: label,
                            kSecMatchSearchList as String: [login], kSecReturnRef as String: true]
let existing = SecItemCopyMatching(query as CFDictionary, nil)
if existing == errSecSuccess {
    print("登录钥匙串中已有同名证书，未创建或替换任何项目。")
    exit(0)
}
guard existing == errSecItemNotFound else { fail("无法确认是否已有证书（\(existing)）。") }

// Limit the leaf to code signing. No CA capability or trust-settings changes.
let config = """
[req]
prompt = no
distinguished_name = subject
x509_extensions = signing
[subject]
CN = \(label)
[signing]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash

"""
let generator = Process()
generator.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
generator.arguments = ["req", "-new", "-x509", "-batch", "-newkey", "rsa:3072", "-sha256", "-days", "3650",
                       "-config", "/dev/stdin", "-nodes", "-keyout", "/dev/stdout", "-out", "/dev/stdout"]
let input = Pipe(), output = Pipe()
generator.standardInput = input
generator.standardOutput = output
generator.standardError = FileHandle.nullDevice
try generator.run()
try input.fileHandleForWriting.write(contentsOf: Data(config.utf8))
try input.fileHandleForWriting.close()
// The private key goes directly from an anonymous pipe to the login keychain.
var pem = output.fileHandleForReading.readDataToEndOfFile()
generator.waitUntilExit()
guard generator.terminationStatus == 0, !pem.isEmpty else { fail("无法生成签名身份。") }
var signer: SecTrustedApplication?
check(SecTrustedApplicationCreateFromPath("/usr/bin/codesign", &signer), "定位系统签名工具")
guard let signer else { fail("未找到系统签名工具。") }
var access: SecAccess?
check(SecAccessCreate(label as CFString, [signer] as CFArray, &access), "创建密钥访问限制")
guard let access else { fail("无法限制密钥访问。") }
let usage = [kSecAttrCanSign] as CFArray
let attributes = [kSecAttrIsPermanent, kSecAttrIsSensitive] as CFArray
var parameters = SecItemImportExportKeyParameters()
parameters.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
parameters.flags = .importOnlyOne
parameters.accessRef = .passUnretained(access)
parameters.keyUsage = .passUnretained(usage)
parameters.keyAttributes = .passUnretained(attributes)
var format = SecExternalFormat.formatPEMSequence
var type = SecExternalItemType.itemTypeAggregate
var result: CFArray?
let status = withExtendedLifetime((usage, attributes, access)) {
    SecItemImport(pem as CFData, nil, &format, &type, [], &parameters, login, &result)
}
pem.resetBytes(in: 0..<pem.count)
check(status, "保存签名身份")
guard let entries = result as? [AnyObject],
      let key = entries.first(where: { CFGetTypeID($0) == SecKeyGetTypeID() }),
      let facts = SecKeyCopyAttributes(key as! SecKey) as? [String: Any],
      facts[kSecAttrIsExtractable as String] as? Bool == false,
      facts[kSecAttrCanSign as String] as? Bool == true,
      SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess else {
    fail("请在登录钥匙串中检查 DeskBlend 证书和私钥，验证未通过。")
}
print("已创建 \(label)。私钥仅用于签名且不可导出，未修改系统信任设置。")
