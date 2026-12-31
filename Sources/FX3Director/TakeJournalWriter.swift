import Foundation
import StudioCore

/// A value-only acknowledgement: no journal or file descriptor crosses back
/// to the main actor after the writer takes ownership of the journal.
struct TakeJournalWriteReport: Sendable {
    enum Result: Sendable {
        case saved
        case failed(description: String?, directoryChanged: Bool, uncertain: Bool)
    }

    let id: UUID
    let token: UUID
    let result: Result
    let cleanupProblem: String?

    static func failure(_ error: Error) -> Result {
        .failed(description: (error as? LocalizedError)?.errorDescription,
                directoryChanged: error is TakeJournal.DirectoryChangedAfterWrite,
                uncertain: error is TakeJournal.WriteMayHaveChanged)
    }
}

/// All writes by one Director share one FIFO and one journal. In particular,
/// its pinned directory, expected bytes and uncertain-write quarantine must
/// never be split between per-take workers. The queue may block on storage;
/// the main actor and recorder commands never wait for it.
final class TakeJournalWriter: @unchecked Sendable {
    static let defaultLimit = 256
    private let queue = DispatchQueue(label: "FX3Director.take-journal", qos: .utility)
    private let lock = NSLock()
    private let journal: TakeJournal
    private let limit: Int
    private let testHook: ((TakeJournal.WriteStage) throws -> Void)?
    private var outstanding = 0

    init(journal: TakeJournal, limit: Int = defaultLimit,
         testHook: ((TakeJournal.WriteStage) throws -> Void)? = nil) {
        self.journal = journal
        self.limit = max(0, limit)
        self.testHook = testHook
    }

    /// Returns false without touching storage when the bounded queue is full.
    /// A later lifecycle update can retry; rejected evidence stays in memory.
    func submit(_ record: TakeRecord, token: UUID,
                completion: @escaping @MainActor @Sendable (TakeJournalWriteReport) -> Void) -> Bool {
        lock.lock()
        guard outstanding < limit else { lock.unlock(); return false }
        outstanding += 1
        lock.unlock()

        queue.async { [self] in
            let result: TakeJournalWriteReport.Result
            do {
                try journal.write(record, testHook: testHook)
                result = .saved
            } catch {
                result = TakeJournalWriteReport.failure(error)
            }
            let report = TakeJournalWriteReport(id: record.id, token: token, result: result,
                                                cleanupProblem: journal.cleanupProblem)
            lock.lock()
            outstanding -= 1
            lock.unlock()
            // All reports leave the serial queue in order. Do not use an
            // unordered Task here: an old acknowledgement must not overtake a
            // newer journal update on the main actor.
            DispatchQueue.main.async { completion(report) }
        }
        return true
    }

    /// For isolated tests only. Production recorder paths never call this.
    func waitUntilDrained() async {
        await withCheckedContinuation { continuation in
            queue.async {
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    /// Tests use this only to avoid deleting a fixture under an active writer.
    var isIdleForTests: Bool {
        lock.lock()
        defer { lock.unlock() }
        return outstanding == 0
    }
}
