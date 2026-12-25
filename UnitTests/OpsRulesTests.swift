import XCTest

/// Monitor and operations of a host (Termoak/Model/OpsRules.swift): the
/// server's answers, the rules shared with the other apps and the log buffer.
final class OpsRulesTests: XCTestCase {
    func testMetrics() {
        let m = OpsParser.metrics("""
        {"collected_at_ms":1000,"hostname":"web1","os":"Ubuntu","uptime_secs":3600,"cpu_percent":42.5,"load_1":0.8,"mem_total_bytes":1000,
         "mem_used_bytes":500,"net_rx_bytes":10,"net_tx_bytes":null,"disks":[{"mount":"/data","total_bytes":9,"used_bytes":1,"used_percent":11},
         {"mount":"/","total_bytes":100,"used_bytes":40,"used_percent":40.0}],
         "top_processes":[{"pid":1,"user":"root","cpu_percent":12,"mem_percent":2.0,"command":"nginx"}]}
        """)
        XCTAssertEqual(m.hostname, "web1")
        XCTAssertEqual(m.cpuPercent, 42.5)
        XCTAssertEqual(m.memPercent, 50)
        XCTAssertEqual(m.netRxBytes, 10)
        XCTAssertNil(m.netTxBytes)
        XCTAssertEqual(m.mainDisk?.mount, "/")
        XCTAssertEqual(m.topProcesses.first?.cpuPercent, 12)
        // A host that says little: unknown, not zero.
        let bare = OpsParser.metrics(#"{"collected_at_ms":1,"cpu_percent":null}"#)
        XCTAssertNil(bare.cpuPercent)
        XCTAssertNil(bare.memPercent)
        XCTAssertNil(bare.mainDisk)
    }

    func testOps() {
        let ops = OpsParser.ops("""
        {"docker":{"available":true,"runtime":"podman","sudo":true,"containers":[{"id":"0123456789abcdef","name":"","image":"api:1","state":"running","status":"Up","ports":""}]},
         "systemd":{"available":true,"units":[{"name":"nginx.service","active_state":"active","sub_state":"running","description":"Web"}]},
         "ports":{"available":true,"ports":[{"proto":"tcp6","address":"[::1]","port":5432,"process":"postgres","pid":912,"local_only":true},
           {"proto":"udp","address":"*","port":53,"process":"","pid":null,"local_only":false}]},
         "firewall":{"available":true,"backend":"ufw","active":false,"needs_root":true,"error":"root only","rules":[{"target":"22/tcp","action":"ALLOW","source":"Anywhere"}]},
         "cron":{"available":true,"jobs":[{"source":"crontab","schedule":"30 3 * * *","human":"Daily at 03:30","command":"backup.sh","next_run":"soon","last_run":null}]}}
        """)
        XCTAssertEqual(ops.docker.runtime, "podman")
        XCTAssertTrue(ops.docker.sudo)
        XCTAssertEqual(ops.docker.containers.first?.title, "0123456789ab")
        XCTAssertEqual(ops.systemd.units.first?.isActive, true)
        XCTAssertEqual(ops.ports.ports.map(\.isTcp), [true, false])
        XCTAssertEqual(ops.ports.ports.map(\.pid), [912, nil])
        XCTAssertTrue(ops.firewall.needsRoot)
        XCTAssertEqual(ops.firewall.rules, [FirewallRule(target: "22/tcp", action: "ALLOW", source: "Anywhere")])
        XCTAssertEqual(ops.cron.jobs.first?.nextRun, "soon")
        XCTAssertNil(ops.cron.jobs.first?.lastRun)
        // A section the server left out is not available.
        XCTAssertEqual(OpsParser.ops("{}"), HostOpsSnapshot())
        XCTAssertEqual(OpsParser.action(#"{"ok":false,"timed_out":true,"exit_code":124,"stderr":"slow"}"#),
                       OpsActionResult(ok: false, timedOut: true, exitCode: 124, stderr: "slow"))
        XCTAssertEqual(OpsParser.log(#"{"lines":"a\n","next_offset":2,"reset":true,"error":null}"#), OpsLog(lines: "a\n", nextOffset: 2, reset: true))
    }

    func testPaths() {
        XCTAssertEqual(OpsRules.path("h1", "ops/systemd/\(OpsRules.segment("getty@tty1.service"))/restart"),
                       "/api/v1/hosts/h1/ops/systemd/getty%40tty1.service/restart")
        XCTAssertEqual(OpsRules.segment("c 1/2?&=+#"), "c%201%2F2%3F%26%3D%2B%23")
        XCTAssertEqual(OpsRules.segment(#"dev-disk\x2dby"#), "dev-disk%5Cx2dby")
        XCTAssertEqual(OpsRules.tailPath("/var/log/my app.log", from: 7, lines: 300), "logs/tail?path=%2Fvar%2Flog%2Fmy%20app.log&lines=300&from=7")
        XCTAssertEqual(OpsRules.tailPath("/a", from: nil, lines: 5), "logs/tail?path=%2Fa&lines=5")
    }

    func testPolling() {
        XCTAssertEqual((0...5).map(OpsRules.pollSeconds), [5, 10, 20, 40, 60, 60])
        XCTAssertTrue(OpsRules.isFinal(status: 403, code: "forbidden"))
        XCTAssertTrue(OpsRules.isFinal(status: 502, code: "auth_failed"))
        XCTAssertTrue(OpsRules.isFinal(status: 502, code: "e2ee_host"))
        XCTAssertFalse(OpsRules.isFinal(status: 502, code: "host_unreachable"))
        XCTAssertFalse(OpsRules.isFinal(status: 429, code: nil))
    }

    func testNetRate() {
        func m(_ ms: Int64, _ rx: Int64?, _ tx: Int64?) -> HostMetrics { HostMetrics(collectedAtMs: ms, netRxBytes: rx, netTxBytes: tx) }
        let rate = OpsRules.netRate(m(0, 1000, 100), m(2000, 2000, 300))
        XCTAssertEqual(rate?.rx, 500)
        XCTAssertEqual(rate?.tx, 100)
        XCTAssertNil(OpsRules.netRate(nil, m(1, 1, 1)))
        XCTAssertNil(OpsRules.netRate(m(0, nil, 1), m(1000, 5, 5)))
        // The host restarted: its counters went back.
        XCTAssertNil(OpsRules.netRate(m(0, 1000, 100), m(2000, 10, 1)))
        XCTAssertNil(OpsRules.netRate(m(5, 1, 1), m(5, 2, 2)))
    }

    func testServices() {
        func unit(_ name: String, _ state: String, _ about: String = "") -> SystemdUnit {
            SystemdUnit(name: name + ".service", activeState: state, subState: "", description: about)
        }
        let all = [unit("b", "inactive"), unit("c", "active", "Web server"), unit("a", "active"), unit("z", "failed")]
        XCTAssertEqual(OpsRules.filterUnits(all, query: "", failedOnly: false).map(\.name), ["z.service", "a.service", "c.service", "b.service"])
        XCTAssertEqual(OpsRules.filterUnits(all, query: "", failedOnly: true).map(\.name), ["z.service"])
        XCTAssertEqual(OpsRules.filterUnits(all, query: " WEB ", failedOnly: false).map(\.name), ["c.service"])
        for u in ["ssh.service", "sshd.socket", "sshd@1.service", "wg-quick@wg0.service", "tailscaled.service", "netplan-ovs.service"] {
            XCTAssertTrue(OpsRules.isLifeline(u), u)
        }
        for u in ["nginx.service", "sshguard.service", "ssh.timer", "ssh"] { XCTAssertFalse(OpsRules.isLifeline(u), u) }
        XCTAssertEqual(OpsAction.allCases.filter(\.asksFirst), [.stop, .restart])
    }

    func testPortsAndCommands() {
        XCTAssertEqual(["0.0.0.0", "*", "[::]", "127.0.0.53%lo", "[::1]"].map(OpsRules.tunnelDestination),
                       ["127.0.0.1", "127.0.0.1", "localhost", "127.0.0.53", "::1"])
        XCTAssertTrue(OpsRules.isWildcard("[::]"))
        XCTAssertFalse(OpsRules.isWildcard("10.0.0.4"))
        XCTAssertEqual([80, 5432].map(OpsRules.localPort), [8080, 5432])
        XCTAssertEqual(OpsRules.containerShell(DockerSummary(runtime: "docker"), "api-1"), "docker exec -it api-1 sh")
        XCTAssertEqual(OpsRules.containerShell(DockerSummary(runtime: "podman", sudo: true), "a b"), "sudo podman exec -it 'a b' sh")
        XCTAssertEqual(OpsRules.shellQuote("a'; rm -rf /"), #"'a'\''; rm -rf /'"#)
        XCTAssertEqual(OpsRules.shellQuote(""), "''")
        XCTAssertEqual(["allow in", "DROP", "log"].map(OpsRules.ruleAllows), [true, false, nil])
        let ports = [ListeningPort(proto: "tcp", address: "0.0.0.0", port: 22, process: "sshd", pid: 1, localOnly: false),
                     ListeningPort(proto: "tcp", address: "127.0.0.1", port: 5432, process: "postgres", pid: 2, localOnly: true)]
        XCTAssertEqual(OpsRules.filterPorts(ports, query: "", localOnly: true).map(\.port), [5432])
        XCTAssertEqual(OpsRules.filterPorts(ports, query: "SSH", localOnly: false).map(\.port), [22])
    }

    func testTexts() {
        XCTAssertEqual([300, 7500, 262_800].map(OpsRules.uptime), ["5m", "2h 5m", "3d 1h"])
        XCTAssertEqual(OpsRules.bytes(Int64?.none), "—")
        XCTAssertEqual(OpsRules.bytes(Int64(512)), "512 B")
        XCTAssertEqual(OpsRules.bytes(Int64(1536)), "1.5 KB")
        XCTAssertEqual(OpsRules.stripAnsi("\u{1B}[1mbold\u{1B}[0m \u{1B}]0;title\u{07}plain\r\nnext"), "bold plain\nnext")
        XCTAssertEqual(OpsRules.failure(OpsActionResult(ok: false, stderr: " \u{1B}[31mdenied\u{1B}[0m\n")), "denied")
        XCTAssertEqual(OpsRules.failure(OpsActionResult(ok: false, exitCode: 3)), "exit 3")
    }

    func testFollowedFile() {
        var b = LogBuffer()
        b.apply(OpsLog(lines: "one\ntw", nextOffset: 6))
        XCTAssertEqual(b.lines, ["one", "tw"])
        // The rest of a line that was half written.
        b.apply(OpsLog(lines: "o\nthree\n", nextOffset: 14))
        XCTAssertEqual(b.lines, ["one", "two", "three"])
        b.apply(OpsLog(lines: "", nextOffset: 14))
        b.apply(OpsLog(lines: "four\r\n", nextOffset: 20))
        XCTAssertEqual(b.lines, ["one", "two", "three", "four"])
        // An answer that is only an error keeps what was read.
        b.apply(OpsLog(lines: "No such file", error: "No such file"))
        XCTAssertEqual(b.offset, 20)
        XCTAssertEqual(b.lines.count, 4)
        // Rotated: only what the new file has.
        b.apply(OpsLog(lines: "new\n", nextOffset: 4, reset: true))
        XCTAssertEqual(b.lines, ["new"])
        XCTAssertEqual(OpsRules.filterLines(b.lines, query: " NE "), ["new"])
        XCTAssertEqual(OpsRules.filterLines(b.lines, query: "x"), [])
    }

    func testWholeLog() {
        // Containers and services have no offset: each answer is all there is.
        var b = LogBuffer()
        b.apply(OpsLog(lines: "a\nb\n"))
        b.apply(OpsLog(lines: "b\nc"))
        b.apply(OpsLog(lines: "b\nc\nd\n"))
        XCTAssertEqual(b.lines, ["b", "c", "d"])
        b.apply(OpsLog(lines: (1...6000).map(String.init).joined(separator: "\n") + "\n"))
        XCTAssertEqual(b.lines.count, OpsRules.maxLogLines)
        XCTAssertEqual(b.lines.last, "6000")
    }

    func testReattach() {
        let waits = (1...10).compactMap(Reattach.seconds)
        XCTAssertEqual(waits, waits.sorted())
        XCTAssertTrue((4...10).contains(waits.count))
        XCTAssertNil(Reattach.seconds(waits.count + 1))
        XCTAssertNil(Reattach.seconds(0))
        XCTAssertTrue(Reattach.worthRetrying(status: 0, unreachable: true))
        XCTAssertTrue(Reattach.worthRetrying(status: 503, unreachable: false))
        XCTAssertTrue(Reattach.worthRetrying(status: 429, unreachable: false))
        // The session ended, or it is not yours any more.
        XCTAssertFalse(Reattach.worthRetrying(status: 404, unreachable: false))
        XCTAssertFalse(Reattach.worthRetrying(status: 0, unreachable: false))
    }
}
