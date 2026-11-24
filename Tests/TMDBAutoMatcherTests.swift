import XCTest
@testable import DriveCinemaCore

final class TMDBAutoMatcherTests: XCTestCase {
    private func matcher() -> TMDBAutoMatcher {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [MockURLProtocol.self]
        return TMDBAutoMatcher(tmdb: TMDBClient(session: URLSession(configuration: config)))
    }
    private let input = PosterMatchInput(title: "Dune", filenames: [], year: 2021, kind: .movie)

    func testOnlyExactTitleAndYearFetchDetailsWithoutAnyAI() async throws {
        var calls = 0
        MockURLProtocol.install { request in
            XCTAssertEqual(request.url?.host, "api.themoviedb.org")
            calls += 1
            if request.url!.path.contains("search") {
                return (200, [:], Data(#"{"results":[{"id":1,"title":"沙丘","original_title":"Dune","release_date":"1984-01-01","poster_path":"/old.jpg"},{"id":2,"title":"沙丘","original_title":"Dune","release_date":"2021-01-01","poster_path":"/new.jpg"},{"id":3,"title":"Dune Part Two","release_date":"2021-01-01","poster_path":"/other.jpg"}]}"#.utf8))
            }
            XCTAssertEqual(request.url?.path, "/3/movie/2")
            return (200, [:], Data(#"{"title":"沙丘","poster_path":"/new.jpg","release_date":"2021-01-01"}"#.utf8))
        }
        let result = try await matcher().match(input, token: "fixture")
        XCTAssertEqual(result.metadata?.id, 2)
        XCTAssertEqual(calls, 2)
    }

    func testAmbiguousRemakesNoYearWrongTitleAndMissingArtStayUnmatched() async throws {
        let unknownYear = PosterMatchInput(title: "Dune", filenames: [], year: nil, kind: .movie)
        let cases: [(PosterMatchInput, String)] = [
            (unknownYear, #"{"results":[{"id":1,"title":"Dune","release_date":"1984-01-01","poster_path":"/old.jpg"},{"id":2,"title":"Dune","release_date":"2021-01-01","poster_path":"/new.jpg"}]}"#),
            (input, #"{"results":[{"id":3,"title":"Dune Part Two","release_date":"2021-01-01","poster_path":"/other.jpg"}]}"#),
            (input, #"{"results":[{"id":2,"title":"Dune","release_date":"2021-01-01"}]}"#)
        ]
        for (source, data) in cases {
            MockURLProtocol.install { request in
                XCTAssertTrue(request.url!.path.contains("search"))
                return (200, [:], Data(data.utf8))
            }
            let result = try await matcher().match(source, token: "fixture")
            XCTAssertNil(result.metadata)
        }
    }

    func testSeriesDoesNotTreatLaterSeasonYearAsFirstAirYear() async throws {
        let series = PosterMatchInput(title: "Show", filenames: ["Show.2025.S02E01.mkv"], year: 2025, kind: .tv)
        MockURLProtocol.install { request in
            if request.url!.path.contains("search") {
                XCTAssertEqual(request.url?.path, "/3/search/tv")
                return (200, [:], Data(#"{"results":[{"id":2,"name":"Show","first_air_date":"2020-01-01","poster_path":"/show.jpg"}]}"#.utf8))
            }
            XCTAssertEqual(request.url?.path, "/3/tv/2")
            return (200, [:], Data(#"{"name":"Show","first_air_date":"2020-01-01","poster_path":"/show.jpg"}"#.utf8))
        }
        let result = try await matcher().match(series, token: "fixture")
        XCTAssertEqual(result.metadata?.kind, .tv)
        XCTAssertEqual(result.metadata?.year, "2020")
    }
}
