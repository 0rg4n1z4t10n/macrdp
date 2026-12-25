// macrdp viewer: asking the person at the Mac to be let in. Both ends show six
// digits made from their one TLS connection and a random number from each
// (server/askcode.h, docs/asking.md).

import CryptoKit
import Foundation

final class AskCode {
    static let label = "EXPORTER-macrdp-ask"
    static let size = 32

    let number: Data
    private(set) var revealed = false
    private let secret: Data
    private let commitment: Data

    /// commitment: macrdp's, to the number it shows once it has ours.
    init?(secret: Data, commitment: Data, number: Data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }) {
        guard secret.count == Self.size, commitment.count == Self.size else { return nil }
        self.secret = secret
        self.commitment = commitment
        self.number = number
    }

    /// The digits, as "123 456", or nil when it is not the number macrdp had committed to.
    func reveal(_ theirs: Data) -> String? {
        guard !revealed, Data(SHA256.hash(data: Data("macrdp ask commitment".utf8) + theirs)) == commitment else { return nil }
        revealed = true
        let mac = HMAC<SHA256>.authenticationCode(for: Data("macrdp ask code".utf8) + number + theirs, using: SymmetricKey(data: secret))
        let v = mac.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000
        return String(format: "%03d %03d", Int(v / 1000), Int(v % 1000))
    }
}
