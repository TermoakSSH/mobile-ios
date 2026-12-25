import XCTest

/// Cloud integrations (Termoak/Model/CloudRules.swift): what the form
/// accepts and sends, and what the server answers.
final class CloudRulesTests: XCTestCase {
    private let saved = CloudIntegration(
        id: "i1", vaultId: "v1", provider: "proxmox", name: "Rack", endpoint: "https://pve.lan:8006", tagPrefix: "pve", hint: "9999",
        networkId: "n1", tlsFingerprint: "ab12", autoSyncMinutes: 60)

    func testProxmoxAddress() {
        XCTAssertEqual(CloudRules.proxmoxUrl(" pve.lan "), "https://pve.lan:8006")
        XCTAssertEqual(CloudRules.proxmoxUrl("https://PVE.lan:443/"), "https://pve.lan:443")
        XCTAssertEqual(CloudRules.proxmoxUrl("10.0.0.5:8006"), "https://10.0.0.5:8006")
        XCTAssertEqual(CloudRules.proxmoxUrl("https://[fd00::1]"), "https://[fd00::1]:8006")
        for bad in ["", "http://pve.lan", "https://user:pw@pve.lan", "https://", "a b"] { XCTAssertNil(CloudRules.proxmoxUrl(bad), bad) }
    }

    func testProblems() {
        XCTAssertEqual(CloudRules.problem(CloudForm(name: "a"), creating: true), .required)
        XCTAssertNil(CloudRules.problem(CloudForm(name: "a"), creating: false))
        XCTAssertEqual(CloudRules.problem(CloudForm(name: " ", token: "t"), creating: true), .required)
        XCTAssertEqual(CloudRules.problem(CloudForm(provider: "proxmox", name: "a", token: "t"), creating: true), .endpoint)
        XCTAssertNil(CloudRules.problem(CloudForm(provider: "proxmox", name: "a", token: "t", endpoint: "pve"), creating: true))
    }

    func testBodies() {
        let new = CloudForm(vaultId: "v1", name: " Prod ", token: " tok ", endpoint: "ignored", defaultUser: "")
        XCTAssertEqual(CloudRules.json(CloudRules.body(new, current: nil)),
                       #"{"auto_sync_minutes":0,"default_user":"root","name":"Prod","provider":"hetzner","token":"tok","vault_id":"v1"}"#)
        // Only what changed, and nothing when nothing did.
        XCTAssertTrue(CloudRules.body(CloudForm(saved), current: saved).isEmpty)
        var form = CloudForm(saved)
        form.name = "Rack 2"
        form.tagPrefix = ""
        let renamed = CloudRules.body(form, current: saved)
        XCTAssertEqual(CloudRules.json(renamed), #"{"name":"Rack 2","tag_prefix":""}"#)
        XCTAssertFalse(CloudRules.reconnects(renamed))
        // Another server forgets the certificate of the old one; leaving the network sends null.
        form = CloudForm(saved)
        form.endpoint = "pve2.lan"
        form.networkId = nil
        form.token = "new"
        let moved = CloudRules.body(form, current: saved)
        XCTAssertEqual(moved["endpoint"] as? String, "https://pve2.lan:8006")
        XCTAssertEqual(moved["tls_fingerprint"] as? String, "")
        XCTAssertTrue(moved["network_id"] is NSNull)
        XCTAssertEqual(moved["token"] as? String, "new")
        XCTAssertTrue(CloudRules.reconnects(moved))
    }

    func testCertificateAndOptions() {
        XCTAssertEqual(CloudRules.fingerprintText("ab120f"), "AB:12:0F")
        XCTAssertEqual(CloudRules.untrustedFingerprint(code: "cloud_tls_untrusted", details: #"{"fingerprint":"ab12"}"#), "ab12")
        XCTAssertNil(CloudRules.untrustedFingerprint(code: "cloud_unauthorized", details: #"{"fingerprint":"ab12"}"#))
        XCTAssertEqual(CloudRules.syncOptions(15), [0, 15, 60, 360, 1440])
        XCTAssertEqual(CloudRules.syncOptions(60), [0, 60, 360, 1440])
        XCTAssertEqual(CloudRules.label("vultr"), "Vultr")
        XCTAssertEqual(CloudRules.label("new"), "new")
    }

    func testAnswers() {
        let one = #"{"id":"i1","vault_id":"v1","provider":"vultr","name":"Lab","endpoint":null,"default_user":"admin","hint":"9999","auto_sync_minutes":60,"last_sync_at":5,"last_count":3,"last_error":"token rejected"}"#
        let expected = CloudIntegration(id: "i1", vaultId: "v1", provider: "vultr", name: "Lab", defaultUser: "admin", hint: "9999",
                                        autoSyncMinutes: 60, lastSyncAt: 5, lastCount: 3, lastError: "token rejected")
        XCTAssertEqual(CloudRules.list("{\"integrations\":[\(one)]}"), [expected])
        XCTAssertEqual(CloudRules.integration(one), expected)
        let r = CloudRules.report(#"{"discovered":4,"created":1,"updated":2,"ignored":1,"skipped":[{"label":"db","reason":"no_address"}],"missing":[{"id":"h","label":"old"}]}"#)
        XCTAssertEqual(r, CloudSyncReport(discovered: 4, created: 1, updated: 2, ignored: 1, skipped: [.init(label: "db", reason: "no_address")], missing: ["old"]))
        XCTAssertTrue(r.hasDetails)
        XCTAssertFalse(CloudSyncReport(discovered: 4, created: 1, updated: 2).hasDetails)
    }
}
