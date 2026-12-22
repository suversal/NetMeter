import Foundation

func testDatabase(_ name: String) -> Database {
    Database(customURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(name).sqlite"))
}
