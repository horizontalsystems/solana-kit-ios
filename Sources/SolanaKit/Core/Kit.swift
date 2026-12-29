import Combine
import Foundation
import HsToolKit

/// Public facade for SolanaKit.
///
/// Instantiate via `Kit.instance(address:rpcSource:walletId:)`.
/// All public state changes are emitted as Combine publishers.
///
/// Lifecycle: `start()` → `stop()` (or `refresh()` / `pause()` / `resume()` for fine-grained control).
public class Kit {

    // MARK: - Constants

    /// Base transaction fee in lamports (5000 lamports = 0.000005 SOL).
    public static let baseFeeLamports: Int64 = 5000

    /// Approximate transaction fee in SOL for UI display.
    public static let fee: Decimal = Decimal(string: "0.000155")!

    /// Minimum SOL balance required to keep a token account alive (rent-exempt reserve).
    public static let accountRentAmount: Decimal = Decimal(string: "0.001")!

    // MARK: - Public metadata

    /// Base58-encoded Solana public key for this wallet instance.
    public let address: String

    /// `true` when this kit instance targets mainnet-beta.
    public let isMainnet: Bool

    // MARK: - Subsystems (wired in Kit.instance())

    private let connectionManager: ConnectionManager
    private let apiSyncer: ApiSyncer
    private let balanceManager: BalanceManager
    private let tokenAccountManager: TokenAccountManager
    private let transactionManager: TransactionManager
    private let transactionSyncer: TransactionSyncer
    private let syncManager: SyncManager

    // MARK: - Services

    private let rpcApiProvider: IRpcApiProvider
    private let jupiterApiService: JupiterApiService

    // MARK: - Combine subjects (private)

    private let balanceSubject: CurrentValueSubject<Decimal, Never>
    private let syncStateSubject: CurrentValueSubject<SyncState, Never>
    private let lastBlockHeightSubject: CurrentValueSubject<Int64, Never>
    private let tokenBalanceSyncStateSubject: CurrentValueSubject<SyncState, Never>
    private let fungibleTokenAccountsSubject: CurrentValueSubject<[FullTokenAccount], Never>
    private let transactionsSyncStateSubject: CurrentValueSubject<SyncState, Never>
    private let transactionsSubject: PassthroughSubject<[FullTransaction], Never>

    // MARK: - Public Combine publishers

    /// Emits the current SOL balance (in SOL) whenever it changes.
    public var balancePublisher: AnyPublisher<Decimal, Never> {
        balanceSubject.eraseToAnyPublisher()
    }

    /// Emits the current balance sync state whenever it transitions.
    public var syncStatePublisher: AnyPublisher<SyncState, Never> {
        syncStateSubject.eraseToAnyPublisher()
    }

    /// Emits the latest block height on every polling tick.
    public var lastBlockHeightPublisher: AnyPublisher<Int64, Never> {
        lastBlockHeightSubject.eraseToAnyPublisher()
    }

    /// Emits the current token balance sync state whenever it transitions.
    public var tokenBalanceSyncStatePublisher: AnyPublisher<SyncState, Never> {
        tokenBalanceSyncStateSubject.eraseToAnyPublisher()
    }

    /// Emits the current list of fungible SPL token accounts whenever it changes.
    public var fungibleTokenAccountsPublisher: AnyPublisher<[FullTokenAccount], Never> {
        fungibleTokenAccountsSubject.eraseToAnyPublisher()
    }

    /// Emits the current transaction sync state whenever it transitions.
    public var transactionsSyncStatePublisher: AnyPublisher<SyncState, Never> {
        transactionsSyncStateSubject.eraseToAnyPublisher()
    }

    /// Emits newly synced transaction batches.
    public var transactionsPublisher: AnyPublisher<[FullTransaction], Never> {
        transactionsSubject.eraseToAnyPublisher()
    }

