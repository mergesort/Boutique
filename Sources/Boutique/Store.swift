@_exported import Bodega
import DequeModule
import OrderedCollections
import Foundation
import Observation

/// A fancy persistence layer.
///
/// A ``Store`` for your app which provides you a dual-layered data architecture with a very simple API.
///
/// The ``Store`` exposes an array of items, which you can reference simply by calling `store.items`.
///
/// Because ``Store`` implements the `@Observable` protocol, you can also observe and respond to changes reactively,
/// for example in an `.onChange` handler.
///
/// The ``Store`` also exposes an `AsyncStream` through the `values` property, which allows you to observe changes
/// to the items in your ``Store`` with a `for await` loop.
///
/// Under the hood the ``Store`` is doing the work of saving all changes to a persistence layer when you insert
/// or remove items, which allows you to build an offline-first app for free, all inclusive, *no extra code required*.
///
/// **How The Store Works**
///
/// A ``Store`` is a higher level abstraction than Bodega's `ObjectStorage`, containing and leveraging an in-memory
/// store, the `items` array, and a `StorageEngine` for it's persistence layer.
///
/// The `StorageEngine` you initialize a ``Store`` with (such as `DiskStorageEngine` or `SQLiteStorageEngine`) will
/// be where items are stored permanently. If you do not provide a `StorageEngine` parameter then the ``Store`` will
/// default to using an Bodega's SQLiteStorageEngine with a database located in the app's `defaultStorageDirectory`,
/// in a "Data" subdirectory.
///
/// As a user you will always be interacting with the ``Store``s memory layer, represented by the ``Store``'s
/// array of ``items``. This means after initializing a ``Store`` with a `StorageEngine` you never have
/// to think about how the data is being saved.
///
/// The `SQLiteStorageEngine` is a safe, fast, and easy database to based on SQLite, a great default!
///
/// **If you prefer to use your own persistence layer or want to save your items to another location,
/// you can use the `storage` parameter like so**
/// ```
/// SQLiteStorageEngine(directory: .documents(appendingPath: "Assets"))
/// ```
///
/// **How Cache Identifiers Work**
///
/// The `cacheIdentifier` generates a unique `String` representing a key for storing your item in the underlying
/// persistence layer (the `StorageEngine`).
///
/// The `cacheIdentifier` is `KeyPath` rather than a `String`, a good strategy for generating a stable
/// and unique `cacheIdentifier` is to conform to `Identifiable` and point to `\.id`.
/// That is *not* required though, and you are free to use any `String` property on your `Item` or even a type
/// which can be converted into a `String` such as `\.url.path`.
///
/// Mutations are serialized per Store, to keep persistence and published items in sync.
@MainActor
@Observable
public final class Store<Item: StorableItem> {
    private let valueSubject: AsyncValueSubject<StoreEvent<Item>>

    private let storageEngine: StorageEngine
    private let cacheIdentifier: KeyPath<Item, String>
    private let coders = Coders()

    @ObservationIgnored
    private var storageKeys: [String: CacheKey]?

    @ObservationIgnored
    private var mutationInProgress = false

    @ObservationIgnored
    private var waitingMutations: Deque<CheckedContinuation<Void, Never>> = []

    /// The items held onto by the ``Store``.
    ///
    /// The user can read the state of ``items`` at any time or subscribe to it however they wish, but you desire making
    /// modifications to ``items`` you must use ``insert(_:)-7z2oe``, ``remove(_:)-3nzlq``, or ``removeAll()-9zfmy``.
    public private(set) var items: [Item] = []

