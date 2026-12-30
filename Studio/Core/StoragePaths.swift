import Foundation

enum StudioStorage {
    static func location(in applicationSupport: URL) -> URL {
        let previous = applicationSupport.appendingPathComponent("SuperGem Studio", isDirectory: true)
        if FileManager.default.fileExists(atPath: previous.path) { return previous }
        return applicationSupport.appendingPathComponent("Noikos Studio", isDirectory: true)
    }
}

struct StudioModelPaths {
    private let changes: [(previous: String, current: URL)]

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let projects = home.appendingPathComponent("Documents/HomeProjects", isDirectory: true).resolvingSymlinksInPath()
        changes = [("SuperGem", "Noikos"), ("SuperGemDesktop", "NoikosDesktop")].map { previous, current in
            (projects.appendingPathComponent(previous, isDirectory: true).path + "/",
             projects.appendingPathComponent(current, isDirectory: true))
        }
    }

    func relocated(_ original: URL) -> URL? {
        let path = original.standardizedFileURL.path
        let manager = FileManager.default
        guard original.isFileURL, let (previous, current) = changes.first(where: { path.hasPrefix($0.previous) }),
              !manager.fileExists(atPath: path) else { return nil }
        let relative = String(path.dropFirst(previous.count))
        let candidate = current.appendingPathComponent(relative).resolvingSymlinksInPath()
        guard manager.isReadableFile(atPath: candidate.path),
              (try? candidate.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return candidate
    }
}
