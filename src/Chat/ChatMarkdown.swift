import AppKit
import SwiftUI

// Data, not HTML: the browser and the native transcript render the same completed reply.
enum ChatMarkdown {
    enum Kind: String, Encodable { case paragraph, heading, bullet, ordered, quote, code, table, rule }

    struct Run: Encodable {
        var text: String
        var bold = false
        var italic = false
        var code = false
        var href: String?
    }

    struct Block: Encodable {
        let kind: Kind
        var level: Int?
        var label: String?
        var runs: [Run] = []
        var rows: [[[Run]]]?
    }

    static func parse(_ source: String) -> [Block] {
        guard !source.isEmpty else { return [] }
        func literalReply() -> [Block] { [Block(kind: .paragraph, runs: [Run(text: source)])] }
        guard source.utf8.count <= 262_144 else { return literalReply() }
        let lines = source.split(maxSplits: 4096, omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }
        guard lines.count <= 4096 else { return literalReply() }
        var blocks: [Block] = [], pending: [Substring] = []
        var i = 0, cellCount = 0
        func flush() {
            guard !pending.isEmpty else { return }
            blocks.append(Block(kind: .paragraph, runs: inline(pending.joined(separator: "\n"))))
            pending.removeAll(keepingCapacity: true)
        }
        while i < lines.count {
            guard blocks.count < 768 else { return literalReply() }
            let line = lines[i], body = line.drop(while: { $0 == " " })
            i += 1
            if body.allSatisfy({ $0 == "\t" || $0 == " " }) { flush(); continue }
            // Four-space indentation isn't a list, heading, or fence in this subset.
            guard line.prefix(4) != "    " else { pending.append(line); continue }
            if let marker = body.first, marker == "`" || marker == "~" {
                let length = body.prefix(while: { $0 == marker }).count
                let info = body.dropFirst(length)
                if length >= 3 && !(marker == "`" && info.contains("`")) {
                    flush()
                    let start = i
                    while i < lines.count {
                        let candidate = lines[i].drop(while: { $0 == " " })
                        let closing = candidate.prefix(while: { $0 == marker })
                        if lines[i].prefix(4) != "    ", closing.count >= length,
                           candidate[closing.endIndex...].allSatisfy({ $0 == " " || $0 == "\t" }) { break }
                        i += 1
                    }
                    let code = start < i ? String(source[lines[start].startIndex..<lines[i - 1].endIndex]) : ""
                    let language = info.trimmingCharacters(in: .whitespaces)
                    blocks.append(Block(kind: .code, label: language.isEmpty ? nil : language, runs: [Run(text: code)]))
                    if i < lines.count { i += 1 }
                    continue
                }
            }
            if i < lines.count, line.contains("|"), let separator = tableCells(lines[i]),
               separator.allSatisfy({ cell in
                   var dashes = cell[...]
                   if dashes.first == ":" { dashes = dashes.dropFirst() }
                   if dashes.last == ":" { dashes = dashes.dropLast() }
                   return dashes.count >= 3 && dashes.allSatisfy { $0 == "-" }
               }), let header = tableCells(line), header.count == separator.count {
                flush(); i += 1
                var rows = [header.map(inline)]
                cellCount += header.count
                while i < lines.count, let cells = tableCells(lines[i]), cells.count == header.count {
                    cellCount += cells.count
                    guard cellCount <= 2048 else { return literalReply() }
                    rows.append(cells.map(inline)); i += 1
                }
                blocks.append(Block(kind: .table, rows: rows)); continue
            }
            if let marker = body.first, marker == "*" || marker == "-" || marker == "_",
               body.allSatisfy({ $0 == marker || $0 == " " || $0 == "\t" }),
               body.lazy.filter({ $0 == marker }).prefix(3).count == 3 {
                flush(); blocks.append(Block(kind: .rule)); continue
            }
            if body.first == "#" {
                let hashes = body.prefix(while: { $0 == "#" }), rest = body[hashes.endIndex...]
                if hashes.count <= 6, rest.isEmpty || rest.first!.isWhitespace {
                    flush(); blocks.append(Block(kind: .heading, level: hashes.count, runs: inline(String(rest.drop(while: \.isWhitespace))))); continue
                }
            }
            if body.first == ">" {
                flush()
                var quote = [String(body.dropFirst().drop(while: { $0 == " " }))]
                while i < lines.count, lines[i].first == ">" {
                    quote.append(String(lines[i].dropFirst().drop(while: { $0 == " " }))); i += 1
                }
                blocks.append(Block(kind: .quote, runs: inline(quote.joined(separator: "\n")))); continue
            }
            if let marker = body.first, marker == "-" || marker == "+" || marker == "*",
               body.dropFirst().first?.isWhitespace == true {
                flush(); blocks.append(Block(kind: .bullet, runs: inline(String(body.dropFirst().drop(while: \.isWhitespace))))); continue
            }
            let digits = body.prefix(while: { $0.isASCII && $0.isNumber })
            if !digits.isEmpty, digits.count <= 9 {
                let rest = body[digits.endIndex...]
                if rest.first == "." || rest.first == ")", rest.dropFirst().first?.isWhitespace == true {
                    flush(); blocks.append(Block(kind: .ordered, label: String(digits), runs: inline(String(rest.dropFirst().drop(while: \.isWhitespace))))); continue
                }
            }
            pending.append(line)
        }
        flush()
        return blocks
    }

