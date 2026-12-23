// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Quotes} from "../libraries/Quotes.sol";

/// @title Peg-out escrow interface (commit-first)
/// @notice Holds the user's RBTC commitment before an LP claims. Settlement after claim
/// stays on PegOutContract. LPs discover work via {PegOutRequested}; there is no off-chain
/// quote acceptance and no liquidity reservation before this deposit.
/// @dev This interface is frozen: any change to it is a cross-lane ABI event, not a side
/// effect of another task.
interface IPegOutEscrow {
    /// @notice Lifecycle of one escrowed peg-out. `NONE` is the storage default so unset
    /// ids are never confused with `REQUESTED`.
    enum EscrowedPegOutState {
        NONE,
        REQUESTED,
        CLAIMED,
        CANCELLED,
        FULFILLED,
        REFUNDED
    }

    /// @notice Emitted when a user escrows RBTC for a peg-out (the sole commitment)
    /// @dev Fee / deadline / confirmation snapshots live on the stored quote
    /// ({getPegOutQuote}); this event is the LPS discovery signal only.
    /// @param requestHash Stable request id = `hashPegOutQuote` of the incomplete quote
    /// (`lpRskAddress = 0`). Same encoding as PegOutContract / OP_RETURN. Distinct requests
    /// stay distinct via `nonce` on the quote.
    /// @param refundAddress Who may cancel and who receives refunds
    /// @param amount BTC-equivalent principal in wei after the fee split
    /// @param destinationScript Output script (scriptPubKey) of the user's BTC destination:
    /// P2PKH, P2SH, P2WPKH, P2WSH or P2TR
    event PegOutRequested(
        bytes32 indexed requestHash,
        address indexed refundAddress,
        uint256 indexed amount,
        bytes destinationScript
    );

    /// @notice Emitted when an LP claims a REQUESTED peg-out and funds move to PegOutContract
    /// @dev A claim is a hard commitment: there is no release / unclaim path.
    event PegOutClaimed(address indexed lpAddress, bytes32 indexed requestHash);

    /// @notice Emitted when the refund address cancels while still REQUESTED (no slash)
    event PegOutCancelled(bytes32 indexed requestHash);

    /// @notice Emitted when nobody claimed by the claim deadline and the user is refunded
    event PegOutRefundedOnNoClaim(bytes32 indexed requestHash, address indexed refundAddress, uint256 amount);

    /// @notice Emitted when {refundOnNoClaim} does not run global slash (user still refunded).
    /// @dev Emitted when Collateral Management is unset (no call) or when the slash attempt reverts.
    event GlobalSlashSkipped(bytes32 indexed requestHash);

    /// @notice Emitted when {claimPegOut} moves a peg-out from its request hash to the completed-quote hash
    /// @dev Later events of the peg-out and {getPegOutState} use `quoteHash`.
    /// @param requestHash Hash of the incomplete quote, as in {PegOutRequested}
    /// @param quoteHash Hash of the completed quote, with the claiming LP set
    event PegOutRekeyed(bytes32 indexed requestHash, bytes32 indexed quoteHash);

    /// @notice Emitted when PegOutContract settles a claimed peg-out through {onSettlement}
    /// @param quoteHash Completed-quote hash the peg-out is stored under since the claim
    /// @param finalState `FULFILLED` after the LP refund, `REFUNDED` after the user refund
    event PegOutSettled(bytes32 indexed quoteHash, EscrowedPegOutState finalState);

    /// @notice Emitted on every {revoke} call, also when `lp` is already revoked
    /// @param lp Liquidity provider whose `restrictedUntil` is now `type(uint256).max`
    event LpRevoked(address indexed lp);

    /// @notice Emitted on every {unrevoke} call, also when `lp` was not restricted
    /// @param lp Liquidity provider whose `restrictedUntil` is now `0`
    event LpUnrevoked(address indexed lp);

    /// @notice Emitted when a claimed peg-out settles as `REFUNDED` and the LP's claim-fail count goes up
    /// @dev Also emitted when `lp` is admin-revoked; `restrictedUntil` then stays `type(uint256).max`.
    /// @param lp Liquidity provider that failed the claim
    /// @param claimFailCount New claim-fail count of `lp`
    /// @param restrictedUntil New timestamp until which `lp` cannot claim
    // claimFailCount and restrictedUntil are values, not search keys.
    // solhint-disable-next-line gas-indexed-events
    event LpClaimFailed(address indexed lp, uint256 claimFailCount, uint256 restrictedUntil);

    error InvalidDestination();
    error NotServiceable(uint256 amount, uint256 minAmount, uint256 maxAmount);
    error InvalidState(bytes32 requestHash, EscrowedPegOutState expected, EscrowedPegOutState actual);
    error ClaimWindowClosed(uint256 depositDateLimit);
    error ClaimWindowOpen(uint256 depositDateLimit);
    error PegOutContractNotSet();
    error CollateralManagementNotSet();
    error OnlyPegOutContract(address caller);
    error LpRestricted(address lp, uint256 restrictedUntil);

