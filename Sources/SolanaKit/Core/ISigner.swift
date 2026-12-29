import CryptoKit
import Foundation

/// Signs on behalf of one Solana account without exposing its secret to the kit.
///
/// The kit builds and serializes everything itself and hands the signer only the final bytes.
/// It does not trust the result: before anything is broadcast or returned, the signature is
/// verified with Ed25519 against the bytes the kit asked to sign and the account key the
/// transaction expects, and a `Kit.SignError` is thrown when it does not match.
/// An error thrown by the signer (including `CancellationError`) is rethrown unchanged, and
/// in that case nothing is broadcast and nothing is stored.
public protocol ISigner: Sendable {
    /// The raw 32-byte Ed25519 public key of the account. Its Base58 form is the Solana address.
    var publicKey: Data { get }

    /// Signs `message` with pure Ed25519 (RFC 8032, no prehash).
    ///
    /// - Parameter message: The exact bytes to sign, of any length. For a transaction this is the
    ///   serialized message: the wire transaction without its signatures section (for a versioned
    ///   transaction it starts with the version byte, `0x80` for v0). It is NOT a hash and must not
    ///   be hashed by the signer. For `Kit.sign(message:signer:)` it is the caller's bytes as given,
    ///   which the kit has checked not to parse as a transaction.
    /// - Returns: The raw 64-byte Ed25519 signature (`R || S`).
    func sign(message: Data) async throws -> Data
}

public extension Kit {
    /// Errors thrown when a signer does not fit the request or returns an unusable signature.
    enum SignError: Error, Equatable {
        /// `ISigner.publicKey` is not a 32-byte Ed25519 public key.
        case invalidPublicKey
        /// The signer's key is not the account that has to sign: the kit's own address for
        /// `sendSol` / `sendSpl`, the fee payer of the transaction for `sendRawTransaction`.
        /// Both values are Base58 addresses.
        case signerMismatch(expected: String, actual: String)
        /// The signer returned something other than 64 bytes.
        case invalidSignatureLength
        /// The signature is not a valid Ed25519 signature of the requested bytes for the expected key.
        case invalidSignature
        /// The bytes given to `Kit.sign(message:signer:)` parse as a Solana transaction or as its
        /// serialized message, so signing them as an off-chain message would authorize it.
        case messageIsTransaction
    }
}

enum SignatureVerifier {
    static func publicKey(of signer: any ISigner) throws -> PublicKey {
        let data = Data(signer.publicKey)

        guard data.count == 32, (try? Curve25519.Signing.PublicKey(rawRepresentation: data)) != nil else {
            throw Kit.SignError.invalidPublicKey
        }

        return try PublicKey(data: data)
    }

    static func require(_ signer: any ISigner, is expected: PublicKey) throws {
        let actual = try publicKey(of: signer)

        guard actual == expected else {
            throw Kit.SignError.signerMismatch(expected: expected.base58, actual: actual.base58)
        }
    }

    static func verified(signature: Data, message: Data, publicKey: PublicKey) throws -> Data {
        let signature = Data(signature)

        guard signature.count == 64 else {
            throw Kit.SignError.invalidSignatureLength
        }

        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey.data),
              key.isValidSignature(signature, for: message)
        else {
            throw Kit.SignError.invalidSignature
        }

        return signature
    }

    static func signature(message: Data, signer: any ISigner, publicKey: PublicKey) async throws -> Data {
        let signature = try await signer.sign(message: message)
        return try verified(signature: signature, message: message, publicKey: publicKey)
    }
}

struct RawTransactionSigning {
    let publicKey: PublicKey
    let messageBytes: Data

    private let message: SolanaSerializer.CompiledMessage
    private let index: Int
    private var signatures: [Data]

    init(rawTransaction: Data, publicKey: PublicKey) throws {
        let (signatures, message) = try SolanaSerializer.deserialize(transactionData: rawTransaction)
        let requiredCount = Int(message.header.numRequiredSignatures)

        guard let index = message.accountKeys.prefix(requiredCount).firstIndex(of: publicKey) else {
            throw SignRawTransactionError.signerNotRequired(publicKey.base58)
        }

        self.publicKey = publicKey
        self.message = message
        self.index = index
        self.signatures = signatures.count < requiredCount
            ? signatures + Array(repeating: Data(repeating: 0, count: 64), count: requiredCount - signatures.count)
            : signatures
        messageBytes = SolanaSerializer.serialize(message: message)
    }

    func signed(with signature: Data) throws -> (transaction: Data, signature: Data) {
        let signature = try SignatureVerifier.verified(signature: signature, message: messageBytes, publicKey: publicKey)

        var signatures = signatures
        signatures[index] = signature

        return (try SolanaSerializer.serialize(signatures: signatures, message: message), signature)
    }
}
