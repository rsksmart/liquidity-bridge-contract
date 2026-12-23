// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {BtcTransactionReader} from "../libraries/BtcTransactionReader.sol";

/// @title Commit-first peg-in interface
/// @notice The claim and settlement surface of the commit-first peg-in redesign: the user's
/// BTC deposit is the only commitment, and liquidity providers compete to serve it by
/// fronting RBTC (requestPegIn) and later settling against the bridge (resolvePegIn).
/// PegInContract implements this surface next to the untouched quote flow.
interface IPegInCommitFirst {
    /// @notice Claim record written by requestPegIn for later settlement
    /// @param claimer The account that fronted the RBTC; address(0) while nobody has claimed the
    /// peg-in. After a peg-in nobody claimed is resolved, it is the resolver, with requestBlock 0
    /// @param success Whether the RBTC payment to the user succeeded
    /// @param frontedAmount The net amount delivered to the user; 0 when the payment failed
    /// @param feeAtClaim The service fee snapshot at claim time
    /// @param gasFeeAtClaim The gas fee snapshot at claim time
    /// @param requestBlock The RSK block number of the claim; 0 when no LP claimed the peg-in
    struct PegInClaim {
        address claimer;
        bool success;
        uint256 frontedAmount;
        uint256 feeAtClaim;
        uint256 gasFeeAtClaim;
        uint256 requestBlock;
    }

    /// @notice Emitted when a peg-in is claimed; the payment to the user, made in the same
    /// transaction, may fail
    /// @param pegInId The id under which the claim was recorded
    /// @param claimer The account that fronted the RBTC and holds the claim
    /// @param rskAddr The RSK destination address of the peg-in
    /// @param amount The gross peg-in amount, in wei — the deposit output's satoshi value
    /// scaled by 10**10, never a caller-supplied figure
    /// @param netToUser The amount sent to destination, in wei: min(amount, maxAmount) - callFee -
    /// gasFee; delivered only when callSuccess is true. For a deposit above
    /// maxAmount, settlement pays rskAddr the part above maxAmount
    /// @param callSuccess Whether the destination accepted the RBTC, or the contract call
    /// succeeded. On false the fronted amount stays in the claimer's balance
    /// @param destination The address that received netToUser: rskAddr, or the contract named by
    /// the deposit's OP_RETURN
    /// @param gasFee The fee for the LP's gas, in wei: the gas of requestPegIn, plus the requested
    /// gas and the 2,300-gas stipend, times tx.gasprice capped at maxGasPriceAboveBaseFee above
    /// block.basefee. The requested gas is maxGasLimit for a contract call, and 2,300 for a
    /// payment to rskAddr
    event PegInRequested(
        bytes32 indexed pegInId,
        address indexed claimer,
        address indexed rskAddr,
        uint256 amount,
        uint256 netToUser,
        bool callSuccess,
        address destination,
        uint256 gasFee
    );

    /// @notice Emitted when a peg-in is settled against the bridge and the released funds
    /// are distributed
    /// @dev The closing event of the peg-in lifecycle (PegInRequested opens it) and the
    /// durable record of settlement distribution: the registry zeroes its registrant slot
    /// after the first-peg-in payout, so the fee payment survives only here.
    /// @param pegInId The id of the settled peg-in
    /// @param claimer The claimer repaid from the claim record; address(0) when no LP claimed
    /// @param registrant The registrant paid the registration fee; address(0) when no fee
    /// was paid (already paid on an earlier peg-in)
    /// @param released The amount the bridge released to the contract, in wei
    /// @param claimerPayout The claimer's payout, in wei: the fronted advance + callFee + gasFee
    /// - registrantFee, capped at released, + any remainder for the user that was dust
    /// @param registrantFee The registrant fee paid, in wei; 0 when none was paid
    /// @param userPayout The amount sent to the destination address, in wei: released above
    /// what the claimer and the registrant are owed, or the whole release when no LP claimed;
    /// 0 when that amount was dust or the send failed
    event PegInResolved(
        bytes32 indexed pegInId,
        address indexed claimer,
        address indexed registrant,
        uint256 released,
        uint256 claimerPayout,
        uint256 registrantFee,
        uint256 userPayout
    );

