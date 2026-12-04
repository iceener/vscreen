import Darwin
import Foundation
import ServiceCore
import Testing

private func exists(_ path: String) -> Bool {
    var status = stat()
    return lstat(path, &status) == 0
}

@Suite struct FreshFolderTests {
    @Test func theFolderHasTheTemplateWithSixNewSigns() throws {
        let temp = try TempFolder()
        let folder = try #require(FreshFolder.make(template: temp.path + "/job-XXXXXX"))
        defer { rmdir(folder) }
        #expect(folder.hasPrefix(temp.path + "/job-"))
        #expect(folder.count == temp.path.count + 11)
        #expect(!folder.hasSuffix("XXXXXX"))
        #expect(exists(folder))
    }

    @Test(arguments: ["", "relative-XXXXXX", "/private/tmp/no-marks", "/private/tmp/vscreen-no-such-base/x-XXXXXX"])
    func anUnclearTemplateGivesNoFolder(template: String) {
        #expect(FreshFolder.make(template: template) == nil)
    }
}

@Suite struct TemporaryOutputTests {
    @Test func theFileIsInsideAFreshFolderOfTheBase() throws {
        let temp = try TempFolder()
        let output = try #require(TemporaryOutput.make(in: temp.path, prefix: "vscreen-record-", name: "record.mov"))
        defer { output.remove() }
        #expect(output.folder.hasPrefix(temp.path + "/vscreen-record-"))
        #expect(output.file == output.folder + "/record.mov")
        var status = stat()
        #expect(lstat(output.folder, &status) == 0)
        #expect(status.st_mode & S_IFMT == S_IFDIR)
        #expect(status.st_mode & 0o777 == 0o700)
        #expect(!exists(output.file))
    }

    @Test func aBaseWithATrailingSlashGivesTheSameShape() throws {
        let temp = try TempFolder()
        let output = try #require(TemporaryOutput.make(in: temp.path + "/", prefix: "vscreen-record-", name: "record.mov"))
        defer { output.remove() }
        #expect(output.folder.hasPrefix(temp.path + "/vscreen-record-"))
        #expect(!output.folder.contains("//"))
    }

    @Test func twoOutputsNeverShareAFolder() throws {
        let temp = try TempFolder()
        let first = try #require(TemporaryOutput.make(in: temp.path, prefix: "a-", name: "x"))
        let second = try #require(TemporaryOutput.make(in: temp.path, prefix: "a-", name: "x"))
        defer { first.remove(); second.remove() }
        #expect(first.folder != second.folder)
    }

    @Test(arguments: [
        ("", "p-", "x"), ("relative", "p-", "x"), ("/private/tmp", "", "x"), ("/private/tmp", "a/b-", "x"),
        ("/private/tmp", "p-", ""), ("/private/tmp", "p-", "a/b"), ("/private/tmp/vscreen-no-such-base", "p-", "x"),
    ])
    func anUnclearPlaceGivesNoOutput(base: String, prefix: String, name: String) {
        #expect(TemporaryOutput.make(in: base, prefix: prefix, name: name) == nil)
    }

    @Test func removeTakesTheFileAndTheEmptyFolder() throws {
        let temp = try TempFolder()
        let output = try #require(TemporaryOutput.make(in: temp.path, prefix: "p-", name: "movie"))
        try Data("m".utf8).write(to: URL(fileURLWithPath: output.file))
        output.remove()
        #expect(!exists(output.file))
        #expect(!exists(output.folder))
        #expect(exists(temp.path))
    }

    @Test func removeNeverTakesAFolderThatHoldsSomethingElse() throws {
        let temp = try TempFolder()
        let project = try temp.folder("project")
        let source = try temp.file("project/source.swift", "keep")
        _ = try temp.folder("project/Sources")
        let nested = try temp.file("project/Sources/deep.swift", "keep")
        let movie = try temp.file("project/record.mov", "m")
        TemporaryOutput(folder: project, file: movie).remove()
        #expect(!exists(movie))
        #expect(exists(project))
        #expect(exists(source))
        #expect(exists(nested))
    }

    @Test func removeOfAFolderGivenAsTheFileChangesNothing() throws {
        let temp = try TempFolder()
        let project = try temp.folder("project")
        let source = try temp.file("project/source.swift", "keep")
        TemporaryOutput(folder: temp.path, file: project).remove()
        #expect(exists(project))
        #expect(exists(source))
        #expect(exists(temp.path))
    }
}
