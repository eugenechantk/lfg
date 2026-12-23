import XCTest
@testable import LFGCore

final class PushTests: XCTestCase {

    // MARK: SC5 — notification → session routing

    func testParseNotificationExtractsSidAndKind() {
        let userInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["title": "Needs you", "body": "?"]],
            "sid": "abc-123",
            "kind": "needs-input",
        ]
        let note = PushNotification(userInfo: userInfo)
        XCTAssertEqual(note?.sid, "abc-123")
        XCTAssertEqual(note?.kind, .needsInput)
    }

    // Foreground backstop for a host that still runs a build without the
    // server-side filter: a push about a hidden directory shows no banner.
    func testNotificationForAHiddenDirectoryIsMuted() {
        let hidden = HiddenDirs(["/Users/e/.gbrain"])
        let inside = PushNotification(userInfo: [
            "sid": "s1", "session": ["id": "s1", "cwd": "/Users/e/.gbrain/run-7"],
        ])
        let outside = PushNotification(userInfo: [
            "sid": "s2", "session": ["id": "s2", "cwd": "/Users/e/dev/lfg"],
        ])
        let noSnapshot = PushNotification(userInfo: ["sid": "s3"])
        XCTAssertEqual(inside?.isMuted(by: hidden), true)
        XCTAssertEqual(outside?.isMuted(by: hidden), false)
        XCTAssertEqual(noSnapshot?.isMuted(by: hidden), false, "no cwd is never hidden")
        XCTAssertEqual(inside?.isMuted(by: HiddenDirs()), false)
    }

    func testParseNotificationToleratesUnknownKind() {
        let note = PushNotification(userInfo: ["sid": "s1", "kind": "weird"])
        XCTAssertEqual(note?.sid, "s1")
        XCTAssertNil(note?.kind)
    }

    func testParseNotificationRejectsMissingSid() {
        XCTAssertNil(PushNotification(userInfo: ["kind": "finished"]))
        XCTAssertNil(PushNotification(userInfo: ["sid": ""]))
    }

    func testParseNotificationExtractsEmbeddedSessionSnapshot() {
        let userInfo: [AnyHashable: Any] = [
            "sid": "abc-123",
            "kind": "finished",
            "session": [
                "id": "abc-123",
                "title": "Fix the bug",
                "project": "lfg",
                "cwd": "/Users/x/dev/lfg",
                "agent": "claude",
                "model": "sonnet",
                "status": "ok",
                "lastActivityAt": 1782700000000,
            ],
        ]
        let note = PushNotification(userInfo: userInfo)
        XCTAssertEqual(note?.session?.sessionId, "abc-123")
        XCTAssertEqual(note?.session?.title, "Fix the bug")
        XCTAssertEqual(note?.session?.cwd, "/Users/x/dev/lfg")
        XCTAssertEqual(note?.session?.model, "sonnet")
        XCTAssertEqual(note?.session?.lastActivityAt, 1782700000000)
    }

    func testParseNotificationWithoutSessionLeavesSnapshotNil() {
        let note = PushNotification(userInfo: ["sid": "s1", "kind": "finished"])
        XCTAssertNil(note?.session)
    }

    func testParseNotificationIgnoresMismatchedSessionId() {
        let note = PushNotification(userInfo: [
            "sid": "abc-123",
            "session": ["id": "different", "title": "X"],
        ])
        XCTAssertNil(note?.session)
    }

    // MARK: token formatting

    func testTokenHexEncoding() {
        let data = Data([0x00, 0x0f, 0xa1, 0xff])
        XCTAssertEqual(apnsTokenHex(data), "000fa1ff")
    }

    // MARK: SC6 — registration state machine

    func testRegistrationHappyPath() {
        var s: PushRegistrationState = .notDetermined
        s = reducePushRegistration(s, .permissionGranted)
        XCTAssertEqual(s, .authorizing)
        s = reducePushRegistration(s, .gotToken("tok"))
        XCTAssertEqual(s, .authorizing)
        s = reducePushRegistration(s, .serverAccepted(token: "tok"))
        XCTAssertEqual(s, .registered(token: "tok"))
        XCTAssertTrue(s.isActive)
    }

    func testRegistrationDenied() {
        let s = reducePushRegistration(.notDetermined, .permissionDenied)
        XCTAssertEqual(s, .denied)
        XCTAssertFalse(s.isActive)
    }

    func testServerFailureSurfacesReason() {
        var s: PushRegistrationState = .authorizing
        s = reducePushRegistration(s, .serverFailed(reason: "HTTP 500"))
        XCTAssertEqual(s, .failed(reason: "HTTP 500"))
        XCTAssertFalse(s.isActive)
    }

    func testDenialAfterRegistrationDeactivates() {
        var s: PushRegistrationState = .registered(token: "t")
        XCTAssertTrue(s.isActive)
        s = reducePushRegistration(s, .permissionDenied)
        XCTAssertEqual(s, .denied)
    }

    // MARK: APNs environment comes from the signing entitlement

    /// A provisioning profile as it sits in the bundle: binary CMS bytes around
    /// an XML plist.
    private func profile(aps: String?) -> Data {
        let entitlement = aps.map { "<key>aps-environment</key><string>\($0)</string>" } ?? ""
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>Entitlements</key><dict>\(entitlement)</dict></dict></plist>
        """
        return Data([0x30, 0x82, 0xff, 0x00]) + Data(xml.utf8) + Data([0xa0, 0x82, 0x01])
    }

    // The 2026-11-14 bug: a Release build signed for development is "production"
    // by #if DEBUG, but its token only works on the sandbox gateway.
    func testDevelopmentProfileIsSandboxEvenWhenTheBuildSaysProduction() {
        XCTAssertEqual(apnsEnvironment(provisioningProfile: profile(aps: "development"), fallback: "production"), "sandbox")
    }

    func testProductionProfileIsProduction() {
        XCTAssertEqual(apnsEnvironment(provisioningProfile: profile(aps: "production"), fallback: "sandbox"), "production")
    }

    func testNoProfileIsProduction() {
        // App Store and TestFlight builds ship without embedded.mobileprovision.
        XCTAssertEqual(apnsEnvironment(provisioningProfile: nil, fallback: "sandbox"), "production")
    }

    func testUnreadableProfileOrNoPushEntitlementFallsBack() {
        XCTAssertEqual(apnsEnvironment(provisioningProfile: Data([0x01, 0x02]), fallback: "sandbox"), "sandbox")
        XCTAssertEqual(apnsEnvironment(provisioningProfile: profile(aps: nil), fallback: "production"), "production")
    }
}
