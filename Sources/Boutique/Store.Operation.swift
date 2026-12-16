public extension Store {
    /// An operation is a type that allows you to stack ``insert(_:)-7z2oe``,
    /// ``remove(_:)-8ufsb``, or ``removeAll()-1xc24`` calls in a chained manner.
    ///
    /// This allows for simple fluent syntax such as `store.removeAll().insert(items)`, rather than having
    /// them be split over two operations, and making two separate dispatches to the `@MainActor`.
    /// (Dispatching to the main actor multiple times can lead to users seeing odd visual experiences
    /// in SwiftUI apps, which is why Boutique goes to great lengths to help avoid that.)
    @MainActor
    final class Operation {
        private let store: Store
        private var operationsHaveRun = false
        private var operations = [Action]()

        internal init(store: Store) {
            self.store = store
        }

        /// Inserts an item into the ``Store``.
        ///
        /// When an item is inserted with the same `cacheIdentifier` as an item that already exists in the ``Store``
        /// the item being inserted will replace the item in the ``Store``. You can think of the ``Store`` as a bag
        /// of items, removing complexity when it comes to managing items, indices, and more,
        /// but it also means you need to choose well thought out and uniquely identifying `cacheIdentifier`s.
        ///
        /// - Parameters:
        ///   - item: The item you are inserting into the ``Store``.
        public func insert(_ item: Item) async throws -> Operation {
            let removal = self.takePrecedingRemoval()
            self.operations.append(.insert(.single(item), removal))

            return self
        }

        /// Inserts an array of items into the ``Store``.
        ///
        /// Prefer inserting multiple items using this method instead of calling ``insert(_:)-1nu61``
        /// multiple times to avoid making multiple separate dispatches to the `@MainActor`.
        ///
        /// - Parameters:
        ///   - items: The items to insert into the store.
        public func insert(_ items: [Item]) async throws -> Operation {
            let removal = self.takePrecedingRemoval()
            self.operations.append(.insert(.batch(items), removal))

            return self
        }

        /// Removes an item from the ``Store``.
        /// - Parameter item: The item you are removing from the ``Store``.
        public func remove(_ item: Item) async throws -> Operation {
            self.operations.append(.removeItem(item))

            return self
        }

        /// Removes a list of items from the ``Store``.
        ///
        /// Prefer removing multiple items using this method instead of calling ``remove(_:)-8ufsb``
        /// multiple times to avoid making multiple separate dispatches to the `@MainActor`.
        /// - Parameter items: The items you are removing from the `Store`.
        public func remove(_ items: [Item]) async throws -> Operation {
            self.operations.append(.removeItems(items))

            return self
        }

        /// Removes all items from the ``Store``'s memory cache and StorageEngine.
        ///
        /// A separate method you should use when removing all data rather than calling
        /// ``remove(_:)-8ufsb`` or ``remove(_:)-2tqlz`` multiple times.
        /// This method handles removing all of the data in one operation rather than iterating over every item
        /// in the ``Store``, avoiding multiple dispatches to the `@MainActor`, with far better performance.
        public func removeAll() async throws -> Operation {
            self.operations.append(.removeAll)

            return self
        }

        /// A function that runs a series of chained operations.
        ///
        /// If you create an `Operation` chain you must manually invoke ``run()`` for the operations to execute.
        /// If you do not then each `Operation` will be created, but not executed.
        public func run() async throws {
            guard !self.operationsHaveRun else { return }

            self.operationsHaveRun = true

            for operation in self.operations {
                switch operation {
                case let .insert(insertion, removal):
                    try await self.store.performInsert(insertion, firstRemovingExistingItems: removal)
                case let .removeItem(item):
                    try await self.store.performRemove(item)
                case let .removeItems(items):
                    try await self.store.performRemove(items)
                case .removeAll:
                    try await self.store.performRemoveAll()
                }
            }
        }
    }
}

private extension Store.Operation {
    enum Action {
        case insert(Store.Insertion, Store.ItemRemovalStrategy<Item>?)
        case removeItem(Item)
        case removeItems([Item])
        case removeAll
    }

    func takePrecedingRemoval() -> Store.ItemRemovalStrategy<Item>? {
        switch self.operations.last {
        case let .removeItems(items):
            self.operations.removeLast()
            return .items(items)
        case .removeAll:
            self.operations.removeLast()
            return .all
        default:
            return nil
        }
    }
}
