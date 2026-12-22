import Foundation
import CryptoKit
import CommonCrypto
import Security

/// Errors thrown during encrypted QR payload envelope operations.
public nonisolated enum CryptoEnvelopeError: Error, Equatable, Sendable {
    case emptyPassphrase
    case invalidFormat
    case invalidSaltLength
    case invalidNonceLength
    case invalidTagLength
    case authenticationFailed
    case encryptionFailed
    /// The header names a key-derivation function this build does not implement.
    case unsupportedKDF
    /// The header asks for KDF parameters outside the bounds a receiver accepts.
    case kdfParametersOutOfBounds
    case keyDerivationFailed
}

/// Key-derivation scheme carried by an envelope header.
public nonisolated enum EnvelopeKDF: Sendable, Equatable {
    /// v0.2-v0.3 `QRE1`: HKDF-SHA256 directly over the passphrase (fast; decrypt-only for old transfers).
    case legacyHKDF
    /// v0.4+ `QRE2`: PBKDF2-HMAC-SHA256 (CommonCrypto) with the given iteration count, then HKDF-SHA256 for context separation.
    case pbkdf2SHA256(iterations: UInt32)

    /// Wire identifier for `QRE2` headers.
    static let pbkdf2SHA256ID: UInt8 = 0x01

    /// Iterations used for every new transfer: about 156 ms on an Apple M4, roughly 150-250 ms on recent iPhones.
    public static let defaultPBKDF2Iterations: UInt32 = 1_000_000
    /// Receiver bounds for header-supplied iteration counts. Anything outside is rejected before any work is done.
    public static let minimumPBKDF2Iterations: UInt32 = 100_000
    public static let maximumPBKDF2Iterations: UInt32 = 4_000_000

    public static var `default`: EnvelopeKDF { .pbkdf2SHA256(iterations: defaultPBKDF2Iterations) }

    /// Throws `.kdfParametersOutOfBounds` when the parameters would demand too little or too much work.
    public func validate() throws {
        switch self {
        case .legacyHKDF:
            return
        case .pbkdf2SHA256(let iterations):
            guard iterations >= Self.minimumPBKDF2Iterations, iterations <= Self.maximumPBKDF2Iterations else {
                throw CryptoEnvelopeError.kdfParametersOutOfBounds
            }
        }
    }
}

