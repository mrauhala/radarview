import Foundation
import Metal

/// A per-frame bump allocator over one shared `MTLBuffer`. The renderer rotates through a few of these so
/// the CPU never writes memory the GPU is still reading.
final class FrameArena {
    let buffer: MTLBuffer
    private(set) var offset = 0

    init(device: MTLDevice, capacity: Int, label: String) throws {
        guard let buffer = device.makeBuffer(length: capacity, options: [.storageModeShared, .cpuCacheModeWriteCombined]) else {
            throw RenderError.resource(label)
        }
        buffer.label = label
        self.buffer = buffer
    }

    func reset() { offset = 0 }

    /// Space for `count` values of `T`, 256-byte aligned; nil when the arena is full (the draw is skipped).
    func allocate<T>(_ type: T.Type, count: Int) -> (pointer: UnsafeMutablePointer<T>, offset: Int)? {
        guard count > 0 else { return nil }
        let start = (offset + 255) & ~255
        let end = start + count * MemoryLayout<T>.stride
        guard end <= buffer.length else { return nil }
        offset = end
        return ((buffer.contents() + start).bindMemory(to: T.self, capacity: count), start)
    }

    /// Copies `values` into the arena.
    func append<T>(_ values: [T]) -> Int? {
        guard let slot = allocate(T.self, count: values.count) else { return nil }
        values.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { slot.pointer.update(from: base, count: values.count) }
        }
        return slot.offset
    }
}

/// Writes instances of one type into an arena region and remembers how many were written.
struct InstanceWriter<T> {
    let pointer: UnsafeMutablePointer<T>?
    let offset: Int
    let capacity: Int
    private(set) var count = 0

    init(arena: FrameArena, capacity: Int) {
        if let slot = arena.allocate(T.self, count: capacity) {
            pointer = slot.pointer
            offset = slot.offset
            self.capacity = capacity
        } else {
            pointer = nil
            offset = 0
            self.capacity = 0
        }
    }

    var isFull: Bool { count >= capacity }

    mutating func append(_ value: T) {
        guard let pointer, count < capacity else { return }
        pointer[count] = value
        count += 1
    }
}
