import XCTest

/// ZeroTier networks (Termoak/Model/Networks.swift, NETWORKS.md §6.7, phase 6):
/// validation (16-hex network ID, optional Central/controller URL, optional API
/// token), create/update/clear JSON body, response parsing, summary and errors.
final class ZerotierNetworksTests: XCTestCase {
    private let ztJson = """
    {"id":"0b9f3c2e-2222-4a5b-8c7d-12345678abcd","name":"Office ZT","kind":"zerotier","vault_id":"v1","description":"Lab",
     "has_secret":true,"secret_hidden":false,"created_at":9,
     "zerotier":{"network_id":"8056c2e21c000001","central_url":"https://zt.example.com","future":"kept"}}
    """

    private func obj(_ json: String) -> [String: Any] { Networks.object(json) ?? [:] }

    func testZerotierOnlyWhenTheServerListsIt() {
        XCTAssertEqual(
            Networks.kinds(infoJson: #"{"features":{"networks":true,"network_kinds":["tailscale","wireguard","zerotier"]}}"#),
            ["tailscale", "wireguard", "zerotier"]
        )
        XCTAssertEqual(Networks.kindLabel(Networks.zerotier), "ZeroTier")
    }

    func testValidationRules() {
        XCTAssertNil(Networks.zerotierProblem(networkId: "8056c2e21c000001", centralUrl: nil, apiToken: nil))
        XCTAssertNil(Networks.zerotierProblem(networkId: " 8056C2E21C000001 ", centralUrl: "https://zt.example.com/controller", apiToken: "tok-123"))
        XCTAssertEqual(Networks.zerotierProblem(networkId: "short", centralUrl: nil, apiToken: nil), .networkId)
        XCTAssertEqual(Networks.zerotierProblem(networkId: "8056c2e21c00000g", centralUrl: nil, apiToken: nil), .networkId)
        XCTAssertEqual(Networks.zerotierProblem(networkId: "8056c2e21c000001", centralUrl: "ftp://zt.local", apiToken: nil), .centralUrl)
        XCTAssertEqual(Networks.zerotierProblem(networkId: "8056c2e21c000001", centralUrl: "https://u:p@zt.local", apiToken: nil), .centralUrl)
        XCTAssertEqual(Networks.zerotierProblem(networkId: "8056c2e21c000001", centralUrl: nil, apiToken: "bad token"), .apiToken)
    }

    func testReadsAndBuildsBodyPreservingUnknownFields() {
        let n = Networks.network(ztJson)!
        XCTAssertTrue(n.isZerotier)
        XCTAssertFalse(n.isTailscale)
        XCTAssertEqual(n.zerotier, ZtConfig(networkId: "8056c2e21c000001", centralUrl: "https://zt.example.com"))

        // Keep stored token: no secret key; preserves unknown fields.
        let keep = obj(Networks.zerotierBody(
            base: n.json, vaultId: nil, name: "Office ZT", description: "Lab",
            zt: ZtConfig(networkId: "8056C2E21C000001", centralUrl: "https://zt.example.com/"),
            secret: .keep
        ))
        XCTAssertNil(keep["id"])
        XCTAssertNil(keep["secret"])
        XCTAssertEqual(keep["kind"] as? String, "zerotier")
        let zt = keep["zerotier"] as? [String: Any] ?? [:]
        XCTAssertEqual(zt["network_id"] as? String, "8056c2e21c000001")
        XCTAssertEqual(zt["central_url"] as? String, "https://zt.example.com")
        XCTAssertEqual(zt["future"] as? String, "kept")

        // Clear token: secret is null.
        let cleared = obj(Networks.zerotierBody(
            base: n.json, vaultId: nil, name: "Office ZT", description: "",
            zt: ZtConfig(networkId: "8056c2e21c000001", centralUrl: nil),
            secret: .clear
        ))
        XCTAssertTrue(cleared["secret"] is NSNull)
        XCTAssertTrue((cleared["zerotier"] as? [String: Any])?["central_url"] is NSNull)

        // Create with token.
        let created = obj(Networks.zerotierBody(
            base: nil, vaultId: "v1", name: "Corp", description: "",
            zt: ZtConfig(networkId: "8056c2e21c000001", centralUrl: nil),
            secret: .set(" my-tok ")
        ))
        XCTAssertEqual(created["vault_id"] as? String, "v1")
        XCTAssertEqual((created["secret"] as? [String: Any])?["api_token"] as? String, "my-tok")
    }

    func testStatesSummaryAndErrors() {
        let up = NetStatus(state: "up", nodeAddresses: ["10.147.20.5/24"], nodeId: "a1b2c3d4e5")
        XCTAssertEqual(Networks.state(up, kind: Networks.zerotier), .up)
        XCTAssertEqual(Networks.zerotierSummary(up), "10.147.20.5/24 · a1b2c3d4e5")

        let auth = NetStatus(state: "needs_auth", nodeId: "a1b2c3d4e5")
        XCTAssertEqual(Networks.state(auth, kind: Networks.zerotier), .needsAuth)

        XCTAssertEqual(
            Networks.zerotierError(code: "network_dial_failed", detailsJson: #"{"netd_code":"needs_auth"}"#, message: "", name: "Corp"),
            .approval("Corp")
        )
        XCTAssertEqual(
            Networks.zerotierError(code: "network_dial_failed", detailsJson: #"{"netd_code":"timeout"}"#, message: "", name: "Corp"),
            .timeout
        )
        XCTAssertEqual(
            Networks.hostTestZerotier(HostTest(ok: false, error: #"the network "Corp" waits for authorization"#,
                                               errorCode: "network_dial_failed", networkName: "Corp", networkKind: Networks.zerotier)),
            .approval("Corp")
        )
    }
}
