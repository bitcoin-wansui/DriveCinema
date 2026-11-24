import Foundation

enum MediaKind: String, Codable, Sendable { case movie, tv }

struct MetadataCandidate: Codable, Identifiable, Sendable {
    let id: Int
    var title: String?
    var name: String?
    var releaseDate: String?
    var firstAirDate: String?
    var posterPath: String?
    var originalTitle: String?
    var originalName: String?
    var overview: String?
    var displayTitle: String { title ?? name ?? "未知标题" }
    var year: String { String((releaseDate ?? firstAirDate ?? "").prefix(4)) }
}

struct MediaMetadata: Codable, Sendable {
    var id: Int
    var kind: MediaKind
    var title: String
    var overview: String
    var year: String
    var posterPath: String?
    var backdropPath: String?
    var logoPath: String?
    var runtime: Int?
    var genres: [String]
    var rating: Double?
    var certification: String?
    var cast: [Credit]
    var trailer: URL?
    var fetchedAt: Date

    struct Credit: Codable, Identifiable, Sendable {
        var id: String
        var name: String
        var role: String
        var profilePath: String?
    }
}

actor TMDBClient {
    private let session: URLSession
    init(session: URLSession = .shared) { self.session = session }
    func search(query: String, kind: MediaKind, token: String) async throws -> [MetadataCandidate] {
        struct SearchResponse: Decodable { let results: [MetadataCandidate] }
        let result: SearchResponse = try await request(path: "search/\(kind.rawValue)", token: token,
                                                      query: [URLQueryItem(name: "query", value: query)])
        return result.results
    }

    func details(id: Int, kind: MediaKind, token: String) async throws -> MediaMetadata {
        let value: Details = try await request(path: "\(kind.rawValue)/\(id)", token: token, query: [
            URLQueryItem(name: "append_to_response", value: kind == .movie ? "credits,images,videos,release_dates" : "credits,images,videos,content_ratings"),
            URLQueryItem(name: "include_image_language", value: "zh,en,null")
        ])
        let logos = value.images?.logos ?? []
        let logo = logos.first(where: { $0.iso6391 == "zh" }) ?? logos.first(where: { $0.iso6391 == "en" })
        let directors = (value.credits?.crew ?? []).filter { $0.job == "Director" }.prefix(3).map {
            MediaMetadata.Credit(id: "crew:\($0.id)", name: $0.name, role: "导演", profilePath: $0.profilePath)
        }
        let cast = (value.credits?.cast ?? []).prefix(20).map {
            MediaMetadata.Credit(id: "cast:\($0.id)", name: $0.name, role: $0.character ?? "", profilePath: $0.profilePath)
        }
        let videos = value.videos?.results ?? []
        let trailer = videos.first(where: { $0.type == "Trailer" && $0.site == "YouTube" })
        var certification: String?
        if kind == .movie,
           let releases = value.releaseDates?.results.first(where: { $0.iso31661 == "US" })?.releaseDates,
           let rating = releases.first(where: { !($0.certification ?? "").isEmpty })?.certification {
            certification = "美国 \(rating)"
        } else if let rating = value.contentRatings?.results.first(where: { $0.iso31661 == "US" && !($0.rating ?? "").isEmpty })?.rating {
            certification = "美国 \(rating)"
        }
        return MediaMetadata(id: id, kind: kind, title: value.title ?? value.name ?? "未知标题",
                             overview: value.overview ?? "", year: String((value.releaseDate ?? value.firstAirDate ?? "").prefix(4)),
                             posterPath: value.posterPath, backdropPath: value.backdropPath, logoPath: logo?.filePath,
                             runtime: value.runtime ?? value.episodeRunTime?.first, genres: (value.genres ?? []).map(\.name),
                             rating: (value.voteCount ?? 0) > 0 ? value.voteAverage : nil, certification: certification,
                             cast: directors + cast,
                             trailer: trailer.flatMap { URL(string: "https://www.youtube.com/watch?v=\($0.key)") }, fetchedAt: .now)
    }

    static func imageURL(_ path: String?, size: String = "w500") -> URL? {
        guard let path, path.hasPrefix("/"), !path.contains("..") else { return nil }
        return URL(string: "https://image.tmdb.org/t/p/\(size)\(path)")
    }

    private func request<T: Decodable>(path: String, token: String, query: [URLQueryItem]) async throws -> T {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CinemaError.configuration("请先在设置中保存 TMDB API Read Access Token。") }
        var components = URLComponents(string: "https://api.themoviedb.org/3/\(path)")!
        components.queryItems = [URLQueryItem(name: "language", value: "zh-CN")] + query
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw CinemaError.invalidResponse }
        guard (200...299).contains(response.statusCode) else { throw CinemaError.http(response.statusCode) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: data)
    }
}

private struct Details: Decodable {
    struct Genre: Decodable { var name: String }
    struct Credits: Decodable {
        struct Person: Decodable {
            var id: Int; var name: String; var character: String?; var job: String?; var profilePath: String?
        }
        var cast: [Person]?; var crew: [Person]?
    }
    struct Images: Decodable {
        struct Logo: Decodable { var filePath: String; var iso6391: String?
        }
        var logos: [Logo]?
    }
    struct Videos: Decodable {
        struct Video: Decodable { var site: String; var key: String; var type: String }
        var results: [Video]
    }
    struct ReleaseDates: Decodable {
        struct Country: Decodable {
            struct Release: Decodable { var certification: String? }
            var iso31661: String
            var releaseDates: [Release]
        }
        var results: [Country]
    }
    struct ContentRatings: Decodable {
        struct Country: Decodable {
            var iso31661: String; var rating: String?
        }
        var results: [Country]
    }
    var title: String?; var name: String?; var overview: String?
    var releaseDate: String?; var firstAirDate: String?; var posterPath: String?; var backdropPath: String?
    var runtime: Int?; var episodeRunTime: [Int]?; var genres: [Genre]?; var voteAverage: Double?; var voteCount: Int?
    var credits: Credits?; var images: Images?; var videos: Videos?
    var releaseDates: ReleaseDates?; var contentRatings: ContentRatings?
}
