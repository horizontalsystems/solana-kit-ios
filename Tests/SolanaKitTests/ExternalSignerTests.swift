import CryptoKit
import XCTest
@testable import SolanaKit

final class ExternalSignerTests: XCTestCase {
    private static let seed = Data((0 ..< 64).map { UInt8($0) })
    private static let foreignSeed = Data((0 ..< 64).map { UInt8(255 - $0) })
    private static let blockhash = Base58.encode(Data(repeating: 7, count: 32))

    private struct StubSigner: ISigner {
        let publicKey: Data
        let handler: @Sendable (Data) async throws -> Data

        func sign(message: Data) async throws -> Data {
            try await handler(message)
        }
    }

    private struct StubError: Error, Equatable {}

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _messages = [Data]()

        var messages: [Data] {
            lock.lock()
            defer { lock.unlock() }
            return _messages
        }

        func record(_ message: Data) {
            lock.lock()
            _messages.append(message)
            lock.unlock()
        }
    }

    private final class MockRpcApiProvider: IRpcApiProvider {
        let source = "mock"
        var blockhashRequests = 0
        var broadcasts = [Data]()

        func fetch<T>(rpc: JsonRpc<T>) async throws -> T {
            if (rpc as Any) is GetLatestBlockhashJsonRpc {
                blockhashRequests += 1
                return RpcBlockhashResponse(blockhash: ExternalSignerTests.blockhash, lastValidBlockHeight: 100) as! T
            }
            if (rpc as Any) is SendTransactionJsonRpc {
                let params = rpc.parameters()["params"] as! [Any]
                let transaction = Data(base64Encoded: params[0] as! String)!
                broadcasts.append(transaction)
                return Base58.encode(transaction[1 ..< 65]) as! T
            }
            throw StubError()
        }

        func fetchBatch<T>(rpcs _: [JsonRpc<T>]) async throws -> [T?] { [] }
        func fetchTransactionsBatch(signatures _: [String]) async throws -> [String: RpcTransactionResponse] { [:] }
    }

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Helpers

    private func legacySigner(seed: Data = ExternalSignerTests.seed) throws -> Signer {
        try Signer.instance(seed: seed)
    }

    private func privateKey(seed: Data = ExternalSignerTests.seed) throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(rawRepresentation: Signer.privateKey(seed: seed))
    }

    private func externalSigner(seed: Data = ExternalSignerTests.seed, recorder: Recorder? = nil) throws -> StubSigner {
        let key = try privateKey(seed: seed)
        return StubSigner(publicKey: key.publicKey.rawRepresentation) { message in
            recorder?.record(message)
            return try key.signature(for: message)
        }
    }

    private func isValid(_ signature: Data, _ message: Data, seed: Data = ExternalSignerTests.seed) throws -> Bool {
        try privateKey(seed: seed).publicKey.isValidSignature(signature, for: message)
    }

    /// Two required signers: ours (fee payer, slot 0) and a foreign one (slot 1), which has already signed.
    private func partiallySignedTransaction() throws -> (transaction: Data, message: Data, foreignSignature: Data) {
        let ours = try legacySigner().address.publicKey
        let foreign = try privateKey(seed: Self.foreignSeed)
        let instruction = SystemProgram.transfer(
            from: try PublicKey(data: foreign.publicKey.rawRepresentation),
            to: try PublicKey(data: Data(repeating: 9, count: 32)),
            lamports: 1000
        )
        let compiled = try SolanaSerializer.compile(feePayer: ours, instructions: [instruction], recentBlockhash: Self.blockhash)
        let message = SolanaSerializer.serialize(message: compiled)
        let foreignSignature = try foreign.signature(for: message)
        let transaction = try SolanaSerializer.serialize(signatures: [Data(repeating: 0, count: 64), foreignSignature], message: compiled)
        return (transaction, message, foreignSignature)
    }

    /// One required signer (ours), placeholder signature.
    private func unsignedTransaction() throws -> Data {
        let ours = try legacySigner().address.publicKey
        let instruction = SystemProgram.transfer(from: ours, to: try PublicKey(data: Data(repeating: 9, count: 32)), lamports: 1000)
        let compiled = try SolanaSerializer.compile(feePayer: ours, instructions: [instruction], recentBlockhash: Base58.encode(Data(repeating: 1, count: 32)))
        return try SolanaSerializer.serialize(signatures: [Data(repeating: 0, count: 64)], message: compiled)
    }

    private func makeManager() throws -> (manager: TransactionManager, rpc: MockRpcApiProvider, storage: TransactionStorage) {
        let address = try legacySigner().address.base58
        let storage = TransactionStorage(databaseDirectoryUrl: directory, databaseFileName: UUID().uuidString, address: address)
        let rpc = MockRpcApiProvider()
        return (TransactionManager(address: address, storage: storage, rpcApiProvider: rpc), rpc, storage)
    }

    private func split(_ transaction: Data) throws -> (signatures: [Data], message: Data) {
        let (signatures, message) = try SolanaSerializer.deserialize(transactionData: transaction)
        return (signatures, SolanaSerializer.serialize(message: message))
    }

    private func assertThrows<T>(_ expected: Kit.SignError, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> T) async {
        do {
            _ = try await body()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? Kit.SignError, expected, file: file, line: line)
        }
    }

    // MARK: - Signer conformance and address

    func testLegacySignerExposesItsPublicKey() async throws {
        let signer = try legacySigner()
        let message = Data("message".utf8)

        XCTAssertEqual(signer.publicKey, signer.address.publicKey.data)
        XCTAssertEqual(signer.publicKey, try privateKey().publicKey.rawRepresentation)
        let signature = try await (signer as any ISigner).sign(message: message)
        XCTAssertTrue(try isValid(signature, message))
    }

    func testAddressFromPublicKey() throws {
        let signer = try legacySigner()

        XCTAssertEqual(try Signer.address(publicKey: signer.publicKey), try Signer.address(seed: Self.seed))
        XCTAssertThrowsError(try Signer.address(publicKey: Data(repeating: 1, count: 31))) {
            XCTAssertEqual($0 as? Kit.SignError, .invalidPublicKey)
        }
    }

    // MARK: - Raw transaction signing

    func testRawSigningMatchesLegacyPath() async throws {
        let fixture = try partiallySignedTransaction()
        let recorder = Recorder()

        let legacy = try Kit.sign(rawTransaction: fixture.transaction, signer: try legacySigner())
        let external = try await Kit.sign(rawTransaction: fixture.transaction, with: try externalSigner(recorder: recorder) as any ISigner)

        XCTAssertEqual(recorder.messages, [fixture.message])

        let legacyParts = try split(legacy.transaction)
        let externalParts = try split(external.transaction)

        XCTAssertEqual(legacyParts.message, fixture.message)
        XCTAssertEqual(externalParts.message, fixture.message)
        XCTAssertEqual(legacyParts.signatures[1], fixture.foreignSignature)
        XCTAssertEqual(externalParts.signatures[1], fixture.foreignSignature)
        XCTAssertEqual(legacyParts.signatures[0], legacy.signature)
        XCTAssertEqual(externalParts.signatures[0], external.signature)
        XCTAssertTrue(try isValid(legacy.signature, fixture.message))
        XCTAssertTrue(try isValid(external.signature, fixture.message))

        // Ed25519 signatures of CryptoKit are randomized, so the bytes are compared with the signature slot replaced.
        var legacyBytes = legacy.transaction
        legacyBytes.replaceSubrange(1 ..< 65, with: external.signature)
        XCTAssertEqual(legacyBytes, external.transaction)
    }

    func testRawSigningWithLegacySignerThroughProtocol() async throws {
        let fixture = try partiallySignedTransaction()
        let signer: any ISigner = try legacySigner()

        let result = try await Kit.sign(rawTransaction: fixture.transaction, with: signer)

        XCTAssertTrue(try isValid(result.signature, fixture.message))
    }

    func testSyncRawSigningStaysCallableWithoutAwait() async throws {
        let fixture = try partiallySignedTransaction()
        let signer = try legacySigner()

        let result = try Kit.sign(rawTransaction: fixture.transaction, signer: signer)
        let mapped = try [fixture.transaction].map { try Kit.sign(rawTransaction: $0, signer: signer).transaction }

        XCTAssertTrue(try isValid(result.signature, fixture.message))
        XCTAssertEqual(mapped.count, 1)
    }

    func testRawSigningRejectsSignatureOfAnotherKey() async throws {
        let fixture = try partiallySignedTransaction()
        let foreign = try privateKey(seed: Self.foreignSeed)
        let signer = StubSigner(publicKey: try privateKey().publicKey.rawRepresentation) { try foreign.signature(for: $0) }

        await assertThrows(.invalidSignature) { try await Kit.sign(rawTransaction: fixture.transaction, with: signer) }
    }

    func testRawSigningRejectsSignatureOverOtherBytes() async throws {
        let fixture = try partiallySignedTransaction()
        let key = try privateKey()
        let signer = StubSigner(publicKey: key.publicKey.rawRepresentation) { try key.signature(for: $0 + [0]) }

        await assertThrows(.invalidSignature) { try await Kit.sign(rawTransaction: fixture.transaction, with: signer) }
    }

    func testRawSigningRejectsWrongSignatureLength() async throws {
        let fixture = try partiallySignedTransaction()
        let key = try privateKey()
        let signer = StubSigner(publicKey: key.publicKey.rawRepresentation) { try key.signature(for: $0) + [0] }

        await assertThrows(.invalidSignatureLength) { try await Kit.sign(rawTransaction: fixture.transaction, with: signer) }
    }

    func testRawSigningRejectsInvalidPublicKey() async throws {
        let fixture = try partiallySignedTransaction()
        let signer = StubSigner(publicKey: Data(repeating: 1, count: 33)) { _ in Data(repeating: 0, count: 64) }

        await assertThrows(.invalidPublicKey) { try await Kit.sign(rawTransaction: fixture.transaction, with: signer) }
    }

    func testRawSigningDoesNotAskSignerThatIsNotRequired() async throws {
        let fixture = try partiallySignedTransaction()
        let recorder = Recorder()
        let key = Curve25519.Signing.PrivateKey()
        let signer = StubSigner(publicKey: key.publicKey.rawRepresentation) {
            recorder.record($0)
            return try key.signature(for: $0)
        }

        do {
            _ = try await Kit.sign(rawTransaction: fixture.transaction, with: signer)
            XCTFail("Expected signerNotRequired")
        } catch SignRawTransactionError.signerNotRequired {
            XCTAssertTrue(recorder.messages.isEmpty)
        }
    }

    func testRawSigningRethrowsSignerError() async throws {
        let fixture = try partiallySignedTransaction()
        let publicKey = try privateKey().publicKey.rawRepresentation

        do {
            _ = try await Kit.sign(rawTransaction: fixture.transaction, with: StubSigner(publicKey: publicKey) { _ in throw StubError() })
            XCTFail("Expected StubError")
        } catch {
            XCTAssertTrue(error is StubError)
        }

        do {
            _ = try await Kit.sign(rawTransaction: fixture.transaction, with: StubSigner(publicKey: publicKey) { _ in throw CancellationError() })
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    // MARK: - Message signing

    func testMessageSigning() async throws {
        let message = Data("Sign in to example".utf8)
        let recorder = Recorder()

        let signature = try await Kit.sign(message: message, signer: try externalSigner(recorder: recorder))

        XCTAssertEqual(recorder.messages, [message])
        XCTAssertTrue(try isValid(signature, message))
        XCTAssertTrue(try isValid(try legacySigner().sign(data: message), message))
    }

    func testMessageSigningRejectsBadSignature() async throws {
        let message = Data("Sign in to example".utf8)
        let foreign = try privateKey(seed: Self.foreignSeed)
        let publicKey = try privateKey().publicKey.rawRepresentation

        await assertThrows(.invalidSignature) {
            try await Kit.sign(message: message, signer: StubSigner(publicKey: publicKey) { try foreign.signature(for: $0) })
        }
        await assertThrows(.invalidSignatureLength) {
            try await Kit.sign(message: message, signer: StubSigner(publicKey: publicKey) { _ in Data() })
        }
    }

    func testMessageSigningRefusesTransactionBytes() async throws {
        let fixture = try partiallySignedTransaction()
        let v0Message = Data([0x80]) + fixture.message + [0]
        let recorder = Recorder()
        let signer = try externalSigner(recorder: recorder)

        XCTAssertNoThrow(try SolanaSerializer.deserialize(messageData: v0Message))

        for bytes in [fixture.message, fixture.transaction, v0Message] {
            await assertThrows(.messageIsTransaction) { try await Kit.sign(message: bytes, signer: signer) }
        }

        XCTAssertTrue(recorder.messages.isEmpty)
    }

    func testMalformedLengthIsAnErrorNotACrash() async throws {
        let overlong = Data([1, 0, 0]) + Data(repeating: 0xFF, count: 9) + Data([0x7F]) + Data(repeating: 0, count: 64)
        let aboveU16 = Data([1, 0, 0, 0xFF, 0xFF, 0x7F]) + Data(repeating: 0, count: 64)

        for bytes in [overlong, aboveU16] {
            XCTAssertThrowsError(try SolanaSerializer.deserialize(messageData: bytes))
            XCTAssertThrowsError(try SolanaSerializer.deserialize(transactionData: bytes.dropFirst(3)))
            let signature = try await Kit.sign(message: bytes, signer: try externalSigner())
            XCTAssertTrue(try isValid(signature, bytes))
        }
    }

    // MARK: - Send SOL

    func testSendSolSignsSameMessageThroughBothPaths() async throws {
        let recipient = Base58.encode(Data(repeating: 9, count: 32))
        let recorder = Recorder()

        let legacy = try makeManager()
        _ = try await legacy.manager.sendSol(toAddress: recipient, amount: 1000, signer: try legacySigner())

        let external = try makeManager()
        let transaction = try await external.manager.sendSol(toAddress: recipient, amount: 1000, signer: try externalSigner(recorder: recorder))

        XCTAssertEqual(legacy.rpc.broadcasts.count, 1)
        XCTAssertEqual(external.rpc.broadcasts.count, 1)

        let legacyParts = try split(legacy.rpc.broadcasts[0])
        let externalParts = try split(external.rpc.broadcasts[0])

        XCTAssertEqual(legacyParts.message, externalParts.message)
        XCTAssertEqual(recorder.messages, [externalParts.message])
        XCTAssertEqual(externalParts.signatures.count, 1)
        XCTAssertTrue(try isValid(legacyParts.signatures[0], legacyParts.message))
        XCTAssertTrue(try isValid(externalParts.signatures[0], externalParts.message))
        XCTAssertEqual(transaction.transaction.hash, Base58.encode(externalParts.signatures[0]))
        XCTAssertNotNil(external.storage.transaction(hash: transaction.transaction.hash))
    }

    func testSendSolDoesNotBroadcastBadSignature() async throws {
        let recipient = Base58.encode(Data(repeating: 9, count: 32))
        let foreign = try privateKey(seed: Self.foreignSeed)
        let key = try privateKey()
        let publicKey = key.publicKey.rawRepresentation
        let signers = [
            StubSigner(publicKey: publicKey) { try foreign.signature(for: $0) },
            StubSigner(publicKey: publicKey) { try key.signature(for: $0.dropLast()) },
        ]

        for signer in signers {
            let context = try makeManager()

            await assertThrows(.invalidSignature) { try await context.manager.sendSol(toAddress: recipient, amount: 1000, signer: signer) }

            XCTAssertTrue(context.rpc.broadcasts.isEmpty)
            XCTAssertTrue(context.storage.pendingTransactions().isEmpty)
        }
    }

    func testSendSolRejectsSignerOfAnotherAccount() async throws {
        let recipient = Base58.encode(Data(repeating: 9, count: 32))
        let recorder = Recorder()
        let context = try makeManager()
        let signer = try externalSigner(seed: Self.foreignSeed, recorder: recorder)

        await assertThrows(.signerMismatch(expected: try legacySigner().address.base58, actual: Base58.encode(signer.publicKey))) {
            try await context.manager.sendSol(toAddress: recipient, amount: 1000, signer: signer)
        }

        XCTAssertTrue(recorder.messages.isEmpty)
        XCTAssertEqual(context.rpc.blockhashRequests, 0)
        XCTAssertTrue(context.rpc.broadcasts.isEmpty)
    }

    func testSendSolRethrowsSignerErrorWithoutBroadcast() async throws {
        let recipient = Base58.encode(Data(repeating: 9, count: 32))
        let publicKey = try privateKey().publicKey.rawRepresentation
        let context = try makeManager()

        do {
            _ = try await context.manager.sendSol(toAddress: recipient, amount: 1000, signer: StubSigner(publicKey: publicKey) { _ in throw CancellationError() })
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        XCTAssertTrue(context.rpc.broadcasts.isEmpty)
        XCTAssertTrue(context.storage.pendingTransactions().isEmpty)
    }

    // MARK: - Cancellation

    /// Ignores cancellation: waits until the task is cancelled, then still returns a valid signature.
    private func signerCompletingAfterCancellation() throws -> StubSigner {
        let key = try privateKey()
        return StubSigner(publicKey: key.publicKey.rawRepresentation) { message in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            return try key.signature(for: message)
        }
    }

    func testSendSolDoesNotBroadcastWhenCancelledWhileSigning() async throws {
        let recipient = Base58.encode(Data(repeating: 9, count: 32))
        let context = try makeManager()
        let signer = try signerCompletingAfterCancellation()

        let task = Task { try await context.manager.sendSol(toAddress: recipient, amount: 1000, signer: signer) }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        XCTAssertTrue(context.rpc.broadcasts.isEmpty)
        XCTAssertTrue(context.storage.pendingTransactions().isEmpty)
    }

    func testSendRawTransactionDoesNotBroadcastWhenCancelledWhileSigning() async throws {
        let rawTransaction = try unsignedTransaction()
        let context = try makeManager()
        let signer = try signerCompletingAfterCancellation()

        let task = Task { try await context.manager.sendRawTransaction(rawTransaction: rawTransaction, signer: signer) }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        XCTAssertTrue(context.rpc.broadcasts.isEmpty)
        XCTAssertTrue(context.storage.pendingTransactions().isEmpty)
    }

    // MARK: - Send raw transaction

    func testSendRawTransactionSignsSameMessageThroughBothPaths() async throws {
        let rawTransaction = try unsignedTransaction()
        let recorder = Recorder()

        let legacy = try makeManager()
        _ = try await legacy.manager.sendRawTransaction(rawTransaction: rawTransaction, signer: try legacySigner())

        let external = try makeManager()
        _ = try await external.manager.sendRawTransaction(rawTransaction: rawTransaction, signer: try externalSigner(recorder: recorder))

        let legacyParts = try split(legacy.rpc.broadcasts[0])
        let externalParts = try split(external.rpc.broadcasts[0])

        XCTAssertEqual(legacyParts.message, externalParts.message)
        XCTAssertEqual(recorder.messages, [externalParts.message])
        XCTAssertTrue(try isValid(legacyParts.signatures[0], legacyParts.message))
        XCTAssertTrue(try isValid(externalParts.signatures[0], externalParts.message))
        XCTAssertEqual(external.storage.pendingTransactions().count, 1)
    }

    func testSendRawTransactionKeepsCoSignedMessage() async throws {
        let fixture = try partiallySignedTransaction()
        let context = try makeManager()

        _ = try await context.manager.sendRawTransaction(rawTransaction: fixture.transaction, signer: try externalSigner())

        let parts = try split(context.rpc.broadcasts[0])
        XCTAssertEqual(parts.message, fixture.message)
        XCTAssertEqual(parts.signatures[1], fixture.foreignSignature)
        XCTAssertTrue(try isValid(parts.signatures[0], fixture.message))
    }

    func testSendRawTransactionRejectsBadSignerAndSignature() async throws {
        let rawTransaction = try unsignedTransaction()
        let foreign = try privateKey(seed: Self.foreignSeed)
        let publicKey = try privateKey().publicKey.rawRepresentation

        let mismatch = try makeManager()
        await assertThrows(.signerMismatch(expected: Base58.encode(publicKey), actual: Base58.encode(foreign.publicKey.rawRepresentation))) {
            try await mismatch.manager.sendRawTransaction(rawTransaction: rawTransaction, signer: try self.externalSigner(seed: Self.foreignSeed))
        }
        XCTAssertEqual(mismatch.rpc.blockhashRequests, 0)
        XCTAssertTrue(mismatch.rpc.broadcasts.isEmpty)

        let invalid = try makeManager()
        await assertThrows(.invalidSignature) {
            try await invalid.manager.sendRawTransaction(rawTransaction: rawTransaction, signer: StubSigner(publicKey: publicKey) { try foreign.signature(for: $0) })
        }
        XCTAssertTrue(invalid.rpc.broadcasts.isEmpty)
        XCTAssertTrue(invalid.storage.pendingTransactions().isEmpty)

        let failing = try makeManager()
        do {
            _ = try await failing.manager.sendRawTransaction(rawTransaction: rawTransaction, signer: StubSigner(publicKey: publicKey) { _ in throw StubError() })
            XCTFail("Expected StubError")
        } catch {
            XCTAssertTrue(error is StubError)
        }
        XCTAssertTrue(failing.rpc.broadcasts.isEmpty)
    }
}