    /// Initializes a new ``Store`` for persisting items to a memory cache and a storage engine,
    /// to act as a source of truth.
    ///
    /// The ``items`` will be loaded asynchronously in a background task. If you are not using this with @``Stored``
    /// and need to show the contents of the Store right away, you have two options.
    ///
    /// - Move the ``Store`` initialization to an `async` context so `init` returns only once items have been loaded.
    ///
    /// ```
    /// let store: Store<Item>
    ///
    /// init() async throws {
    ///     store = try await Store(...)
    ///     // Now the store will have `items` already loaded.
    ///     let items = await store.items
    /// }
    /// ```
    ///
    /// - Alternatively you can use the synchronous initializer and then await for items to load before accessing them.
    ///
    /// ```
    /// let store: Store<Item> = Store(...)
    ///
    /// func getItems() async throws -> [Item] {
    ///     try await store.itemsHaveLoaded()
    ///     return await store.items
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - storage: A `StorageEngine` to initialize a ``Store`` instance with.
    ///   - cacheIdentifier: A `KeyPath` from the `Item` pointing to a `String`, which the ``Store`` will use
    ///   to create a unique identifier for the item when it's saved.
    public init(storage: StorageEngine, cacheIdentifier: KeyPath<Item, String>) {
        self.storageEngine = storage
        self.cacheIdentifier = cacheIdentifier
        self.valueSubject = AsyncValueSubject(.initial)

        // Begin loading items in the background.
        _ = self.loadStoreTask
    }

    /// Initializes a new ``Store`` for persisting items to a memory cache and a storage engine,
    /// to act as a source of truth, and await for the ``items`` to load.
    ///
    /// - Parameters:
    ///   - storage: A `StorageEngine` to initialize a ``Store`` instance with.
    ///   - cacheIdentifier: A `KeyPath` from the `Item` pointing to a `String`, which the ``Store`` will use
    ///   to create a unique identifier for the item when it's saved.
    public init(storage: StorageEngine, cacheIdentifier: KeyPath<Item, String>) async throws {
        self.storageEngine = storage
        self.cacheIdentifier = cacheIdentifier
        self.valueSubject = AsyncValueSubject(.initial)

        try await self.itemsHaveLoaded()
    }

    /// Awaits for ``items`` to be loaded.
    ///
    /// When initializing a ``Store`` in a non-async context, the items are loaded in a background task.
    /// This function provides a way to `await` its completion before accessing the ``items``.
    ///
    /// This method throws if the `StorageEngine` can't be read or the ``Store`` value can't be decoded.
    ///
    /// This will always report the initial load's result. After a failed load, an explicit successful
    /// ``removeAll()-9zfmy`` allows new mutations, but this method continues to throw the original loading error.
    public func itemsHaveLoaded() async throws {
        try await loadStoreTask.value
    }

    /// Inserts an item into the store.
    ///
    /// When an item is inserted with the same `cacheIdentifier` as an item that already exists
    /// in the ``Store`` the item being inserted will replace the item in the ``Store``.
    /// You can think of the ``Store`` as a bag of items, removing complexity when it comes to managing items, indices,
    /// and more, but it also means you need to choose well thought out and uniquely identifying `cacheIdentifier`s.
    ///
    /// - Parameters:
    ///   - item: The item you are inserting into the ``Store``.
    /// - Returns: An ``Operation`` that can be used to insert an item as part of a chain.
    @_disfavoredOverload
    public func insert(_ item: Item) async throws -> Operation {
        let operation = Operation(store: self)
        return try await operation.insert(item)
    }

    /// Inserts an item into the ``Store``.
    ///
    /// When an item is inserted with the same `cacheIdentifier` as an item that already exists
    /// in the ``Store`` the item being inserted will replace the item in the ``Store``.
    /// You can think of the ``Store`` as a bag of items, removing complexity when it comes to managing items, indices,
    /// and more, but it also means you need to choose well thought out and uniquely identifying `cacheIdentifier`s.
    ///
    /// - Parameters:
    ///   - item: The item you are inserting into the ``Store``.
    public func insert(_ item: Item) async throws {
        try await self.performInsert(item)
    }

