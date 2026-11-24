import XCTest
@testable import DriveCinemaCore

final class LibraryPlacementTests: XCTestCase {
    private func file(_ id: String, _ name: String, parent: String, folder: Bool = false) -> DriveFile {
        DriveFile(id: id, name: name, mimeType: folder ? "application/vnd.google-apps.folder" : "video/mkv", parents: [parent])
    }
    func testUnstructuredVideosBecomeOneDirectoryCollectionButMoviesAndEpisodesRemainSeparate() {
        let folders = [file("clips", "我的收藏", parent: "root", folder: true), file("movies", "Movies", parent: "root", folder: true), file("show", "Show", parent: "root", folder: true)]
        let files = [file("one", "P1020251115A.mkv", parent: "clips"), file("two", "P1120251115B.mkv", parent: "clips"),
                     file("movie1", "Dune.2021.mkv", parent: "movies"), file("movie2", "Alien.1979.mkv", parent: "movies"),
                     file("ep1", "Show.S01E01.mkv", parent: "show"), file("ep2", "Show.S01E02.mkv", parent: "show")]
        let resolver = LibraryPlacementResolver(snapshot: .init(files: files, artwork: [], folders: folders))
        XCTAssertEqual(resolver.resolve(files[0]).collectionID, "clips")
        XCTAssertEqual(resolver.resolve(files[1]).collectionTitle, "我的收藏")
        for file in files.dropFirst(2) { XCTAssertNil(resolver.resolve(file).collectionID) }
    }
    func testNestedFeaturettesAreExcludedWithoutHidingTheMainFeature() {
        let folders = [file("movie", "Kill Bill Vol.1 (2003)", parent: "root", folder: true),
                       file("extras", "Featurettes", parent: "movie", folder: true), file("nested", "Disc 1", parent: "extras", folder: true)]
        let main = file("main", "Kill Bill Vol.1 (2003).mkv", parent: "movie")
        let making = file("making", "The Making of Kill Bill.mkv", parent: "extras")
        let bonus = file("bonus", "The 5, 6, 7, 8's bonus musical performances.mkv", parent: "nested")
        let resolver = LibraryPlacementResolver(snapshot: .init(files: [main, making, bonus], artwork: [], folders: folders))
        XCTAssertFalse(resolver.resolve(main).isSupplement)
        XCTAssertTrue(resolver.resolve(making).isSupplement)
        XCTAssertTrue(resolver.resolve(bonus).isSupplement)
        XCTAssertTrue(LibraryPlacementResolver.isSupplementFilename(bonus.name))
    }
}