    /// Returns a publisher that emits all transactions, optionally filtered by direction.
    ///
    /// When `incoming` is `nil`, all transactions are included.
    /// When set, includes only transactions with a SOL transfer or SPL token transfer
    /// in the given direction. Empty batches are suppressed.
    public func allTransactionsPublisher(incoming: Bool? = nil) -> AnyPublisher<[FullTransaction], Never> {
        transactionManager.allTransactionsPublisher(incoming: incoming)
    }

    /// Returns a publisher that emits only SOL-transfer transactions,
    /// optionally filtered by direction. Empty batches are suppressed.
    public func solTransactionsPublisher(incoming: Bool? = nil) -> AnyPublisher<[FullTransaction], Never> {
        transactionManager.solTransactionsPublisher(incoming: incoming)
    }

    /// Returns a publisher that emits only SPL token transactions for the given mint,
    /// optionally filtered by direction. Empty batches are suppressed.
    public func splTransactionsPublisher(mintAddress: String, incoming: Bool? = nil) -> AnyPublisher<[FullTransaction], Never> {
        transactionManager.splTransactionsPublisher(mintAddress: mintAddress, incoming: incoming)
    }

    // MARK: - Public synchronous accessors

    /// The last known SOL balance (in SOL). Returns the subject's current value.
    public var balance: Decimal {
        balanceSubject.value
    }

    /// The current balance sync state. Returns the subject's current value.
    public var syncState: SyncState {
        syncStateSubject.value
    }

    /// The last known block height. Returns the subject's current value.
    public var lastBlockHeight: Int64 {
        lastBlockHeightSubject.value
    }

    /// The current token balance sync state. Returns the subject's current value.
    public var tokenBalanceSyncState: SyncState {
        tokenBalanceSyncStateSubject.value
    }

    /// The current transaction sync state. Returns the subject's current value.
    public var transactionsSyncState: SyncState {
        transactionsSyncStateSubject.value
    }

    /// Returns the current list of fungible SPL token accounts.
    public func fungibleTokenAccounts() -> [FullTokenAccount] {
        fungibleTokenAccountsSubject.value
    }

    /// Returns the full token account for the given mint address, or `nil` if not found.
    public func fullTokenAccount(mintAddress: String) -> FullTokenAccount? {
        tokenAccountManager.fullTokenAccount(mintAddress: mintAddress)
    }

    /// Returns a diagnostic snapshot for debugging and support tooling.
    ///
    /// Mirrors Android's `SolanaKit.statusInfo()` and EvmKit's `Kit.statusInfo()`.
    public func statusInfo() -> [(String, Any)] {
        let blockHeight = lastBlockHeightSubject.value
        let blockHeightDisplay: Any = blockHeight > 0 ? blockHeight : "N/A"
        return [
            ("Last Block Height", blockHeightDisplay),
            ("Sync State", syncStateSubject.value.description),
            ("Token Sync State", tokenBalanceSyncStateSubject.value.description),
            ("Transactions Sync State", transactionsSyncStateSubject.value.description),
            ("RPC Source", rpcApiProvider.source),
        ]
    }

    // MARK: - Transaction query methods

    /// Returns all transactions, optionally filtered by direction, paginated from `fromHash`.
    public func transactions(incoming: Bool? = nil, fromHash: String? = nil, limit: Int? = nil) -> [FullTransaction] {
        transactionManager.transactions(incoming: incoming, fromHash: fromHash, limit: limit)
    }

    /// Returns SOL-only transactions, optionally filtered by direction, paginated from `fromHash`.
    public func solTransactions(incoming: Bool? = nil, fromHash: String? = nil, limit: Int? = nil) -> [FullTransaction] {
        transactionManager.solTransactions(incoming: incoming, fromHash: fromHash, limit: limit)
    }

    /// Returns SPL token transactions for the given mint, optionally filtered by direction.
    public func splTransactions(mintAddress: String, incoming: Bool? = nil, fromHash: String? = nil, limit: Int? = nil) -> [FullTransaction] {
        transactionManager.splTransactions(mintAddress: mintAddress, incoming: incoming, fromHash: fromHash, limit: limit)
    }

    // MARK: - Send

