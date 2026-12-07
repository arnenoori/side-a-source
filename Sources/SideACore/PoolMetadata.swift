import Foundation

/// Finds top-level metadata in a UTF-8 request without materializing the conversation.
struct PoolMetadata {
    enum Match {
        case missing, found(Range<Int>), fallback
    }

    static let limit = 64 << 10
    private static let key = Array(#""metadata""#.utf8)

    static func scan(_ body: Data) -> Match {
        body.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return .fallback }
            var scanner = Self(bytes: bytes, base: base)
            return scanner.scanObject()
        }
    }

    private let bytes: UnsafeRawBufferPointer
    private let base: UnsafeRawPointer
    private var index = 0
    private var next: UInt8? { index < bytes.count ? bytes[index] : nil }

    private mutating func scanObject() -> Match {
        skipWhitespace()
        guard take(0x7B) else { return .fallback } // {
        var metadata: Range<Int>?
        skipWhitespace()
        if !take(0x7D) { // }
            repeat {
                skipWhitespace()
                let keyStart = index
                guard skipString() else { return .fallback }
                let name = bytes[keyStart..<index]
                // An escaped top-level key can spell "metadata". Leave duplicate resolution to Foundation too.
                guard !name.contains(0x5C) else { return .fallback }
                skipWhitespace()
                guard take(0x3A) else { return .fallback } // :
                skipWhitespace()
                let start = index
                guard skipValue() else { return .fallback }
                if name.elementsEqual(Self.key) {
                    guard metadata == nil, index - start <= Self.limit else { return .fallback }
                    metadata = start..<index
                }
                skipWhitespace()
            } while take(0x2C) // ,
            guard take(0x7D) else { return .fallback }
        }
        skipWhitespace()
        guard next == nil else { return .fallback }
        return metadata.map(Match.found) ?? .missing
    }

    private mutating func skipValue() -> Bool {
        guard let first = next else { return false }
        switch first {
        case 0x22: return skipString()
        case 0x7B, 0x5B: break // { [
        case 0x2D, 0x30...0x39, 0x66, 0x6E, 0x74: // number, false, null, true
            index += 1
            while let byte = next, !Self.whitespace(byte), byte != 0x2C, byte != 0x7D { index += 1 }
            return true
        default: return false
        }
        var ends: [UInt8] = []
        while let byte = next {
            switch byte {
            case 0x22:
                guard skipString() else { return false }
                continue
            case 0x7B: ends.append(0x7D)
            case 0x5B: ends.append(0x5D)
            case 0x7D, 0x5D:
                guard ends.popLast() == byte else { return false }
            default: break
            }
            index += 1
            if ends.isEmpty { return true }
            if ends.count > 512 { return false }
        }
        return false
    }

    private mutating func skipString() -> Bool {
        guard take(0x22) else { return false }
        let start = index
        // Large message strings can be skipped at libc's byte-search speed.
        while let quote = memchr(base + index, 0x22, bytes.count - index) {
            let end = base.distance(to: UnsafeRawPointer(quote))
            var slash = end
            while slash > start, bytes[slash - 1] == 0x5C { slash -= 1 }
            index = end + 1
            if (end - slash).isMultiple(of: 2) { return true }
        }
        return false
    }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard next == byte else { return false }
        index += 1
        return true
    }

    private mutating func skipWhitespace() {
        while let byte = next, Self.whitespace(byte) { index += 1 }
    }

    private static func whitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09
    }
}
