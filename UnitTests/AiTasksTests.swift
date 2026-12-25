import XCTest

/// Pure rules of the AI screens (Termoak/Model/AiTasks.swift): a new task's
/// options cleaned up, the provider choice, durations and the copilot's chip labels.
final class AiTasksTests: XCTestCase {
    func testNewTaskCleanup() {
        var t = NewAiTask(prompt: "  check disk \n")
        XCTAssertEqual(t.cleanPrompt, "check disk")
        XCTAssertNil(t.cleanProvider)
        XCTAssertNil(t.cleanEffort)
        XCTAssertNil(t.cleanTag)
        t.provider = ""
        t.effort = ""
        t.tag = "   "
        XCTAssertNil(t.cleanProvider)
        XCTAssertNil(t.cleanEffort)
        XCTAssertNil(t.cleanTag)
        t.provider = NewAiTask.provider("claude", model: "opus")
        t.effort = "high"
        t.tag = " web "
        XCTAssertEqual(t.cleanProvider, "claude::opus")
        XCTAssertEqual(t.cleanEffort, "high")
        XCTAssertEqual(t.cleanTag, "web")
        XCTAssertEqual(NewAiTask.provider("gpt", model: nil), "gpt")
        XCTAssertEqual(NewAiTask.provider("gpt", model: ""), "gpt")
        XCTAssertNil(NewAiTask.provider(nil, model: "x"))
    }

    func testProviderReasons() {
        for code in ["not_configured", "own_key_required", "plan"] { XCTAssertNotNil(aiProviderReason(code: code), code) }
        XCTAssertNil(aiProviderReason(code: "something_new"))
        XCTAssertNil(aiProviderReason(code: nil))
    }

    func testDurations() {
        XCTAssertEqual(aiDuration(ms: 800), "800 ms")
        XCTAssertEqual(aiDuration(ms: 5_000), "5 s")
        XCTAssertEqual(aiDuration(ms: 65_000), "1 min 5 s")
        XCTAssertEqual(aiDuration(ms: 120_000), "2 min")
    }

    func testChipLabels() {
        XCTAssertEqual(CopilotChipLabel.command("  make test \nsecond line"), "make test")
        XCTAssertEqual(CopilotChipLabel.command(String(repeating: "a", count: 40)), String(repeating: "a", count: 31) + "…")
        XCTAssertNil(CopilotChipLabel.command(nil))
        XCTAssertNil(CopilotChipLabel.command("  \n"))
        XCTAssertEqual(CopilotChipLabel.lines("one"), 1)
        XCTAssertEqual(CopilotChipLabel.lines("one\ntwo\n"), 2)
        XCTAssertEqual(CopilotChipLabel.lines("a\n\nb"), 3)
        XCTAssertEqual(CopilotChipLabel.lines("\n"), 0)
    }

    // MARK: The AI of a conversation (0.8)

    func testPickFollowsTheConversation() {
        var p = AiPick()
        XCTAssertNil(p.change)
        p.follow(spec: "gemini::gemini-2.5-flash", effort: "high")
        XCTAssertEqual(p.provider, "gemini")
        XCTAssertEqual(p.model, "gemini-2.5-flash")
        XCTAssertEqual(p.effort, "high")
        // Nothing was changed: the message keeps the conversation's AI.
        XCTAssertNil(p.change)
        p.follow(spec: "auto", effort: nil)
        XCTAssertNil(p.provider)
        XCTAssertNil(p.effort)
    }

    func testPickSendsOnlyWhatChanged() {
        var p = AiPick()
        p.follow(spec: "claude", effort: "low")
        p.choose(provider: "claude", model: nil, effort: "max")
        XCTAssertEqual(p.change, AiPick.Change(provider: nil, effort: "max"))
        p.choose(provider: "codex", model: "gpt", effort: "max")
        XCTAssertEqual(p.change, AiPick.Change(provider: "codex::gpt", effort: "max"))
        // Back to the defaults is a change too.
        p.choose(provider: nil, model: nil, effort: nil)
        XCTAssertEqual(p.change, AiPick.Change(provider: "", effort: ""))
        // While choosing, what the server says does not undo it.
        p.follow(spec: "claude", effort: "low")
        XCTAssertNil(p.provider)
        p.sent()
        XCTAssertNil(p.change)
        p.follow(spec: "claude", effort: "low")
        XCTAssertEqual(p.provider, "claude")
    }

    func testEffortsAndProfiles() {
        XCTAssertEqual(aiEfforts(all: false), [nil, "low", "medium", "high"])
        XCTAssertEqual(aiEfforts(all: true).last, "max")
        let all = ["Check the logs", "Free the disk"]
        XCTAssertEqual(aiProfilePrompt(typed: "", chosen: all[0], all: all), all[0])
        XCTAssertEqual(aiProfilePrompt(typed: all[0], chosen: all[1], all: all), all[1])
        // What was typed stays; the question of the profile that is left does not.
        XCTAssertEqual(aiProfilePrompt(typed: "my own", chosen: all[1], all: all), "my own")
        XCTAssertEqual(aiProfilePrompt(typed: all[1], chosen: nil, all: all), "")
        XCTAssertEqual(aiProfilePrompt(typed: "my own", chosen: nil, all: all), "my own")
    }
}
