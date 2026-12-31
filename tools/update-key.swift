// update-key.swift — Dinky's update key: signs a release so the in-app updater will install it.
//
//   swift tools/update-key.swift create      make the key and print the public half (once, ever)
//   swift tools/update-key.swift check       is the key on this Mac? (release.sh runs this first)
//   swift tools/update-key.swift sign FILE   write FILE.sig (release.sh does this)
//   swift tools/update-key.swift backup      copy the private key, to save somewhere safe
//   swift tools/update-key.swift restore     put the copied private key on this Mac
//
// The private key lives in the login keychain and is never printed. macOS asks before each use: choose
// Allow, not Always Allow. If the key is lost, installed copies can't update in-app. Keep a backup.

import AppKit
import CryptoKit
import Security

let app = "Dinky"
let source = "Dinky/Services/UpdateSignature.swift"
let item: [CFString: Any] = [
    kSecClass: kSecClassGenericPassword,
    kSecAttrService: "\(app) update key",
    kSecAttrAccount: "ed25519",
]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("✗ \(message)\n".utf8))
    exit(1)
}

func exists() -> Bool {
    SecItemCopyMatching(item as CFDictionary, nil) == errSecSuccess
}

func store(_ key: Curve25519.Signing.PrivateKey) {
    if exists() { fail("\(app)'s update key is already on this Mac. Replacing it would stop installed copies updating.") }
    // No trusted apps, so macOS asks every time something reads the key.
    var access: SecAccess?
    guard SecAccessCreate("\(app) update key" as CFString, [] as CFArray, &access) == errSecSuccess, let access else {
        fail("Couldn't set up keychain access.")
    }
    var new = item
    new[kSecAttrLabel] = "\(app) update key"
    new[kSecAttrAccess] = access
    new[kSecValueData] = Data(key.rawRepresentation.base64EncodedString().utf8)
    let status = SecItemAdd(new as CFDictionary, nil)
    if status != errSecSuccess { fail("Couldn't save the key (\(status)).") }
}

func load() -> Curve25519.Signing.PrivateKey {
    var query = item
    query[kSecReturnData] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess, let data = result as? Data, let raw = Data(base64Encoded: data),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    else { fail("Couldn't read \(app)'s update key (\(status)).") }
    return key
}

/// The public half that ships in the app.
func shippedPublicKey() -> String {
    guard let text = try? String(contentsOfFile: source, encoding: .utf8),
          let match = text.firstMatch(of: #/publicKey = "([^"]+)"/#)
    else { fail("Couldn't find the public key in \(source). Run this from the top of the repo.") }
    return String(match.1)
}

func publicHalf(_ key: Curve25519.Signing.PrivateKey) -> String {
    key.publicKey.rawRepresentation.base64EncodedString()
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "create":
    let key = Curve25519.Signing.PrivateKey()
    store(key)
    print(publicHalf(key))

case "check":
    if !exists() { fail("\(app)'s update key isn't on this Mac, so this release couldn't be signed. See tools/update-key.swift.") }

case "sign" where arguments.count == 2:
    let file = URL(fileURLWithPath: arguments[1])
    guard let data = try? Data(contentsOf: file) else { fail("Couldn't read \(file.path).") }
    let key = load()
    if publicHalf(key) != shippedPublicKey() { fail("This key doesn't match the one in \(source), so installed copies would refuse the update.") }
    guard let signature = try? key.signature(for: data), key.publicKey.isValidSignature(signature, for: data) else { fail("Couldn't sign \(file.path).") }
    do { try Data((signature.base64EncodedString() + "\n").utf8).write(to: URL(fileURLWithPath: file.path + ".sig")) }
    catch { fail("Couldn't write the signature: \(error.localizedDescription)") }
    print("→ Signed \(file.lastPathComponent)")

case "backup":
    let entry = NSPasteboardItem()
    entry.setString(load().rawRepresentation.base64EncodedString(), forType: .string)
    entry.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    NSPasteboard.general.prepareForNewContents(with: .currentHostOnly)
    NSPasteboard.general.writeObjects([entry])
    print("Copied. Save it as \"\(app) update key\", then copy something else.")

case "restore":
    guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
          let raw = Data(base64Encoded: text), let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    else { fail("Copy the private key first.") }
    if publicHalf(key) != shippedPublicKey() { fail("That isn't \(app)'s update key.") }
    store(key)
    print("\(app)'s update key is on this Mac.")

default:
    fail("Use create, check, sign FILE, backup or restore.")
}
