import XCTest
@testable import QRDropCore

/// v0.4.0: QRE2 envelopes use PBKDF2-HMAC-SHA256 with bounded, authenticated parameters,
/// while QRE1 (HKDF) transfers made by v0.3.0 still decrypt.
final class PasswordKDFTests: XCTestCase {
    // Produced by the v0.3.0 CLI (commit 5dde3d2):
    //   qrdrop encrypt --text "QRDrop 0.3.0 legacy fixture" --passphrase "legacy-pass-030" --context "fx030"
    static let legacyEnvelopeFixture =
        "QRE1|6aqQRXrDVAtvFciZug3NEg==|yjZxoDZGe/MkG/9h|3gN0pGS4lCQuJSlWEm69nQ==|rUbG4GwPwJTOcsZggTCjEr6SMM3/LJMAsqt0"
    //   qrdrop encode --text "QRDrop 0.3.0 legacy packet fixture" --name "legacy.txt" --passphrase "legacy-pass-030"
    static let legacyPacketFixture =
        "QRF2|f00d01|0|1|2|bGVnYWN5LnR4dA==|34|ab390f635ed8e90df71a34b0638d0e18f08abc45fc997ff96272cf3663d5637a|c7d0cace|UVJFMboIcX9G1Xairm1dnDfISge0Lon0Z8i87sJZ/1u+0dkRwxpj0f1oswT1pqYlHGRVU8S5zJKwr1nueUcTglP1lIEeayMqioEsUEA5m1WOPQ=="
    static let legacyPassphrase = "legacy-pass-030"

    // Cheap iteration count (the receiver minimum) so tamper tests stay fast; the default is measured separately.
    let fastIterations = EnvelopeKDF.minimumPBKDF2Iterations

    func testLegacyQRE1FixtureFromV030StillDecrypts() throws {
        let envelope = try EncryptedPayloadEnvelope.deserialize(from: Self.legacyEnvelopeFixture)
        XCTAssertEqual(envelope.kdf, .legacyHKDF)
        XCTAssertEqual(envelope.formatHeader, "QRE1")
        let plaintext = try envelope.open(passphrase: Self.legacyPassphrase, context: "fx030")
        XCTAssertEqual(String(decoding: plaintext, as: UTF8.self), "QRDrop 0.3.0 legacy fixture")
        // Round-trips to the identical legacy wire string.
        XCTAssertEqual(envelope.serialize(), Self.legacyEnvelopeFixture)
        XCTAssertEqual(QRPayloadInspector.inspect(Self.legacyEnvelopeFixture).typeIdentifier, "qre1")
        XCTAssertThrowsError(try envelope.open(passphrase: "wrong", context: "fx030")) { err in
            XCTAssertEqual(err as? CryptoEnvelopeError, .authenticationFailed)
        }
    }

    func testLegacyEncryptedQRF2TransferFromV030StillAssembles() throws {
        var assembler = TransferSessionAssembler()
        let result = try assembler.ingest(frameText: Self.legacyPacketFixture, passphrase: Self.legacyPassphrase)
        guard case .completed(let info) = result else {
            return XCTFail("expected completed transfer, got \(result)")
        }
        XCTAssertEqual(info.name, "legacy.txt")
        XCTAssertEqual(String(decoding: info.data, as: UTF8.self), "QRDrop 0.3.0 legacy packet fixture")

        var wrong = TransferSessionAssembler()
        XCTAssertThrowsError(try wrong.ingest(frameText: Self.legacyPacketFixture, passphrase: "nope")) { err in
            XCTAssertEqual(err as? TransferReassemblyError, .decryptionFailed)
        }
    }

