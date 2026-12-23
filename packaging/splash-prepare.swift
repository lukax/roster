import Darwin
import Foundation

@main struct PrepareSplash {
    static func run(_ args: [String]) throws {
        guard (4...5).contains(args.count) else { throw SplashPackage.Failure("usage: prepare-splash.sh FIRST_SHARD DRAFT_DIRECTORY TOKENIZER_DIRECTORY [PROJECTOR_GGUF]") }
        let model = URL(fileURLWithPath: args[1]).standardizedFileURL
        try SplashPackage.prepare(model: model, draft: URL(fileURLWithPath: args[2], isDirectory: true),
                                  tokenizer: URL(fileURLWithPath: args[3], isDirectory: true),
                                  projector: args.count == 5 ? URL(fileURLWithPath: args[4]) : nil)
        print(model.appendingPathExtension("splash").path)
    }
    static func main() async {
        // Route a terminal interrupt through the same cooperative cancellation as
        // the app, so private staging (and any partial full-volume copy) is removed.
        let signals = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            return DispatchSource.makeSignalSource(signal: number, queue: .global())
        }
        let work = Task.detached { try run(CommandLine.arguments) }
        for source in signals { source.setEventHandler { work.cancel() }; source.resume() }
        defer { for source in signals { source.cancel() } }
        do { try await work.value }
        catch is CancellationError { FileHandle.standardError.write(Data("Preparation cancelled\n".utf8)); exit(1) }
        catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
    }
}
