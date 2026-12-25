@testable import Boutique
import Foundation
import Testing

/// Runs random operations against a ``Store`` and compares it with an array-sized model, in memory and after reopening.
///
/// Some operations are interrupted between two storage calls, as they would be if the app were killed.
/// A failure is reduced to the fewest operations that still reproduce it, and printed with its seed.
/// Set `BOUTIQUE_TORTURE_SEED` to replay one seed, or `BOUTIQUE_TORTURE_RUNS` to search further than the default.
@MainActor
@Suite("Store torture tests", .timeLimit(.minutes(5)))
struct StoreTortureTests {
    @Test("Random operations match the model, even when they are interrupted", arguments: Backend.allCases)
    func randomOperationsMatchTheModel(backend: Backend) async throws {
        for seed in Self.seeds {
            var generator = SeededGenerator(seed: seed)
            let steps = (0..<30).map({ _ in Step.random(using: &generator) })

            guard let failure = await Self.failure(running: steps, on: backend) else { continue }

            let reduced = await Self.reduce(steps, failure: failure, on: backend)
            let description = reduced.steps.map({ "  \($0)" }).joined(separator: "\n")
                .replacingOccurrences(of: "BoutiqueTests.StoreTortureTests.", with: "")

            Issue.record("Seed \(seed) on \(backend): \(reduced.failure)\n\(description)")
            return
        }
    }

    @Test("Replacing items doesn't lose them when the app is killed halfway", arguments: Backend.allCases, [false, true])
    func interruptedReplacementKeepsItems(backend: Backend, removingAll: Bool) async throws {
        let directory = FileManager.Directory.temporary(appendingPath: "Boutique-Interrupted-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory.url) }
        let storage = InterruptibleStorage(try backend.makeStorage(directory: directory))
        let store = try await Store<Item>(storage: storage, cacheIdentifier: \.id)
        let original = Item(id: "original", payload: 1)
        let replacement = Item(id: "replacement", payload: 2)
        try await store.insert(original)

        await storage.interrupt(afterChanges: 1)
        await #expect(throws: InterruptibleStorage.Interruption.self) {
            if removingAll {
                try await store.removeAll().insert(replacement).run()
            } else {
                try await store.remove([original]).insert(replacement).run()
            }
        }

        let reopened = try await Store<Item>(storage: backend.makeStorage(directory: directory), cacheIdentifier: \.id)
        #expect(reopened.items.contains(original) || reopened.items.contains(replacement))
    }

    @Test("Replaced items reopen in their new order")
    func replacedItemsReopenInOrder() async throws {
        let directory = FileManager.Directory.temporary(appendingPath: "Boutique-Reordered-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory.url) }
        let store = try await Store<Item>(storage: Backend.sqlite.makeStorage(directory: directory), cacheIdentifier: \.id)
        let items = (1...4).map({ Item(id: "item-\($0)", payload: $0) })
        try await store.insert(items)

        let reordered = [items[2], items[0], items[3]]
        try await store.removeAll().insert(reordered).run()
        let reopened = try await Store<Item>(storage: Backend.sqlite.makeStorage(directory: directory), cacheIdentifier: \.id)
        #expect(store.items == reordered)
        #expect(reopened.items == reordered)

        try await store.remove([items[2]]).insert(items[2]).run()
        let reopenedAgain = try await Store<Item>(storage: Backend.sqlite.makeStorage(directory: directory), cacheIdentifier: \.id)
        #expect(store.items == [items[0], items[3], items[2]])
        #expect(reopenedAgain.items == store.items)
    }
}

extension StoreTortureTests {
    enum Backend: String, CaseIterable, Sendable {
        case disk, sqlite

        func makeStorage(directory: FileManager.Directory) throws -> any StorageEngine {
            switch self {
            case .disk: DiskStorageEngine(directory: directory)
            case .sqlite: try #require(SQLiteStorageEngine(directory: directory))
            }
        }
    }

    struct Item: Codable, Sendable, Equatable, CustomStringConvertible {
        let id: String
        let payload: Int

        var description: String { "\(self.id.debugDescription): \(self.payload)" }