    /// @notice Emitted when settlement tries to send the user the part of the release above
    /// what the claimer and the registrant are owed, or the whole release when no LP claimed
    /// @dev On failure the amount is credited to rskAddr's balance, and rskAddr can withdraw it
    /// @param pegInId The id of the settled peg-in
    /// @param rskAddr The destination address the remainder was sent to
    /// @param amount The remainder, or the whole release when no LP claimed, in wei
    /// @param success Whether the destination address accepted the transfer
    // amount and success are values, not search keys, and indexing them would change the log layout.
    // solhint-disable-next-line gas-indexed-events
    event UserRemainderRefunded(
        bytes32 indexed pegInId,
        address indexed rskAddr,
        uint256 amount,
        bool success
    );

    /// @notice Emitted when the bridge rejects the deposit over its locking cap and refunds the BTC
    /// @dev The peg-in is settled and no RBTC is distributed. -100 means the bridge refunded the
    /// user refund address, -200 the liquidity provider address. Both are the zero placeholders in
    /// PegInDerivation, so the refunded BTC is burned. With the current cap of 21,000,000 BTC this
    /// cannot happen; see docs/PEGIN_LOCKING_CAP_REFUND.md
    /// @param pegInId The id of the settled peg-in
    /// @param errorCode The error code returned by the bridge
    event BridgeCapExceeded(bytes32 indexed pegInId, int256 indexed errorCode);

    /// @notice Emitted when a peg-in that no LP claimed is settled
    /// @dev Records the caller, which PegInResolved does not report as a claimer because the
    /// caller is repaid nothing
    /// @param pegInId The id of the settled peg-in
    /// @param rskAddr The destination address the release was sent to
    /// @param caller The account that called resolvePegIn
    /// @param released The amount the bridge released to the contract, in wei
    event UnclaimedPegInSettled(
        bytes32 indexed pegInId,
        address indexed rskAddr,
        address indexed caller,
        uint256 released
    );

    /// @notice Emitted when the global slash of the peg-in LPs was attempted on an unclaimed peg-in
    /// and reverted
    /// @dev The revert is caught so the user is still paid. Not emitted when the slash rules skip the
    /// slash; those settles show UnclaimedPegInSettled with no PegInGlobalSlashShare events.
    /// @param pegInId The id of the settled peg-in
    event GlobalSlashSkipped(bytes32 indexed pegInId);

    /// @notice Reverts requestPegIn when the peg-in already has a claimer, and resolvePegIn
    /// when the peg-in is already settled
    /// @dev First check in requestPegIn, so the loser of a claim race burns minimal gas. The
    /// deposit txid is hashed out of the raw transaction before it, because the id is keyed on
    /// that txid; nothing else runs ahead of it. A settle without a claim stores its caller as
    /// the claimer, so this check also stops an LP from fronting RBTC that settlement can no
    /// longer repay.
    /// @param pegInId The id of the already-claimed or already-settled peg-in
    error PegInAlreadyProcessed(bytes32 pegInId);

    /// @notice Reverts resolvePegIn when no claim record exists for the peg-in
    /// @param pegInId The id of the unclaimed peg-in
    error PegInNotClaimed(bytes32 pegInId);

    /// @notice Reverts requestPegIn when the destination address has no registration record
    /// @param rskAddr The unregistered RSK destination address
    error AddressNotRegistered(address rskAddr);

    /// @notice Reverts requestPegIn when the presented transaction has no output paying the
    /// deposit address derived from the destination address
    /// @dev The check that makes the peg-in amount a value read off the deposit instead of one
    /// declared by the caller.
    /// Without it any confirmed txid pairs with any registered destination, so a dust claim
    /// locks the real depositor out under PegInAlreadyProcessed. Same rule the registry
    /// enforces at registration, through the same shared helper.
    /// @param rskAddr The destination address whose derived deposit output was not found
    /// @param btcTxHash The hash of the presented transaction
    error DepositOutputNotFound(address rskAddr, bytes32 btcTxHash);

    /// @notice Reverts requestPegIn when the bridge would refuse to register the deposit, which
    /// would leave the BTC locked and the provider's fronted RBTC unrecovered
    /// @dev Checked before the Flyover minimum, which may be configured lower. The bridge checks
    /// every output paying the deposit address, so this reports the smallest one.
    error DepositBelowBridgeMinimum(uint256 smallestOutputSats, uint256 bridgeMinSats);

    /// @notice Reverts requestPegIn when the deposit amount is below the configured minimum
    /// @param amount The peg-in amount read from the deposit, in wei
    /// @param minAmount The configured Flyover minimum, in wei
    error PegInBelowMinimum(uint256 amount, uint256 minAmount);

