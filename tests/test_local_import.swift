import Foundation

// A single F32 tensor, with real GGUF framing but only 32 bytes of synthetic weights.
private func gguf(shard: UInt16? = nil) -> Data {
    var data = Data("GGUF".utf8)
    func number<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    func string(_ value: String) {
        number(UInt64(value.utf8.count)); data.append(contentsOf: value.utf8)
    }
    number(UInt32(3)); number(UInt64(1)); number(UInt64(shard == nil ? 1 : 3))
    string("general.architecture"); number(UInt32(8)); string("llama")
    if let shard {
        string("split.no"); number(UInt32(2)); number(shard)
        string("split.count"); number(UInt32(2)); number(UInt16(2))
    }
    string("weight\(shard ?? 0)"); number(UInt32(1)); number(UInt64(8)); number(UInt32(0)); number(UInt64(0))
    data.append(Data(repeating: 0, count: (32 - data.count % 32) % 32 + 32))
    return data
}

@main struct LocalImportCheck {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func checkNames(_ fixture: String) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let registry = root.appendingPathComponent("LocalModels/installed")
        try fm.createDirectory(at: registry, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        var expected = [String: String]()
        for (index, line) in try String(contentsOfFile: fixture, encoding: .utf8).split(separator: "\n").enumerated() {
            let fields = line.components(separatedBy: "\t")
            guard fields.count == 3, ["gguf", "mlx"].contains(fields[0]) else { throw Failure(message: "Invalid fixture: \(line)") }
            let key = String(format: "%04x", index)
            let record = Hub.RegistryEntry(name: "receipt", path: root.appendingPathComponent(fields[1]).path,
                                           sizes: nil, backend: fields[0] == "mlx" ? "mlx" : nil)
            try JSONEncoder().encode(record).write(to: registry.appendingPathComponent("\(key).json"))
            expected["hub-" + key] = fields[2]
        }
        let models = LocalModel.candidates(in: root, registeredHubIDs: [])
        let names = Dictionary(uniqueKeysWithValues: models.map { ($0.id, $0.name) })
        for (id, name) in expected where names[id] != name {
            throw Failure(message: "\(id): expected library name \(name), got \(names[id] ?? "<missing>")")
        }
    }