    /// Builds, signs, broadcasts, and persists a pending SOL transfer.
    ///
    /// The caller passes its own `ISigner`. `Kit` never owns or stores key material, and the
    /// signer only receives the serialized message to sign.
    ///
    /// - Parameters:
    ///   - toAddress: Base58-encoded recipient Solana address.
    ///   - amount: Transfer amount in lamports.
    ///   - signer: The signer of the sender's wallet. Its public key must be the kit's address;
    ///     the signature is verified before the transaction is broadcast (`Kit.SignError`).
    /// - Returns: The pending `FullTransaction` that was broadcast and persisted.
    /// - Throws: `SendError` for invalid addresses or failed broadcasts.
    public func sendSol(toAddress: String, amount: UInt64, signer: any ISigner) async throws -> FullTransaction {
        try await transactionManager.sendSol(toAddress: toAddress, amount: amount, signer: signer)
    }

    /// Builds, signs, broadcasts, and persists a pending SPL token transfer.
    ///
    /// If the recipient has no Associated Token Account for the given mint, a
    /// `CreateIdempotent` instruction is prepended automatically (matching Android behaviour).
    ///
    /// The caller passes its own `ISigner`, which only receives the serialized message to sign.
    ///
    /// - Parameters:
    ///   - mintAddress: The SPL token mint address.
    ///   - toAddress: Base58-encoded recipient wallet address.
    ///   - amount: Raw (non-UI-adjusted) token amount to transfer.
    ///   - signer: The signer of the sender's wallet. Its public key must be the kit's address;
    ///     the signature is verified before the transaction is broadcast (`Kit.SignError`).
    /// - Returns: The pending `FullTransaction` that was broadcast and persisted.
    /// - Throws: `SendError` for missing sender token accounts, same-address sends, or
    ///   invalid addresses.
    public func sendSpl(mintAddress: String, toAddress: String, amount: UInt64, signer: any ISigner) async throws -> FullTransaction {
        try await transactionManager.sendSpl(mintAddress: mintAddress, toAddress: toAddress, amount: amount, signer: signer)
    }

    /// Signs, broadcasts, and persists an externally-built raw transaction.
    ///
    /// Use this for transactions constructed outside the kit (e.g. Jupiter swap transactions)
    /// that arrive as raw wire bytes with a placeholder fee-payer signature. The kit signs the
    /// message bytes with `signer`, replaces the fee-payer slot, broadcasts, and tracks the
    /// pending transaction via `PendingTransactionSyncer`.
    ///
    /// Both legacy and V0 versioned transactions (with address lookup tables) are supported.
    ///
    /// - Parameters:
    ///   - rawTransaction: Raw wire-format transaction bytes (NOT base64-encoded).
    ///   - signer: The signer of the fee payer. Its public key must be the first account key;
    ///     the signature is verified before the transaction is broadcast (`Kit.SignError`).
    /// - Returns: The pending `FullTransaction` that was broadcast and persisted.
    /// - Throws: Serialization errors or RPC errors on broadcast failure.
    ///
    /// Mirrors Android `SolanaKit.sendRawTransaction()`.
    public func sendRawTransaction(rawTransaction: Data, signer: any ISigner) async throws -> FullTransaction {
        try await transactionManager.sendRawTransaction(rawTransaction: rawTransaction, signer: signer)
    }

    // MARK: - Jupiter Swap

    /// Fetches a swap quote from Jupiter for the given token pair and amount.
    ///
    /// - Parameters:
    ///   - inputMint: Base58 address of the token being sold.
    ///   - outputMint: Base58 address of the token being bought.
    ///   - amount: Input token amount in the token's smallest unit (e.g. lamports for SOL).
    ///   - slippageBps: Maximum allowed slippage in basis points (e.g. 50 = 0.5%).
    /// - Returns: `JupiterQuoteResponse` with the best route and expected output amount.
    public func jupiterQuote(inputMint: String, outputMint: String, amount: UInt64, slippageBps: Int) async throws -> JupiterQuoteResponse {
        try await jupiterApiService.quote(inputMint: inputMint, outputMint: outputMint, amount: amount, slippageBps: slippageBps)
    }