    private static func tableCells(_ line: Substring) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        var cells: [String] = [], start = trimmed.startIndex, escaped = false, hadSeparator = false
        for i in trimmed.indices {
            let c = trimmed[i]
            if escaped { escaped = false; continue }
            if c == "\\" { escaped = true; continue }
            if c == "|" {
                hadSeparator = true
                if i != trimmed.startIndex { cells.append(trimmed[start..<i].trimmingCharacters(in: .whitespaces)) }
                guard cells.count <= 32 else { return nil }
                start = trimmed.index(after: i)
            }
        }
        guard hadSeparator else { return nil }
        if start < trimmed.endIndex { cells.append(trimmed[start...].trimmingCharacters(in: .whitespaces)) }
        return cells.isEmpty || cells.count > 32 ? nil : cells
    }

    private static func inline(_ text: String) -> [Run] {
        guard text.utf8.count <= 32_768, text.utf8.contains(where: { $0 == 42 || $0 == 95 || $0 == 96 || $0 == 91 || $0 == 92 }) else { return [Run(text: text)] }
        var parser = InlineParser(bytes: Array(text.utf8), budget: text.utf8.count * 12 + 64)
        do { try parser.scan(0..<parser.bytes.count, style: Run(text: ""), depth: 0); return parser.runs }
        catch { return [Run(text: text)] }
    }

    // Only explicitly supported syntax consumes delimiters. In particular, never pass
    // arbitrary model output to a Markdown importer that can discard HTML or load attachments.
    private struct InlineParser {
        let bytes: [UInt8]
        var budget: Int
        var runs: [Run] = []
        enum Exhausted: Error { case limit }

        mutating func step() throws {
            budget -= 1
            if budget < 0 { throw Exhausted.limit }
        }

        func string(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }

        mutating func emit(_ range: Range<Int>, _ style: Run) throws {
            guard !range.isEmpty else { return }
            guard runs.count < 512 else { throw Exhausted.limit }
            var run = style; run.text = string(range); runs.append(run)
        }

        func space(_ byte: UInt8) -> Bool { byte == 32 || (9...13).contains(byte) }
        func word(_ byte: UInt8) -> Bool { byte >= 128 || (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) }

        mutating func closing(_ index: Int, before end: Int, open: UInt8, close: UInt8) throws -> Int? {
            var i = index, depth = 1
            while i < end {
                try step()
                if bytes[i] == 92 { i += 2; continue }
                if bytes[i] == open { depth += 1 }
                if bytes[i] == close { depth -= 1; if depth == 0 { return i } }
                i += 1
            }
            return nil
        }

        mutating func scan(_ range: Range<Int>, style: Run, depth: Int) throws {
            guard depth < 8 else { throw Exhausted.limit }
            let end = range.upperBound
            var i = range.lowerBound, plain = i
            while i < end {
                try step()
                let marker = bytes[i]
                // Keep literal angle-bracket constructs (including HTML attributes)
                // opaque. A Markdown-looking link inside a tag isn't a user link.
                if marker == 60, i + 1 < end, word(bytes[i + 1]) || bytes[i + 1] == 47 || bytes[i + 1] == 33 {
                    var j = i + 2, quote: UInt8?
                    while j < end {
                        try step()
                        let c = bytes[j]; j += 1
                        if let q = quote { if c == q { quote = nil } }
                        else if c == 34 || c == 39 { quote = c }
                        else if c == 62 { break }
                    }
                    i = j; continue
                }
                if marker == 92, i + 1 < end, (33...126).contains(bytes[i + 1]), !word(bytes[i + 1]) {
                    try emit(plain..<i, style); i += 2; try emit((i - 1)..<i, style); plain = i; continue
                }
                let image = marker == 33 && i + 1 < end && bytes[i + 1] == 91
                if image || marker == 91 {
                    let labelStart = i + (image ? 2 : 1)
                    if let labelEnd = try closing(labelStart, before: end, open: 91, close: 93), labelEnd + 1 < end,
                       bytes[labelEnd + 1] == 40, let finish = try closing(labelEnd + 2, before: end, open: 40, close: 41) {
                        let destination = (labelEnd + 2)..<finish
                        if !image, style.href == nil, labelStart < labelEnd, destination.count <= 4096,
                           let href = ChatMarkdown.safeLink(string(destination)) {
                            try emit(plain..<i, style)
                            var link = style; link.href = href
                            try scan(labelStart..<labelEnd, style: link, depth: depth + 1); plain = finish + 1
                        }
                        i = finish + 1; continue
                    }
                }
                guard marker == 42 || marker == 95 || marker == 96 else { i += 1; continue }
                var after = i + 1
                while after < end, bytes[after] == marker { after += 1 }
                let width = after - i, code = marker == 96
                guard after < end, code || (width <= 3 && !space(bytes[after]) && !(marker == 95 && i > range.lowerBound && word(bytes[i - 1]))) else { i = after; continue }
                var j = after, matched = false
                while j < end {
                    try step()
                    if !code, bytes[j] == 92 { j += 2; continue }
                    guard bytes[j] == marker else { j += 1; continue }
                    var close = j + 1
                    while close < end, bytes[close] == marker { try step(); close += 1 }
                    if close - j == width, code || (!space(bytes[j - 1]) && !(marker == 95 && close < end && word(bytes[close]))) {
                        try emit(plain..<i, style)
                        var next = style
                        if code { next.code = true; try emit(after..<j, next) }
                        else {
                            if width >= 2 { next.bold = true }; if width != 2 { next.italic = true }
                            try scan(after..<j, style: next, depth: depth + 1)
                        }
                        i = close; plain = close; matched = true; break
                    }
                    j = close
                }
                if !matched { i = after }
            }
            try emit(plain..<end, style)
        }
    }

    private static func safeLink(_ target: String) -> String? {
        guard !target.contains("\\"), target.unicodeScalars.allSatisfy({ !$0.properties.isWhitespace && !CharacterSet.controlCharacters.contains($0) }),
              let parts = URLComponents(string: target), let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, let url = parts.url else { return nil }
        return url.absoluteString
    }
}

