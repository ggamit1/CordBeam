import Foundation

struct TransferHistoryEntry: Identifiable, Codable, Equatable, Sendable {
    enum Direction: String, Codable, Sendable {
        case sent, received
    }

    let id: UUID
    let direction: Direction
    let name: String
    let size: UInt64
    let isFolder: Bool
    let date: Date
    let localURL: URL?

    init(direction: Direction, name: String, size: UInt64, isFolder: Bool, localURL: URL? = nil) {
        id = UUID()
        self.direction = direction
        self.name = name
        self.size = size
        self.isFolder = isFolder
        date = .now
        self.localURL = localURL
    }
}

struct TransferHistoryStore {
    let url: URL

    static var forApp: Self? {
        // Keep the original location so previous releases can read the same transfer history.
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first.map {
            Self(url: $0.appending(path: "USB Transfer/Transfer History.json"))
        }
    }

    func load() throws -> [TransferHistoryEntry] {
        do {
            return try JSONDecoder().decode([TransferHistoryEntry].self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    func save(_ entries: [TransferHistoryEntry]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(entries).write(to: url, options: .atomic)
    }
}