    /// Builds a Jupiter swap transaction for the given quote.
    ///
    /// Automatically supplies this wallet's public key as the fee-payer.
    /// The returned `JupiterSwapResponse.swapTransaction` is a base64-encoded V0 versioned
    /// transaction. Typical usage:
    /// ```swift
    /// let quote = try await kit.jupiterQuote(inputMint:outputMint:amount:slippageBps:)
    /// let swapResponse = try await kit.jupiterSwapTransaction(quoteResponse: quote)
    /// let rawTx = Data(base64Encoded: swapResponse.swapTransaction)!
    /// let fee = try Kit.estimateFee(rawTransaction: rawTx)
    /// let result = try await kit.sendRawTransaction(rawTransaction: rawTx, signer: signer)
    /// ```
    ///
    /// - Parameters:
    ///   - quoteResponse: Quote obtained from `jupiterQuote(inputMint:outputMint:amount:slippageBps:)`.
    ///   - prioritizationMaxLamports: Optional cap for the Compute Budget priority fee in lamports.
    ///     When `nil`, no prioritization fee instruction is added.
    /// - Returns: `JupiterSwapResponse` with the base64-encoded transaction and fee metadata.
    public func jupiterSwapTransaction(quoteResponse: JupiterQuoteResponse, prioritizationMaxLamports: Int64? = nil) async throws -> JupiterSwapResponse {
        try await jupiterApiService.swap(quoteResponse: quoteResponse, userPublicKey: address, prioritizationMaxLamports: prioritizationMaxLamports)
    }

    // MARK: - Init

    private init(
        address: String,
        isMainnet: Bool,
        connectionManager: ConnectionManager,
        apiSyncer: ApiSyncer,
        balanceManager: BalanceManager,
        tokenAccountManager: TokenAccountManager,
        transactionManager: TransactionManager,
        transactionSyncer: TransactionSyncer,
        syncManager: SyncManager,
        rpcApiProvider: IRpcApiProvider,
        jupiterApiService: JupiterApiService,
        balanceSubject: CurrentValueSubject<Decimal, Never>,
        syncStateSubject: CurrentValueSubject<SyncState, Never>,
        lastBlockHeightSubject: CurrentValueSubject<Int64, Never>,
        tokenBalanceSyncStateSubject: CurrentValueSubject<SyncState, Never>,
        fungibleTokenAccountsSubject: CurrentValueSubject<[FullTokenAccount], Never>,
        transactionsSyncStateSubject: CurrentValueSubject<SyncState, Never>,
        transactionsSubject: PassthroughSubject<[FullTransaction], Never>
    ) {
        self.address = address
        self.isMainnet = isMainnet
        self.connectionManager = connectionManager
        self.apiSyncer = apiSyncer
        self.balanceManager = balanceManager
        self.tokenAccountManager = tokenAccountManager
        self.transactionManager = transactionManager
        self.transactionSyncer = transactionSyncer
        self.syncManager = syncManager
        self.rpcApiProvider = rpcApiProvider
        self.jupiterApiService = jupiterApiService
        self.balanceSubject = balanceSubject
        self.syncStateSubject = syncStateSubject
        self.lastBlockHeightSubject = lastBlockHeightSubject
        self.tokenBalanceSyncStateSubject = tokenBalanceSyncStateSubject
        self.fungibleTokenAccountsSubject = fungibleTokenAccountsSubject
        self.transactionsSyncStateSubject = transactionsSyncStateSubject
        self.transactionsSubject = transactionsSubject
    }

    // MARK: - Factory

