import Darwin
import Foundation
import Security

/// The caller supplies a release DMG whose digest has already been verified.
/// Applying the update does not launch the app or change any model job.
enum AppUpdateInstall {
    private static let bundleName = "Roster.app"
    private static let identifier = "local.roster.model-controls"
    private static let fm = FileManager.default
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    struct AlreadyInstalled: LocalizedError {
        let version: AppVersion
        var errorDescription: String? { "Roster \(version) is installed. Quit and reopen the app to use it." }
    }

    private static func localURL(_ url: URL) -> Bool {
        url.isFileURL && (url.host ?? "").isEmpty && !url.path.utf8.contains(0)
    }

    private static func canonical(_ url: URL) -> Bool {
        guard localURL(url), let path = realpath(url.path, nil) else { return false }
        defer { free(path) }
        return String(cString: path) == url.path
    }

    private static func canonicalFile(_ url: URL) -> Bool {
        var attributes = stat()
        return canonical(url) && lstat(url.path, &attributes) == 0 && attributes.st_mode & S_IFMT == S_IFREG
    }

    private static func bundleInfo(_ app: URL) throws -> [String: Any] {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        let executable = app.appendingPathComponent("Contents/MacOS/LocalModels")
        guard canonicalFile(plist), canonicalFile(executable), access(executable.path, X_OK) == 0,
              let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == identifier,
              info["CFBundlePackageType"] as? String == "APPL",
              info["CFBundleExecutable"] as? String == "LocalModels" else {
            throw Failure("Not a recognized Roster app bundle.")
        }
        return info
    }