        /// The two spellings of "café" are the same Swift string, so they have to be the same item.
        static let identifiers = ["a", "b", "c", "d", "caf\u{E9}", "cafe\u{301}", "emoji 🐼", "it's/a \"path\"", ""]
    }

    enum Operation: Sendable {
        case insert(Item)
        case insertBatch([Item])
        case remove(Item)
        case removeBatch([Item])
        case removeAll
        case replace([Item], with: [Item])
        case replaceAll(with: [Item])

        static func random(using generator: inout SeededGenerator) -> Operation {
            var items: [Item] {
                (0..<Int.random(in: 0...4, using: &generator)).map({ _ in item })
            }
            var item: Item {
                Item(id: Item.identifiers.randomElement(using: &generator)!, payload: Int.random(in: 0...99, using: &generator))
            }

            switch Int.random(in: 0..<12, using: &generator) {
            case 0..<2: return .insert(item)
            case 2..<4: return .insertBatch(items)
            case 4: return .remove(item)
            case 5: return .removeBatch(items)
            case 6: return .removeAll
            case 7..<9: return .replace(items, with: items)
            default: return .replaceAll(with: items)
            }
        }

        @MainActor
        func run(on store: Store<Item>) async throws {
            switch self {
            case .insert(let item): try await store.insert(item)
            case .insertBatch(let items): try await store.insert(items)
            case .remove(let item): try await store.remove(item)
            case .removeBatch(let items): try await store.remove(items)
            case .removeAll: try await store.removeAll()
            case .replace(let removed, let items): try await store.remove(removed).insert(items).run()
            case .replaceAll(let items): try await store.removeAll().insert(items).run()
            }
        }

        /// The items a store should hold after this operation.
        func result(from items: [Item]) -> [Item] {
            switch self {
            case .insert(let item): Self.inserting([item], into: items)
            case .insertBatch(let inserted): Self.inserting(inserted, into: items)
            case .remove(let item): Self.removing([item], from: items)
            case .removeBatch(let removed): Self.removing(removed, from: items)
            case .removeAll: []
            case .replace(let removed, let inserted): Self.inserting(inserted, into: Self.removing(removed, from: items))
            case .replaceAll(let inserted): Self.inserting(inserted, into: [])
            }
        }

        private static func inserting(_ inserted: [Item], into items: [Item]) -> [Item] {
            inserted.reduce(into: items) { items, item in
                if let index = items.firstIndex(where: { $0.id == item.id }) {
                    items[index] = item
                } else {
                    items.append(item)
                }
            }
        }

        private static func removing(_ removed: [Item], from items: [Item]) -> [Item] {
            items.filter({ item in !removed.contains(where: { $0.id == item.id }) })
        }
    }

    enum Step: Sendable {
        case run(Operation)
        case reopen
        /// Runs an operation that is killed after some of its storage changes, then reopens the store.
        case interrupt(Operation, afterChanges: Int)

        static func random(using generator: inout SeededGenerator) -> Step {
            let operation = Operation.random(using: &generator)

            switch Int.random(in: 0..<10, using: &generator) {
            case 0: return .reopen
            case 1..<4: return .interrupt(operation, afterChanges: Int.random(in: 0...1, using: &generator))
            default: return .run(operation)
            }
        }
    }
}

private extension StoreTortureTests {
    static var seeds: [UInt64] {
        let environment = ProcessInfo.processInfo.environment

        if let seed = environment["BOUTIQUE_TORTURE_SEED"].flatMap({ UInt64($0) }) {
            return [seed]
        }

        let count = environment["BOUTIQUE_TORTURE_RUNS"].flatMap({ UInt64($0) }) ?? 25
        return Array(1...max(count, 1))
    }