    /// Creates a fully-wired `Kit` instance.
    ///
    /// - Parameters:
    ///   - address: Base58-encoded Solana public key for the wallet.
    ///   - rpcSource: RPC endpoint configuration.
    ///   - walletId: Unique identifier used to namespace the GRDB databases on disk.
    public static func instance(address: String, rpcSource: RpcSource, auth: String?, walletId: String, minLogLevel: Logger.Level = .error) throws -> Kit {
        let logger = Logger(minLogLevel: minLogLevel)
        let connectionManager = ConnectionManager()

        let mainStorage = try MainStorage(walletId: walletId)
        let transactionStorage = try TransactionStorage(walletId: walletId, address: address)

        let networkManager = NetworkManager(logger: logger)
        let rpcApiProvider = RpcApiProvider(
            networkManager: networkManager,
            urls: rpcSource.urls,
            auth: auth,
            logger: logger
        )

        let nftClient = NftClient(rpcApiProvider: rpcApiProvider)

        // Each service gets its own NetworkManager instance (standard EvmKit pattern).
        let jupiterApiService = JupiterApiService(networkManager: NetworkManager(logger: logger))

        let apiSyncer = ApiSyncer(
            rpcApiProvider: rpcApiProvider,
            connectionManager: connectionManager,
            storage: mainStorage,
            syncInterval: rpcSource.syncInterval
        )

        // Create BalanceManager first so its init-time storage restore sets `balance`
        // before we seed the subject with that value.
        let balanceManager = BalanceManager(
            address: address,
            rpcApiProvider: rpcApiProvider,
            storage: mainStorage
        )

        let tokenAccountManager = TokenAccountManager(
            address: address,
            rpcApiProvider: rpcApiProvider,
            nftClient: nftClient,
            storage: transactionStorage,
            mainStorage: mainStorage
        )

        let transactionManager = TransactionManager(address: address, storage: transactionStorage, rpcApiProvider: rpcApiProvider, logger: logger)

        let pendingTransactionSyncer = PendingTransactionSyncer(
            rpcApiProvider: rpcApiProvider,
            storage: transactionStorage,
            transactionManager: transactionManager,
            logger: logger
        )

        // Signature providers — pluggable sources for transaction discovery.
        let walletSignatureProvider = WalletSignatureProvider(
            address: address,
            rpcApiProvider: rpcApiProvider,
            storage: transactionStorage,
            logger: logger
        )
        let tokenAccountSignatureProvider = TokenAccountSignatureProvider(
            rpcApiProvider: rpcApiProvider,
            storage: transactionStorage,
            logger: logger
        )
        let signatureProvider = CompositeSignatureProvider(
            providers: [walletSignatureProvider, tokenAccountSignatureProvider],
            logger: logger
        )

        let transactionSyncer = TransactionSyncer(
            address: address,
            rpcApiProvider: rpcApiProvider,
            nftClient: nftClient,
            storage: transactionStorage,
            transactionManager: transactionManager,
            tokenAccountManager: tokenAccountManager,
            pendingTransactionSyncer: pendingTransactionSyncer,
            signatureProvider: signatureProvider,
            logger: logger
        )

        // Initialise subjects with persisted values so consumers see correct state
        // immediately after Kit.instance() returns, before any RPC response arrives.
        let balanceSubject = CurrentValueSubject<Decimal, Never>(balanceManager.balance ?? 0)
        let syncStateSubject = CurrentValueSubject<SyncState, Never>(.notSynced(error: SyncError.notStarted))
        let lastBlockHeightSubject = CurrentValueSubject<Int64, Never>(apiSyncer.lastBlockHeight ?? 0)
        let tokenBalanceSyncStateSubject = CurrentValueSubject<SyncState, Never>(.notSynced(error: SyncError.notStarted))
        let transactionsSyncStateSubject = CurrentValueSubject<SyncState, Never>(.notSynced(error: SyncError.notStarted))
        let transactionsSubject = PassthroughSubject<[FullTransaction], Never>()

        // Seed fungible token accounts from storage so the value is available immediately.
        let initialFungibleAccounts = tokenAccountManager.tokenAccounts().filter { !$0.mintAccount.isNft }
        let fungibleTokenAccountsSubject = CurrentValueSubject<[FullTokenAccount], Never>(initialFungibleAccounts)

        let syncManager = SyncManager(
            apiSyncer: apiSyncer,
            balanceManager: balanceManager,
            tokenAccountManager: tokenAccountManager,
            transactionSyncer: transactionSyncer,
            transactionManager: transactionManager
        )

        // Wire delegates: ApiSyncer → SyncManager → Kit
        apiSyncer.delegate = syncManager
        balanceManager.delegate = syncManager
        tokenAccountManager.delegate = syncManager
        transactionSyncer.delegate = syncManager

        let kit = Kit(
            address: address,
            isMainnet: rpcSource.isMainnet,
            connectionManager: connectionManager,
            apiSyncer: apiSyncer,
            balanceManager: balanceManager,
            tokenAccountManager: tokenAccountManager,
            transactionManager: transactionManager,
            transactionSyncer: transactionSyncer,
            syncManager: syncManager,
            rpcApiProvider: rpcApiProvider,
            jupiterApiService: jupiterApiService,
            balanceSubject: balanceSubject,
            syncStateSubject: syncStateSubject,
            lastBlockHeightSubject: lastBlockHeightSubject,
            tokenBalanceSyncStateSubject: tokenBalanceSyncStateSubject,
            fungibleTokenAccountsSubject: fungibleTokenAccountsSubject,
            transactionsSyncStateSubject: transactionsSyncStateSubject,
            transactionsSubject: transactionsSubject
        )

        // Post-init: wire SyncManager → Kit (circular reference avoided via weak delegate)
        syncManager.delegate = kit

        return kit
    }

