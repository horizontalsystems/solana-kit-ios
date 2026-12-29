import Combine
import Foundation
import HsToolKit

/// Aggregates parsed transactions, handles pending-to-confirmed merging,
/// persists to storage, and emits Combine events.
///
/// `TransactionManager` is the Combine emission layer for transaction history.
/// It owns the `transactionsSubject` that consumers observe, and implements
/// the merge strategy for pending → confirmed transitions.
///
/// Mirrors Android `TransactionManager.handle()` (lines 67–108).
final class TransactionManager {
    // MARK: - Dependencies

    private let address: String
    private let storage: ITransactionStorage
    private let rpcApiProvider: IRpcApiProvider
    private let logger: Logger?

    // MARK: - Combine

    private let transactionsSubject = PassthroughSubject<[FullTransaction], Never>()

    /// Publisher that emits a batch of newly-synced or updated transactions.
    var transactionsPublisher: AnyPublisher<[FullTransaction], Never> {
        transactionsSubject.eraseToAnyPublisher()
    }

    // MARK: - Init

    init(address: String, storage: ITransactionStorage, rpcApiProvider: IRpcApiProvider, logger: Logger? = nil) {
        self.address = address
        self.storage = storage
        self.rpcApiProvider = rpcApiProvider
        self.logger = logger
    }

    // MARK: - Private filter helpers

    /// Returns `true` when the transaction represents a SOL transfer that matches
    /// the optional direction filter.
    ///
    /// Mirrors Android `TransactionManager` lines 115–122.
    private func hasSolTransfer(_ transaction: FullTransaction, incoming: Bool?) -> Bool {
        guard let amount = transaction.transaction.decimalAmount, amount > 0 else {
            return false
        }
        guard let incoming = incoming else {
            return true
        }
        return incoming ? transaction.transaction.to == address : transaction.transaction.from == address
    }

    /// Returns `true` when at least one token transfer matches the given mint address
    /// and optional direction filter.
    ///
    /// Mirrors Android `TransactionManager` lines 124–129.
    private func hasSplTransfer(mintAddress: String, tokenTransfers: [FullTokenTransfer], incoming: Bool?) -> Bool {
        tokenTransfers.contains { fullTransfer in
            guard fullTransfer.mintAccount.address == mintAddress else { return false }
            guard let incoming = incoming else { return true }
            return fullTransfer.tokenTransfer.incoming == incoming
        }
    }

    // MARK: - Filtered publishers

    /// Publisher that emits all transactions, optionally filtered by direction.
    ///
    /// When `incoming` is `nil`, all transactions pass through.
    /// When set, keeps only transactions that have a SOL transfer in the given direction
    /// OR at least one SPL token transfer in the given direction.
    /// Empty batches are suppressed.
    ///
    /// Mirrors Android `_transactionsFlow.map { }.filter { it.isNotEmpty() }`.
    func allTransactionsPublisher(incoming: Bool? = nil) -> AnyPublisher<[FullTransaction], Never> {
        transactionsSubject
            .map { [weak self] transactions -> [FullTransaction] in
                guard let incoming = incoming else {
                    return transactions
                }
                guard let self = self else { return [] }
                return transactions.filter { tx in
                    self.hasSolTransfer(tx, incoming: incoming) ||
                        tx.tokenTransfers.contains { $0.tokenTransfer.incoming == incoming }
                }
            }
            .filter { !$0.isEmpty }
            .eraseToAnyPublisher()
    }

    /// Publisher that emits only transactions containing a SOL transfer, optionally
    /// filtered by direction. Empty batches are suppressed.
    func solTransactionsPublisher(incoming: Bool? = nil) -> AnyPublisher<[FullTransaction], Never> {
        transactionsSubject
            .map { [weak self] transactions -> [FullTransaction] in
                guard let self = self else { return [] }
                return transactions.filter { self.hasSolTransfer($0, incoming: incoming) }
            }
            .filter { !$0.isEmpty }
            .eraseToAnyPublisher()
    }