    /// @notice User commits RBTC. Splits `msg.value` into `amount` + `callFee` + `gasFee` from
    /// FlyoverConfigurations, stores a quote-shaped record, emits {PegOutRequested}.
    /// @dev **Amount / fee split:** `requestPegOut` takes no explicit `amount`. For active
    /// config `fixedFee`, `percentageFee` (basis points over `FEE_PERCENTAGE_DENOMINATOR` =
    /// 10_000), and `maxMinerFee` snapshotted into `quote.gasFee`:
    /// `amount = ((msg.value - fixedFee - gasFee) * DEN) / (DEN + percentageFee)`;
    /// then `amount -= amount % SAT_TO_WEI` (satoshi floor);
    /// `callFee = calculatePegOutFee(amount)` (same satoshi-floor fee as configs);
    /// `gasFee = maxMinerFee` (TODO: confirm this snapshot vs other fee-economics options later).
    /// **Overpayment rule:** `required = amount + callFee + gasFee`. If
    /// `msg.value - required` is at least the wired PegOutContract `dustThreshold`,
    /// the excess is refunded to the refund address (legacy `depositPegOut` dust-change
    /// semantics). Otherwise the residual is absorbed into `callFee` so escrow balance
    /// stays attributed. `msg.value` must exceed `fixedFee + gasFee` and the derived
    /// `amount` must lie in `[minAmount, maxAmount]` or the call reverts.
    /// @param destinationScript Output script (scriptPubKey) of the user's BTC destination:
    /// P2PKH, P2SH, P2WPKH, P2WSH or P2TR
    /// @param refundAddress Who may cancel and who receives refunds; must be non-zero
    /// @return requestHash `hashPegOutQuote` of the incomplete quote (`lpRskAddress = 0`)
    function requestPegOut(
        bytes calldata destinationScript,
        address refundAddress
    ) external payable returns (bytes32 requestHash);

    /// @notice User cancels while still REQUESTED. Only `rskRefundAddress` on the quote.
    /// @dev Full refund, no slash.
    function cancelPegOut(bytes32 requestHash) external;

    /// @notice Registered LP claims the peg-out and moves funds into PegOutContract.
    /// @dev Hard commitment: no release/unclaim path. Caller must pass EIP-712 over the
    /// reconstructed quote with `lpRskAddress = msg.sender`. Forwards to
    /// {IPegOut.depositPegOut} with the completed quote.
    function claimPegOut(bytes32 requestHash, bytes calldata signature) external;

    /// @notice Permissionless refund after `depositDateLimit` if nobody claimed.
    /// @dev Attempts global slash; user refund must not depend on slash success.
    function refundOnNoClaim(bytes32 requestHash) external;

    /// @notice Called by PegOutContract when settlement finishes (`FULFILLED` or `REFUNDED`)
    /// @dev `quoteHash` is PegOut's storage key = `hashPegOutQuote` of the completed quote.
    /// After claim, escrow is rekeyed to that same hash, so no id translation is needed.
    /// Does not move funds; custody left at claim. On `REFUNDED`, increments the LP's `claimFailCount`
    /// and sets a timed freeze unless the LP is already admin-revoked (`restrictedUntil == type(uint256).max`).
    function onSettlement(bytes32 quoteHash, EscrowedPegOutState finalState) external;

    /// @notice Admin indefinite ban: `restrictedUntil = type(uint256).max`. Does not change fail count.
    function revoke(address lp) external;

    /// @notice Admin clear ban / timed freeze: `restrictedUntil = 0`. Does not change fail count.
    function unrevoke(address lp) external;

    /// @notice Current lifecycle state for `requestHash` (`NONE` if never requested)
    function getPegOutState(bytes32 requestHash) external view returns (EscrowedPegOutState);

    /// @notice Quote-shaped terms snapshotted at request (and `lpRskAddress` after claim)
    /// @dev Reverts if state is `NONE`. Fee/deadline/confirmation fields are the LPS and
    /// settlement source of truth alongside the lean {PegOutRequested} event.
    function getPegOutQuote(bytes32 requestHash) external view returns (Quotes.PegOutQuote memory);

    /// @notice Number of requests ever minted (monotone nonce high-water mark)
    /// @dev With {requestIdAt}, an LPS can rebuild the pending set after missed events.
    function totalRequests() external view returns (uint256);

    /// @notice `requestHash` minted for sequence `nonce` (1-based); zero if unused
    function requestIdAt(uint256 nonce) external view returns (bytes32);

    /// @notice Number of claim-fail bumps for `lp` (used as exponent `n` in freeze length)
    function claimFailCount(address lp) external view returns (uint256);

    /// @notice Timestamp until which `lp` cannot call {claimPegOut} (`0` ⇒ not frozen)
    function restrictedUntil(address lp) external view returns (uint256);
}