    static func main() throws {
        let args = CommandLine.arguments
        if args.count == 3, args[1] == "--check-names" { try checkNames(args[2]); return }
        if args.dropFirst().first == "--folders" {
            // Drive the production index in separate processes to exercise saved
            // grants and restart behavior. Refuse to touch a real library.
            let home = FileManager.default.homeDirectoryForCurrentUser
            guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == home.path,
                  FileManager.default.fileExists(atPath: home.appendingPathComponent(".folder-test-home").path)
            else { throw Failure(message: "Folder fixture requires its isolated home") }
            switch Array(args.dropFirst(2)) {
            case ["scan"]: try ModelFolderIndex.scan()
            case let operation where operation.count == 2 && operation[1].hasPrefix(home.path + "/"):
                let root = URL(fileURLWithPath: operation[1], isDirectory: true)
                switch operation[0] {
                case "add": try ModelFolderIndex.add(root)
                case "remove": try ModelFolderIndex.remove(root)
                default: throw Failure(message: "Unknown folder operation")
                }
            default: throw Failure(message: "Expected a folder test operation")
            }
            return
        }
        if args.count > 1 {
            guard (args.count == 3 || args.count == 4), args[1] == "--write-fixture", args[2].hasPrefix("/"),
                  URL(fileURLWithPath: args[2]).pathExtension.lowercased() == "gguf",
                  args.count == 3 || ["0", "1"].contains(args[3]) else {
                throw Failure(message: "Usage: \(args[0]) [--write-fixture ABSOLUTE_GGUF_PATH [0|1]]")
            }
            try gguf(shard: args.count == 4 ? UInt16(args[3]) : nil).write(to: URL(fileURLWithPath: args[2]), options: .withoutOverwriting)
            return
        }
        let fm = FileManager.default, home = fm.homeDirectoryForCurrentUser
        guard let fixed = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"], fixed == home.path,
              !fm.fileExists(atPath: home.appendingPathComponent("Models").path) else {
            throw Failure(message: "Requires a fresh isolated home")
        }
        let source = home.appendingPathComponent("Offline models", isDirectory: true)
        let nested = source.appendingPathComponent("subfolder", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let single = source.appendingPathComponent("tiny.gguf")
        let first = nested.appendingPathComponent("split-00001-of-00002.gguf")
        let second = nested.appendingPathComponent("split-00002-of-00002.gguf")
        let bytes = gguf(), part1 = gguf(shard: 0), part2 = gguf(shard: 1)
        try bytes.write(to: single); try part1.write(to: first); try part2.write(to: second)
        let projector = nested.appendingPathComponent("mmproj-tiny.gguf")
        try bytes.write(to: projector)
        let alias = source.appendingPathComponent("alias.gguf")
        try fm.createSymbolicLink(at: alias, withDestinationURL: single)
        guard try Hub.localModels(at: single).map(\.path) == [single.path],
              try Hub.localModels(at: second).map(\.path) == [first.path] else {
            throw Failure(message: "Selecting a file must resolve the launchable entrypoint")
        }
        let found = try Hub.localModels(at: source).map(\.path)
        guard found.sorted() == [single.path, first.path].sorted() else {
            throw Failure(message: "Folder discovery should return each launchable model once: \(found)")
        }

        let registry = Hub.models.appendingPathComponent("LocalModels/installed")
        let owned = Hub.models.appendingPathComponent("Hub/LocalImports").path + "/"
        func receipts() throws -> Set<URL> {
            Set(try fm.contentsOfDirectory(at: registry, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" })
        }
        func installed(_ receipt: URL, _ sizes: [Int64]) throws -> URL {
            guard let record = Hub.registryEntry(at: receipt), record.sizes == sizes, record.path.hasPrefix(owned),
                  Hub.installedEntry(record.path, sizes: sizes) else {
                throw Failure(message: "Library cannot admit \(receipt.lastPathComponent) as a managed model")
            }
            return URL(fileURLWithPath: record.path)
        }
        func reject(_ url: URL) throws {
            do { try Hub.importLocal(url) } catch { return }
            throw Failure(message: "Unexpectedly imported \(url.lastPathComponent)")
        }

        try Hub.importLocal(single)
        let before = try receipts()
        guard before.count == 1, let receipt = before.first else { throw Failure(message: "Expected one receipt") }
        let managed = try installed(receipt, [Int64(bytes.count)])
        try Hub.importLocal(single)
        guard try receipts() == before, try installed(receipt, [Int64(bytes.count)]) == managed else {
            throw Failure(message: "A repeated import changed the model identity")
        }

        try fm.removeItem(at: second)
        try reject(first) // Changed since discovery: the sibling is now missing.
        try Data(repeating: 0, count: part2.count).write(to: second)
        try reject(first) // Same expected length, but the sibling no longer contains a GGUF header.
        try reject(second); try reject(projector); try reject(alias)
        let corrupt = nested.appendingPathComponent("broken.gguf")
        try Data("GGUF".utf8).write(to: corrupt); try reject(corrupt)
        guard try receipts() == before else { throw Failure(message: "Failed imports left library receipts") }

        try part2.write(to: second)
        try Hub.importLocal(first)
        let after = try receipts(), added = after.subtracting(before)
        guard after.count == 2, added.count == 1, let splitReceipt = added.first else {
            throw Failure(message: "A shard family must produce just one additional receipt")
        }
        let managedFirst = try installed(splitReceipt, [Int64(part1.count), Int64(part2.count)])
        let managedSecond = managedFirst.deletingLastPathComponent().appendingPathComponent(second.lastPathComponent)
        // In-place edits followed by removal distinguish independent copies from links back to the selection.
        let writer = try FileHandle(forWritingTo: single)
        try writer.write(contentsOf: Data([0])); try writer.close()
        try fm.removeItem(at: source)
        guard try Data(contentsOf: managed) == bytes, try Data(contentsOf: managedFirst) == part1,
              try Data(contentsOf: managedSecond) == part2 else { throw Failure(message: "Import depends on source files") }
        print("Verified offline discovery, managed single/sharded imports, rejection and repeat import.")
    }
}
