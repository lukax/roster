import Foundation

@main struct MarkdownCheck {
    static func main() throws {
        let source = """
        ## Results

        | Measure | Value |
        | --- | --- |
        | **Count** | `42` |

        > Review this result.

        - [Documentation](https://example.org/docs)
        1. [Do not open](file:///etc/hosts)

        ```html
        <img src="https://example.org/image.png">
        ```
        """
        let encoded = try JSONEncoder().encode(ChatMarkdown.parse(source))
        let blocks = try JSONSerialization.jsonObject(with: encoded) as! [[String: Any]]
        let kinds = blocks.compactMap { $0["kind"] as? String }
        precondition(kinds == ["heading", "table", "quote", "bullet", "ordered", "code"], "Unexpected block order: \(kinds)")
        let cells = blocks[1]["rows"] as! [[[[String: Any]]]]
        precondition(cells.count == 2 && cells[1][0].contains { $0["text"] as? String == "Count" && $0["bold"] as? Bool == true })
        precondition(cells[1][1].contains { $0["text"] as? String == "42" && $0["code"] as? Bool == true })
        func runs(_ i: Int) -> [[String: Any]] { blocks[i]["runs"] as? [[String: Any]] ?? [] }
        precondition(runs(3).contains { $0["href"] as? String == "https://example.org/docs" })
        precondition(!runs(4).contains { $0["href"] != nil })
        precondition(runs(5).compactMap { $0["text"] as? String }.joined().contains("<img src=\"https://example.org/image.png\">"))
        print("Verified headings, list and quote structure, formatted table cells, safe links, and literal fenced markup.")
    }
}
