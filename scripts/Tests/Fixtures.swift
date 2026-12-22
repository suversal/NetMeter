import Foundation

func testDatabaseURL(_ name: String) -> URL {
    let base: URL
    if let envTmp = ProcessInfo.processInfo.environment["TMPDIR"], !envTmp.isEmpty {
        base = URL(fileURLWithPath: envTmp, isDirectory: true)
    } else {
        base = FileManager.default.temporaryDirectory
    }
    return base.appendingPathComponent("\(name)-\(UUID().uuidString).sqlite")
}

func testDatabase(_ name: String) -> Database {
    Database(customURL: testDatabaseURL(name))
}