    /// Publisher that emits only transactions containing an SPL token transfer for
    /// the given mint, optionally filtered by direction. Empty batches are suppressed.
    func splTransactionsPublisher(mintAddress: String, incoming: Bool? = nil) -> AnyPublisher<[FullTransaction], Never> {
        transactionsSubject
            .map { [weak self] transactions -> [FullTransaction] in
                guard let self = self else { return [] }
                return transactions.filter {
                    self.hasSplTransfer(mintAddress: mintAddress, tokenTransfers: $0.tokenTransfers, incoming: incoming)
                }
            }
            .filter { !$0.isEmpty }
            .eraseToAnyPublisher()
    }

    // MARK: - Handle

    /// Merges synced transactions with existing DB records, persists, and emits.
    ///
    /// - Parameters:
    ///   - transactions: Freshly parsed `Transaction` records.
    ///   - tokenTransfers: Freshly parsed `TokenTransfer` records.
    ///   - mintAccounts: Resolved `MintAccount` records for new mints.
    ///   - tokenAccounts: Newly discovered `TokenAccount` records.
    /// - Returns: A tuple of token accounts and existing mint addresses for
    ///   forwarding to `TokenAccountManager.addAccount`.
    @discardableResult
    func handle(
        transactions: [Transaction],
        tokenTransfers: [TokenTransfer],
        mintAccounts: [MintAccount],
        tokenAccounts: [TokenAccount]
    ) -> (tokenAccounts: [TokenAccount], existingMintAddresses: [String]) {
        guard !transactions.isEmpty else {
            return (tokenAccounts, [])
        }

        let hashes = transactions.map { $0.hash }

        // Fetch existing DB records for the same hashes (for pending → confirmed merging).
        let existingFullByHash: [String: FullTransaction] = {
            var map: [String: FullTransaction] = [:]
            for fullTx in storage.fullTransactions(hashes: hashes) {
                map[fullTx.transaction.hash] = fullTx
            }
            return map
        }()

        // Group synced token transfers by transaction hash for quick lookup.
        let syncedTransfersByHash = Dictionary(grouping: tokenTransfers) { $0.transactionHash }

        var mergedTransactions: [Transaction] = []
        var existingMintAddresses: [String] = []

        for tx in transactions {
            if let existing = existingFullByHash[tx.hash] {
                // Merge by MUTATING the stored record (Transaction is a class) instead of
                // reconstructing it field-by-field: columns not named here (blockHash,
                // lastValidBlockHeight, base64Encoded, retryCount, and any future ones) keep
                // their stored values automatically, so a new column can't be silently nulled
                // by an incomplete constructor call.
                let merged = existing.transaction
                // Keep the stored timestamp when the confirmed record reports none (blockTime can
                // be null on a just-confirmed tx) — the pending row's send-time value beats
                // overwriting it with 0, which would jump the row to 1970.
                merged.timestamp = tx.timestamp != 0 ? tx.timestamp : merged.timestamp
                merged.fee = tx.fee
                merged.from = tx.from ?? merged.from
                merged.to = tx.to ?? merged.to
                merged.amount = tx.amount ?? merged.amount
                merged.error = tx.error
                merged.pending = false
                // Freshly derived tag wins (the stored one may predate the program joining
                // KnownPrograms); fall back to the stored value when the sync derived none.
                merged.programIds = tx.programIds ?? merged.programIds
                merged.createdTokenAccount = tx.createdTokenAccount ?? merged.createdTokenAccount
                mergedTransactions.append(merged)

                // If synced has no token transfers but DB has some, collect their mint
                // addresses for re-resolution. Mirrors Android lines 91–97.
                let syncedTransfers = syncedTransfersByHash[tx.hash] ?? []
                if syncedTransfers.isEmpty, !existing.tokenTransfers.isEmpty {
                    existingMintAddresses.append(contentsOf: existing.tokenTransfers.map { $0.mintAccount.address })
                }
            } else {
                mergedTransactions.append(tx)
            }
        }

        // Persist.
        try? storage.save(transactions: mergedTransactions)
        try? storage.save(tokenTransfers: tokenTransfers)
        try? storage.save(mintAccounts: mintAccounts)

        // Re-fetch full records to include joined token transfers / mint accounts.
        let saved = storage.fullTransactions(hashes: hashes)
        transactionsSubject.send(saved)

        return (tokenAccounts, existingMintAddresses)
    }

