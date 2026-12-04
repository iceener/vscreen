import CoreGraphics
import Darwin
import Foundation
import ServiceCore
import Testing

private func job(_ argv: [String], _ change: (inout FakeFacts) -> Void = { _ in }) throws -> JobPolicy<FakeFacts> {
    let policy = ServicePolicy(facts: FakeFacts())
    let authorization = try policy.authorize(ServiceRequest(scope: Fixture.scope, argv: argv), peer: Fixture.token(Fixture.peer))
    var facts = FakeFacts()
    change(&facts)
    return JobPolicy(policy: ServicePolicy(facts: facts), authorization: authorization)
}

private func refusal(_ body: () throws(Refusal) -> Void) -> Refusal? {
    do {
        try body()
        return nil
    } catch {
        return error
    }
}

struct DirectPolicyTests {
    @Test func directPolicyAllowsWhatTheCommandsAllowToday() {
        let direct = DirectPolicy()
        #expect(!direct.inService)
        #expect(refusal { () throws(Refusal) in try direct.admitElement(ownerPID: nil) } == nil)
        #expect(refusal { () throws(Refusal) in try direct.admitElement(ownerPID: Fixture.ownersApp) } == nil)
        #expect(refusal { () throws(Refusal) in try direct.admitWindow(nil) } == nil)
        #expect(refusal { () throws(Refusal) in try direct.admitWindow(Fixture.ownersWindow) } == nil)
        #expect(direct.showsWindow(nil) && direct.showsWindow(Fixture.ownersWindow))
        #expect(direct.listsWindow(ownerPID: Fixture.ownersApp))
        #expect(refusal { () throws(Refusal) in try direct.recheck() } == nil)
    }
}

struct JobPolicyTests {
    @Test func elementGateFollowsTheCheckedPid() throws {
        let policy = try job(["tree", "--pid", "\(Fixture.app)"])
        #expect(policy.inService)
        #expect(refusal { () throws(Refusal) in try policy.admitElement(ownerPID: Fixture.app) } == nil)
        for owner: pid_t? in [Fixture.helper, Fixture.ownersApp, nil] {
            #expect(refusal { () throws(Refusal) in try policy.admitElement(ownerPID: owner) }?.code == .elementOutsideJob)
        }
    }

    @Test func windowOfTheCheckedPidOnTheDisplayIsAdmittedAndRemembered() throws {
        let policy = try job(["tree", "--pid", "\(Fixture.app)"])
        try policy.admitWindow(Fixture.appWindow)
        try policy.admitWindow(Fixture.appWindow)
        #expect(policy.checkedWindows.map(\.window) == [Fixture.appWindow])
    }

    @Test func windowWithoutAnIdIsOutsideTheVirtualDisplay() throws {
        let policy = try job(["key", "--pid", "\(Fixture.app)", "--key", "return"])
        #expect(refusal { () throws(Refusal) in try policy.admitWindow(nil) }?.code == .outsideVirtualDisplay)
        #expect(!policy.showsWindow(nil))
    }

    @Test func windowOfAnotherProcessOfTheSameJobIsNotOwnedByTheCheckedPid() throws {
        let policy = try job(["tree", "--pid", "\(Fixture.app)"])
        #expect(refusal { () throws(Refusal) in try policy.admitWindow(Fixture.helperWindow) }?.code == .notOwned)
        let capture = try job(["shot", "--window", "\(Fixture.helperWindow)"])
        #expect(refusal { () throws(Refusal) in try capture.admitWindow(Fixture.helperWindow) } == nil)
    }

    @Test func windowsOutsideTheJobOrTheDisplayAreSkipped() throws {
        let policy = try job(["tree", "--pid", "\(Fixture.app)"])
        #expect(policy.showsWindow(Fixture.appWindow))
        #expect(policy.showsWindow(Fixture.secondAppWindow))
        #expect(!policy.showsWindow(Fixture.straddlingWindow))
        #expect(!policy.showsWindow(Fixture.ownersWindow))
        #expect(!policy.showsWindow(Fixture.otherJobWindow))
        #expect(!policy.showsWindow(999))
        #expect(policy.checkedWindows.map(\.window) == [Fixture.appWindow, Fixture.secondAppWindow])
    }

    @Test func windowListHoldsOnlyTheJobsProcesses() throws {
        let policy = try job(["window", "list"])
        #expect(policy.listsWindow(ownerPID: Fixture.app))
        #expect(policy.listsWindow(ownerPID: Fixture.helper))
        #expect(!policy.listsWindow(ownerPID: Fixture.ownersApp))
        #expect(!policy.listsWindow(ownerPID: Fixture.otherJobApp))
    }

