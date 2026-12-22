import Foundation
import Darwin

// Directory creation is the permanent, exclusive reservation. No unlock or reset.
struct Ledger {
    let root: URL

    static func fixed() throws -> Ledger {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { throw Halt.journal }
        let support = URL(fileURLWithPath:String(cString:home)).appendingPathComponent("Library/Application Support")
        return Ledger(root:support.appendingPathComponent("ResumeMacAcceptance-46709-Fixture"))
    }

    func unused() throws {
        var info = stat()
        guard lstat(root.path,&info) == -1, errno == ENOENT else { throw Halt.journal }
    }

    private func sync(_ directory:URL) throws {
        let fd = open(directory.path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw Halt.journal }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw Halt.journal }
    }

    func reserve() throws {
        guard mkdir(root.path,0o700) == 0 else { throw Halt.journal }
        try sync(root.deletingLastPathComponent())
        try mark(.reserved)
    }

    enum Stage:String { case reserved, invocationPossible, unknown }
    func mark(_ stage:Stage) throws {
        let fd = open(root.appendingPathComponent(stage.rawValue).path,
                      O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,0o600)
        guard fd >= 0 else { throw Halt.journal }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw Halt.journal }
        try sync(root)
    }
}