    /// Inserts an array of items into the ``Store``.
    ///
    /// Prefer inserting multiple items using this method instead of calling ``insert(_:)-7z2oe`` multiple times
    /// to avoid making multiple separate dispatches to the `@MainActor`.
    ///
    /// - Parameters:
    ///   - items: The items to insert into the store.
    /// - Returns: An ``Operation`` that can be used to insert items as part of a chain.
    @_disfavoredOverload
    public func insert(_ items: [Item]) async throws -> Operation {
        let operation = Operation(store: self)
        return try await operation.insert(items)
    }

    /// Inserts an array of items into the ``Store``.
    ///
    /// Prefer inserting multiple items using this method instead of calling ``insert(_:)-3j9hw`` multiple times
    /// to avoid making multiple separate dispatches to the `@MainActor`.
    ///
    /// - Parameters:
    ///   - items: The items to insert into the store.
    public func insert(_ items: [Item]) async throws {
        try await self.performInsert(items)
    }

    /// Removes an item from the ``Store``.
    ///
    /// - Parameter item: The item you are removing from the ``Store``.
    /// - Returns: An ``Operation`` that can be used to remove an item as part of a chain.
    @_disfavoredOverload
    public func remove(_ item: Item) async throws -> Operation {
        let operation = Operation(store: self)
        return try await operation.remove(item)
    }

    /// Removes an item from the ``Store``.
    /// - Parameter item: The item you are removing from the ``Store``.
    public func remove(_ item: Item) async throws {
        try await self.performRemove(item)
    }

    /// Removes a list of items from the ``Store``.
    ///
    /// Prefer removing multiple items using this method instead of calling ``remove(_:)-51ya6`` multiple times
    /// to avoid making multiple separate dispatches to the `@MainActor`.
    /// - Parameter items: The items you are removing from the ``Store``.
    /// - Returns: An ``Operation`` that can be used to remove items as part of a chain.
    @_disfavoredOverload
    public func remove(_ items: [Item]) async throws -> Operation {
        let operation = Operation(store: self)
        return try await operation.remove(items)
    }

    /// Removes a list of items from the ``Store``.
    ///
    /// Prefer removing multiple items using this method instead of calling ``remove(_:)-5dwyv`` multiple times
    /// to avoid making multiple separate dispatches to the `@MainActor`.
    /// - Parameter items: The items you are removing from the ``Store``.
    public func remove(_ items: [Item]) async throws {
        try await self.performRemove(items)
    }

    /// Removes all items from the store's memory cache and storage engine.
    ///
    /// A separate method you should use when removing all data rather than calling ``remove(_:)-1w3lx``
    /// or ``remove(_:)-51ya6`` multiple times. This method handles removing all of the data in one operation
    /// rather than iterating over every item in the ``Store``, avoiding multiple dispatches to the `@MainActor`,
    /// with far better performance.
    /// - Returns: An ``Operation`` that can be used to remove items as part of a chain.
    @_disfavoredOverload
    public func removeAll() async throws -> Operation {
        let operation = Operation(store: self)
        return try await operation.removeAll()
    }

    /// Removes all items from the store's memory cache and storage engine.
    ///
    /// A separate method you should use when removing all data rather than calling ``remove(_:)-5dwyv``
    /// or ``remove(_:)-3nzlq`` multiple times. This method handles removing all of the data in one operation
    /// rather than iterating over every item in the ``Store``, avoiding multiple dispatches to the `@MainActor`,
    /// with far better performance.
    public func removeAll() async throws {
        try await self.performRemoveAll()
    }

