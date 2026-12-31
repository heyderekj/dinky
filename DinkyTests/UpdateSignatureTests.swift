import CryptoKit
import XCTest

/// The updater must refuse anything our update key didn't sign, and anything but the promised version.
final class UpdateSignatureTests: XCTestCase {

    private let key = Curve25519.Signing.PrivateKey()
    private let download = Data("a zip".utf8)

    private var publicKey: String { key.publicKey.rawRepresentation.base64EncodedString() }

    /// Same format as tools/update-key.swift writes.
    private func sign(_ data: Data, with key: Curve25519.Signing.PrivateKey) throws -> Data {
        Data((try key.signature(for: data).base64EncodedString() + "\n").utf8)
    }

    func testAcceptsADownloadSignedWithTheKey() throws {
        XCTAssertTrue(UpdateSignature.isValid(try sign(download, with: key), for: download, publicKey: publicKey))
    }

    func testRefusesAChangedDownload() throws {
        XCTAssertFalse(UpdateSignature.isValid(try sign(download, with: key), for: download + [0], publicKey: publicKey))
    }

    func testRefusesAnotherKeyAndJunk() throws {
        XCTAssertFalse(UpdateSignature.isValid(try sign(download, with: .init()), for: download, publicKey: publicKey))
        XCTAssertFalse(UpdateSignature.isValid(try sign(download, with: .init()), for: download))
        XCTAssertFalse(UpdateSignature.isValid(Data(), for: download, publicKey: publicKey))
        XCTAssertFalse(UpdateSignature.isValid(Data("Not Found".utf8), for: download, publicKey: publicKey))
    }

    func testTheShippedKeyIsUsable() throws {
        let raw = try XCTUnwrap(Data(base64Encoded: UpdateSignature.publicKey))
        XCTAssertNoThrow(try Curve25519.Signing.PublicKey(rawRepresentation: raw))
        XCTAssertEqual(raw.count, 32)
    }

    func testOnlyThePromisedAppAndVersion() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: app) }
        func write(_ identifier: String, _ version: String) throws {
            let info = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": version]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
        }
        XCTAssertFalse(UpdateSignature.isExpected(app, version: "9.0.0"))
        try write("com.dinky.app", "9.0.0")
        XCTAssertTrue(UpdateSignature.isExpected(app, version: "9.0.0"))
        XCTAssertFalse(UpdateSignature.isExpected(app, version: "9.0.1"))
        try write("com.example.app", "9.0.0")
        XCTAssertFalse(UpdateSignature.isExpected(app, version: "9.0.0"))
    }
}
