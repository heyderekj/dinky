// UpdateSignature.swift — decides whether a downloaded Dinky may replace this one.

import Foundation
import Security

enum UpdateSignature {

    /// Only an app signed by Testament Made's Apple team, with Dinky's identifier, may be installed.
    /// `release.sh` signs with this team and checks the build against the same rule. If the team ever
    /// changes, ship a release that accepts both teams first, or installed copies can't update in-app.
    static let requirement =
        #"identifier "com.dinky.app" and anchor apple generic and certificate leaf[subject.OU] = "B3U6BXA8KP""#

    /// The signature is intact (nothing changed since signing) and meets `requirement`.
    static func isTrusted(_ app: URL, requirement: String = requirement) -> Bool {
        var code: SecStaticCode?
        var rule: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule
        else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess
    }
}
