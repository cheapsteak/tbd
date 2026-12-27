import Foundation
import TBDShared

/// Finds worktree rows without fetching every row there is.
///
/// Archived rows are kept forever, so an unfiltered `worktree.list` grows to
/// tens of megabytes on a long-lived install. Each lookup here asks the daemon
/// for the narrowest list that can hold the answer. The daemon's filters are
/// only ever an optimisation: one that predates a filter ignores it and returns
/// more rows, so callers still match on the client.
struct WorktreeLookup {
    /// One `worktree.list` call. A closure so tests can record the params.
    let fetch: (WorktreeListParams) throws -> [Worktree]

    init(fetch: @escaping (WorktreeListParams) throws -> [Worktree]) {
        self.fetch = fetch
    }

    init(client: SocketClient) {
        self.init { params in
            try client.call(
                method: RPCMethod.worktreeList, params: params, resultType: [Worktree].self)
        }
    }

    /// A list holding every live row, plus every archived row when one of `ids`
    /// is not live. An id absent from the result has no row at all.
    ///
    /// There is no by-id filter, so an archived id costs the full list; ids are
    /// nearly always live, and then the archived rows are never read.
    func rows(including ids: [UUID]) throws -> [Worktree] {
        let live = try fetch(WorktreeListParams(excludeArchived: true, includeSessionCounts: false))
        let found = Set(live.map(\.id))
        if ids.allSatisfy(found.contains) { return live }
        return try fetch(WorktreeListParams(excludeArchived: false, includeSessionCounts: false))
    }

    /// The row with this id, live or archived.
    func row(id: UUID) throws -> Worktree? {
        try rows(including: [id]).first { $0.id == id }
    }

    /// Every row, live or archived, whose folder name or display name is
    /// exactly `name`.
    func rows(named name: String) throws -> [Worktree] {
        try fetch(WorktreeListParams(
            excludeArchived: false, includeSessionCounts: false,
            nameQuery: Self.nameQuery(forExactName: name)
        )).filter { $0.name == name || $0.displayName == name }
    }

    /// ASCII characters that a non-ASCII one is canonically equivalent to: the
    /// Greek question mark (U+037E), the Greek varia (U+1FEF) and the Kelvin
    /// sign (U+212A). A scan of every Unicode scalar found no others. Lowercase
    /// "k" is not one: the Kelvin sign equals "K" alone.
    private static let asciiWithLookalikes: Set<Unicode.Scalar> = [";", "`", "K"]

    /// A `nameQuery` that every row named exactly `name` is sure to match, or
    /// nil when there is none: the longest run in `name` that can be stored only
    /// one way.
    ///
    /// The two sides compare differently. The daemon matches code point by code
    /// point, while Swift's `==` treats canonically equivalent spellings as
    /// equal, so a query holding one spelling would drop a row stored in the
    /// other. A run therefore ends at:
    /// - any non-ASCII character, and also leaves out the ASCII character
    ///   directly before it: the pair may be a letter and its combining mark,
    ///   stored elsewhere as one code point;
    /// - any of `asciiWithLookalikes`.
    static func nameQuery(forExactName name: String) -> String? {
        let scalars = Array(name.unicodeScalars)
        var best: Range<Int> = 0..<0
        var start = 0
        for index in 0...scalars.count {
            var end = index
            if index < scalars.count {
                if !scalars[index].isASCII {
                    end = max(start, index - 1)
                } else if !asciiWithLookalikes.contains(scalars[index]) {
                    continue
                }
            }
            if end - start > best.count { best = start..<end }
            start = index + 1
        }
        var run = String.UnicodeScalarView()
        run.append(contentsOf: scalars[best])
        let query = String(run).trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? nil : query
    }
}
