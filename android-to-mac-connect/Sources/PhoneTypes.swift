import Foundation
import os

struct PhoneKey: Hashable, Sendable {
    let bus: UInt32
    let address: UInt8
    let vendor: UInt16
    let product: UInt16
}

struct PhoneCandidate: Identifiable, Equatable, Sendable {
    let id: PhoneKey
    let name: String
}

struct PhoneStorage: Identifiable, Equatable, Sendable {
    let id: UInt32
    let name: String
    let isReadOnly: Bool
}

struct PhoneFolder: Equatable, Sendable {
    let storageID: UInt32
    let objectID: UInt32?

    var mtpParent: UInt32 { objectID ?? UInt32.max }
}

struct PhoneEntry: Identifiable, Hashable, Sendable {
    let id: UInt32
    let name: String
    let isFolder: Bool
    let size: UInt64
    let modifiedAt: Date?

    init(id: UInt32, name: String, isFolder: Bool, size: UInt64, modifiedAt: Date? = nil) {
        self.id = id
        self.name = name
        self.isFolder = isFolder
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

struct PhoneSortOrder: Equatable {
    enum Field: String, CaseIterable {
        case name, size, modifiedDate

        var title: String {
            switch self {
            case .name: "Name"
            case .size: "Size"
            case .modifiedDate: "Date Modified"
            }
        }

        var ascendingTitle: String {
            switch self {
            case .name: "A to Z"
            case .size: "Smallest First"
            case .modifiedDate: "Oldest First"
            }
        }

        var descendingTitle: String {
            switch self {
            case .name: "Z to A"
            case .size: "Largest First"
            case .modifiedDate: "Newest First"
            }
        }

        var defaultAscending: Bool { self == .name }
    }

    let field: Field
    let ascending: Bool

    init(field: Field = .name, ascending: Bool? = nil) {
        self.field = field
        self.ascending = ascending ?? field.defaultAscending
    }

    func precedes(_ lhs: PhoneEntry, _ rhs: PhoneEntry) -> Bool {
        if field != .modifiedDate, lhs.isFolder != rhs.isFolder { return lhs.isFolder }

        let comparison: ComparisonResult
        switch field {
        case .name:
            comparison = lhs.name.localizedStandardCompare(rhs.name)
        case .size:
            if lhs.size == rhs.size { comparison = .orderedSame }
            else { comparison = lhs.size < rhs.size ? .orderedAscending : .orderedDescending }
        case .modifiedDate:
            switch (lhs.modifiedAt, rhs.modifiedAt) {
            case let (lhsDate?, rhsDate?): comparison = lhsDate.compare(rhsDate)
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): comparison = .orderedSame
            }
        }

        if comparison != .orderedSame { return comparison == (ascending ? .orderedAscending : .orderedDescending) }
        if field != .name {
            let byName = lhs.name.localizedStandardCompare(rhs.name)
            if byName != .orderedSame { return byName == .orderedAscending }
        }
        return lhs.id < rhs.id
    }
}

struct PhoneSession: Sendable {
    let key: PhoneKey
    let name: String
    let storages: [PhoneStorage]
}

enum PhoneError: LocalizedError {
    case connection(String)
    case operation(String, detail: String? = nil, partialUpload: Bool = false)
    case unsupportedFile(String)
    case unsafeName(String)
    case incompleteDownload(String)
    case invalidFolder
    case cancelled

    var errorDescription: String? {
        switch self {
        case .connection(let message):
            message
        case .operation(let message, let detail, _):
            detail.map { "\(message) \($0)" } ?? message
        case .unsupportedFile(let name):
            "“\(name)” can’t be copied. Choose regular files or folders."
        case .unsafeName(let name):
            "“\(name)” can’t be used as a file or folder name."
        case .incompleteDownload(let name):
            "The phone sent an incomplete copy of “\(name)”."
        case .invalidFolder:
            "The phone reported a folder that points back to itself."
        case .cancelled:
            "The transfer was canceled."
        }
    }

    var partialUpload: Bool {
        guard case .operation(_, _, let partial) = self else { return false }
        return partial
    }
}

typealias ByteProgress = (UInt64, UInt64) -> Bool

protocol PhoneBackend: AnyObject {
    func candidates() throws -> [PhoneCandidate]
    func connect(to key: PhoneKey) throws -> PhoneSession
    func close()
    func entries(in folder: PhoneFolder) throws -> [PhoneEntry]
    func deleteFile(_ entry: PhoneEntry) throws
    func embeddedThumbnail(for entry: PhoneEntry) throws -> Data?
    func createFolder(named name: String, in folder: PhoneFolder) throws -> UInt32
    func download(_ entry: PhoneEntry, to descriptor: Int32, progress: @escaping ByteProgress) throws
    func upload(name: String, size: UInt64, from descriptor: Int32, to folder: PhoneFolder,
                progress: @escaping ByteProgress) throws
}

extension PhoneBackend {
    func embeddedThumbnail(for entry: PhoneEntry) throws -> Data? { nil }
}

// Owns the MTP session and runs all operations against it in order.
final class PhoneWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "CordBeam MTP", qos: .userInitiated)
    private let backend: any PhoneBackend

    init(_ backend: any PhoneBackend) {
        self.backend = backend
    }

    func run<Value: Sendable>(
        _ operation: @escaping @Sendable (any PhoneBackend) throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try operation(self.backend) })
            }
        }
    }
}

final class TransferControl: Sendable {
    private let cancellation = OSAllocatedUnfairLock(initialState: false)

    var isCancelled: Bool { cancellation.withLock { $0 } }

    func cancel() {
        cancellation.withLock { $0 = true }
    }

    func check() throws {
        if isCancelled { throw PhoneError.cancelled }
    }
}

struct TransferProgress: Sendable {
    let name: String
    let completed: Int
    let total: Int
    let fraction: Double?
    var fileBytes: UInt64?
    var fileSize: UInt64?
    var bytesPerSecond: Double?
    var secondsRemaining: Double?
}

struct TransferResult: Sendable {
    let completed: Int
    let total: Int
    var failure: String?
    var cancelled = false
    var partialUpload = false
    var history: [TransferHistoryEntry] = []
}