    func testNewTransfersUseQRE2WithDefaultIterationsAndRoundTrip() throws {
        let secret = Data("QRE2 round trip".utf8)
        let envelope = try EncryptedPayloadEnvelope.seal(plaintext: secret, passphrase: "pw-2026", context: "ctx")
        XCTAssertEqual(envelope.kdf, .pbkdf2SHA256(iterations: EnvelopeKDF.defaultPBKDF2Iterations))
        XCTAssertEqual(envelope.formatHeader, "QRE2")

        let wire = envelope.serialize()
        XCTAssertTrue(wire.hasPrefix("QRE2|p1|\(EnvelopeKDF.defaultPBKDF2Iterations)|"))
        XCTAssertEqual(QRPayloadInspector.inspect(wire).typeIdentifier, "qre2")
        let parsed = try EncryptedPayloadEnvelope.deserialize(from: wire)
        XCTAssertEqual(parsed, envelope)
        XCTAssertEqual(try parsed.open(passphrase: "pw-2026", context: "ctx"), secret)

        let binary = envelope.toBinary()
        XCTAssertEqual(Array(binary.prefix(4)), Array("QRE2".utf8))
        XCTAssertEqual(binary[4], 0x01)
        XCTAssertEqual(try EncryptedPayloadEnvelope.unpackBinary(packed: binary, passphrase: "pw-2026", context: "ctx"), secret)

        // Fresh random salt per transfer.
        let other = try EncryptedPayloadEnvelope.seal(plaintext: secret, passphrase: "pw-2026", context: "ctx", iterations: fastIterations)
        XCTAssertNotEqual(other.salt, envelope.salt)
        XCTAssertNotEqual(other.nonce, envelope.nonce)

        // Full transfer pipelines (QRF2 packets and QRFF fountain) emit QRE2 and reassemble.
        let fileData = Data(String(repeating: "qre2 transfer\n", count: 40).utf8)
        let packets = try TransferSessionAssembler.encodePackets(fileName: "n.txt", data: fileData, fileID: "qre2id", chunkSize: 120, passphrase: "pw-2026")
        var assembler = TransferSessionAssembler()
        var completed: TransferredFileInfo?
        for packet in packets {
            if case .completed(let info) = try assembler.ingest(frameText: packet.serializeV2(), passphrase: "pw-2026") {
                completed = info
            }
        }
        XCTAssertEqual(completed?.data, fileData)
    }

    func testWrongPassphraseAndWrongContextFail() throws {
        let envelope = try EncryptedPayloadEnvelope.seal(plaintext: Data("x".utf8), passphrase: "right", context: "c", iterations: fastIterations)
        XCTAssertThrowsError(try envelope.open(passphrase: "wrong", context: "c")) { err in
            XCTAssertEqual(err as? CryptoEnvelopeError, .authenticationFailed)
        }
        XCTAssertThrowsError(try envelope.open(passphrase: "right", context: "d")) { err in
            XCTAssertEqual(err as? CryptoEnvelopeError, .authenticationFailed)
        }
        XCTAssertThrowsError(try envelope.open(passphrase: "", context: "c")) { err in
            XCTAssertEqual(err as? CryptoEnvelopeError, .emptyPassphrase)
        }
    }

    func testTamperedSaltOrParametersAreRejected() throws {
        let envelope = try EncryptedPayloadEnvelope.seal(plaintext: Data("tamper".utf8), passphrase: "pw", context: "c", iterations: fastIterations)

        var salt = envelope.salt
        salt[0] ^= 0x01
        let saltTampered = try EncryptedPayloadEnvelope(salt: salt, nonce: envelope.nonce, tag: envelope.tag, ciphertext: envelope.ciphertext, kdf: envelope.kdf)
        XCTAssertThrowsError(try saltTampered.open(passphrase: "pw", context: "c")) { err in
            XCTAssertEqual(err as? CryptoEnvelopeError, .authenticationFailed)
        }

        // Iteration count edited in the binary header (still within bounds) fails authentication.
        var binary = envelope.toBinary()
        binary[8] ^= 0x01
        XCTAssertThrowsError(try EncryptedPayloadEnvelope.unpackBinary(packed: binary, passphrase: "pw", context: "c")) { err in
            XCTAssertEqual(err as? CryptoEnvelopeError, .authenticationFailed)
        }

        // Iteration count edited in the string header fails authentication.
        let wire = envelope.serialize().replacingOccurrences(of: "|p1|\(fastIterations)|", with: "|p1|\(fastIterations + 1)|")
        XCTAssertThrowsError(try EncryptedPayloadEnvelope.deserialize(from: wire).open(passphrase: "pw", context: "c")) { err in
            XCTAssertEqual(err as? CryptoEnvelopeError, .authenticationFailed)
        }

        // Unknown KDF identifiers are refused outright.
        var unknownKDF = envelope.toBinary()
        unknownKDF[4] = 0x02
        XCTAssertThrowsError(try EncryptedPayloadEnvelope.fromBinary(unknownKDF)) { err in
            XCTAssertEqual(err as? CryptoEnvelopeError, .unsupportedKDF)
        }
        XCTAssertThrowsError(try EncryptedPayloadEnvelope.deserialize(from: envelope.serialize().replacingOccurrences(of: "QRE2|p1|", with: "QRE2|s1|"))) { err in
            XCTAssertEqual(err as? CryptoEnvelopeError, .unsupportedKDF)
        }

        // Downgrade: relabelling a QRE2 body as QRE1 (HKDF) cannot authenticate.
        let downgraded = try EncryptedPayloadEnvelope(salt: envelope.salt, nonce: envelope.nonce, tag: envelope.tag, ciphertext: envelope.ciphertext, kdf: .legacyHKDF)
        XCTAssertThrowsError(try downgraded.open(passphrase: "pw", context: "c")) { err in
            XCTAssertEqual(err as? CryptoEnvelopeError, .authenticationFailed)
        }
    }