struct ChatMarkdownView: View {
    let blocks: [ChatMarkdown.Block]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks.indices, id: \.self) { i in blockView(blocks[i]) }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    private func text(_ runs: [ChatMarkdown.Run]) -> Text {
        var result = AttributedString()
        for run in runs {
            var part = AttributedString(run.text)
            var intent: InlinePresentationIntent = []
            if run.bold { intent.insert(.stronglyEmphasized) }
            if run.italic { intent.insert(.emphasized) }
            if run.code {
                intent.insert(.code)
                part.font = .body.monospaced()
                part.backgroundColor = Color.primary.opacity(0.07)
            }
            part.inlinePresentationIntent = intent
            if let href = run.href { part.link = URL(string: href) }
            result.append(part)
        }
        return Text(result)
    }

    @ViewBuilder private func blockView(_ block: ChatMarkdown.Block) -> some View {
        switch block.kind {
        case .paragraph: text(block.runs).lineSpacing(3)
        case .heading:
            text(block.runs).font(block.level == 1 ? .title2.bold() : block.level == 2 ? .title3.bold() : .headline)
                .tracking(-0.01)
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)
        case .bullet, .ordered:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: block.kind == .bullet ? "•" : (block.label ?? "1") + ".").foregroundStyle(.secondary)
                text(block.runs).lineSpacing(2)
            }.accessibilityElement(children: .combine)
        case .quote:
            text(block.runs).lineSpacing(2).foregroundStyle(.secondary).padding(.leading, 11)
                .overlay(alignment: .leading) { Capsule().fill(Color.accentColor.opacity(0.45)).frame(width: 2.5) }
        case .rule: Divider()
        case .code:
            MarkdownCodeBlock(language: block.label, code: block.runs.first?.text ?? "")
        case .table:
            if let rows = block.rows {
                ScrollView(.horizontal) {
                    Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 5) {
                        ForEach(rows.indices, id: \.self) { r in
                            GridRow {
                                ForEach(rows[r].indices, id: \.self) { c in
                                    text(rows[r][c]).fontWeight(r == 0 ? .semibold : .regular)
                                        .frame(maxWidth: 280, alignment: .leading)
                                        .accessibilityAddTraits(r == 0 ? .isHeader : [])
                                }
                            }
                            if r == 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                        }
                    }.padding(.vertical, 2)
                }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .padding(10).rowSurface()
            }
        }
    }
}

private struct MarkdownCodeBlock: View {
    private final class CopyState: ObservableObject { @Published var copied = false }
    @StateObject private var copyState = CopyState()
    let language: String?
    let code: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(verbatim: language ?? "Code").font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    guard !copyState.copied else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copyState.copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        copyState.copied = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copyState.copied ? "checkmark" : "doc.on.doc")
                            .contentTransition(.symbolEffect(.replace))
                        Text(copyState.copied ? "Copied" : "Copy")
                    }
                    .font(.caption)
                    .foregroundStyle(copyState.copied ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                }
                .buttonStyle(.plain)
                .hoverSurface(cornerRadius: 4)
                .help(copyState.copied ? "Copied" : "Copy code")
                .accessibilityLabel(copyState.copied ? "Copied code" : "Copy code")
            }.padding(.horizontal, 10).padding(.vertical, 6)
            Divider().opacity(0.6)
            ScrollView(.horizontal) {
                Text(verbatim: code).font(.callout.monospaced()).fixedSize(horizontal: true, vertical: true)
                    .padding(10)
            }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }.codeWellSurface()
    }
}
