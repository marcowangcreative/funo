import Foundation

/// A small, deterministic in-memory LRU. `NSCache` evicts under memory
/// pressure with no warning, which is what made already-cut face crops
/// vanish after a few dozen photos (and again whenever a thumbnail decode
/// spiked memory). This one evicts only at `capacity`, oldest first.
public struct LRUMemoryCache<Key: Hashable, Value> {
    public let capacity: Int
    private var map: [Key: Value] = [:]
    private var order: [Key] = []

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { map.count }

    public subscript(_ key: Key) -> Value? {
        mutating get { touch(key) }
        set {
            if let newValue {
                set(key, newValue)
            } else {
                remove(key)
            }
        }
    }

    public mutating func value(for key: Key) -> Value? { touch(key) }

    public mutating func set(_ key: Key, _ value: Value) {
        if map[key] != nil {
            order.removeAll { $0 == key }
        } else if map.count >= capacity, let evict = order.first {
            order.removeFirst()
            map[evict] = nil
        }
        map[key] = value
        order.append(key)
    }

    public mutating func remove(_ key: Key) {
        guard map.removeValue(forKey: key) != nil else { return }
        order.removeAll { $0 == key }
    }

    public mutating func removeAll() {
        map.removeAll()
        order.removeAll()
    }

    private mutating func touch(_ key: Key) -> Value? {
        guard let value = map[key] else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return value
    }
}
