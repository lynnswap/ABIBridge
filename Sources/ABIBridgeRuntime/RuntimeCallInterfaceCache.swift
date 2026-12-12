import ABIBridgeCore
import Foundation
import Synchronization

struct RuntimeCallInterfaceKey: Sendable, Hashable {
    let result: RuntimeValueType
    let parameters: [RuntimeValueType]
    var fixedParameterCount: Int? = nil
    var error: RuntimeValueType? = nil
    var typedError = false
    var inheritsCallerIsolation = false
    var witnessMethod = false

    func hash(into hasher: inout Hasher) {
        // Keep hashing independent of the argument count. Equality checks
        // every native layout, including the middle arguments and nested fields.
        hasher.combine(fixedParameterCount)
        hasher.combine(typedError)
        hasher.combine(inheritsCallerIsolation)
        hasher.combine(witnessMethod)
        hasher.combine(result.size)
        hasher.combine(result.alignment)
        hasher.combine(error?.size)
        hasher.combine(parameters.count)
        hasher.combine(parameters.first?.size)
        hasher.combine(parameters.last?.size)
    }

    static func == (first: Self, second: Self) -> Bool {
        guard first.parameters.count == second.parameters.count,
            first.fixedParameterCount == second.fixedParameterCount,
            first.typedError == second.typedError,
            first.inheritsCallerIsolation == second.inheritsCallerIsolation,
            first.witnessMethod == second.witnessMethod,
            equal(first.result, second.result)
        else { return false }
        switch (first.error, second.error) {
        case (.none, .none): break
        case (.some(let first), .some(let second)):
            guard equal(first, second) else { return false }
        default: return false
        }
        for index in first.parameters.indices {
            if !equal(first.parameters[index], second.parameters[index]) { return false }
        }
        return true
    }

    private static func equal(_ first: RuntimeValueType, _ second: RuntimeValueType) -> Bool {
        first === second || ABIValueTypesEqual(first.handle, second.handle)
    }
}

// Keys contain only native layouts. Codecs, metatypes, image discovery, and
// callback bodies are resolved before reaching this cache.
final class RuntimeCallInterfaceCache<Interface: Sendable>: Sendable {
    #if DEBUG
    private let beforeWaitingForPreparation: (@Sendable () -> Void)?

    init(beforeWaitingForPreparation: (@Sendable () -> Void)? = nil) {
        self.beforeWaitingForPreparation = beforeWaitingForPreparation
    }
    #endif

    private enum Entry: Sendable {
        case preparing(Preparation)
        case ready(Interface)
    }

    // Only concurrent callers joining the same build wait on this condition.
    private final class Preparation: @unchecked Sendable {
        private let condition = NSCondition()
        private var result: Result<Interface, any Error>?
        #if DEBUG
        private let beforeWaiting: (@Sendable () -> Void)?

        init(beforeWaiting: (@Sendable () -> Void)?) {
            self.beforeWaiting = beforeWaiting
        }
        #endif

        func wait() throws -> Interface {
            condition.lock()
            defer { condition.unlock() }
            while true {
                if let result { return try result.get() }
                #if DEBUG
                // Notify under the condition lock so completion cannot
                // overtake the waiter. The callback must not reenter the cache.
                beforeWaiting?()
                #endif
                condition.wait()
            }
        }

        func complete(_ result: Result<Interface, any Error>) {
            condition.lock()
            self.result = result
            condition.broadcast()
            condition.unlock()
        }
    }

    private struct State {
        var entries: [RuntimeCallInterfaceKey: Entry] = [:]
        var completed: [(key: RuntimeCallInterfaceKey, interface: Interface)] = []
    }

    private let state = Mutex(State())

    func interface(
        for key: RuntimeCallInterfaceKey,
        build: () throws -> Interface
    ) throws -> Interface {
        var builder = false
        let entry = state.withLock { state -> Entry in
            if let last = state.completed.indices.last, state.completed[last].key == key {
                return .ready(state.completed[last].interface)
            }
            if let entry = state.entries[key] { return entry }
            #if DEBUG
            let preparation = Preparation(beforeWaiting: beforeWaitingForPreparation)
            #else
            let preparation = Preparation()
            #endif
            builder = true
            state.entries[key] = .preparing(preparation)
            return .preparing(preparation)
        }
        switch entry {
        case .ready(let interface):
            return interface
        case .preparing(let preparation):
            guard builder else { return try preparation.wait() }
            let result = Result { try build() }
            let retired = state.withLock { state -> Interface? in
                guard case .success(let interface) = result else {
                    state.entries[key] = nil
                    return nil
                }
                state.entries[key] = .ready(interface)
                // Only completed entries participate in eviction. Other
                // callers can still join any in-flight build by its key.
                state.completed.append((key, interface))
                guard state.completed.count > 64 else { return nil }
                let oldest = state.completed.removeFirst()
                state.entries[oldest.key] = nil
                return oldest.interface
            }
            preparation.complete(result)
            // Interface disposal can reenter the loader or another lookup.
            withExtendedLifetime(retired) {}
            return try result.get()
        }
    }
}
