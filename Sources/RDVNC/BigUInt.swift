import Foundation

/// Minimal arbitrary-precision unsigned integer: just enough for the Diffie-Hellman exchange in
/// Apple Remote Desktop authentication (modular exponentiation with an odd modulus).
///
/// Limbs are 32-bit, little-endian. Exponentiation uses Montgomery multiplication (CIOS), so a
/// 1024-bit modexp takes a few milliseconds.
struct BigUInt: Equatable, CustomStringConvertible {
    private(set) var limbs: [UInt32]

    init(_ value: UInt64 = 0) {
        limbs = [UInt32(truncatingIfNeeded: value), UInt32(truncatingIfNeeded: value >> 32)]
        normalize()
    }

    /// Big-endian bytes.
    init(bytes: [UInt8]) {
        var limbs = [UInt32](repeating: 0, count: (bytes.count + 3) / 4)
        for (i, byte) in bytes.reversed().enumerated() {
            limbs[i / 4] |= UInt32(byte) << (UInt32(i % 4) * 8)
        }
        self.limbs = limbs
        normalize()
    }

    private init(limbs: [UInt32]) {
        self.limbs = limbs
        normalize()
    }

    private mutating func normalize() {
        while limbs.count > 1, limbs.last == 0 { limbs.removeLast() }
        if limbs.isEmpty { limbs = [0] }
    }

    var isZero: Bool { limbs.count == 1 && limbs[0] == 0 }
    var isOdd: Bool { limbs[0] & 1 == 1 }

    var bitWidth: Int {
        guard let top = limbs.last, top != 0 else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    func bit(_ i: Int) -> Bool {
        let limb = i / 32
        guard limb < limbs.count else { return false }
        return (limbs[limb] >> UInt32(i % 32)) & 1 == 1
    }

    /// Big-endian bytes, left-padded with zeros to `length` (truncating high bytes if longer).
    func bytes(length: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: length)
        for i in 0..<length {
            let limb = i / 4
            guard limb < limbs.count else { break }
            out[length - 1 - i] = UInt8(truncatingIfNeeded: limbs[limb] >> (UInt32(i % 4) * 8))
        }
        return out
    }

    var description: String { bytes(length: limbs.count * 4).map { String(format: "%02x", $0) }.joined() }

    static func compare(_ a: [UInt32], _ b: [UInt32]) -> Int {
        let n = max(a.count, b.count)
        for i in stride(from: n - 1, through: 0, by: -1) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    /// a -= b (requires a >= b, same length).
    private static func subtract(_ a: inout [UInt32], _ b: [UInt32]) {
        var borrow: UInt64 = 0
        for i in 0..<a.count {
            let bi = i < b.count ? UInt64(b[i]) : 0
            let diff = UInt64(a[i]) &- bi &- borrow
            a[i] = UInt32(truncatingIfNeeded: diff)
            borrow = (diff >> 63) & 1
        }
    }

    /// Computes `self^exponent mod modulus`. Returns nil for an even or zero modulus.
    func power(_ exponent: BigUInt, modulus: BigUInt) -> BigUInt? {
        guard modulus.isOdd, modulus.bitWidth > 1 else { return nil }
        let m = modulus.limbs
        let n = m.count

        // m' = -m^{-1} mod 2^32 via Newton iteration.
        var inv: UInt32 = 1
        for _ in 0..<5 { inv = inv &* (2 &- m[0] &* inv) }
        let mPrime = 0 &- inv

        func montMul(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
            var t = [UInt32](repeating: 0, count: n + 2)
            for i in 0..<n {
                var carry: UInt64 = 0
                let bi = UInt64(b[i])
                for j in 0..<n {
                    let s = UInt64(t[j]) + UInt64(a[j]) * bi + carry
                    t[j] = UInt32(truncatingIfNeeded: s)
                    carry = s >> 32
                }
                var s = UInt64(t[n]) + carry
                t[n] = UInt32(truncatingIfNeeded: s)
                t[n + 1] = UInt32(s >> 32)

                let u = UInt64(t[0] &* mPrime)
                s = UInt64(t[0]) + u * UInt64(m[0])
                carry = s >> 32
                for j in 1..<n {
                    s = UInt64(t[j]) + u * UInt64(m[j]) + carry
                    t[j - 1] = UInt32(truncatingIfNeeded: s)
                    carry = s >> 32
                }
                s = UInt64(t[n]) + carry
                t[n - 1] = UInt32(truncatingIfNeeded: s)
                t[n] = t[n + 1] + UInt32(s >> 32)
            }
            var result = Array(t[0...n])
            if result[n] != 0 || Self.compare(Array(result[0..<n]), m) >= 0 {
                Self.subtract(&result, m)
            }
            return Array(result[0..<n])
        }

        func padded(_ x: [UInt32]) -> [UInt32] {
            x.count >= n ? Array(x[0..<n]) : x + [UInt32](repeating: 0, count: n - x.count)
        }

        // R^2 mod m by repeated doubling of 1 (2·32·n doublings).
        var r2 = padded([1])
        for _ in 0..<(2 * 32 * n) {
            var carry: UInt32 = 0
            for i in 0..<n {
                let v = r2[i]
                r2[i] = (v << 1) | carry
                carry = v >> 31
            }
            if carry != 0 || Self.compare(r2, m) >= 0 { Self.subtract(&r2, m) }
        }

        // The Montgomery bound needs base < 2^(32n). DH values are never wider than the modulus;
        // reject rather than compute a wrong result.
        guard limbs.count <= n else { return nil }
        let baseM = montMul(padded(limbs), r2)
        var acc = montMul(padded([1]), r2) // 1 in Montgomery form
        let bits = exponent.bitWidth
        if bits > 0 {
            for i in stride(from: bits - 1, through: 0, by: -1) {
                acc = montMul(acc, acc)
                if exponent.bit(i) { acc = montMul(acc, baseM) }
            }
        }
        return BigUInt(limbs: montMul(acc, padded([1])))
    }
}