    /// An `AsyncStream` that emits all changes for the `items` in a ``Store``, .
    ///
    /// This stream will emit an `initial` value when subscribed to, and will further emit any changes
    /// to the value with their associated operation when ``insert(_:)-3j9hw`` or ``remove(_:)-51ya6``,
    /// or ``removeAll()-1xc24`` are called.
    ///
    /// The `StoreEvent` contains both the operation type (.initialized, .loaded, .insert,
    /// or .remove) and the items affected by the operation. This allows for more granular observation of changes
    /// to the Store compared to simply observing the items array.
    ///
    /// ```swift
    /// func monitorStoreEvents() async {
    ///     for await event in store.events {
    ///         switch event.operation {
    ///         case .initialized:
    ///             print("Store has initialized")
    ///         case .loaded:
    ///             print("Store has loaded with items", event.items)
    ///         case .insert:
    ///             print("Store inserted items", event.items)
    ///         case .remove:
    ///             print("Store removed items", event.items)
    ///         }
    ///     }
    /// }
    /// ```
    public var events: AsyncStream<StoreEvent<Item>> {
        self.valueSubject.values
    }

    /// A `Task` that will kick off loading items into the ``Store``.
    @ObservationIgnored
    private lazy var loadStoreTask: Task<Void, Error> = Task { @MainActor in
        // Preview stores are already loaded and never read from a storage engine.
        guard self.storageKeys == nil else { return }

        do {
            let records = try await self.storageEngine.readAllDataAndKeys()
            let items = try await self.coders.decode(records.map(\.data))
            var storageKeys = Dictionary<String, CacheKey>(minimumCapacity: records.count)

            for (item, record) in zip(items, records) {
                let identifier = item[keyPath: self.cacheIdentifier]
                guard storageKeys.updateValue(record.key, forKey: identifier) == nil else {
                    throw LoadingError.duplicateIdentifier(identifier)
                }
            }

            self.storageKeys = storageKeys
            self.items = items
        } catch {
            self.items = []
            throw error
        }

        self.valueSubject.send(.loaded(self.items))
    }

    #if DEBUG
    private init(previewItems: [Item], cacheIdentifier: KeyPath<Item, String>) {
        self.storageEngine = PreviewStorage()
        self.cacheIdentifier = cacheIdentifier
        self.storageKeys = [:]
        self.items = previewItems
        self.valueSubject = AsyncValueSubject(.loaded(previewItems))
    }
    #endif
}

public extension Store {
    /// A failure to load records that have a unique logical identity.
    enum LoadingError: Error {
        /// When multiple persisted records use equal identifiers. The records will be preserved
        /// until explicitly cleared.
        case duplicateIdentifier(String)
    }
}

#if DEBUG
public extension Store {
    /// A ``Store`` to be used for SwiftUI Previews and only SwiftUI Previews!
    ///
    /// This version of a ``Store`` allows you to pass in the ``items`` you would like to render in a SwiftUI Preview.
    /// It will create a a ``Store`` that **only** holds items in memory so it should not be used in production,
    /// nor will it compile for Release builds.
    ///
    /// - Parameters:
    ///   - items: The items that the ``Store`` will be initialized with.
    ///   - cacheIdentifier: A `KeyPath` from the `Item` pointing to a `String`, which the ``Store`` will use
    ///   to create a unique identifier for the item when it's saved.
    /// - Returns: A ``Store`` that populates items in memory so you can pass a ``Store``
    /// to @``Stored`` in SwiftUI Previews.
    @MainActor
    static func previewStore(items: [Item], cacheIdentifier: KeyPath<Item, String>) -> Store<Item> {
        Store(previewItems: items, cacheIdentifier: cacheIdentifier)
    }

    /// A ``Store`` to be used for SwiftUI Previews and only SwiftUI Previews!
    ///
    /// This version of a ``Store`` allows you to pass in the ``items`` you would like to render in a SwiftUI Preview.
    /// It will create a a ``Store`` that **only** holds items in memory so it should not be used in production,
    /// nor will it compile for Release builds.
    ///
    /// This function eschews providing a `cacheIdentifier` when our `Item` conforms to `Identifiable`
    /// with an `id` that is a `String`. While it's not required for your `Item` to conform to `Identifiable`,
    /// many SwiftUI-related objects do so this initializer provides a nice convenience.
    ///
    /// - Parameters:
    ///   - items: The items that the ``Store`` will be initialized with.
    /// - Returns: A ``Store`` that populates items in memory so you can pass a ``Store``
    /// to @``Stored`` in SwiftUI Previews.
    static func previewStore(items: [Item]) -> Store<Item> where Item: Identifiable, Item.ID == String {
        previewStore(items: items, cacheIdentifier: \.id)
    }