    // MARK: - Static token info lookup

    /// Fetches SPL token metadata for the given mint address without requiring a `Kit` instance.
    ///
    /// This is a stateless convenience that creates a temporary `JupiterApiService` internally.
    /// Use it in flows (e.g. "Add Token") where no wallet session exists yet.
    ///
    /// Mirrors the pattern established by `Eip20Kit.Kit.tokenInfo(networkManager:rpcSource:contractAddress:)`.
    ///
    /// - Parameters:
    ///   - networkManager: HsToolKit networking layer.
    ///   - apiKey: Optional Jupiter API key sent as `x-api-key`.
    ///   - mintAddress: Base58-encoded SPL token mint address.
    /// - Returns: `TokenInfo` containing name, symbol, and decimals.
    /// - Throws: `JupiterError` on lookup failure.
    public static func tokenInfo(networkManager: NetworkManager, apiKey: String? = nil, mintAddress: String) async throws -> TokenInfo {
        let service = JupiterApiService(networkManager: networkManager, apiKey: apiKey)
        return try await service.tokenInfo(mintAddress: mintAddress)
    }

    // MARK: - Fee estimation

    /// Estimates the total transaction fee (in SOL) for a raw serialized transaction.
    ///
    /// Parses the wire-format transaction bytes to extract any `SetComputeUnitLimit` and
    /// `SetComputeUnitPrice` Compute Budget instructions, then calculates:
    /// ```
    /// fee = baseFee + (computeUnitPrice × computeUnitLimit ÷ 1_000_000) [in lamports]
    /// feeSol = fee ÷ 1_000_000_000
    /// ```
    ///
    /// This is a **static** method — no `Kit` instance required. Callers (e.g. Jupiter swap adapters)
    /// may call it before the kit is instantiated or independently of a wallet session.
    ///
    /// Mirrors Android's `SolanaKit.estimateFee(hexEncoded: ByteArray)` / `BaseSolanaAdapter`.
    ///
    /// - Parameter rawTransaction: Raw transaction wire bytes (NOT base64-encoded).
    /// - Returns: Estimated fee in SOL as a `Decimal`.
    /// - Throws: `SolanaSerializer.SerializerError.invalidTransactionData` on malformed input.
    public static func estimateFee(rawTransaction: Data) throws -> Decimal {
        let (_, message) = try SolanaSerializer.deserialize(transactionData: rawTransaction)
        return ComputeBudgetProgram.calculateFee(from: message, baseFeeLamports: baseFeeLamports)
    }

