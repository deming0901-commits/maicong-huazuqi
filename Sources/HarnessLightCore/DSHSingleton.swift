import Foundation

/// DeepSeek Harness keeps Electron's single-instance lock in its userData
/// directory. Launching while a previous process still owns it makes the new
/// process quit immediately (and show an error), which is the "bounce + sound,
/// no window" symptom. Check the owner first; only clean a stale lock.
public enum DSHSingleton {
    private static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/@deepseek-ai/dsh-desktop", isDirectory: true)
    }

    public static var lockURL: URL { directory.appendingPathComponent("SingletonLock") }
    private static var socketURL: URL { directory.appendingPathComponent("SingletonSocket") }
    private static var cookieURL: URL { directory.appendingPathComponent("SingletonCookie") }

    /// PID parsed from the lock symlink target ("MacBook-Pro-12345").
    public static func ownerPID() -> pid_t? {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: lockURL.path) else {
            return nil
        }
        guard let suffix = target.split(separator: "-").last, let pid = pid_t(suffix) else { return nil }
        return pid
    }

    public static func isAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// Executable path of the lock owner, used before signalling it so a
    /// recycled PID can never hit an unrelated process.
    public static func processPath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    public static var ownerIsAlive: Bool {
        guard let pid = ownerPID() else { return false }
        return isAlive(pid)
    }

    /// All live processes running the DeepSeek Harness executable, including
    /// the desktop host child. The single-instance socket can outlive the
    /// SingletonLock symlink, so this is the authoritative "is an instance
    /// still around?" check.
    public static func harnessProcesses() -> [(pid: pid_t, path: String)] {
        let capacity = 8192
        var pids = [pid_t](repeating: 0, count: capacity)
        let bytes = proc_listpids(
            UInt32(PROC_ALL_PIDS), 0, &pids,
            Int32(capacity * MemoryLayout<pid_t>.size)
        )
        guard bytes > 0 else { return [] }
        let count = Int(bytes) / MemoryLayout<pid_t>.size
        return pids.prefix(max(0, count)).compactMap { pid in
            guard pid > 1, let path = processPath(pid),
                  path.contains("DeepSeek Harness.app/Contents/MacOS/DeepSeek Harness")
            else { return nil }
            return (pid, path)
        }
    }

    /// Removes the singleton files when their owner is gone (or when no
    /// Harness process exists at all). Never touches a live instance.
    ///
    /// Returns whether anything was removed, so the caller can log it. A ghost
    /// Electron process can leave a dangling symlink behind: `fileExists` lies
    /// about those, so the symlink itself has to be checked too.
    @discardableResult
    public static func cleanStaleLock(force: Bool = false) -> Bool {
        if !force {
            // Any live process anywhere in the bundle means the lock is not
            // stale, even if the symlink owner looks dead.
            guard harnessProcesses().isEmpty else { return false }
            if let pid = ownerPID(), isAlive(pid) { return false }
        }
        var removed = false
        for url in [lockURL, socketURL, cookieURL] {
            let exists = (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
                || FileManager.default.fileExists(atPath: url.path)
            guard exists else { continue }
            if (try? FileManager.default.removeItem(at: url)) != nil { removed = true }
        }
        return removed
    }
}
