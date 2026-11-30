import Darwin
import Foundation

// Synchronous kernel queries; probe periodically off the main actor, not from View.body.
enum ExternalTransfer {
    enum State: Equatable, Sendable { case running, paused }

    private struct FileID: Hashable { let device: UInt32, inode: UInt64 }
    private struct Writer {
        let pid: pid_t, seconds: UInt64, microseconds: UInt64, state: State
        var token: audit_token_t
    }
    private struct Unavailable: LocalizedError {
        var errorDescription: String? { "Cannot verify a single Hugging Face writer for this model. No signal was sent." }
    }

    static func state(modelDirectory: URL, partialFiles: [URL]) -> State? {
        writer(modelDirectory, partialFiles)?.state
    }

    static func setPaused(_ paused: Bool, modelDirectory: URL, partialFiles: [URL]) throws {
        guard var found = writer(modelDirectory, partialFiles),
              let current = inspect(found.pid, token: found.token, directory: modelDirectory.path,
                                    files: partialIDs(modelDirectory, partialFiles)),
              current.seconds == found.seconds, current.microseconds == found.microseconds else { throw Unavailable() }
        guard current.state != (paused ? .paused : .running) else { return }
        // Unlike kill(pid), the kernel checks the process generation even if the target
        // exits or execs in the interval between inspection and signal delivery.
        guard proc_signal_with_audittoken(&found.token, paused ? SIGSTOP : SIGCONT) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func partialIDs(_ directory: URL, _ files: [URL]) -> Set<FileID> {
        let root = directory.resolvingSymlinksInPath().appendingPathComponent(".cache/huggingface/download").path + "/"
        var result = Set<FileID>()
        for file in files where file.isFileURL && file.pathExtension == "incomplete" {
            let path = file.resolvingSymlinksInPath().path
            var s = stat()
            // A single-link regular inode identifies the exact cache entry, not a hard link
            // opened elsewhere. Don't follow cache symlinks to a file outside this model.
            guard path.hasPrefix(root), lstat(file.path, &s) == 0, s.st_nlink == 1,
                  s.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { continue }
            result.insert(FileID(device: UInt32(bitPattern: s.st_dev), inode: s.st_ino))
        }
        return result
    }

    private static func writer(_ directory: URL, _ partials: [URL]) -> Writer? {
        let files = partialIDs(directory, partials)
        guard !files.isEmpty else { return nil }
        // One process-table snapshot; inspect arguments and descriptors only for likely writers.
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())], size = 0
        let stride = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return nil }
        var table = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 8)
        size = table.count * stride
        guard sysctl(&mib, 4, &table, &size, nil, 0) == 0 else { return nil }
        var found: Writer?
        for i in 0..<(size / stride) {
            let pid = table[i].kp_proc.p_pid
            guard pid > 1, pid != getpid() else { continue }
            let possible = withUnsafeBytes(of: &table[i].kp_proc.p_comm) { bytes in
                let name = bytes.bindMemory(to: CChar.self).baseAddress!
                return strncasecmp(name, "python", 6) == 0 || strcmp(name, "hf") == 0 || strcmp(name, "huggingface-cli") == 0
            }
            guard possible, let token = auditToken(pid), let match = inspect(pid, token: token, directory: directory.path, files: files) else { continue }
            guard found == nil else { return nil }
            found = match
        }
        return found
    }

    private static func auditToken(_ pid: pid_t) -> audit_token_t? {
        var port = mach_port_name_t(MACH_PORT_NULL)
        guard task_name_for_pid(mach_task_self_, pid, &port) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, port) }
        var token = audit_token_t()
        let words = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(words)
        let status = withUnsafeMutablePointer(to: &token) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: words) { task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count) }
        }
        return status == KERN_SUCCESS && count == words ? token : nil
    }

    private static func inspect(_ pid: pid_t, token: audit_token_t, directory: String, files: Set<FileID>) -> Writer? {
        var token = token, info = proc_bsdinfo()
        let length = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard !files.isEmpty, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, length) == length,
              info.pbi_pid == UInt32(pid), info.pbi_uid == getuid(), info.pbi_ruid == getuid(),
              info.pbi_flags & UInt32(PROC_FLAG_TRACED | PROC_FLAG_INEXIT) == 0 else { return nil }
        let state: State
        switch Int32(info.pbi_status) {
        case SRUN, SSLEEP: state = .running
        case SSTOP: state = .paused
        default: return nil
        }
        guard hasDirectoryArgument(pid, directory), hasWritableFile(pid, capacity: Int(info.pbi_nfiles), files: files) else { return nil }
        // Check the real executable, not argv[0]; this lookup also fails if the audit
        // token stopped identifying this execution during the preceding PID-based reads.
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard proc_pidpath_audittoken(&token, &path, UInt32(path.count)) > 0 else { return nil }
        let name = URL(fileURLWithPath: String(cString: path)).lastPathComponent.lowercased()
        if name != "hf", name != "huggingface-cli", name != "python" {
            guard name.hasPrefix("python") else { return nil }
            let version = name.dropFirst(6).split(separator: ".", omittingEmptySubsequences: false)
            guard !version.isEmpty, version.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        }
        return Writer(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec, state: state, token: token)
    }

    private static func hasDirectoryArgument(_ pid: pid_t, _ directory: String) -> Bool {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        let header = MemoryLayout<Int32>.size
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > header else { return false }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > header else { return false }
        // argc, executable C string, NUL padding, then exactly argc NUL-terminated
        // arguments. Environment entries and substrings must never authorize control.
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 1, let end = bytes[header..<size].firstIndex(of: 0) else { return false }
        var index = end
        while index < size, bytes[index] == 0 { index += 1 }
        for arg in 0..<argc {
            guard let end = bytes[index..<size].firstIndex(of: 0) else { return false }
            if arg > 0, bytes[index..<end].elementsEqual(directory.utf8) { return true }
            index = end + 1
        }
        return false
    }

    private static func hasWritableFile(_ pid: pid_t, capacity: Int, files: Set<FileID>) -> Bool {
        let stride = MemoryLayout<proc_fdinfo>.stride
        guard capacity > 0, capacity <= Int(Int32.max) / stride else { return false }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(capacity * stride))
        guard bytes > 0 else { return false }
        var node = vnode_fdinfo()
        let length = Int32(MemoryLayout<vnode_fdinfo>.size)
        for i in 0..<(Int(bytes) / stride) where fds[i].proc_fdtype == PROX_FDTYPE_VNODE {
            guard proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDVNODEINFO, &node, length) == length,
                  node.pfi.fi_openflags & UInt32(FWRITE) != 0 else { continue }
            let s = node.pvi.vi_stat
            if files.contains(FileID(device: s.vst_dev, inode: s.vst_ino)) { return true }
        }
        return false
    }
}
