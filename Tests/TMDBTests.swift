import XCTest
@testable import DriveCinemaCore

final class TMDBTests: XCTestCase {
    func testChineseLogoCertificationAndRealRating() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let client = TMDBClient(session: URLSession(configuration: configuration))
        MockURLProtocol.install { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            return (200, [:], Data(#"{"title":"中文片名","overview":"简介","release_date":"2020-01-01","runtime":120,"vote_average":8.2,"vote_count":10,"genres":[{"name":"剧情"}],"images":{"logos":[{"file_path":"/en.png","iso_639_1":"en"},{"file_path":"/zh.png","iso_639_1":"zh"}]},"credits":{"cast":[{"id":1,"name":"演员","character":"角色"}],"crew":[{"id":2,"name":"导演","job":"Director"}]},"release_dates":{"results":[{"iso_3166_1":"US","release_dates":[{"certification":"PG-13"}]}]},"videos":{"results":[{"site":"YouTube","key":"actual-id","type":"Trailer"}]}}"#.utf8))
        }
        let metadata = try await client.details(id: 1, kind: .movie, token: "fixture-token")
        XCTAssertEqual(metadata.title, "中文片名")
        XCTAssertEqual(metadata.logoPath, "/zh.png")
        XCTAssertEqual(metadata.certification, "美国 PG-13")
        XCTAssertEqual(metadata.rating, 8.2)
        XCTAssertEqual(metadata.cast.map(\.role), ["导演", "角色"])
        XCTAssertEqual(metadata.trailer?.host, "www.youtube.com")
    }
    func testNoVotesDoesNotInventRatingOrTrailer() async throws {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [MockURLProtocol.self]
        let client = TMDBClient(session: URLSession(configuration: configuration))
        MockURLProtocol.install { _ in (200, [:], Data(#"{"name":"电视剧","vote_average":0,"vote_count":0,"episode_run_time":[49]}"#.utf8)) }
        let metadata = try await client.details(id: 2, kind: .tv, token: "fixture-token")
        XCTAssertNil(metadata.rating); XCTAssertNil(metadata.trailer); XCTAssertEqual(metadata.runtime, 49)
    }
}