    /// Convenience overload that accepts a base64-encoded transaction string.
    ///
    /// Decodes the string then delegates to `estimateFee(rawTransaction:)`.
    ///
    /// - Parameter base64EncodedTransaction: A base64-encoded Solana transaction.
    /// - Returns: Estimated fee in SOL as a `Decimal`.
    /// - Throws: `SolanaSerializer.SerializerError.invalidTransactionData` on malformed input or
    ///   invalid base64.
    public static func estimateFee(base64EncodedTransaction: String) throws -> Decimal {
        guard let rawData = Data(base64Encoded: base64EncodedTransaction) else {
            throw SolanaSerializer.SerializerError.invalidTransactionData(
                "Invalid base64 encoding"
            )
        }
        return try estimateFee(rawTransaction: rawData)
    }

    // MARK: - Raw transaction signing

    /// Base58 keys of the accounts that must sign a raw serialized transaction —
    /// the first `numRequiredSignatures` account keys of its message.
    ///
    /// - Parameter rawTransaction: Raw transaction wire bytes (NOT base64-encoded).
    /// - Throws: `SolanaSerializer.SerializerError.invalidTransactionData` on malformed input.
    public static func requiredSigners(rawTransaction: Data) throws -> [String] {
        let (_, message) = try SolanaSerializer.deserialize(transactionData: rawTransaction)
        return requiredSigners(of: message)
    }

    /// Base58 keys of the accounts that must sign a serialized message — the bytes a signer signs,
    /// i.e. a transaction without its signatures section.
    ///
    /// - Parameter message: Raw message wire bytes (NOT base64-encoded).
    /// - Throws: `SolanaSerializer.SerializerError.invalidTransactionData` on malformed input.
    public static func requiredSigners(message: Data) throws -> [String] {
        try requiredSigners(of: SolanaSerializer.deserialize(messageData: message))
    }

    private static func requiredSigners(of message: SolanaSerializer.CompiledMessage) -> [String] {
        message.accountKeys.prefix(Int(message.header.numRequiredSignatures)).map(\.base58)
    }

    /// Signs a raw serialized transaction with `signer` without modifying its message.
    ///
    /// The signature is written into the slot of `signer.address` among the required signers;
    /// signatures already present for other signers are preserved. Unlike `sendRawTransaction`,
    /// the recent blockhash is left untouched, so the signed bytes match what the caller built.
    ///
    /// - Parameters:
    ///   - rawTransaction: Raw transaction wire bytes (NOT base64-encoded), possibly partially signed.
    ///   - signer: The `Signer` whose key is one of the transaction's required signers.
    /// - Returns: The fully serialized signed transaction and the signature produced by `signer`.
    /// - Throws: `SignRawTransactionError.signerNotRequired` if `signer` is not a required signer;
    ///   `SolanaSerializer.SerializerError` on malformed input.
    public static func sign(rawTransaction: Data, signer: Signer) throws -> (transaction: Data, signature: Data) {
        let signing = try RawTransactionSigning(rawTransaction: rawTransaction, publicKey: signer.address.publicKey)
        return try signing.signed(with: signer.sign(data: signing.messageBytes))
    }

    /// Signs a raw serialized transaction through an external signer without modifying its message.
    ///
    /// Behaves like `sign(rawTransaction:signer:)`: the signature goes into the slot of `signer.publicKey`
    /// among the required signers, other signatures and the recent blockhash are left untouched.
    /// The label differs (`with:`) because an `async` overload with the same labels would be
    /// preferred in every async context and break existing calls of the synchronous one.
    /// The signer receives the serialized message of the transaction. Its signature is verified
    /// against these bytes and `signer.publicKey` before the transaction is returned.
    ///
    /// - Throws: `SignRawTransactionError.signerNotRequired` if the signer's key is not a required
    ///   signer; `Kit.SignError` if the public key or the returned signature is not valid;
    ///   `SolanaSerializer.SerializerError` on malformed input; the signer's own error unchanged.
    public static func sign(rawTransaction: Data, with signer: any ISigner) async throws -> (transaction: Data, signature: Data) {
        let signing = try RawTransactionSigning(rawTransaction: rawTransaction, publicKey: SignatureVerifier.publicKey(of: signer))
        return try signing.signed(with: await signer.sign(message: signing.messageBytes))
    }