    /// A ``Store`` to be used for SwiftUI Previews and only SwiftUI Previews!
    ///
    /// This version of a ``Store`` allows you to pass in the ``items`` you would like to render in a SwiftUI Preview.
    /// It will create a a ``Store`` that **only** holds items in memory so it should not be used in production,
    /// nor will it compile for Release builds.
    ///
    /// This function eschews providing a `cacheIdentifier` when our `Item` conforms to `Identifiable`
    /// with an `id` that is a `UUID`. While it's not required for your `Item` to conform to `Identifiable`,
    /// many SwiftUI-related objects do so this initializer provides a nice convenience.
    ///
    /// - Parameters:
    ///   - items: The items that the ``Store`` will be initialized with.
    /// - Returns: A ``Store`` that populates items in memory so you can pass a ``Store``
    /// to @``Stored`` in SwiftUI Previews.
    static func previewStore(items: [Item]) -> Store<Item> where Item: Identifiable, Item.ID == UUID {
        previewStore(items: items, cacheIdentifier: \.id.uuidString)
    }
}
#endif

// Internal versions of the `insert`, `remove`, and `removeAll` function code paths so we can avoid duplicating code.
internal extension Store {
    func performInsert(_ item: Item, firstRemovingExistingItems existingItemsStrategy: ItemRemovalStrategy<Item>? = nil) async throws {
        if let strategy = existingItemsStrategy {
            return try await self.performInsert([item], firstRemovingExistingItems: strategy)
        }

        await self.beginMutation()

        defer {
            self.endMutation()
        }

        try Task.checkCancellation()
        try await self.requireLoadedKeys()

        let data = try await self.coders.encode(item)
        try Task.checkCancellation()
        let currentItems = self.items

        // Take the current items array and turn it into an OrderedDictionary.
        let identifier = item[keyPath: self.cacheIdentifier]
        let currentItemsKeys = currentItems.map({ $0[keyPath: self.cacheIdentifier] })
        var currentValuesDictionary = OrderedDictionary<String, Item>(uniqueKeys: currentItemsKeys, values: currentItems)
        currentValuesDictionary[identifier] = item

        // We persist only the newly added items, rather than rewriting all of the items
        try await self.persistItem(item, data: data)

        self.items = Array(currentValuesDictionary.values)

        self.valueSubject.send(.insert([item]))
    }