    @Test func recheckCoversTheWindowsFoundAtRunTime() throws {
        let seen = try job(["tree", "--pid", "\(Fixture.app)"])
        let unseen = try job(["tree", "--pid", "\(Fixture.app)"])
        #expect(seen.showsWindow(Fixture.secondAppWindow))
        #expect(refusal { () throws(Refusal) in try seen.recheck() } == nil)
        var facts = FakeFacts()
        facts.windows[Fixture.secondAppWindow] = WindowFacts(ownerPID: Fixture.app,
                                                             windowServerBounds: CGRect(x: 100, y: 100, width: 300, height: 200))
        let later = ServicePolicy(facts: facts)
        let moved = refusal { () throws(Refusal) in try later.recheck(seen.authorization, windows: seen.checkedWindows) }
        #expect(moved?.code == .targetChanged)
        #expect(refusal { () throws(Refusal) in try later.recheck(unseen.authorization, windows: unseen.checkedWindows) } == nil)
    }

    @Test func reusedPidFailsTheRecheck() throws {
        let policy = try job(["click", "--pid", "\(Fixture.app)", "--match", "id=x"]) { $0.starts[Fixture.app] = 77 }
        #expect(refusal { () throws(Refusal) in try policy.recheck() }?.code == .targetChanged)
    }
}

struct RedactionTests {
    @Test func frontmostAppIsRemovedAtEveryDepth() throws {
        let answer: [String: Any] = [
            "ok": true,
            "frontmostApp": ["name": "Mail", "pid": 1],
            "focus": [
                "frontmostBefore": ["name": "Mail"], "frontmostDuring": ["name": "Mail"], "frontmostAfter": ["name": "Mail"],
                "frontmostUnchanged": true, "targetBecameFrontmost": false,
            ],
            "error": ["details": ["focus": ["frontmostAfter": ["name": "Mail"], "targetActiveBefore": false]]],
            "list": [["frontmostApp": 1, "keep": 2]],
        ]
        let redacted = Redaction.apply(answer)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: redacted, options: [.sortedKeys]), as: UTF8.self)
        #expect(!text.contains("Mail"))
        #expect(!text.contains("frontmostApp"))
        #expect(text.contains("\"frontmostUnchanged\":true"))
        #expect(text.contains("\"targetActiveBefore\":false"))
        #expect(text.contains("\"keep\":2"))
    }
}

struct SyntaxTests {
    @Test func everyCommandHasOneSyntax() {
        #expect(Syntax.find(["window", "list", "--pid", "1"]) == Syntax.windowList)
        #expect(Syntax.find(["tree", "--pid", "1"]) == Syntax.tree)
        #expect(Syntax.find(["type"]) == Syntax.typeText)
        #expect(Syntax.find(["window"]) == nil)
        #expect(Syntax.find(["help"]) == nil)
        #expect(Set(Syntax.all.map(\.words)).count == Syntax.all.count)
    }

    @Test func serviceAllowsOnlyOptionsThatTheCommandKnows() {
        for syntax in [Syntax.tree, Syntax.click, Syntax.typeText, Syntax.key, Syntax.shot, Syntax.record, Syntax.windowList] {
            let unknown = syntax.words + ["--unknown-option", "1"]
            #expect(refusal { () throws(Refusal) in _ = try CommandGate.check(unknown) }?.code == .notAllowedInService)
        }
    }

    @Test func extractTakesTheOptionAndItsValueOnly() {
        let shot = Syntax.shot
        #expect(shot.extract("-o", from: ["--window", "5", "-o", "a.png"]) == (["--window", "5"], "a.png"))
        #expect(shot.extract("-o", from: ["--title", "-o", "--window", "5"]) == (["--title", "-o", "--window", "5"], nil))
        #expect(shot.extract("-o", from: ["-o", "a.png", "--pid", "3", "-o", "b.png"]) == (["--pid", "3"], "b.png"))
        #expect(shot.extract("-o", from: ["--window", "5", "-o"]) == (["--window", "5", "-o"], nil))
    }
}

struct ProcessIdentityTests {
    @Test func identityCarriesTheProcessName() throws {
        let child = try Child("/bin/sleep", ["30"])
        try SandboxLab.waitUntil("sleep runs") { ProcessIdentity.live(child.pid)?.name == "sleep" }
        #expect(ProcessIdentity.any(child.pid) == ProcessIdentity.live(child.pid))
    }

    @Test func zombieAndGoneProcessHaveNoLiveIdentity() throws {
        let child = try Child("/usr/bin/true", [])
        try SandboxLab.waitUntil("pid \(child.pid) is a zombie") { SandboxLab.isZombie(child.pid) }
        #expect(ProcessIdentity.live(child.pid) == nil)
        child.waitForExit()
        #expect(ProcessIdentity.live(child.pid) == nil)
        #expect(ProcessIdentity.any(child.pid) == nil)
    }
}
