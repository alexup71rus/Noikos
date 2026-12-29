import Foundation

/// Pagination and excerpts use the same byte budgets on the phone and during
/// offline replay. These operations only need the data in the tool result.
enum LibraryResult {
    private static let listLimit = 60

    static func boundedList(_ entries: ArraySlice<[String: String]>, offset: Int, unreadable: Int,
                            hasMore: Bool = false, resultBytes: Int) throws -> String {
        try boundedPage(count: min(listLimit, entries.count), resultBytes: resultBytes) { count in
            let truncated = hasMore || count < entries.count
            return try toolJSON(["entries": Array(entries.prefix(count)),
                                 "next_offset": truncated ? offset + count as Any : NSNull(),
                                 "truncated": truncated, "skipped_unreadable_items": unreadable])
        }
    }

    static func readPage(_ contents: Substring, path: String, source: String, offset: Int,
                         hasMore: Bool = false, resultBytes: Int, question: String,
                         previousExcerpt: [String: Any]? = nil) throws -> String {
        // The size limit applies to the serialized result, including escaping, while offsets are
        // character positions in the original document.
        let page = contents.prefix(6_000)
        func encode(_ count: Int, excerpt: [String: Any]? = nil) throws -> String {
            let text = page.prefix(count)
            let truncated = hasMore || text.endIndex < contents.endIndex
            var result: [String: Any] = ["path": path, "source": source, "text": String(text),
                                        "next_offset": truncated ? offset + count as Any : NSNull(), "truncated": truncated]
            result["relevant_excerpt"] = excerpt
            return try toolJSON(result)
        }
        // A separate quote is never part of the continuous page. Moving next_offset
        // past the quote would silently skip the intervening text.
        let count = page.count
        var quote = previousExcerpt
        if quote == nil, !question.isEmpty {
            let full = try encode(count)
            if full.utf8.count <= resultBytes { return full }
            if let match = relevantExcerpt(page, question: question, offset: offset),
               let start = match["offset"] as? Int, let text = match["text"] as? String,
               try encode(start - offset + text.count).utf8.count > resultBytes {
                quote = match
            }
        }
        if let quote, count > 1, try encode(1, excerpt: quote).utf8.count <= resultBytes * 3 / 4 {
            return try boundedPage(count: count, resultBytes: resultBytes) { try encode($0, excerpt: quote) }
        }
        return try boundedPage(count: count, resultBytes: resultBytes) { try encode($0) }
    }

    private static func relevantExcerpt(_ page: Substring, question: String, offset: Int) -> [String: Any]? {
        let words = question.prefix(512).split { !$0.isLetter && !$0.isNumber }
        let terms = Set(words.filter { $0.count >= 4 || $0.allSatisfy(\.isNumber) }.map { $0.lowercased() })
        guard !terms.isEmpty else { return nil }
        var best: Substring?
        var score = 0
        for line in page.split(whereSeparator: \.isNewline) {
            let matches = line.split { !$0.isLetter && !$0.isNumber }.filter { terms.contains($0.lowercased()) }
            guard let first = matches.first else { continue }
            let rank = Set(matches.map { $0.lowercased() }).count
            if rank > score {
                let begin = line[..<first.startIndex].suffix(16).startIndex
                best = line[begin...].prefix(72)
                score = rank
                if rank == terms.count { break }
            }
        }
        guard let best else { return nil }
        return ["text": String(best), "offset": offset + page.distance(from: page.startIndex, to: best.startIndex)]
    }

    // Keep at least one indivisible item when the path or cursor alone requires more space.
    // An empty page with the same continuation would leave the caller unable to advance.
    static func boundedPage(count: Int, resultBytes: Int, encode: (Int) throws -> String) throws -> String {
        let full = try encode(count)
        guard full.utf8.count > resultBytes, count > 1 else { return full }
        var best = try encode(1)
        var low = 2
        var high = count - 1
        while low <= high {
            let middle = (low + high) / 2
            let candidate = try encode(middle)
            if candidate.utf8.count <= resultBytes {
                best = candidate
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return best
    }

    static func compactResult(_ object: [String: Any], call: ToolCall, resultBytes: Int, question: String) throws -> String? {
        let offset = call.arguments["offset"] as? Int ?? 0
        guard offset >= 0 else { return nil }
        switch call.name {
        case "library_read":
            guard let path = object["path"] as? String, let source = object["source"] as? String,
                  let text = object["text"] as? String, offset <= Int.max - text.count,
                  let next = object["next_offset"],
                  next is NSNull || next as? Int == offset + text.count else { return nil }
            return try readPage(text[...], path: path, source: source, offset: offset,
                                hasMore: !(next is NSNull), resultBytes: resultBytes, question: question,
                                previousExcerpt: object["relevant_excerpt"] as? [String: Any])
        case "library_list":
            guard let entries = object["entries"] as? [[String: String]], offset <= Int.max - entries.count,
                  let next = object["next_offset"],
                  next is NSNull || next as? Int == offset + entries.count else { return nil }
            return try boundedList(entries[...], offset: offset, unreadable: object["skipped_unreadable_items"] as? Int ?? 0,
                                   hasMore: !(next is NSNull), resultBytes: resultBytes)
        case "library_search":
            guard let matches = object["matches"] as? [[String: Any]], object["next_cursor"] != nil,
                  let query = call.arguments["query"] as? String else { return nil }
            // The cursor covers all rows on this page. Keep them even if the snippets
            // need shortening, so an already reported match remains reachable.
            var reduced = object
            let width = max(40, resultBytes / max(1, matches.count) / 2)
            reduced["matches"] = matches.map { row in
                guard row["kind"] as? String == "content", let text = row["text"] as? String,
                      text.utf8.count > width, let hit = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else {
                    return row
                }
                var match = row
                match["text"] = String(text[..<hit.lowerBound].suffix(10)) +
                    String(text[hit]) + String(text[hit.upperBound...].prefix(16))
                return match
            }
            return try toolJSON(reduced)
        default:
            return nil
        }
    }
}
