import XCTest

/// Host certificates and approvals by several people (0.8) without the interface.
final class HostCaRulesTests: XCTestCase {
    private let now: Int64 = 1_800_000_000_000
    private let day: Int64 = 86_400_000
    private let hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJ8g0fY0b8Zc6v3n1m2k4j5h6g7f8d9s0aPQRSTUVWXY root@web-1"

    func testCertificatesSayWhenToRenew() {
        func state(_ before: Int64, revoked: Bool = false) -> HostCert.State { HostCert(serial: 7, validBefore: before, revoked: revoked).state(now) }
        XCTAssertEqual(state(now + 200 * day), .valid)
        XCTAssertEqual(state(now + 10 * day), .soon)
        XCTAssertEqual(state(now), .expired)
        XCTAssertEqual(state(now + 200 * day, revoked: true), .revoked)
    }

    func testSigningAsksWhatTheFormSays() {
        let b = HostCaRules.signBody(.install, address: "Web-1.example.com", names: "web-1 WEB-1.example.com, 10.0.0.5,web-1", days: 365, key: "ignored")
        XCTAssertEqual(b["principals"] as? [String], ["web-1", "10.0.0.5"])
        XCTAssertEqual(b["install"] as? Bool, true)
        XCTAssertEqual(b["days"] as? Int, 365)
        XCTAssertNil(b["public_key"])
        let k = HostCaRules.signBody(.key, address: "h", names: "", days: 90, key: " \(hostKey)\n")
        XCTAssertEqual(k["public_key"] as? String, hostKey)
        XCTAssertEqual(k["install"] as? Bool, false)
        XCTAssertTrue(HostCaRules.hostKeyOk(hostKey))
        XCTAssertFalse(HostCaRules.hostKeyOk("nope"))
        XCTAssertFalse(HostCaRules.hostKeyOk("sk-" + hostKey))
        XCTAssertEqual(HostCaRules.overlapHours("2160"), 2160)
        XCTAssertNil(HostCaRules.overlapHours("2161"))
    }

    func testTheServersAnswers() {
        let ca = HostCaRules.authority(#"{"ca":{"algorithm":"ssh-ed25519","fingerprint":"SHA256:ca","created_at":3},"previous":[{"status":"retiring","fingerprint":"SHA256:old","retire_at":8},{"status":"retired","fingerprint":"x"}],"known_hosts":["@cert-authority * ssh-ed25519 AAAA"],"certificates":2,"can_manage":true}"#)
        XCTAssertTrue(ca.exists && ca.canManage)
        XCTAssertEqual(ca.createdAt, 3)
        XCTAssertEqual(ca.previous, [HostCa.Previous(fingerprint: "SHA256:old", until: 8)])
        XCTAssertEqual(ca.knownHosts.count, 1)
        XCTAssertEqual(ca.certificates, 2)
        XCTAssertFalse(HostCaRules.authority(#"{"ca":null,"can_manage":true}"#).exists)

        let none = HostCaRules.ofHost(#"{"available":true,"can_sign":false,"certificate":null}"#)
        XCTAssertEqual(none, HostCertInfo(available: true, canSign: false, certificate: nil))
        let cert = #"{"serial":9,"host_id":"h1","principals":["h"],"key_fingerprint":"SHA256:k","valid_before":5,"created_at":1,"revoked_at":null}"#
        XCTAssertEqual(HostCaRules.certificates("[\(cert)]"), [HostCert(serial: 9, hostId: "h1", principals: ["h"], keyFingerprint: "SHA256:k", validBefore: 5, createdAt: 1)])
        let s = HostCaRules.signed(##"{"certificate":\##(cert),"script":"#!/bin/sh","installed":false,"install_error":"sudo: a password is required"}"##)
        XCTAssertEqual(s.installError, "sudo: a password is required")
        XCTAssertFalse(s.installed)
        XCTAssertEqual(s.certificate.serial, 9)
    }

    func testPathsOfTheTeamOrYours() {
        XCTAssertEqual(HostCaRules.path(nil), "/api/v1/me/ca/host")
        XCTAssertEqual(HostCaRules.path("t1"), "/api/v1/teams/t1/ca/host")
        XCTAssertEqual(HostCaRules.disablePath("t1", confirm: "Ops & co"), "/api/v1/teams/t1/ca/host?confirm=Ops%20%26%20co")
        XCTAssertEqual(HostCaRules.hostPath("h1"), "/api/v1/hosts/h1/host-certificate")
    }

    func testSeveralPeopleApprove() {
        let json: [String: Any] = ["type": "access_request", "event": "updated",
                                   "request": ["id": "r1", "requester_id": "me", "status": "pending", "approvals_needed": 2,
                                               "approvals": [["user_id": "u2", "name": "Ana", "minutes": 30]]] as [String: Any]]
        let ev = AccessRules.event(json)!
        XCTAssertEqual(ev.request.approvalsNeeded, 2)
        XCTAssertEqual(ev.request.approvalsGiven, 1)
        XCTAssertEqual(AccessRules.notice(me: "me", event: ev.event, request: ev.request), .updated)
        XCTAssertNil(AccessRules.notice(me: "other", event: ev.event, request: ev.request))
        // A server from before says nothing about it: one is enough.
        let old = AccessRules.event(["type": "access_request", "event": "created", "request": ["id": "r2"]])!
        XCTAssertEqual(old.request.approvalsNeeded, 1)

        XCTAssertNil(HostCaRules.neededProblem("2", chosen: 0))
        XCTAssertNil(HostCaRules.neededProblem("2", chosen: 2))
        XCTAssertEqual(HostCaRules.neededProblem("3", chosen: 2), .fewApprovers)
        XCTAssertEqual(HostCaRules.neededProblem("11", chosen: 0), .number)
        XCTAssertEqual(HostCaRules.neededProblem("", chosen: 0), .number)
    }

    func testFeaturesOfTheServer() {
        XCTAssertEqual(HostCaRules.extras(["teams_security": ["roles_v2": true, "host_ca": true, "multi_approval": false, "policies": [String: Any]()] as [String: Any]]),
                       ["roles_v2", "host_ca"])
        XCTAssertEqual(HostCaRules.extras(nil), [])
    }
}
