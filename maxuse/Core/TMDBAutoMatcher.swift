import Foundation

struct PosterMatchInput: Codable, Sendable {
    let title: String
    let filenames: [String]
    let year: Int?
    let kind: MediaKind
}

struct PosterMatchResult: Sendable {
    let metadata: MediaMetadata?
    let reason: String
}

actor TMDBAutoMatcher {
    private let tmdb: TMDBClient
    init(tmdb: TMDBClient = TMDBClient()) { self.tmdb = tmdb }

    func match(_ input: PosterMatchInput, token: String) async throws -> PosterMatchResult {
        let candidates = try await tmdb.search(query: input.title, kind: input.kind, token: token)
        let title = Self.normalized(input.title)
        let exact = candidates.filter { candidate in
            let names = [candidate.title, candidate.name, candidate.originalTitle, candidate.originalName].compactMap { $0 }
            return !title.isEmpty && names.contains { Self.normalized($0) == title } &&
                (input.kind == .tv || input.year == nil || candidate.year == input.year.map(String.init))
        }
        // Count all matching IDs, including those without art: absence of a poster cannot resolve ambiguity.
        let ids = Set(exact.map(\.id))
        guard ids.count == 1, let candidate = exact.first, TMDBClient.imageURL(candidate.posterPath) != nil else {
            return PosterMatchResult(metadata: nil, reason: "没有唯一的片名与年份匹配，可手动搜索。")
        }
        try Task.checkCancellation()
        let metadata = try await tmdb.details(id: candidate.id, kind: input.kind, token: token)
        guard TMDBClient.imageURL(metadata.posterPath) != nil else {
            return PosterMatchResult(metadata: nil, reason: "TMDB 条目没有海报，请手动确认。")
        }
        return PosterMatchResult(metadata: metadata, reason: "TMDB 片名与年份唯一匹配")
    }

    static func normalized(_ title: String) -> String {
        title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }
}