    /// @notice Reverts requestPegIn when the deposit lacks the confirmations the
    /// configuration requires for its amount
    /// @dev The amount driving the tier lookup is the one read off the deposit output, so
    /// understating a large deposit to buy the low tier is not expressible.
    /// @param have The confirmations the bridge reports, 0 or more
    /// @param required The confirmations the active configuration requires
    error InsufficientConfirmations(uint256 have, uint256 required);

    /// @notice Reverts requestPegIn when the bridge rejects the deposit proof
    /// @dev Same signature, and so the same selector, as IPegOut and IPegInAddressRegistry.
    /// Bridge codes: -1 block hash not in the bridge's block store, -2 block not in the best chain,
    /// -3 the bridge failed to read the block at its height, -4 block too old, -5 invalid merkle
    /// branch. The same proof can succeed on a retry for -1, after the bridge receives the block
    /// header, and for -2, after a reorg puts the block back in the best chain. The bridge code gives
    /// no retry guarantee for -3. -4 is final for the deposit, and -5 needs a correct proof
    /// @param errorCode The negative code returned by getBtcTransactionConfirmations
    error UnableToGetConfirmations(int256 errorCode);

    /// @notice Reverts requestPegIn when the deposit's first OP_RETURN output is not a valid
    /// Flyover contract call
    /// @dev Any first OP_RETURN counts as a Flyover OP_RETURN, so one from another protocol also
    /// reverts. LPs cannot claim such a deposit, so its unclaimed settlement does not slash them.
    /// See docs/PEGIN_OP_RETURN.md.
    /// @param fault The first check the OP_RETURN fails
    error InvalidOpReturn(BtcTransactionReader.OpReturnFault fault);

    /// @notice Reverts requestPegIn when the OP_RETURN's maxGasLimit is 0 or above the configured
    /// maxCallGas
    /// @dev 0 is rejected so the LP never chooses the gas the user pays for. The maximum keeps a
    /// deposit that no LP can claim from being slashable. Like InvalidOpReturn, such a deposit
    /// settles unclaimed without a slash.
    /// @param maxGasLimit The gas the OP_RETURN requests for the call
    /// @param maxCallGas The configured maximum
    error CallGasOutOfRange(uint256 maxGasLimit, uint256 maxCallGas);

    /// @notice Reverts requestPegIn when too little gas is left to forward maxGasLimit to the
    /// contract call
    /// @dev Without this check an LP could send just enough gas to start the call but not to
    /// finish it, so the call fails and the LP still collects its fees. The LP can retry with
    /// more gas.
    /// @param gasLeft The gas left before the call
    /// @param required The gas the call needs: maxGasLimit plus the cost of the CALL itself
    error InsufficientCallGas(uint256 gasLeft, uint256 required);

    /// @notice Reverts requestPegIn when gasFee is more than the amount left after callFee
    /// @dev The LP can retry with a lower gas price.
    /// @param gasFee As in {PegInRequested}, in wei
    /// @param remainingAmount min(amount, maxAmount) - callFee, in wei
    error GasFeeTooHigh(uint256 gasFee, uint256 remainingAmount);

    /// @notice Reverts requestPegIn when msg.value is not the required fronting
    /// @param expected The required msg.value, in wei
    /// @param actual The msg.value sent, in wei
    error IncorrectFronting(uint256 expected, uint256 actual);

    /// @notice Reverts resolvePegIn when the bridge cannot validate the deposit proof: too few
    /// confirmations, an invalid height, or a partial merkle tree that does not match the block.
    /// The peg-in stays unsettled, so it can be resolved again later
    error BridgeValidationFailed();

    /// @notice Reverts resolvePegIn when the bridge returns an error code that is not handled
    /// @param errorCode The error code returned by the bridge
    error UnexpectedBridgeError(int256 errorCode);

