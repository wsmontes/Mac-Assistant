import Foundation

/// Cheap, deterministic change detection for captured frames.
/// The capturer downsamples a frame to a tiny grayscale grid before hashing, so no image is kept for unchanged frames.
public enum PerceptionFingerprint {
    /// A small, stable, deterministic fingerprint of sampled grayscale pixels.
    public static func hash(grayscale: [UInt8]) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for value in grayscale {
            hash ^= UInt64(value)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    /// Downsample packed BGRA bytes to a small grayscale grid and hash it.
    public static func bgra(bytes: UnsafeRawBufferPointer, width: Int, height: Int, gridWidth: Int = 32, gridHeight: Int = 20) -> String? {
        guard width > 0, height > 0, bytes.count >= width * height * 4, gridWidth > 0, gridHeight > 0 else { return nil }
        var gray = [UInt8]()
        gray.reserveCapacity(gridWidth * gridHeight)
        for gy in 0..<gridHeight {
            let y = min(height - 1, (gy * height + height / 2) / gridHeight)
            for gx in 0..<gridWidth {
                let x = min(width - 1, (gx * width + width / 2) / gridWidth)
                let offset = (y * width + x) * 4
                let b = Double(bytes[offset])
                let g = Double(bytes[offset + 1])
                let r = Double(bytes[offset + 2])
                gray.append(UInt8(max(0, min(255, (0.114 * b + 0.587 * g + 0.299 * r).rounded()))))
            }
        }
        return hash(grayscale: gray)
    }

    /// Mean absolute grayscale difference in 0...1. Useful for deciding whether a change is meaningful.
    public static func meanDifference(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return 1 }
        var total = 0
        for index in lhs.indices {
            total += abs(Int(lhs[index]) - Int(rhs[index]))
        }
        return Double(total) / (255.0 * Double(lhs.count))
    }
}

public struct PerceptionDebounceDecision: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case ignoreUnchanged
        case schedule
        case emit
    }
    public var action: Action
    public var deadline: Date?
}

/// Latest-only debounce with a minimum spacing between emissions.
/// A burst of changes collapses to the last frame; stable duplicates are ignored.
public struct PerceptionDebouncer: Equatable, Sendable {
    public var debounce: TimeInterval
    public var minInterval: TimeInterval
    private var lastEmittedDigest: String?
    private var lastEmittedAt: Date?
    private var pendingDigest: String?
    private var pendingLastAt: Date?
    private var pendingFirstAt: Date?

    public init(debounce: TimeInterval, minInterval: TimeInterval) {
        self.debounce = max(0, debounce)
        self.minInterval = max(0, minInterval)
    }

    public var hasPending: Bool { pendingDigest != nil }

    public mutating func reset() {
        lastEmittedDigest = nil
        lastEmittedAt = nil
        pendingDigest = nil
        pendingLastAt = nil
        pendingFirstAt = nil
    }

    public mutating func clearPending() {
        pendingDigest = nil
        pendingLastAt = nil
        pendingFirstAt = nil
    }

    /// Feeds a new frame digest at `date`.
    /// Returns `.emit` when the debounce window and minimum interval have both elapsed,
    /// otherwise `.schedule` with the deadline at which `flush` should be called.
    public mutating func note(digest: String, at date: Date) -> PerceptionDebounceDecision {
        if digest == lastEmittedDigest && pendingDigest == nil {
            return PerceptionDebounceDecision(action: .ignoreUnchanged, deadline: nil)
        }
        if pendingDigest == digest {
            // The same change is still on screen: wait for a quiet window.
            pendingLastAt = date
            return scheduleDecision(at: date)
        }
        pendingDigest = digest
        pendingFirstAt = pendingFirstAt ?? date
        pendingLastAt = date
        return scheduleDecision(at: date)
    }

    /// Called when the scheduled deadline arrives. Emits the latest pending digest if it is still worth emitting.
    public mutating func flush(at date: Date) -> PerceptionDebounceDecision {
        guard let pendingDigest, let pendingLastAt else {
            return PerceptionDebounceDecision(action: .ignoreUnchanged, deadline: nil)
        }
        let quietDeadline = pendingLastAt.addingTimeInterval(debounce)
        let spacingDeadline = lastEmittedAt.map { $0.addingTimeInterval(minInterval) } ?? .distantPast
        let deadline = max(quietDeadline, spacingDeadline)
        if date < deadline {
            return PerceptionDebounceDecision(action: .schedule, deadline: deadline)
        }
        if pendingDigest == lastEmittedDigest {
            clearPending()
            return PerceptionDebounceDecision(action: .ignoreUnchanged, deadline: nil)
        }
        lastEmittedDigest = pendingDigest
        lastEmittedAt = date
        clearPending()
        return PerceptionDebounceDecision(action: .emit, deadline: nil)
    }

    /// Forces the pending change out, bypassing time checks (used when the task ends or a refresh is requested).
    public mutating func flushNow(at date: Date) -> String? {
        guard let pendingDigest else { return nil }
        clearPending()
        if pendingDigest == lastEmittedDigest { return nil }
        lastEmittedDigest = pendingDigest
        lastEmittedAt = date
        return pendingDigest
    }

    public var nextDeadline: Date? {
        guard let pendingLastAt else { return nil }
        let quietDeadline = pendingLastAt.addingTimeInterval(debounce)
        let spacingDeadline = lastEmittedAt.map { $0.addingTimeInterval(minInterval) } ?? .distantPast
        return max(quietDeadline, spacingDeadline)
    }

    private func scheduleDecision(at date: Date) -> PerceptionDebounceDecision {
        guard let deadline = nextDeadline else {
            return PerceptionDebounceDecision(action: .schedule, deadline: nil)
        }
        if date >= deadline {
            return PerceptionDebounceDecision(action: .emit, deadline: nil)
        }
        return PerceptionDebounceDecision(action: .schedule, deadline: deadline)
    }
}
