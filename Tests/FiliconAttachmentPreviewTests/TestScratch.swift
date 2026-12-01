import Foundation

enum TestScratch {
    static let directory: URL = {
        if let path = ProcessInfo.processInfo.environment["FILICON_TEST_SCRATCH_DIR"], !path.isEmpty {
            return URL(filePath: path, directoryHint: .isDirectory)
        }
        return FileManager.default.temporaryDirectory
    }()
}
