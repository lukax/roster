import Foundation

struct PackagingError: LocalizedError, CustomStringConvertible {
    let description: String
    var errorDescription: String? { description }
    init(_ message: String) { description = message }
}

@discardableResult
func runTool(_ executable: String, _ arguments: [String], captureOutput: Bool = false) throws -> String {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: executable)
    child.arguments = arguments
    let pipe = captureOutput ? Pipe() : nil
    if let pipe { child.standardOutput = pipe }
    try child.run()
    let output = pipe?.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    guard child.terminationReason == .exit, child.terminationStatus == 0 else {
        throw PackagingError("\(executable) failed (status \(child.terminationStatus))")
    }
    guard let output else { return "" }
    guard let text = String(data: output, encoding: .utf8) else { throw PackagingError("Invalid UTF-8 from \(executable)") }
    return text
}

@main enum RuntimeTool {
    static func main() {
        let args = CommandLine.arguments.dropFirst()
        do {
            switch args.first {
            case "stage": try stageImages(Array(args.dropFirst()))
            case "probe": try probeRuntime(Array(args.dropFirst()))
            default: throw PackagingError("Usage: runtime-tool stage|probe ...")
            }
        } catch {
            FileHandle.standardError.write(Data("runtime-tool: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
