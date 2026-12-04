import Darwin
import ServiceCore
import Testing

@Suite(.enabled(if: SandboxLab.available, "needs /usr/bin/sandbox-exec and a test process outside any sandbox"))
struct SandboxMembershipTests {
    @Test func childIsMemberOfTheFolderItMayWrite() throws {
        let temp = try TempFolder()
        let a = try temp.folder("A")
        let canary = try temp.folder("canary")
        let child = try SandboxLab.sandboxedSleep(writable: a, in: temp)
        #expect(Sandbox.isSandboxed(child.pid))
        #expect(Sandbox.rawMayWrite(child.pid, a) == .yes)
        #expect(Sandbox.rawMayWrite(child.pid, canary) == .no)
        #expect(Sandbox.membership(of: child.pid, in: a, canary: canary) == .member)
    }

    @Test func childIsNotMemberOfAnotherJobsFolder() throws {
        let temp = try TempFolder()
        let a = try temp.folder("A")
        let b = try temp.folder("B")
        let canary = try temp.folder("canary")
        let childA = try SandboxLab.sandboxedSleep(writable: a, in: temp)
        let childB = try SandboxLab.sandboxedSleep(writable: b, in: temp)
        #expect(Sandbox.membership(of: childA.pid, in: b, canary: canary) == .notMember(.mayNotWriteFolder))
        #expect(Sandbox.membership(of: childB.pid, in: a, canary: canary) == .notMember(.mayNotWriteFolder))
        #expect(Sandbox.membership(of: childB.pid, in: b, canary: canary) == .member)
    }

    @Test func processOutsideAnySandboxIsNoMember() throws {
        let temp = try TempFolder()
        let a = try temp.folder("A")
        let canary = try temp.folder("canary")
        let plain = try SandboxLab.plainSleep()
        #expect(Sandbox.rawSandboxed(plain.pid) == .no)
        #expect(!Sandbox.isSandboxed(plain.pid))
        #expect(Sandbox.membership(of: plain.pid, in: a, canary: canary) == .notMember(.notSandboxed))
        #expect(Sandbox.membership(of: getpid(), in: a, canary: canary) == .notMember(.notSandboxed))
    }

    @Test func childOfAMemberIsAMember() throws {
        let temp = try TempFolder()
        let a = try temp.folder("A")
        let canary = try temp.folder("canary")
        let shell = try SandboxLab.sandboxed(["/bin/sh", "-c", "/bin/sleep 30 & wait"], writable: a, in: temp)
        var helper: pid_t = 0
        try SandboxLab.waitUntil("sh starts sleep") {
            helper = SandboxLab.childPids(of: shell.pid).first { SandboxLab.processName($0) == "sleep" } ?? 0
            return helper > 0
        }
        defer { kill(helper, SIGKILL) }
        #expect(Sandbox.membership(of: helper, in: a, canary: canary) == .member)
    }

    @Test func canaryThatTheChildMayWriteRefusesMembership() throws {
        let temp = try TempFolder()
        let a = try temp.folder("A")
        let inside = try temp.folder("A/inside")
        let child = try SandboxLab.sandboxedSleep(writable: a, in: temp)
        #expect(Sandbox.membership(of: child.pid, in: a, canary: inside) == .notMember(.mayWriteCanary))
        #expect(Sandbox.membership(of: child.pid, in: a, canary: a) == .notMember(.folderIsCanary))
    }

    @Test func missingCanaryRefusesMembership() throws {
        let temp = try TempFolder()
        let a = try temp.folder("A")
        let child = try SandboxLab.sandboxedSleep(writable: a, in: temp)
        #expect(Sandbox.rawMayWrite(child.pid, temp.path + "/missing") == .no)
        #expect(Sandbox.membership(of: child.pid, in: a, canary: temp.path + "/missing") == .notMember(.canaryNotCanonical))
    }

    @Test func folderThatIsNotACanonicalDirectoryRefusesMembership() throws {
        let temp = try TempFolder()
        let a = try temp.folder("A")
        let canary = try temp.folder("canary")
        let file = try temp.file("A/file", "x")
        let link = temp.path + "/link-to-A"
        #expect(symlink(a, link) == 0)
        #expect(a.hasPrefix("/private/"))
        let child = try SandboxLab.sandboxedSleep(writable: a, in: temp)
        #expect(Sandbox.rawMayWrite(child.pid, link) == .yes)
        let refused = [
            a + "/missing", "A", "", link, a + "/../A", a + "/", file, String(a.dropFirst("/private".count)), a + "\u{0}x",
        ]
        for path in refused {
            #expect(Sandbox.membership(of: child.pid, in: path, canary: canary) == .notMember(.folderNotCanonical), "\(path)")
        }
        #expect(Sandbox.rawMayWrite(child.pid, a + "\u{0}x") == .unknown(-1))
    }

    @Test func goneProcessIsNoMember() throws {
        let temp = try TempFolder()
        let a = try temp.folder("A")
        let canary = try temp.folder("canary")
        let child = try SandboxLab.sandboxedSleep(writable: a, in: temp)
        let pid = child.pid
        child.stop()
        #expect(!Sandbox.isSandboxed(pid))
        #expect(Sandbox.rawMayWrite(pid, a) != .yes)
        #expect(Sandbox.membership(of: pid, in: a, canary: canary) == .notMember(.processGone))
    }

    @Test func zombieProcessIsNoMember() throws {
        let temp = try TempFolder()
        let a = try temp.folder("A")
        let canary = try temp.folder("canary")
        let child = try SandboxLab.sandboxed(["/usr/bin/true"], writable: a, in: temp)
        try SandboxLab.waitUntil("pid \(child.pid) is a zombie") { SandboxLab.isZombie(child.pid) }
        #expect(ProcessIdentity.live(child.pid) == nil)
        #expect(!Sandbox.isSandboxed(child.pid))
        #expect(Sandbox.membership(of: child.pid, in: a, canary: canary) == .notMember(.processGone))
        child.waitForExit()
    }
}

struct SandboxWithoutChildTests {
    @Test func invalidPidsAreNoMembers() throws {
        let temp = try TempFolder()
        let a = try temp.folder("A")
        let canary = try temp.folder("canary")
        for pid: pid_t in [0, -1, Int32.min] {
            #expect(!Sandbox.isSandboxed(pid))
            #expect(Sandbox.membership(of: pid, in: a, canary: canary) == .notMember(.invalidPid))
        }
    }

    @Test func liveIdentityOfThisProcessIsStable() {
        let first = ProcessIdentity.live(getpid())
        #expect(first != nil)
        #expect(ProcessIdentity.live(getpid()) == first)
    }

    @Test func canonicalDirectoryRule() {
        #expect(Sandbox.isCanonicalDirectory("/private/tmp"))
        #expect(!Sandbox.isCanonicalDirectory("/tmp"))
        #expect(!Sandbox.isCanonicalDirectory("tmp"))
        #expect(!Sandbox.isCanonicalDirectory(""))
        #expect(!Sandbox.isCanonicalDirectory("/private/tmp/"))
        #expect(!Sandbox.isCanonicalDirectory("/bin/sh"))
    }
}