    func testHostileIterationCountsAreRejectedBeforeAnyWork() throws {
        let envelope = try EncryptedPayloadEnvelope.seal(plaintext: Data("b".utf8), passphrase: "pw", context: "c", iterations: fastIterations)
        let tail = envelope.serialize().components(separatedBy: "|").suffix(4).joined(separator: "|")

        for hostile: UInt32 in [0, 1, EnvelopeKDF.minimumPBKDF2Iterations - 1, EnvelopeKDF.maximumPBKDF2Iterations + 1, UInt32.max] {
            XCTAssertThrowsError(try EncryptedPayloadEnvelope.deserialize(from: "QRE2|p1|\(hostile)|\(tail)"), "iterations \(hostile)") { err in
                XCTAssertEqual(err as? CryptoEnvelopeError, .kdfParametersOutOfBounds)
            }
            var binary = envelope.toBinary()
            binary.replaceSubrange(5..<9, with: [UInt8(hostile >> 24 & 0xff), UInt8(hostile >> 16 & 0xff), UInt8(hostile >> 8 & 0xff), UInt8(hostile & 0xff)])
            let start = Date()
            XCTAssertThrowsError(try EncryptedPayloadEnvelope.unpackBinary(packed: binary, passphrase: "pw", context: "c")) { err in
                XCTAssertEqual(err as? CryptoEnvelopeError, .kdfParametersOutOfBounds)
            }
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.05, "rejection must not run the KDF")
            XCTAssertThrowsError(try EncryptedPayloadEnvelope.deriveKey(passphrase: "pw", salt: envelope.salt, kdf: .pbkdf2SHA256(iterations: hostile))) { err in
                XCTAssertEqual(err as? CryptoEnvelopeError, .kdfParametersOutOfBounds)
            }
        }
        // Overflowing / non-numeric iteration fields are malformed.
        for bad in ["99999999999", "-1", "1e6", ""] {
            XCTAssertThrowsError(try EncryptedPayloadEnvelope.deserialize(from: "QRE2|p1|\(bad)|\(tail)"))
        }
        // Senders cannot produce out-of-bounds envelopes either.
        XCTAssertThrowsError(try EncryptedPayloadEnvelope.seal(plaintext: Data(), passphrase: "pw", iterations: 1000)) { err in
            XCTAssertEqual(err as? CryptoEnvelopeError, .kdfParametersOutOfBounds)
        }
        // The bounds themselves are accepted.
        XCTAssertNoThrow(try EnvelopeKDF.pbkdf2SHA256(iterations: EnvelopeKDF.minimumPBKDF2Iterations).validate())
        XCTAssertNoThrow(try EnvelopeKDF.pbkdf2SHA256(iterations: EnvelopeKDF.maximumPBKDF2Iterations).validate())
    }

    func testPBKDF2MatchesRFC7914TestVector() throws {
        // RFC 7914 section 11: PBKDF2-HMAC-SHA256, P="passwd", S="salt", c=1, dkLen=64 (first 32 bytes).
        let derived = try EncryptedPayloadEnvelope.pbkdf2SHA256(passphrase: "passwd", salt: Data("salt".utf8), iterations: 1)
        XCTAssertEqual(derived.map { String(format: "%02x", $0) }.joined(),
                       "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc")
    }

    func testDefaultKDFTiming() throws {
        let salt = Data(repeating: 7, count: EncryptedPayloadEnvelope.saltByteCount)
        _ = try EncryptedPayloadEnvelope.deriveKey(passphrase: "warm-up", salt: salt, kdf: .pbkdf2SHA256(iterations: fastIterations))
        let runs = 3
        let start = Date()
        for _ in 0..<runs {
            _ = try EncryptedPayloadEnvelope.deriveKey(passphrase: "correct horse battery staple", salt: salt, kdf: .default)
        }
        let ms = Date().timeIntervalSince(start) * 1000 / Double(runs)
        print(String(format: "QRDROP_KDF_TIMING PBKDF2-HMAC-SHA256 %u iterations: %.1f ms per derivation", EnvelopeKDF.defaultPBKDF2Iterations, ms))
        XCTAssertGreaterThan(ms, 20, "default KDF is suspiciously fast")
    }
}
