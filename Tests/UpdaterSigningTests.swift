import Foundation
import Security

struct UpdaterSigningTests {
    private static var failures = 0
    private static var checks = 0

    static func run() -> Bool {
        testRepositoryURL()
        testSignaturePolicy()
        print("UpdaterSigning: \(checks - failures)/\(checks) checks passed")
        return failures == 0
    }

    private static func testRepositoryURL() {
        check(Updater.releaseAPIURL(repository: "ShumaoHou/stats").absoluteString ==
              "https://api.github.com/repos/ShumaoHou/stats/releases/latest",
              "Updater must target the fork's GitHub latest release")
    }

    private static func testSignaturePolicy() {
        // kSecCodeSignatureAdhoc from Security/CSCommon.h.
        let adhoc: UInt32 = 0x0002
        let unsigned: UInt32 = 0x00020002
        check(Updater.signatureValidationError(currentTeam: nil, currentFlags: adhoc,
                                               dmgTeam: nil, dmgFlags: adhoc) == nil,
              "Two valid ad-hoc signatures must be accepted")
        check(Updater.signatureValidationError(currentTeam: "TEAM", currentFlags: 0,
                                               dmgTeam: "TEAM", dmgFlags: 0) == nil,
              "Matching normal signing teams must remain accepted")
        check(Updater.signatureValidationError(currentTeam: "TEAM-A", currentFlags: 0,
                                               dmgTeam: "TEAM-B", dmgFlags: 0) != nil,
              "Different normal signing teams must be rejected")
        check(Updater.signatureValidationError(currentTeam: nil, currentFlags: unsigned,
                                               dmgTeam: nil, dmgFlags: unsigned) != nil,
              "Unsigned code must not be mistaken for ad-hoc code")
        check(Updater.signatureValidationError(currentTeam: nil, currentFlags: adhoc,
                                               dmgTeam: "TEAM", dmgFlags: 0) != nil,
              "An ad-hoc current app must not accept a normally signed DMG without a matching team")
        check(Updater.signatureValidationError(currentTeam: "TEAM", currentFlags: 0,
                                               dmgTeam: nil, dmgFlags: adhoc) != nil,
              "A normally signed current app must not accept an ad-hoc DMG")
    }

    private static func check(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }
}