    /// @notice Claims a confirmed BTC deposit by fronting the net amount in RBTC, which is
    /// sent to the destination address in the same transaction
    /// @dev Takes the raw deposit transaction, not an amount and not a txid. The gross amount
    /// is READ from the output paying the address derived for rskAddr, and the txid is hashed
    /// from the same bytes, so the SPV proof, the peg-in id and the amount provably describe
    /// one transaction. Nothing about the deposit's value is caller-supplied.
    ///
    /// Payable: msg.value must equal min(amount, maxAmount) - callFee - gasFee, where callFee
    /// is on the capped amount and gasFee is as in {PegInRequested}. A simulation of the call
    /// with a wrong msg.value reverts with {IncorrectFronting}, which gives the exact value. When
    /// tx.gasprice is above the cap, gasFee depends on the block.basefee of the block that
    /// includes the transaction. maxAmount limits what one provider advances per peg-in.
    ///
    /// Settlement distributes any bridge release above the fronted amount + callFee + gasFee.
    /// A remainder greater than dustThreshold is sent to rskAddr with a 2,300-gas call;
    /// if the send fails, it is credited to rskAddr's balance, and only rskAddr can withdraw it.
    /// A remainder at or below dustThreshold is credited to the claimer instead.
    /// Contract destinations must accept the send or be able to call withdraw.
    ///
    /// The claim record stores the claimer, the fronted amount, callFee and gasFee at claim
    /// time, because the configuration can change before settlement pays the claimer back
    /// (~17 hours later).
    ///
    /// A destination that refuses the RBTC does not revert the claim: otherwise a destination
    /// that always refuses would leave the deposit unclaimable and locked in the bridge. The
    /// claim is stored with success = false and a fronted amount of 0, and msg.value is
    /// credited to the claimer's balance. The payment forwards 2300 gas, plus the 2300-gas stipend
    /// when it sends value, and copies no return data. A destination that needs more gas is
    /// treated as one that refuses.
    /// @param rskAddr The RSK destination address of the peg-in
    /// @param btcTxSerialized The witness-stripped raw BTC deposit transaction
    /// @param btcBlockHash The hash of the Bitcoin block containing the deposit
    /// @param merkleBranchPath The path bitmap of the merkle branch proving inclusion
    /// @param merkleBranchHashes The hashes of the merkle branch proving inclusion
    /// @return pegInId The id under which the claim was recorded:
    /// keccak256(rskAddr ++ btcTxHash), with btcTxHash hashed from btcTxSerialized — the same
    /// id resolvePegIn re-derives at settlement
    function requestPegIn(
        address rskAddr,
        bytes calldata btcTxSerialized,
        bytes32 btcBlockHash,
        uint256 merkleBranchPath,
        bytes32[] calldata merkleBranchHashes
    ) external payable returns (bytes32 pegInId);

    /// @notice Settles a peg-in against the bridge once the deposit reaches the bridge's
    /// required depth, and distributes the released funds from the records written at
    /// request and registration time
    /// @dev Takes no registrant parameter: settlement reads the registrant from registry
    /// storage, never from a caller-supplied argument, so resolving someone else's peg-in
    /// redirects nothing. The contract passes the stored payment result as
    /// shouldTransferToContract; the bridge pays the contract and the contract distributes
    /// from storage.
    ///
    /// When no LP claimed, the whole release goes to rskAddr with no fee, and the caller is
    /// stored as the claimer. Before the payout, peg-in LPs past the grace window are slashed
    /// penaltyFee in proportion to their peg-in collateral, but only when the address is
    /// registered, an LP could claim the deposit, and claimWindow seconds plus any hard-pause time
    /// have passed since the later of two times: the deposit reached its confirmation tier, and
    /// the address was registered. A failed slash never blocks the payout.
    /// @param rskAddr The RSK destination address of the peg-in
    /// @param btcRawTransaction The raw witness-stripped deposit transaction
    /// @param partialMerkleTree The partial merkle tree proving the deposit's inclusion
    /// @param height The Bitcoin block height of the deposit
    /// @return registerResult The released amount, or -100/-200 when the bridge refunded the
    /// BTC over its locking cap; the peg-in is then settled with no payout. Other non-positive
    /// results revert
    function resolvePegIn(
        address rskAddr,
        bytes calldata btcRawTransaction,
        bytes calldata partialMerkleTree,
        uint256 height
    ) external returns (int256 registerResult);

    /// @dev In satoshis, unlike the wei amounts in the Flyover configuration.
    function getBridgeMinDepositSats() external view returns (uint256 bridgeMinDepositSats);

    /// @notice Returns the claim record kept for a peg-in
    /// @param pegInId keccak256 of the RSK destination address packed with the BTC deposit txid
    /// @return claim The claim record; every field is zero when the peg-in has no record
    function getPegInClaim(bytes32 pegInId) external view returns (PegInClaim memory claim);
}