    func performInsert(_ items: [Item], firstRemovingExistingItems existingItemsStrategy: ItemRemovalStrategy<Item>? = nil) async throws {
        await self.beginMutation()

        defer {
            self.endMutation()
        }

        try Task.checkCancellation()
        try await self.requireLoadedKeys(unlessRemovingAll: existingItemsStrategy)

        var insertedItemsDictionary = OrderedDictionary<String, Item>()

        // Deduplicate items passed into `insert(items:)` by taking advantage
        // of the fact that an OrderedDictionary can't have duplicate keys.
        for item in items {
            let identifier = item[keyPath: self.cacheIdentifier]
            insertedItemsDictionary[identifier] = item
        }

        let insertedItems = Array(insertedItemsDictionary.values)
        let data = try await self.coders.encode(insertedItems)
        try Task.checkCancellation()
        var currentItems = self.items

        if let strategy = existingItemsStrategy {
            self.removeItemsFromMemory(&currentItems, withStrategy: strategy)
        }

        // Take the current items array and turn it into an OrderedDictionary.
        let currentItemsKeys = currentItems.map({ $0[keyPath: self.cacheIdentifier] })
        var currentValuesDictionary = OrderedDictionary<String, Item>(uniqueKeys: currentItemsKeys, values: currentItems)

        // Add the new items into the dictionary representation of our items.
        for item in insertedItemsDictionary {
            let identifier = item.value[keyPath: self.cacheIdentifier]
            currentValuesDictionary[identifier] = item.value
        }

        if case .allStoredItems? = existingItemsStrategy?.removalScope, insertedItems.isEmpty || self.storageKeys == nil {
            // Clear storage first when nothing replaces its items, or when they never loaded and may be unreadable.
            try await self.storageEngine.removeAllData()
            self.storageKeys = [:]
        }

        // We persist only the newly added items, rather than rewriting all of the items
        try await self.persistItems(insertedItems, data: data)

        // Remove existing items only after saving their replacements, so that a crash or a failed write
        // in between leaves extra items in storage rather than none.
        if let strategy = existingItemsStrategy {
            try await self.removeItemsFromStorageEngine(withStrategy: strategy, keeping: insertedItems)
        }

        self.items = Array(currentValuesDictionary.values)

        self.valueSubject.send(.insert(insertedItems))
    }

    func performRemove(_ item: Item) async throws {
        await self.beginMutation()

        defer {
            self.endMutation()
        }

        try Task.checkCancellation()
        try await self.requireLoadedKeys()

        try await self.removePersistedItem(item)

        let cacheKeyString = item[keyPath: self.cacheIdentifier]
        let itemKeys = Set([cacheKeyString])

        self.items.removeAll(where: { item in
            itemKeys.contains(item[keyPath: self.cacheIdentifier])
        })

        self.valueSubject.send(.remove([item]))
    }

    func performRemove(_ items: [Item]) async throws {
        await self.beginMutation()

        defer {
            self.endMutation()
        }

        try Task.checkCancellation()
        try await self.requireLoadedKeys()

        let itemKeys = Set(items.map({ $0[keyPath: self.cacheIdentifier] }))

        try await self.removePersistedItems(items: items)

        self.items.removeAll(where: { item in
            itemKeys.contains(item[keyPath: self.cacheIdentifier])
        })

        self.valueSubject.send(.remove(items))
    }

    func performRemoveAll() async throws {
        await self.beginMutation()

        defer {
            self.endMutation()
        }

        try Task.checkCancellation()

        let currentItems = self.items

        try await self.storageEngine.removeAllData()

        self.storageKeys = [:]
        self.items = []

        self.valueSubject.send(.remove(currentItems))
    }
}

private extension Store {
    func requireLoadedKeys(unlessRemovingAll strategy: ItemRemovalStrategy<Item>? = nil) async throws {
        if case .allStoredItems? = strategy?.removalScope { return }

        if self.storageKeys == nil {
            try await self.loadStoreTask.value
        }
    }

    // Loading and encoding work suspend, so a mutation must own this gate through
    // persistence and publication rather than holding a stale snapshot of items.
    func beginMutation() async {
        // Preserve the ability to clear or replace data after a failed load.
        _ = await self.loadStoreTask.result

        if !self.mutationInProgress {
            self.mutationInProgress = true
            return
        }

        await withCheckedContinuation { continuation in
            self.waitingMutations.append(continuation)
        }
    }

    func endMutation() {
        if let continuation = self.waitingMutations.popFirst() {
            continuation.resume()
        } else {
            self.mutationInProgress = false
        }
    }

    func persistItem(_ item: Item, data: Data) async throws {
        let identifier = item[keyPath: self.cacheIdentifier]
        let cacheKey = self.storageKeys?[identifier] ?? CacheKey(identifier)

        // Reserve before writing: a throwing engine may already have committed.
        self.storageKeys?[identifier] = cacheKey

        try await self.storageEngine.write(data, key: cacheKey)
    }