    /// Signs arbitrary bytes (an off-chain message, e.g. WalletConnect `solana_signMessage`)
    /// through an external signer and verifies the result against `signer.publicKey`.
    ///
    /// A signature over the serialized message of a transaction authorizes that transaction.
    /// Bytes that parse as a legacy or v0 transaction message, or as a whole serialized
    /// transaction, are therefore refused before the signer is asked. Other bytes reach the
    /// signer exactly as given.
    ///
    /// - Returns: The raw 64-byte Ed25519 signature.
    /// - Throws: `Kit.SignError.messageIsTransaction` for bytes that parse as a transaction;
    ///   `Kit.SignError` if the public key or the returned signature is not valid;
    ///   the signer's own error unchanged.
    public static func sign(message: Data, signer: any ISigner) async throws -> Data {
        guard (try? SolanaSerializer.deserialize(messageData: message)) == nil,
              (try? SolanaSerializer.deserialize(transactionData: message)) == nil
        else {
            throw SignError.messageIsTransaction
        }

        let publicKey = try SignatureVerifier.publicKey(of: signer)
        return try await SignatureVerifier.signature(message: message, signer: signer, publicKey: publicKey)
    }

    // MARK: - Static cleanup

    /// Deletes all persisted data (both GRDB databases) for the given wallet identifier.
    ///
    /// Call this when a wallet is removed from the application.
    /// Mirrors Android's `SolanaKit.clear(context, walletId)`.
    public static func clear(walletId: String) throws {
        try MainStorage.clear(walletId: walletId)
        try TransactionStorage.clear(walletId: walletId)
    }

    // MARK: - Lifecycle

    /// Starts all subsystems (network monitoring, sync timers, etc.).
    public func start() {
        connectionManager.start()
        syncManager.start()
    }

    /// Stops all subsystems cleanly.
    public func stop() {
        syncManager.stop()
        connectionManager.stop()
    }

    /// Triggers an immediate sync cycle regardless of the timer interval.
    public func refresh() {
        syncManager.refresh()
    }

    /// Temporarily suspends polling without tearing down the connection monitor.
    public func pause() {
        syncManager.pause()
    }

    /// Resumes polling after a `pause()` call.
    public func resume() {
        syncManager.resume()
    }
}

// MARK: - ISyncManagerDelegate

extension Kit: ISyncManagerDelegate {

    func didUpdate(balance: Decimal) {
        balanceSubject.send(balance)
    }

    func didUpdate(balanceSyncState: SyncState) {
        syncStateSubject.send(balanceSyncState)
    }

    func didUpdate(lastBlockHeight: Int64) {
        lastBlockHeightSubject.send(lastBlockHeight)
    }

    func didUpdate(tokenAccounts: [FullTokenAccount]) {
        fungibleTokenAccountsSubject.send(tokenAccounts)
    }

    func didUpdate(tokenBalanceSyncState: SyncState) {
        tokenBalanceSyncStateSubject.send(tokenBalanceSyncState)
    }

    func didUpdate(transactionsSyncState: SyncState) {
        transactionsSyncStateSubject.send(transactionsSyncState)
    }

    func didUpdate(transactions: [FullTransaction]) {
        transactionsSubject.send(transactions)
    }
}

// MARK: - SendError

/// Errors thrown by `Kit.sendSol(_:)` / `Kit.sendSpl(_:)` and their underlying
/// `TransactionManager` implementations.
public enum SendError: Error {
    /// The requested mint has no Associated Token Account in the sender's local storage.
    case tokenAccountNotFound(String)
    /// The derived sender and recipient ATAs are identical — sending to yourself.
    case sameSourceAndDestination
    /// One of the provided addresses could not be decoded as a valid Solana public key.
    case invalidAddress(String)
}

// MARK: - SignRawTransactionError

/// Errors thrown by `Kit.sign(rawTransaction:signer:)` and `Kit.sign(rawTransaction:with:)`. See also `Kit.SignError`.
public enum SignRawTransactionError: Error {
    /// The signer's address is not among the transaction's required signers.
    case signerNotRequired(String)
}