    // MARK: - Notify

    /// Emits a batch of pending-transaction status updates through `transactionsSubject`.
    ///
    /// Called by `PendingTransactionSyncer` after updating pending transactions in storage.
    /// Mirrors Android `TransactionManager.notifyTransactionsUpdate()` (lines 111–113).
    func notifyTransactionsUpdate(_ transactions: [FullTransaction]) {
        transactionsSubject.send(transactions)
    }

    // MARK: - Read queries

    func transactions(incoming: Bool?, fromHash: String?, limit: Int?) -> [FullTransaction] {
        storage.transactions(incoming: incoming, fromHash: fromHash, limit: limit)
    }

    func solTransactions(incoming: Bool?, fromHash: String?, limit: Int?) -> [FullTransaction] {
        storage.solTransactions(incoming: incoming, fromHash: fromHash, limit: limit)
    }

    func splTransactions(mintAddress: String, incoming: Bool?, fromHash: String?, limit: Int?) -> [FullTransaction] {
        storage.splTransactions(mintAddress: mintAddress, incoming: incoming, fromHash: fromHash, limit: limit)
    }

    // MARK: - Send SOL

    /// Builds, signs, broadcasts, persists, and emits a pending SOL transfer.
    ///
    /// Steps mirror Android's `TransactionManager.sendSol()`:
    /// 1. Fetch latest blockhash.
    /// 2. Build ComputeBudget + SystemProgram.transfer instructions.
    /// 3. Serialize message → sign → build wire transaction → base64-encode → broadcast.
    /// 4. Persist as a pending `Transaction` and emit via `transactionsSubject`.
    ///
    /// - Parameters:
    ///   - toAddress: Base58-encoded recipient Solana address.
    ///   - amount: Amount in lamports to transfer.
    ///   - signer: The signer of the sender's wallet; its key must be the kit's address.
    /// - Returns: The pending `FullTransaction` that was persisted.
    /// - Throws: `SendError.invalidAddress` if either address is malformed,
    ///   or any lower-level RPC / serialization error.
    func sendSol(toAddress: String, amount: UInt64, signer: any ISigner) async throws -> FullTransaction {
        let senderPublicKey = try senderKey()
        try SignatureVerifier.require(signer, is: senderPublicKey)
        guard let recipientPublicKey = try? PublicKey(toAddress) else {
            throw SendError.invalidAddress(toAddress)
        }

        // 1. Fetch recent blockhash.
        let blockhashResponse = try await rpcApiProvider.getLatestBlockhash()

        // 2. Build instructions: priority fees + SOL transfer.
        let instructions: [TransactionInstruction] = priorityFeeInstructions() + [
            SystemProgram.transfer(from: senderPublicKey, to: recipientPublicKey, lamports: amount),
        ]

        // 3–6. Serialize, sign, build wire transaction, broadcast.
        let (base64Tx, txHash) = try await serializeSignAndSend(
            feePayer: senderPublicKey,
            instructions: instructions,
            recentBlockhash: blockhashResponse.blockhash,
            signer: signer
        )

        // 7. Construct a pending Transaction record.
        let transaction = Transaction(
            hash: txHash,
            timestamp: Int64(Date().timeIntervalSince1970),
            fee: "\(Kit.fee)",
            from: address,
            to: toAddress,
            amount: String(amount),
            pending: true,
            blockHash: blockhashResponse.blockhash,
            lastValidBlockHeight: blockhashResponse.lastValidBlockHeight,
            base64Encoded: base64Tx,
            retryCount: 0
        )

        // 8. Persist and emit.
        try? storage.save(transactions: [transaction])
        let fullTx = FullTransaction(transaction: transaction, tokenTransfers: [])
        transactionsSubject.send([fullTx])
        return fullTx
    }

