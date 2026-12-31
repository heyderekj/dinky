import XCTest

/// The updater must refuse anything that isn't a Dinky signed by our team.
final class UpdateSignatureTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("update-signature-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: dir)
    }

    /// A tiny app that claims to be Dinky, ad-hoc signed the way anyone could.
    private func makeAdHocApp() throws -> URL {
        let app = dir.appendingPathComponent("Dinky.app")
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macOS.appendingPathComponent("Dinky"))
        let info: [String: Any] = ["CFBundleIdentifier": "com.dinky.app", "CFBundleExecutable": "Dinky", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", app.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        return app
    }

    func testRefusesAdHocAppWithOurIdentifier() throws {
        let app = try makeAdHocApp()
        XCTAssertTrue(UpdateSignature.isTrusted(app, requirement: #"identifier "com.dinky.app""#), "the fixture itself should be validly signed")
        XCTAssertFalse(UpdateSignature.isTrusted(app))
    }

    func testRefusesAppChangedAfterSigning() throws {
        let app = try makeAdHocApp()
        try Data("changed".utf8).write(to: app.appendingPathComponent("Contents/Info.plist"))
        XCTAssertFalse(UpdateSignature.isTrusted(app, requirement: #"identifier "com.dinky.app""#))
    }

    func testRefusesAppFromAnotherDeveloper() {
        let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        XCTAssertTrue(UpdateSignature.isTrusted(calculator, requirement: "anchor apple"))
        XCTAssertFalse(UpdateSignature.isTrusted(calculator))
    }

    func testRefusesMissingApp() {
        XCTAssertFalse(UpdateSignature.isTrusted(dir.appendingPathComponent("Nope.app")))
    }
}
