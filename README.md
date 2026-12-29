# SolanaKit

Solana wallet kit for iOS in Swift: balance and SPL token sync, transaction history, sending SOL and SPL tokens, and signing of externally built transactions.

## Signing

`Kit` holds no key material. Everything that needs a signature takes an `ISigner`, which the app implements on top of its own key storage (keychain, hardware key):

```swift
public protocol ISigner: Sendable {
    var publicKey: Data { get }                          // raw 32-byte Ed25519 public key
    func sign(message: Data) async throws -> Data        // raw 64-byte Ed25519 signature
}
```

`message` is the exact byte string to sign with pure Ed25519. For a transaction it is the serialized message (the wire transaction without its signatures section, starting with `0x80` for a v0 transaction). It is not a hash and must not be hashed by the signer.

```swift
let transaction = try await kit.sendSol(toAddress: address, amount: lamports, signer: signer)
let transaction = try await kit.sendSpl(mintAddress: mint, toAddress: address, amount: amount, signer: signer)

// Externally built transaction (swap): refreshes the blockhash when the signer is the only signer, signs as fee payer, broadcasts
let transaction = try await kit.sendRawTransaction(rawTransaction: rawTransaction, signer: signer)

// Sign only, message untouched (WalletConnect solana_signTransaction)
let signed = try await Kit.sign(rawTransaction: rawTransaction, with: signer)

// Off-chain message (WalletConnect solana_signMessage); bytes that parse as a transaction throw Kit.SignError.messageIsTransaction
let signature = try await Kit.sign(message: message, signer: signer)

let address = try Signer.address(publicKey: signer.publicKey)
```

The kit does not trust the signer:

- `sendSol` and `sendSpl` require `signer.publicKey` to be the kit's address, `sendRawTransaction` requires it to be the fee payer (first account key), otherwise `Kit.SignError.signerMismatch` is thrown before any request is made. `Kit.sign(rawTransaction:with:)` throws `SignRawTransactionError.signerNotRequired` when the key is not a required signer.
- The returned signature must be 64 bytes and a valid Ed25519 signature of the requested bytes for that key, otherwise `Kit.SignError.invalidSignatureLength` or `.invalidSignature` is thrown. Nothing is broadcast or stored in that case.
- An error thrown by the signer, `CancellationError` included, is rethrown unchanged, and nothing is broadcast or stored.
- If the task is cancelled while the signer is working and the signer still returns a signature, the send throws `CancellationError` and nothing is broadcast or stored.

The seed-based `Signer` conforms to `ISigner` and keeps working with every method above. `Signer.instance(seed:)` is deprecated: with it the seed has to be handed to the kit.

## Installation

```swift
dependencies: [
    .package(url: "https://github.com/horizontalsystems/solana-kit-ios.git", .upToNextMajor(from: "1.2.0"))
]
```