    // MARK: - Send SPL

    /// Builds, signs, broadcasts, persists, and emits a pending SPL token transfer.
    ///
    /// Steps mirror Android's `TransactionManager.sendSpl()`:
    /// 1. Look up sender's existing token account from local storage.
    /// 2. Derive recipient's ATA address.
    /// 3. Check whether recipient's ATA exists on-chain.
    /// 4. Fetch latest blockhash.
    /// 5. Build ComputeBudget + (optional CreateIdempotent) + TokenProgram.transfer instructions.
    /// 6. Serialize message → sign → build wire transaction → base64-encode → broadcast.
    /// 7. Persist pending Transaction + TokenTransfer records and emit.
    ///
    /// - Parameters:
    ///   - mintAddress: The SPL token mint address.
    ///   - toAddress: Base58-encoded recipient wallet address.
    ///   - amount: Raw token amount (not UI-adjusted) to transfer.
    ///   - signer: The signer of the sender's wallet; its key must be the kit's address.
    /// - Returns: The pending `FullTransaction` that was persisted.
    /// - Throws: `SendError.tokenAccountNotFound` if the sender has no token account for the mint,
    ///   `SendError.sameSourceAndDestination` if sender and recipient ATAs are identical,
    ///   `SendError.invalidAddress` if the recipient address is malformed.
    func sendSpl(mintAddress: String, toAddress: String, amount: UInt64, signer: any ISigner) async throws -> FullTransaction {
        let senderPublicKey = try senderKey()
        try SignatureVerifier.require(signer, is: senderPublicKey)

        guard let recipientPublicKey = try? PublicKey(toAddress) else {
            throw SendError.invalidAddress(toAddress)
        }
        guard let mintPublicKey = try? PublicKey(mintAddress) else {
            throw SendError.invalidAddress(mintAddress)
        }

        // 1. Look up sender's existing token account from local storage.
        guard let senderFullTokenAccount = storage.fullTokenAccount(mintAddress: mintAddress) else {
            throw SendError.tokenAccountNotFound(mintAddress)
        }

        // 2. A mint is Token-2022 when its account is owned by the Token-2022 program. Resolved at
        //    send time (mirrors Android): a missing account reads as classic, an RPC failure fails
        //    the send.
        let mintInfos = try await rpcApiProvider.getMultipleAccounts(addresses: [mintAddress])
        let isToken2022 = mintInfos.first.flatMap { $0 }?.owner == PublicKey.token2022ProgramId.base58
        let tokenProgramId: PublicKey = isToken2022 ? .token2022ProgramId : .tokenProgramId

        // 3. Resolve source and destination token accounts. Token-2022 derives BOTH with the
        //    Token-2022 program id in the PDA seeds (as Android's Token2022Sender); classic keeps
        //    the stored sender account.
        let senderATA: PublicKey
        if isToken2022 {
            senderATA = try AssociatedTokenAccountProgram.associatedTokenAddress(
                wallet: senderPublicKey,
                mint: mintPublicKey,
                tokenProgramId: tokenProgramId
            )
        } else {
            senderATA = try PublicKey(senderFullTokenAccount.tokenAccount.address)
        }
        let recipientATA = try AssociatedTokenAccountProgram.associatedTokenAddress(
            wallet: recipientPublicKey,
            mint: mintPublicKey,
            tokenProgramId: tokenProgramId
        )

        // Guard: sender and recipient ATAs must differ.
        guard senderATA != recipientATA else {
            throw SendError.sameSourceAndDestination
        }

        // 4. Check whether recipient's ATA exists on-chain.
        let recipientATAAccounts = try await rpcApiProvider.getMultipleAccounts(addresses: [recipientATA.base58])
        // `getMultipleAccounts` returns `[BufferInfo?]`; a non-nil inner element means the account exists.
        let recipientATAExists = recipientATAAccounts.first.flatMap { $0 } != nil

        // 5. Fetch recent blockhash.
        let blockhashResponse = try await rpcApiProvider.getLatestBlockhash()

        // 6. Build instructions.
        var instructions: [TransactionInstruction] = priorityFeeInstructions()
        if !recipientATAExists {
            instructions.append(AssociatedTokenAccountProgram.createIdempotent(
                payer: senderPublicKey,
                associatedToken: recipientATA,
                owner: recipientPublicKey,
                mint: mintPublicKey,
                tokenProgramId: tokenProgramId
            ))
        }
        if isToken2022 {
            // Fee-bearing Token-2022 mints reject plain Transfer; TransferChecked carries the
            // mint + decimals the Token-2022 program requires.
            instructions.append(TokenProgram.transferChecked(
                source: senderATA,
                mint: mintPublicKey,
                destination: recipientATA,
                authority: senderPublicKey,
                amount: amount,
                decimals: UInt8(senderFullTokenAccount.tokenAccount.decimals),
                tokenProgramId: tokenProgramId
            ))
        } else {
            instructions.append(TokenProgram.transfer(
                source: senderATA,
                destination: recipientATA,
                authority: senderPublicKey,
                amount: amount
            ))
        }

        // 6. Serialize, sign, build wire transaction, broadcast.
        let (base64Tx, txHash) = try await serializeSignAndSend(
            feePayer: senderPublicKey,
            instructions: instructions,
            recentBlockhash: blockhashResponse.blockhash,
            signer: signer
        )

        // 7. Construct pending Transaction + TokenTransfer records.
        let transaction = Transaction(
            hash: txHash,
            timestamp: Int64(Date().timeIntervalSince1970),
            fee: "\(Kit.fee)",
            from: address,
            to: toAddress,
            pending: true,
            blockHash: blockhashResponse.blockhash,
            lastValidBlockHeight: blockhashResponse.lastValidBlockHeight,
            base64Encoded: base64Tx,
            retryCount: 0,
            // Known exactly here (unlike synced rows, which infer it from invoked programs).
            createdTokenAccount: !recipientATAExists
        )
        let tokenTransfer = TokenTransfer(
            transactionHash: txHash,
            mintAddress: mintAddress,
            incoming: false,
            amount: String(amount)
        )

        // 8. Persist transaction and token transfer, then emit.
        try? storage.save(transactions: [transaction])
        try? storage.save(tokenTransfers: [tokenTransfer])

        // Assemble FullTokenTransfer for emission (use stored MintAccount if available).
        let mintAccount = storage.mintAccount(address: mintAddress)
            ?? MintAccount(address: mintAddress, decimals: senderFullTokenAccount.tokenAccount.decimals)
        let fullTokenTransfer = FullTokenTransfer(tokenTransfer: tokenTransfer, mintAccount: mintAccount)
        let fullTx = FullTransaction(transaction: transaction, tokenTransfers: [fullTokenTransfer])
        transactionsSubject.send([fullTx])
        return fullTx
    }

