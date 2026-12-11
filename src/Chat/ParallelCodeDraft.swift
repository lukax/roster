import Foundation

struct ParallelCodeDraft {
    struct Function {
        let name: String
        let signature: String
    }

    let contract: String
    let functions: [Function]

    private static let format = "Use 2–4 distinct Python declarations, one per line: def name(...) -> type: # requirement. Put shared context before the declarations."

    init(_ text: String) throws {
        guard text.utf8.count <= 16_384 else { throw ChatFailure("Keep the shared contract under 16 KiB.") }
        contract = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var parsed: [Function] = []
        for rawLine in contract.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line == "def" || line.hasPrefix("def ") || line.hasPrefix("def\t") {
                guard let function = Self.declaration(line) else { throw ChatFailure(Self.format) }
                guard !parsed.contains(where: { $0.name == function.name }) else {
                    throw ChatFailure("Each function needs a distinct name; \(function.name) appears twice.")
                }
                guard parsed.count < 4 else { throw ChatFailure(Self.format) }
                parsed.append(function)
            } else if !parsed.isEmpty {
                throw ChatFailure(Self.format)
            }
        }
        guard parsed.count >= 2 else { throw ChatFailure(Self.format) }
        functions = parsed
    }

    private static let keywords: Set<String> = [
        "False", "None", "True", "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del",
        "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "nonlocal",
        "not", "or", "pass", "raise", "return", "try", "while", "with", "yield"
    ]

    private static func declaration(_ line: String) -> Function? {
        guard let opening = line.firstIndex(of: "(") else { return nil }
        let name = line[..<opening].dropFirst(3).trimmingCharacters(in: .whitespaces)
        guard let initial = name.unicodeScalars.first, initial == "_" || initial.properties.isXIDStart,
              name.unicodeScalars.allSatisfy({ $0.properties.isXIDContinue }), !keywords.contains(name),
              let closing = delimiter(")", in: line[line.index(after: opening)...]) else { return nil }
        let arrow = line[line.index(after: closing)...].drop(while: { $0.isWhitespace })
        guard arrow.hasPrefix("->") else { return nil }
        let annotation = arrow.dropFirst(2)
        guard let colon = delimiter(":", in: annotation), annotation[..<colon].contains(where: { !$0.isWhitespace }) else { return nil }
        let comment = line[line.index(after: colon)...].drop(while: { $0.isWhitespace })
        guard comment.first == "#", comment.dropFirst().contains(where: { !$0.isWhitespace }) else { return nil }
        return Function(name: name, signature: String(line[...colon]))
    }

    // Find a signature boundary without mistaking punctuation in defaults or type arguments for it.
    private static func delimiter(_ target: Character, in text: Substring) -> String.Index? {
        var closers: [Character] = [], quote: Character?, escaped = false
        for i in text.indices {
            let c = text[i]
            if let current = quote {
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == current { quote = nil }
            } else if closers.isEmpty && c == target { return i }
            else {
                switch c {
                case "'", "\"": quote = c
                case "(": closers.append(")")
                case "[": closers.append("]")
                case "{": closers.append("}")
                case ")", "]", "}": guard closers.popLast() == c else { return nil }
                case ";", "#": return nil
                default: break
                }
            }
        }
        return nil
    }

    func assemble(_ replies: [String]) throws -> String {
        guard replies.count == functions.count else { throw ChatFailure("Missing or unexpected parallel worker replies.") }
        let parts = try zip(functions, replies).map { function, reply in
            guard reply.utf8.count <= 65_536 else { throw ChatFailure("The reply for \(function.name) exceeds 64 KiB.") }
            var lines = reply.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)[...]
            func stripBlankLines() {
                while let first = lines.first, first.allSatisfy(\.isWhitespace) { lines = lines.dropFirst() }
                while let last = lines.last, last.allSatisfy(\.isWhitespace) { lines = lines.dropLast() }
            }
            stripBlankLines()
            if let opener = lines.first?.trimmingCharacters(in: .whitespaces).lowercased(),
               ["```python", "```py", "```"].contains(opener) {
                lines = lines.dropFirst()
                guard lines.last?.trimmingCharacters(in: .whitespaces) == "```" else {
                    throw ChatFailure("The code fence for \(function.name) is incomplete.")
                }
                lines = lines.dropLast()
                stripBlankLines()
            }
            guard lines.first == Substring(function.signature) else {
                throw ChatFailure("Expected the exact signature: \(function.signature)")
            }
            var hasStatement = false
            for line in lines.dropFirst() {
                let content = line.drop(while: { $0 == " " || $0 == "\t" })
                guard !content.isEmpty else { continue }
                guard content.startIndex != line.startIndex, !content.hasPrefix("```") else {
                    throw ChatFailure("Expected only an indented body for \(function.name), with no prose or extra declarations.")
                }
                if !content.hasPrefix("#") { hasStatement = true }
            }
            guard hasStatement else { throw ChatFailure("The reply for \(function.name) has no function body.") }
            return lines.joined(separator: "\n")
        }
        return "Untested preview:\n\n```python\n" + parts.joined(separator: "\n\n") + "\n```"
    }
}