    func persistItems(_ items: [Item], data: [Data]) async throws {
        let dataAndKeys = zip(items, data).map { item, data in
            let identifier = item[keyPath: self.cacheIdentifier]
            let key = self.storageKeys?[identifier] ?? CacheKey(identifier)
            self.storageKeys?[identifier] = key
            return (key: key, data: data)
        }

        try await self.storageEngine.write(dataAndKeys)
    }

    func removePersistedItem(_ item: Item) async throws {
        let identifier = item[keyPath: self.cacheIdentifier]
        let cacheKey = self.storageKeys?[identifier] ?? CacheKey(identifier)

        try await self.storageEngine.remove(key: cacheKey)
        self.storageKeys?.removeValue(forKey: identifier)
    }

    func removePersistedItems(items: [Item]) async throws {
        let identifiers = items.map({ $0[keyPath: self.cacheIdentifier] })
        let itemKeys = identifiers.map({ self.storageKeys?[$0] ?? CacheKey($0) })

        try await self.storageEngine.remove(keys: itemKeys)

        for identifier in identifiers {
            self.storageKeys?.removeValue(forKey: identifier)
        }
    }

    func removeItemsFromStorageEngine(withStrategy strategy: ItemRemovalStrategy<Item>, keeping insertedItems: [Item]) async throws {
        let insertedIdentifiers = Set(insertedItems.map({ $0[keyPath: self.cacheIdentifier] }))

        switch strategy.removalScope {
        case .allStoredItems:
            let insertedKeys = (self.storageKeys ?? [:]).filter({ insertedIdentifiers.contains($0.key) })

            // An engine lists a record by its key's hashed value, or by the identifier the key was made from.
            // Compare bytes, because String treats different spellings of an accented character as equal.
            let insertedNames = Set(insertedKeys.flatMap({ [Array($0.key.utf8), Array($0.value.value.utf8)] }))

            // Ask storage for its keys, since it can hold records that this store never loaded.
            let removedKeys = try await self.storageEngine.allKeys().filter({ !insertedNames.contains(Array($0.value.utf8)) })

            if !removedKeys.isEmpty {
                try await self.storageEngine.remove(keys: removedKeys)
            }

            self.storageKeys = insertedKeys

        case .selectedItems:
            let items = strategy.removedItems(self.items).filter({ !insertedIdentifiers.contains($0[keyPath: self.cacheIdentifier]) })

            guard !items.isEmpty else { return }

            try await self.removePersistedItems(items: items)
        }
    }

    func removeItemsFromMemory(_ items: inout [Item], withStrategy strategy: ItemRemovalStrategy<Item>) {
        switch strategy.removalScope {
        case .allStoredItems:
            items.removeAll()
        case .selectedItems:
            let removedItems = strategy.removedItems(items)
            let identifiers = Set(removedItems.map({ $0[keyPath: self.cacheIdentifier] }))
            items.removeAll(where: { identifiers.contains($0[keyPath: self.cacheIdentifier]) })
        }
    }
}

#if DEBUG
private extension Store {
    // Store owns preview state; this actor keeps mutations on the ordinary path
    // without sharing or persisting any data between previews.
    actor PreviewStorage: StorageEngine {
        func write(_ data: Data, key: CacheKey) {}
        func write(_ dataAndKeys: [(key: CacheKey, data: Data)]) {}
        func read(key: CacheKey) -> Data? { nil }
        func readDataAndKeys(keys: [CacheKey]) -> [(key: CacheKey, data: Data)] { [] }
        func remove(key: CacheKey) {}
        func removeAllData() {}
        func keyExists(_ key: CacheKey) -> Bool { false }
        func allKeys() -> [CacheKey] { [] }
        func createdAt(key: CacheKey) -> Date? { nil }
        func updatedAt(key: CacheKey) -> Date? { nil }
    }
}
#endif