    // MARK: - Send Raw Transaction

    /// Deserializes, signs, broadcasts, persists, and emits an externally-built transaction.
    ///
    /// Designed for externally-constructed transactions (e.g. Jupiter swap transactions) that
    /// arrive as raw wire bytes with a placeholder (all-zero) fee-payer signature. The caller
    /// provides a `Signer` whose key material matches the fee payer embedded in the message.
    ///
    /// Steps mirror Android `SolanaKit.sendRawTransaction()` — EXCEPT steps 1b and 7, which are
    /// iOS-only for now (pre-signing blockhash refresh; Android still fetches post-broadcast and
    /// likely has the stale-blockhash bug this fixes — port it):
    /// 1. Deserialize raw bytes → `(signatures, message)`.
    ///    1b. Refresh `recentBlockhash` pre-signing (single-signer txs only) — quote-time
    ///        blockhashes expire in ~60-90s and would fail broadcast with "Blockhash not found".
    /// 2. Re-serialize message bytes (includes `0x80` prefix for V0, per `serialize(message:)`).
    /// 3. Sign message bytes with `signer`.
    /// 4. Replace the fee-payer signature slot (index 0) with the new signature.
    /// 5. Re-serialize the full transaction and base64-encode.
    /// 6. Broadcast via `sendTransaction`.
    /// 7. Resolve `lastValidBlockHeight` for pending-tx expiry tracking (see inline comment).
    /// 8. Estimate fee from ComputeBudget instructions.
    /// 9. Persist a pending `Transaction` record and emit via `transactionsSubject`.
    ///
    /// - Parameters:
    ///   - rawTransaction: Raw wire-format transaction bytes (NOT base64-encoded).
    ///   - signer: The signer of the fee payer; its key must be the first account key.
    /// - Returns: The pending `FullTransaction` that was broadcast and persisted.
    /// - Throws: Serialization errors or RPC errors on broadcast failure.
    func sendRawTransaction(rawTransaction: Data, signer: any ISigner) async throws -> FullTransaction {
        // 1. Deserialize.
        var (signatures, message) = try SolanaSerializer.deserialize(transactionData: rawTransaction)

        // The signature goes into slot 0, so the signer has to be the fee payer.
        guard let feePayer = message.accountKeys.first else {
            throw SolanaSerializer.SerializerError.invalidTransactionData("No account keys")
        }
        try SignatureVerifier.require(signer, is: feePayer)

        // 1b. Refresh the recent blockhash just before signing. Externally-built transactions
        //     routinely outlive their embedded blockhash (~60-90s) while the user reviews a
        //     confirmation screen — broadcasting then fails with "Blockhash not found".
        //     Replacing it is only safe while nobody else has signed (a co-signature covers the
        //     old bytes), so it is limited to single-signer transactions — and the RPC fetch is
        //     equally limited, keeping the co-signed path free of a pre-broadcast dependency
        //     (a transient getLatestBlockhash failure must not abort a send whose embedded
        //     blockhash is still valid). `refreshedBlockhash` is non-nil only when the message
        //     was actually rewritten.
        var refreshedBlockhash: RpcBlockhashResponse? = nil
        if signatures.count <= 1 {
            let response = try await rpcApiProvider.getLatestBlockhash()
            if let fresh = try? Base58.decode(response.blockhash), fresh.count == 32 {
                message.recentBlockhash = fresh
                refreshedBlockhash = response
            }
        }

        // 2. Re-serialize the message bytes — this is the data that must be signed.
        //    For V0 messages `serialize(message:)` prepends 0x80, matching the wire format.
        let messageBytes = SolanaSerializer.serialize(message: message)

        // 3. Sign with the fee payer's key and verify the result before it is used.
        let signature = try await SignatureVerifier.signature(message: messageBytes, signer: signer, publicKey: feePayer)

        // 4. Replace the fee-payer signature slot (always index 0).
        if signatures.isEmpty {
            signatures = [signature]
        } else {
            signatures[0] = signature
        }

        // 5. Re-serialize the full signed transaction.
        let txData = try SolanaSerializer.serialize(signatures: signatures, message: message)
        let base64Tx = txData.base64EncodedString()

        // 6. Broadcast. A signer may return a signature after the caller cancelled the send,
        //    so cancellation is checked here, after signing and before anything is submitted.
        try Task.checkCancellation()
        let txHash = try await rpcApiProvider.sendTransaction(serializedBase64: base64Tx)

        // 7. lastValidBlockHeight for pending-expiry tracking. When step 1b rewrote the message,
        //    the reused response describes the blockhash actually embedded. Otherwise (co-signed
        //    tx, or a malformed RPC blockhash) fetch now, post-broadcast, as before 1.0.3 — the
        //    height is then an UPPER BOUND for the older embedded blockhash, so expiry detection
        //    can lag but never fires early.
        let blockhashResponse: RpcBlockhashResponse
        if let refreshedBlockhash {
            blockhashResponse = refreshedBlockhash
        } else {
            blockhashResponse = try await rpcApiProvider.getLatestBlockhash()
        }

        // 8. Estimate fee from ComputeBudget instructions.
        let feeSol = ComputeBudgetProgram.calculateFee(from: message, baseFeeLamports: Kit.baseFeeLamports)

        // 9. Construct pending Transaction record. blockHash comes from the (possibly refreshed)
        //    message itself — always the broadcast bytes. programIds: the program invoked by each
        //    compiled instruction (program ids are always static account keys), filtered to the
        //    recognized set — lets clients render e.g. a Jupiter interaction as a swap while it
        //    is still pending. Same instruction-based derivation as TransactionSyncer's.
        let invokedPrograms = message.instructions.compactMap { ix -> String? in
            let index = Int(ix.programIdIndex)
            return index < message.accountKeys.count ? message.accountKeys[index].base58 : nil
        }
        let blockHashString = Base58.encode(message.recentBlockhash)
        let transaction = Transaction(
            hash: txHash,
            timestamp: Int64(Date().timeIntervalSince1970),
            fee: "\(feeSol)",
            from: address,
            to: nil,
            amount: nil,
            pending: true,
            blockHash: blockHashString,
            lastValidBlockHeight: blockhashResponse.lastValidBlockHeight,
            base64Encoded: base64Tx,
            retryCount: 0,
            programIds: KnownPrograms.recognized(in: invokedPrograms),
            createdTokenAccount: KnownPrograms.createsTokenAccount(in: invokedPrograms)
        )

        // 10. Persist and emit.
        try? storage.save(transactions: [transaction])
        let fullTx = FullTransaction(transaction: transaction, tokenTransfers: [])
        transactionsSubject.send([fullTx])

        // 11. Return.
        return fullTx
    }