/// Authenticated encrypted payload envelope (AES-GCM-256) with a slow password KDF.
///
/// `QRE2` (v0.4+, written by every new transfer): PBKDF2-HMAC-SHA256 with a per-transfer random salt
/// and an iteration count carried in the header, both bound into the AES-GCM AAD.
///   String: QRE2|p1|<iterations>|<saltB64>|<nonceB64>|<tagB64>|<ciphertextB64>
///   Binary: [4B "QRE2"][1B kdf id = 0x01][4B iterations, big-endian][16B salt][12B nonce][16B tag][ciphertext...]
///
/// `QRE1` (v0.2-v0.3, read-only for backward compatibility): HKDF-SHA256 over the passphrase.
///   String: QRE1|<saltB64>|<nonceB64>|<tagB64>|<ciphertextB64>
///   Binary: [4B "QRE1"][16B salt][12B nonce][16B tag][ciphertext...]
public nonisolated struct EncryptedPayloadEnvelope: Sendable, Equatable {
    /// Header written by new transfers.
    public static let magicHeader = "QRE2"
    /// Header of pre-0.4 transfers, still accepted for decryption.
    public static let legacyMagicHeader = "QRE1"
    private static let pbkdf2DomainInfoPrefix = "QRDrop-v0.4-PBKDF2-AES256GCM"
    public static let saltByteCount = 16
    public static let nonceByteCount = 12
    public static let tagByteCount = 16
    private static let domainInfoPrefix = "QRDrop-v0.2-AES256GCM"

    public let salt: Data
    public let nonce: Data
    public let tag: Data
    public let ciphertext: Data
    public let kdf: EnvelopeKDF

    /// Header magic for this envelope's format (`QRE2` or legacy `QRE1`).
    public var formatHeader: String {
        kdf == .legacyHKDF ? Self.legacyMagicHeader : Self.magicHeader
    }

    public init(salt: Data, nonce: Data, tag: Data, ciphertext: Data, kdf: EnvelopeKDF = .legacyHKDF) throws {
        try kdf.validate()
        guard salt.count == Self.saltByteCount else {
            throw CryptoEnvelopeError.invalidSaltLength
        }
        guard nonce.count == Self.nonceByteCount else {
            throw CryptoEnvelopeError.invalidNonceLength
        }
        guard tag.count == Self.tagByteCount else {
            throw CryptoEnvelopeError.invalidTagLength
        }
        self.salt = salt
        self.nonce = nonce
        self.tag = tag
        self.ciphertext = ciphertext
        self.kdf = kdf
    }

    /// Derives a 256-bit symmetric key from a passphrase, 16-byte salt, and domain context.
    /// `.pbkdf2SHA256` runs PBKDF2-HMAC-SHA256 (bounded iterations) and then HKDF-SHA256 with the context as info;
    /// `.legacyHKDF` reproduces the v0.2-v0.3 derivation so old transfers still open.
    public static func deriveKey(
        passphrase: String,
        salt: Data,
        context: String = "",
        kdf: EnvelopeKDF = .legacyHKDF
    ) throws -> SymmetricKey {
        guard !passphrase.isEmpty else {
            throw CryptoEnvelopeError.emptyPassphrase
        }
        guard salt.count == saltByteCount else {
            throw CryptoEnvelopeError.invalidSaltLength
        }
        try kdf.validate()
        switch kdf {
        case .legacyHKDF:
            let ikm = SymmetricKey(data: Data(passphrase.utf8))
            let info = Data("\(domainInfoPrefix)|\(context)".utf8)
            return HKDF<SHA256>.deriveKey(
                inputKeyMaterial: ikm,
                salt: salt,
                info: info,
                outputByteCount: 32
            )
        case .pbkdf2SHA256(let iterations):
            let stretched = try pbkdf2SHA256(passphrase: passphrase, salt: salt, iterations: iterations)
            let info = Data("\(pbkdf2DomainInfoPrefix)|\(context)".utf8)
            return HKDF<SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: stretched),
                salt: salt,
                info: info,
                outputByteCount: 32
            )
        }
    }

    /// Raw PBKDF2-HMAC-SHA256 via CommonCrypto `CCKeyDerivationPBKDF`, 32-byte output.
    static func pbkdf2SHA256(passphrase: String, salt: Data, iterations: UInt32) throws -> Data {
        let password = Array(passphrase.utf8)
        let saltBytes = Array(salt)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = password.withUnsafeBufferPointer { pw -> Int32 in
            pw.withMemoryRebound(to: CChar.self) { pwChars in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pwChars.baseAddress,
                    pwChars.count,
                    saltBytes,
                    saltBytes.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    &derived,
                    derived.count
                )
            }
        }
        guard status == Int32(kCCSuccess) else {
            throw CryptoEnvelopeError.keyDerivationFailed
        }
        return Data(derived)
    }

    /// Encrypts plaintext into a `QRE2` envelope (PBKDF2-HMAC-SHA256 + AES-GCM-256) with a fresh random salt.
    /// `iterations` defaults to `EnvelopeKDF.defaultPBKDF2Iterations` and must lie within the receiver bounds.
    public static func seal(
        plaintext: Data,
        passphrase: String,
        context: String = "",
        salt: Data? = nil,
        nonce: Data? = nil,
        iterations: UInt32 = EnvelopeKDF.defaultPBKDF2Iterations
    ) throws -> EncryptedPayloadEnvelope {
        guard !passphrase.isEmpty else {
            throw CryptoEnvelopeError.emptyPassphrase
        }
        let kdf = EnvelopeKDF.pbkdf2SHA256(iterations: iterations)
        try kdf.validate()

        let effectiveSalt: Data
        if let salt {
            guard salt.count == saltByteCount else {
                throw CryptoEnvelopeError.invalidSaltLength
            }
            effectiveSalt = salt
        } else {
            effectiveSalt = randomBytes(count: saltByteCount)
        }

        let effectiveNonceData: Data
        if let nonce {
            guard nonce.count == nonceByteCount else {
                throw CryptoEnvelopeError.invalidNonceLength
            }
            effectiveNonceData = nonce
        } else {
            effectiveNonceData = randomBytes(count: nonceByteCount)
        }

        let key = try deriveKey(passphrase: passphrase, salt: effectiveSalt, context: context, kdf: kdf)
        let gcmNonce: AES.GCM.Nonce
        do {
            gcmNonce = try AES.GCM.Nonce(data: effectiveNonceData)
        } catch {
            throw CryptoEnvelopeError.invalidNonceLength
        }

        let aad = makeAAD(kdf: kdf, salt: effectiveSalt, nonce: effectiveNonceData, context: context)
        let sealedBox: AES.GCM.SealedBox
        do {
            sealedBox = try AES.GCM.seal(plaintext, using: key, nonce: gcmNonce, authenticating: aad)
        } catch {
            throw CryptoEnvelopeError.encryptionFailed
        }

        return try EncryptedPayloadEnvelope(
            salt: effectiveSalt,
            nonce: effectiveNonceData,
            tag: sealedBox.tag,
            ciphertext: sealedBox.ciphertext,
            kdf: kdf
        )
    }

    /// Decrypts and authenticates the envelope using the supplied passphrase and context.
    /// KDF parameters are bounds-checked before any key derivation runs.
    public func open(passphrase: String, context: String = "") throws -> Data {
        let key = try Self.deriveKey(passphrase: passphrase, salt: salt, context: context, kdf: kdf)
        let gcmNonce: AES.GCM.Nonce
        do {
            gcmNonce = try AES.GCM.Nonce(data: nonce)
        } catch {
            throw CryptoEnvelopeError.invalidNonceLength
        }

        let sealedBox: AES.GCM.SealedBox
        do {
            sealedBox = try AES.GCM.SealedBox(nonce: gcmNonce, ciphertext: ciphertext, tag: tag)
        } catch {
            throw CryptoEnvelopeError.invalidFormat
        }

        let aad = Self.makeAAD(kdf: kdf, salt: salt, nonce: nonce, context: context)
        do {
            return try AES.GCM.open(sealedBox, using: key, authenticating: aad)
        } catch {
            throw CryptoEnvelopeError.authenticationFailed
        }
    }

    /// Serializes to `QRE2|p1|<iterations>|<saltB64>|<nonceB64>|<tagB64>|<ciphertextB64>`
    /// (or the legacy five-field `QRE1|...` form for a legacy envelope).
    public func serialize() -> String {
        var fields: [String]
        switch kdf {
        case .legacyHKDF:
            fields = [Self.legacyMagicHeader]
        case .pbkdf2SHA256(let iterations):
            fields = [Self.magicHeader, "p1", String(iterations)]
        }
        fields += [
            salt.base64EncodedString(),
            nonce.base64EncodedString(),
            tag.base64EncodedString(),
            ciphertext.base64EncodedString()
        ]
        return fields.joined(separator: "|")
    }

    /// Deserializes a `QRE2|...` or legacy `QRE1|...` string. Out-of-bounds KDF parameters are rejected.
    public static func deserialize(from text: String) throws -> EncryptedPayloadEnvelope {
        let parts = text.components(separatedBy: "|")
        let kdf: EnvelopeKDF
        let rest: ArraySlice<String>
        if parts.count == 5, parts[0] == legacyMagicHeader {
            kdf = .legacyHKDF
            rest = parts[1...]
        } else if parts.count == 7, parts[0] == magicHeader {
            guard parts[1] == "p1" else {
                throw CryptoEnvelopeError.unsupportedKDF
            }
            guard parts[2].count <= 10, parts[2].allSatisfy(\.isASCII), let iterations = UInt32(parts[2]) else {
                throw CryptoEnvelopeError.invalidFormat
            }
            kdf = .pbkdf2SHA256(iterations: iterations)
            rest = parts[3...]
        } else {
            throw CryptoEnvelopeError.invalidFormat
        }
        let fields = Array(rest)
        guard let salt = Data(base64Encoded: fields[0]),
              let nonce = Data(base64Encoded: fields[1]),
              let tag = Data(base64Encoded: fields[2]),
              let ciphertext = Data(base64Encoded: fields[3]) else {
            throw CryptoEnvelopeError.invalidFormat
        }
        return try EncryptedPayloadEnvelope(salt: salt, nonce: nonce, tag: tag, ciphertext: ciphertext, kdf: kdf)
    }

    /// Packs into `[4B "QRE2"][1B kdf id][4B iterations BE][16B salt][12B nonce][16B tag][ciphertext]`
    /// (or the legacy `QRE1` layout for a legacy envelope).
    public func toBinary() -> Data {
        var data = Data(formatHeader.utf8)
        data.append(Self.kdfHeaderBytes(kdf))
        data.append(salt)
        data.append(nonce)
        data.append(tag)
        data.append(ciphertext)
        return data
    }

    /// Unpacks a `QRE2` or legacy `QRE1` binary container. Out-of-bounds KDF parameters are rejected.
    public static func fromBinary(_ data: Data) throws -> EncryptedPayloadEnvelope {
        let bytes = [UInt8](data)
        let headerLen = 4
        guard bytes.count >= headerLen else {
            throw CryptoEnvelopeError.invalidFormat
        }
        let magic = String(decoding: bytes[0..<headerLen], as: UTF8.self)
        let kdf: EnvelopeKDF
        var cursor = headerLen
        if magic == legacyMagicHeader {
            kdf = .legacyHKDF
        } else if magic == magicHeader {
            guard bytes.count >= headerLen + 5 else {
                throw CryptoEnvelopeError.invalidFormat
            }
            guard bytes[cursor] == EnvelopeKDF.pbkdf2SHA256ID else {
                throw CryptoEnvelopeError.unsupportedKDF
            }
            let iterations = bytes[(cursor + 1)..<(cursor + 5)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            kdf = .pbkdf2SHA256(iterations: iterations)
            cursor += 5
        } else {
            throw CryptoEnvelopeError.invalidFormat
        }
        guard bytes.count >= cursor + saltByteCount + nonceByteCount + tagByteCount else {
            throw CryptoEnvelopeError.invalidFormat
        }
        let nonceStart = cursor + saltByteCount
        let tagStart = nonceStart + nonceByteCount
        let cipherStart = tagStart + tagByteCount

        return try EncryptedPayloadEnvelope(
            salt: Data(bytes[cursor..<nonceStart]),
            nonce: Data(bytes[nonceStart..<tagStart]),
            tag: Data(bytes[tagStart..<cipherStart]),
            ciphertext: Data(bytes[cipherStart...]),
            kdf: kdf
        )
    }

    /// Convenience helper to seal plaintext and pack it into the binary container format.
    public static func packBinary(plaintext: Data, passphrase: String, context: String = "") throws -> Data {
        let envelope = try seal(plaintext: plaintext, passphrase: passphrase, context: context)
        return envelope.toBinary()
    }

    /// Convenience helper to unpack and decrypt a binary container.
    public static func unpackBinary(packed: Data, passphrase: String, context: String = "") throws -> Data {
        let envelope = try fromBinary(packed)
        return try envelope.open(passphrase: passphrase, context: context)
    }

    /// AAD binds the header magic, KDF id and parameters, context, salt and nonce, so any header tampering fails authentication.
    /// For legacy `QRE1` it is byte-identical to v0.2-v0.3.
    private static func makeAAD(kdf: EnvelopeKDF, salt: Data, nonce: Data, context: String) -> Data {
        let magic = kdf == .legacyHKDF ? legacyMagicHeader : magicHeader
        var aad = Data("\(magic)|\(context)|".utf8)
        aad.append(kdfHeaderBytes(kdf))
        aad.append(salt)
        aad.append(nonce)
        return aad
    }

    private static func kdfHeaderBytes(_ kdf: EnvelopeKDF) -> Data {
        switch kdf {
        case .legacyHKDF:
            return Data()
        case .pbkdf2SHA256(let iterations):
            return Data([
                EnvelopeKDF.pbkdf2SHA256ID,
                UInt8(truncatingIfNeeded: iterations >> 24),
                UInt8(truncatingIfNeeded: iterations >> 16),
                UInt8(truncatingIfNeeded: iterations >> 8),
                UInt8(truncatingIfNeeded: iterations)
            ])
        }
    }

    private static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in 0..<count {
                bytes[i] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return Data(bytes)
    }
}
