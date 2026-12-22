import Darwin
import Foundation

final class InstanceLock {
    private let fd: Int32
    init() throws {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("ResumeMacIntegrated0411")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        fd = open(root.appendingPathComponent("instance.lock").path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            throw CocoaError(.fileLocking)
        }
    }
    deinit { close(fd) }
}