    /// Returns a description of the first difference between the store and the model, or `nil` if they agree.
    static func failure(running steps: [Step], on backend: Backend) async -> String? {
        let directory = FileManager.Directory.temporary(appendingPath: "Boutique-Torture-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory.url) }

        do {
            var storage = InterruptibleStorage(try backend.makeStorage(directory: directory))
            var store = try await Store<Item>(storage: storage, cacheIdentifier: \.id)
            var expected = [Item]()

            for step in steps {
                switch step {
                case .run(let operation):
                    try await operation.run(on: store)
                    expected = operation.result(from: expected)

                    guard store.items == expected else {
                        return "after \(step): the store has \(store.items), expected \(expected)"
                    }

                case .reopen, .interrupt:
                    var possible = expected

                    if case .interrupt(let operation, let changes) = step {
                        await storage.interrupt(afterChanges: changes)
                        try? await operation.run(on: store)
                        possible = operation.result(from: expected)
                    }

                    storage = InterruptibleStorage(try backend.makeStorage(directory: directory))
                    store = try await Store<Item>(storage: storage, cacheIdentifier: \.id)

                    // Storage must hold everything from before the operation or everything from after it.
                    // Items that were about to be removed may remain.
                    let isUnchanged = store.items.count == expected.count && expected.allSatisfy(store.items.contains)
                    let isComplete = possible.allSatisfy(store.items.contains) && store.items.allSatisfy({ item in
                        possible.contains(item) || (expected.contains(item) && !possible.contains(where: { $0.id == item.id }))
                    })

                    guard isUnchanged || isComplete else {
                        return "after \(step): storage has \(store.items), expected \(expected) or \(possible)"
                    }

                    if case .reopen = step, store.items.count != expected.count {
                        return "after \(step): storage has \(store.items), expected \(expected)"
                    }

                    expected = store.items
                }
            }

            return nil
        } catch {
            return "threw \(error)"
        }
    }

    /// Removes steps for as long as the remaining ones still fail.
    static func reduce(_ steps: [Step], failure: String, on backend: Backend) async -> (steps: [Step], failure: String) {
        var steps = steps
        var failure = failure
        var chunk = steps.count / 2

        while chunk > 0 {
            var index = 0
            var removedAny = false

            while index < steps.count {
                var candidate = steps
                candidate.removeSubrange(index..<min(index + chunk, steps.count))

                if let candidateFailure = await self.failure(running: candidate, on: backend) {
                    steps = candidate
                    failure = candidateFailure
                    removedAny = true
                } else {
                    index += chunk
                }
            }

            if chunk > 1 || !removedAny {
                chunk /= 2
            }
        }

        return (steps, failure)
    }
}

/// Forwards to another storage engine until it's interrupted. After that nothing reaches storage, as if the app had been killed.
private actor InterruptibleStorage: StorageEngine {
    struct Interruption: Error {}

    private let storage: any StorageEngine
    private var remainingChanges = Int.max

    init(_ storage: any StorageEngine) {
        self.storage = storage
    }

    func interrupt(afterChanges changes: Int) {
        self.remainingChanges = changes
    }

    private func change() throws {
        guard self.remainingChanges > 0 else { throw Interruption() }
        self.remainingChanges -= 1
    }

    func write(_ data: Data, key: CacheKey) async throws {
        try self.change()
        try await self.storage.write(data, key: key)
    }

    func write(_ dataAndKeys: [(key: CacheKey, data: Data)]) async throws {
        try self.change()
        try await self.storage.write(dataAndKeys)
    }

    func remove(key: CacheKey) async throws {
        try self.change()
        try await self.storage.remove(key: key)
    }

    func remove(keys: [CacheKey]) async throws {
        try self.change()
        try await self.storage.remove(keys: keys)
    }

    func removeAllData() async throws {
        try self.change()
        try await self.storage.removeAllData()
    }

    func read(key: CacheKey) async throws -> Data? { try await self.storage.read(key: key) }
    func readDataAndKeys(keys: [CacheKey]) async throws -> [(key: CacheKey, data: Data)] { try await self.storage.readDataAndKeys(keys: keys) }
    func readAllDataAndKeys() async throws -> [(key: CacheKey, data: Data)] { try await self.storage.readAllDataAndKeys() }
    func keyExists(_ key: CacheKey) async throws -> Bool { try await self.storage.keyExists(key) }
    func allKeys() async throws -> [CacheKey] { try await self.storage.allKeys() }
    func createdAt(key: CacheKey) async throws -> Date? { try await self.storage.createdAt(key: key) }
    func updatedAt(key: CacheKey) async throws -> Date? { try await self.storage.updatedAt(key: key) }
}

/// SplitMix64, so that a seed always produces the same operations.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        self.state &+= 0x9E37_79B9_7F4A_7C15
        var value = self.state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB

        return value ^ (value >> 31)
    }
}