    static func validateDestination(_ installed: URL) throws {
        let parent = installed.deletingLastPathComponent()
        let userApps = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        guard installed.lastPathComponent == bundleName,
              parent.path == "/Applications" || parent.path == userApps.path,
              canonical(installed), access(parent.path, W_OK | X_OK) == 0,
              access(installed.path, W_OK | X_OK) == 0 else {
            throw Failure("Automatic updates need a writable Roster.app in Applications or ~/Applications.")
        }
        let volume = try installed.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsReadOnlyKey])
        guard volume.volumeIsLocal == true, volume.volumeIsReadOnly == false else {
            throw Failure("Automatic updates need a local, writable installation.")
        }
        _ = try bundleInfo(installed)
    }

    private static func version(of info: [String: Any]) throws -> AppVersion {
        guard let text = info["CFBundleShortVersionString"] as? String, let version = AppVersion(installed: text) else {
            throw Failure("Roster's bundle version is invalid.")
        }
        return version
    }

    private static func supportedMinimum(_ value: Any?) -> Bool {
        guard let text = value as? String else { return false }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return false }
        var numbers = [0, 0, 0]
        for (index, part) in parts.enumerated() {
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(part) else { return false }
            numbers[index] = n
        }
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(
            majorVersion: numbers[0], minorVersion: numbers[1], patchVersion: numbers[2]))
    }

    private static func staticCode(_ app: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        let arch = [kSecCodeAttributeArchitecture as String: "arm64"] as CFDictionary
        guard SecStaticCodeCreateWithPathAndAttributes(app as CFURL, [], arch, &code) == errSecSuccess, let code else {
            throw Failure("Roster has no readable Apple Silicon signature.")
        }
        return code
    }

    private static func signingInfo(_ code: SecStaticCode) throws -> NSDictionary {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info else { throw Failure("Cannot read Roster's code signature.") }
        return info as NSDictionary
    }

    private static func cdHash(_ info: NSDictionary) throws -> Data {
        guard let hash = info[kSecCodeInfoUnique as String] as? Data, !hash.isEmpty else {
            throw Failure("Roster has no signed code directory.")
        }
        return hash
    }

    private struct Seal: Equatable {
        let hash: Data
        let team: String?
    }

    private static func verify(_ app: URL) throws -> Seal {
        let executable = app.appendingPathComponent("Contents/MacOS/LocalModels")
        guard let architectures = CFBundleCopyExecutableArchitecturesForURL(executable as CFURL) as? [NSNumber],
              architectures.contains(NSNumber(value: CPU_TYPE_ARM64)) else { throw Failure("Roster requires an Apple Silicon executable.") }
        let code = try staticCode(app)
        let info = try signingInfo(code)
        guard let flags = info[kSecCodeInfoFlags as String] as? NSNumber else { throw Failure("Roster is not signed.") }
        var rule = "identifier \"\(identifier)\""
        var signer: String?
        // CS_ADHOC is a CodeDirectory flag, not a certificate name or an absent TeamIdentifier.
        if flags.uint32Value & 0x2 == 0 {
            guard let team = info[kSecCodeInfoTeamIdentifier as String] as? String, team.utf8.count == 10,
                  team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else {
                throw Failure("Roster does not have a supported Developer ID signature.")
            }
            signer = team
            rule += " and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            rule += " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(team)\""
        }
        var requirement: SecRequirement?
        let deep = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures | kSecCSRestrictSymlinks)
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, deep, requirement) == errSecSuccess else {
            throw Failure("Roster's signature or sealed resources failed verification.")
        }
        return try Seal(hash: cdHash(info), team: signer)
    }

    private static func verifyPair(staged: URL, version expected: AppVersion, installed: URL, pin: Data) throws -> Seal {
        let candidate = try bundleInfo(staged)
        guard try version(of: candidate) == expected else {
            throw Failure("The staged release is not the expected Roster version.")
        }
        let installedInfo = try bundleInfo(installed)
        let current = try version(of: installedInfo)
        guard current < expected else {
            throw AlreadyInstalled(version: current)
        }
        guard supportedMinimum(candidate["LSMinimumSystemVersion"]) else { throw Failure("This release requires a different macOS version.") }
        if let perArch = candidate["LSMinimumSystemVersionByArchitecture"] {
            guard let minima = perArch as? [String: String], minima["arm64"].map(supportedMinimum) ?? true else {
                throw Failure("This release has an incompatible Apple Silicon macOS requirement.")
            }
        }
        let marker = "Contents/Resources/llama-capabilities"
        if fm.fileExists(atPath: installed.appendingPathComponent(marker).path),
           !canonicalFile(staged.appendingPathComponent(marker)) { throw Failure("This release would remove runtime capability overrides.") }
        if installedInfo["RosterSplashWorkerCDHash"] != nil && candidate["RosterSplashWorkerCDHash"] == nil {
            throw Failure("This release would remove the installed Splash worker. Choose a Roster release that includes Splash.")
        }
        let existing = try verify(installed), replacement = try verify(staged)
        guard replacement.hash == pin, existing.team == nil || replacement.team == existing.team else {
            throw Failure("Roster's publisher or verified release signature changed.")
        }
        return existing
    }

    private static func command(_ path: String, _ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure("\(URL(fileURLWithPath: path).lastPathComponent) failed (\(process.terminationStatus)).") }
    }

    // Keep both directory descriptors until discard/apply. A persisted or forged pathname is
    // not a receipt, and can never authorize deletion. Never recursively delete a stage root.
    private final class Stage {
        let parentFD: Int32
        let stageFD: Int32
        let name: String
        let installed: URL
        let bundle: URL

        init(installed: URL) throws {
            let parent = installed.deletingLastPathComponent()
            let name = ".roster-update-" + UUID().uuidString
            let p = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard p >= 0 else { throw Failure("Cannot open the Applications folder.") }
            guard mkdirat(p, name, 0o700) == 0 else { close(p); throw Failure("Cannot create a private update folder.") }
            let s = openat(p, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard s >= 0 else { unlinkat(p, name, AT_REMOVEDIR); close(p); throw Failure("Cannot open the update folder.") }
            parentFD = p; stageFD = s; self.name = name; self.installed = installed
            bundle = parent.appendingPathComponent(name).appendingPathComponent(bundleName)
        }

        deinit { close(stageFD); close(parentFD) }

        func located() -> Bool {
            var held = stat(), atName = stat(), parent = stat(), atParent = stat()
            return fstat(parentFD, &parent) == 0 && lstat(installed.deletingLastPathComponent().path, &atParent) == 0 &&
                parent.st_dev == atParent.st_dev && parent.st_ino == atParent.st_ino &&
                fstat(stageFD, &held) == 0 && held.st_uid == geteuid() && held.st_mode & 0o777 == 0o700 &&
                fstatat(parentFD, name, &atName, AT_SYMLINK_NOFOLLOW) == 0 && held.st_dev == atName.st_dev && held.st_ino == atName.st_ino
        }

        // Walk relative to held directory descriptors; never descend through links.
        private func removeTree(_ parent: Int32, _ name: String) {
            if unlinkat(parent, name, 0) == 0 { return }
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return }
            guard let directory = fdopendir(fd) else { close(fd); return }
            defer { closedir(directory) }
            while let entry = readdir(directory) {
                let child = withUnsafeBytes(of: &entry.pointee.d_name) {
                    String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
                }
                if child != "." && child != ".." { removeTree(fd, child) }
            }
            unlinkat(parent, name, AT_REMOVEDIR)
        }

        func clean() {
            guard located() else { return }
            removeTree(stageFD, bundleName)
            if located() { unlinkat(parentFD, name, AT_REMOVEDIR) }
        }
    }

    private struct Receipt {
        let stage: Stage
        let installed: Seal
        let hash: Data
    }
    private static let lock = NSLock()
    private static var receipts: [String: Receipt] = [:]

    static func stage(dmg: URL, version: AppVersion, installed: URL) throws -> URL {
        try validateDestination(installed)
        var image = stat()
        guard localURL(dmg), lstat(dmg.path, &image) == 0, image.st_mode & S_IFMT == S_IFREG else { throw Failure("Not a local release image.") }
        let stage = try Stage(installed: installed)
        var published = false
        defer { if !published { stage.clean() } }
        guard stage.located() else { throw Failure("Unsafe update folder.") }

        guard let temp = realpath(fm.temporaryDirectory.path, nil) else { throw Failure("Cannot resolve the temporary directory.") }
        let mount = URL(fileURLWithPath: String(cString: temp)).appendingPathComponent("roster-mount-" + UUID().uuidString)
        free(temp)
        guard mkdir(mount.path, 0o700) == 0 else { throw Failure("Cannot create a private disk-image mount point.") }
        // The private parent stays private even when hdiutil overlays its child with the image's permissions.
        let volume = mount.appendingPathComponent("volume")
        defer { rmdir(volume.path); rmdir(mount.path) } // never traverse a possibly mounted disk
        guard mkdir(volume.path, 0o700) == 0 else { throw Failure("Cannot create the disk-image mount point.") }
        try command("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", volume.path, "-quiet", dmg.path])
        var attached = true
        defer { if attached { try? command("/usr/bin/hdiutil", ["detach", "-force", "-quiet", volume.path]) } }
        let source = volume.appendingPathComponent(bundleName)
        guard canonical(source) else { throw Failure("The release image contains no Roster.app.") }
        let pin = try cdHash(signingInfo(staticCode(source))) // bind the copy to the read-only, digest-verified image
        try command("/usr/bin/ditto", [source.path, stage.bundle.path])
        try command("/usr/bin/hdiutil", ["detach", "-quiet", volume.path])
        attached = false
        let original = try verifyPair(staged: stage.bundle, version: version, installed: installed, pin: pin)
        lock.lock()
        receipts[stage.bundle.path] = Receipt(stage: stage, installed: original, hash: pin)
        lock.unlock()
        published = true
        return stage.bundle
    }

    static func apply(staged: URL, version: AppVersion, installed: URL) throws {
        lock.lock(); defer { lock.unlock() }
        guard localURL(staged), let receipt = receipts[staged.path], receipt.stage.installed.path == installed.path,
              receipt.stage.located(), canonical(staged) else { throw Failure("This update folder is no longer trusted.") }
        // Serialize with controller mutations, not with the lifetime of a launchd worker.
        // A running server keeps its mapped executable; future launches use the new bundle.
        let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Models/LocalModels")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.appendingPathComponent("lifecycle.lock").path,
                      O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK, 0o600)
        guard fd >= 0 else { throw Failure("Could not lock the model controller for the app update.") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw Failure("Invalid model controller lock.")
        }
        try validateDestination(installed)
        guard try verifyPair(staged: staged, version: version, installed: installed, pin: receipt.hash) == receipt.installed else {
            throw Failure("The installed app changed since the update was staged.")
        }
        let stage = receipt.stage
        guard stage.located() else { throw Failure("The private update folder moved during verification.") }
        guard renameatx_np(stage.stageFD, bundleName, stage.parentFD, bundleName, UInt32(RENAME_SWAP)) == 0 else {
            throw Failure("Could not atomically replace Roster.app: \(String(cString: strerror(errno))).")
        }
        receipts.removeValue(forKey: staged.path)
        stage.clean()
    }

    /// Arm once, after apply succeeds and immediately before quitting for that update.
    static func relaunchAfterExit(installed: URL) throws {
        guard canonical(installed), installed.pathExtension == "app" else {
            throw Failure("Cannot reopen the updated app at its installed path.")
        }
        let waiter = Process()
        waiter.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Pin the bundle directory as cwd. If another app replaces it while we wait,
        // don't launch the replacement. Never resolve an app by name or bundle ID.
        waiter.currentDirectoryURL = installed
        waiter.arguments = ["-c", """
            remaining=30
            while kill -0 "$1" 2>/dev/null; do
                [ "$remaining" -gt 0 ] || exit 1
                remaining=$((remaining - 1))
                /bin/sleep 1
            done
            [ . -ef "$2" ] || exit 1
            exec /usr/bin/open -g -a "$2" --args --after-update
            """, "roster-update", String(getpid()), installed.path]
        // A reused PID can only defer/expire the handoff, never trigger an early launch.
        waiter.standardInput = FileHandle.nullDevice
        waiter.standardOutput = FileHandle.nullDevice
        waiter.standardError = FileHandle.nullDevice
        try waiter.run()
    }

    static func discard(staged: URL, installed: URL) {
        lock.lock(); defer { lock.unlock() }
        guard localURL(staged), localURL(installed), let receipt = receipts[staged.path], receipt.stage.installed.path == installed.path else { return }
        receipts.removeValue(forKey: staged.path)
        receipt.stage.clean()
    }
}