    // MARK: - Private helpers

    /// Returns the two ComputeBudget priority fee instructions used in every send transaction.
    ///
    /// Hardcoded values match Android's `TransactionManager.priorityFeeInstructions()`:
    /// - 300,000 compute unit limit
    /// - 500,000 micro-lamports per compute unit
    private func priorityFeeInstructions() -> [TransactionInstruction] {
        [
            ComputeBudgetProgram.setComputeUnitLimit(units: 300_000),
            ComputeBudgetProgram.setComputeUnitPrice(microLamports: 500_000),
        ]
    }

    /// Parses the sender's stored address into a `PublicKey`.
    private func senderKey() throws -> PublicKey {
        guard let key = try? PublicKey(address) else {
            throw SendError.invalidAddress(address)
        }
        return key
    }

    /// Serializes the compiled message, signs it, builds the full wire transaction,
    /// base64-encodes it, and broadcasts it via RPC.
    ///
    /// - Returns: A tuple of `(base64EncodedTransaction, txSignature)`.
    private func serializeSignAndSend(
        feePayer: PublicKey,
        instructions: [TransactionInstruction],
        recentBlockhash: String,
        signer: any ISigner
    ) async throws -> (base64Tx: String, txHash: String) {
        let messageBytes = try SolanaSerializer.serializeMessage(
            feePayer: feePayer,
            instructions: instructions,
            recentBlockhash: recentBlockhash
        )
        let signature = try await SignatureVerifier.signature(message: messageBytes, signer: signer, publicKey: feePayer)
        let txData = try SolanaSerializer.buildTransaction(
            feePayer: feePayer,
            instructions: instructions,
            recentBlockhash: recentBlockhash,
            signatures: [signature]
        )
        let base64Tx = txData.base64EncodedString()

        // A signer may return a signature after the caller cancelled the send.
        try Task.checkCancellation()
        let txHash = try await rpcApiProvider.sendTransaction(serializedBase64: base64Tx)
        return (base64Tx, txHash)
    }
}
