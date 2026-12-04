import Darwin
import Foundation

public enum FreshFolder {
    public static func make(template: String) -> String? {
        guard template.hasPrefix("/"), template.hasSuffix("XXXXXX"), !template.utf8.contains(0) else { return nil }
        var bytes = Array(template.utf8CString)
        let made = bytes.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let start = buffer.baseAddress, mkdtemp(start) != nil else { return nil }
            return String(cString: start)
        }
        guard let folder = made, folder.count == template.count, folder.hasPrefix(template.dropLast(6)), folder != template else {
            return nil
        }
        return folder
    }
}

public struct TemporaryOutput: Equatable, Sendable {
    public let folder: String
    public let file: String

    public init(folder: String, file: String) {
        self.folder = folder
        self.file = file
    }

    public static func make(in base: String, prefix: String, name: String) -> TemporaryOutput? {
        guard base.hasPrefix("/"), !prefix.isEmpty, !prefix.contains("/"), !name.isEmpty, !name.contains("/") else { return nil }
        let parent = base.hasSuffix("/") ? base : base + "/"
        guard let folder = FreshFolder.make(template: parent + prefix + "XXXXXX") else { return nil }
        return TemporaryOutput(folder: folder, file: folder + "/" + name)
    }

    public func remove() {
        unlink(file)
        rmdir(folder)
    }
}
