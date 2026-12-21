// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Flyover} from "../libraries/Flyover.sol";
import {Quotes} from "../libraries/Quotes.sol";
import {IPausable} from "./IPausable.sol";

event CollateralManagementSet(address indexed oldAddress, address indexed newAddress);

/// @title Collateral Management interface
/// @notice This interface is used to expose the required functions to
/// provide the Flyover collateral management service.
/// This involves, slashing, resigning and registering processes.
interface ICollateralManagement is IPausable {

    /// @notice Emitted when the collateral is withdrawn
    /// @param caller The liquidity provider whose collateral was withdrawn (msg.sender)
    /// @param recipient The address that received the withdrawn collateral
    /// @param amount The amount of collateral withdrawn
    event WithdrawCollateral(address indexed caller, address indexed recipient, uint256 indexed amount);

    /// @notice Emitted when the liquidity provider resigns
    /// @param addr The address of the liquidity provider
    event Resigned(address indexed addr);

    /// @notice Emitted when a resigned liquidity provider with no collateral left withdraws after the resign
    /// delay, which clears the resignation without moving funds
    /// @dev A withdrawal that moves collateral also clears the resignation, and emits {WithdrawCollateral} instead.
    /// @param addr The address of the liquidity provider
    event ResignationCleared(address indexed addr);

    /// @notice Emitted when the rewards are withdrawn by a punisher
    /// @param caller The punisher whose rewards were withdrawn (msg.sender)
    /// @param recipient The address that received the withdrawn rewards
    /// @param amount The amount of rewards withdrawn
    event RewardsWithdrawn(address indexed caller, address indexed recipient, uint256 indexed amount);

    /// @notice Emitted when the peg in collateral is added
    /// @param addr The address of the liquidity provider
    /// @param amount The amount of peg in collateral added
    event PegInCollateralAdded(address indexed addr, uint256 indexed amount);

    /// @notice Emitted when the peg out collateral is added
    /// @param addr The address of the liquidity provider
    /// @param amount The amount of peg out collateral added
    event PegOutCollateralAdded(address indexed addr, uint256 indexed amount);

    /// @notice Emitted when a liquidity provider is penalized by not behaving as expected
    /// @param liquidityProvider The address of the liquidity provider
    /// @param punisher The address of the punisher
    /// @param quoteHash The hash of the quote
    /// @param collateralType The type of collateral
    /// @param penalty The penalty amount for the liquidity provider
    /// @param reward The reward amount for the punisher
    event Penalized(
        address indexed liquidityProvider,
        address indexed punisher,
        bytes32 indexed quoteHash,
        Flyover.ProviderType collateralType,
        uint256 penalty,
        uint256 reward
    );

    /// @notice Emitted for each eligible LP whose peg-out collateral was reduced by a global slash
    /// @param liquidityProvider The LP that was slashed
    /// @param amount The peg-out collateral taken from this LP
    event GlobalSlashShare(address indexed liquidityProvider, uint256 indexed amount);

    /// @notice Emitted for each eligible LP whose peg-in collateral was reduced by a global slash
    /// @param liquidityProvider The LP that was slashed
    /// @param amount The peg-in collateral taken from this LP
    event PegInGlobalSlashShare(address indexed liquidityProvider, uint256 indexed amount);

    /// @notice Emitted once, when the backfill block is recorded
    /// @dev LPs with collateral but no recorded registration block report this block, for both peg-in and
    /// peg-out. Emitted even when no such LP exists.
    /// @param backfillBlock The recorded backfill block
    // backfillBlock is a value, not a search key.
    // solhint-disable-next-line gas-indexed-events
    event RegistrationBlocksBackfilled(uint256 backfillBlock);

    /// @notice Emitted when a liquidity provider has already resigned
    /// @param from The address of the liquidity provider
    error AlreadyResigned(address from);

    /// @notice Emitted when a liquidity provider has not resigned yet
    /// @param from The address of the liquidity provider
    error NotResigned(address from);

    /// @notice Emitted when a liquidity provider has not resigned yet
    /// @param from The address of the liquidity provider
    /// @param resignationBlockNum The block number at which the liquidity provider resigned
    /// @param resignDelayInBlocks The delay in blocks before a liquidity provider can withdraw their collateral
    error ResignationDelayNotMet(address from, uint resignationBlockNum, uint resignDelayInBlocks);

    /// @notice Emitted when a liquidity provider tries to withdraw collateral but the withdrawal fails
    /// @param from The address of the liquidity provider
    /// @param amount The amount of collateral that was attempted to be withdrawn
    error WithdrawalFailed(address from, uint amount);

    /// @notice Emitted when a liquidity provider tries to withdraw collateral but has nothing to withdraw
    /// @param from The address of the liquidity provider
    error NothingToWithdraw(address from);

    /// @notice Emitted when reward percentage exceeds the allowed maximum
    /// @param maxRewardPercentage The maximum allowed reward percentage (basis points)
    /// @param passedRewardPercentage The provided reward percentage (basis points)
    error InvalidRewardPercentage(uint256 maxRewardPercentage, uint256 passedRewardPercentage);

    /// @notice Emitted when the minimum collateral is lower than the minimum allowed
    /// @param minCollateral The minimum collateral that was invalid
    error MinCollateralTooLow(uint256 minCollateral);

    /// @notice Raised when {globalSlash} is called with a zero aggregate amount
    error GlobalSlashZeroAmount();

    /// @notice Raised when a global slash finds no eligible LPs of the slashed side past the grace window
    error GlobalSlashNoEligibleProviders();

    /// @notice Adds peg in collateral to an account
    /// @param addr The address of the account
    /// @dev This function requires the COLLATERAL_ADDER role
    function addPegInCollateralTo(address addr) external payable;

    /// @notice Adds peg in collateral to the caller
    /// @dev This function can only be called by a liquidity provider. This means an
    /// account that has been registered by adding collateral with addPegInCollateralTo.
    /// This means the COLLATERAL_ADDER can't use this function unless they register themselves.
    function addPegInCollateral() external payable;

    /// @notice Slashes peg in collateral from a liquidity provider. The slashed amount
    /// is the penalty fee of the quote. Depending on the reward percentage, the punisher
    /// will receive a reward. The rest of the penalty fee remains in the contract.
    /// The punisher's reward is calculated using integer division (rounded down), and any
    /// remainder from this calculation stays in the protocol as additional penalties.
    /// @param punisher The address of the punisher
    /// @param quote The quote of the peg in collateral
    /// @param quoteHash The hash of the quote
    /// @dev This function requires the COLLATERAL_SLASHER role
    function slashPegInCollateral(
        address punisher,
        Quotes.PegInQuote calldata quote,
        bytes32 quoteHash
    ) external;

    /// @notice Adds peg out collateral to an account
    /// @param addr The address of the account
    /// @dev This function requires the COLLATERAL_ADDER role
    function addPegOutCollateralTo(address addr) external payable;

    /// @notice Adds peg out collateral to the caller
    /// @dev This function can only be called by a liquidity provider. This means an
    /// account that has been registered by adding collateral with addPegOutCollateralTo.
    /// This means the COLLATERAL_ADDER can't use this function unless they register themselves.
    function addPegOutCollateral() external payable;

    /// @notice Slashes peg out collateral from a liquidity provider. The slashed amount
    /// is the penalty fee of the quote. Depending on the reward percentage, the punisher
    /// will receive a reward. The reward is calculated using integer division (rounded
    /// down), and any remainder from this calculation remains in the contract as part
    /// of the protocol penalties.
    /// @param punisher The address of the punisher
    /// @param quote The quote of the peg out collateral
    /// @param quoteHash The hash of the quote
    /// @dev This function requires the COLLATERAL_SLASHER role
    function slashPegOutCollateral(
        address punisher,
        Quotes.PegOutQuote calldata quote,
        bytes32 quoteHash
    ) external;

    /// @notice Slashes `total` proportionally across listed peg-out LPs past the
    /// grace window.
    /// @dev Requires the COLLATERAL_SLASHER role. The provider set is
    /// {IFlyoverDiscovery-getProviders}: LPs with sufficient collateral, not resigned, and either
    /// active or deactivated (`status == false`) less than {getResignDelayInBlocks} blocks ago.
    /// Deactivating therefore does not escape a slash inside that window; after it the LP is skipped.
    /// Only PegOut / Both types are slashed. Peg-in
    /// collateral and peg-in-only LPs are untouched. LPs still inside the post-registration
    /// grace window are skipped. 100% of the taken amount is credited to protocol
    /// {getPenalties}; there is no punisher reward. Callers that must not block a user
    /// refund should wrap this in try/catch.
    /// @param total Aggregate penalty amount to distribute across eligible peg-out LPs
    function globalSlash(uint256 total) external;

    /// @notice Slashes `total` proportionally across listed peg-in LPs past the
    /// grace window.
    /// @dev Requires the COLLATERAL_SLASHER role. The provider set is
    /// {IFlyoverDiscovery-getProviders}, with the same listing rules as {globalSlash}.
    /// Only PegIn / Both types are slashed. Peg-out
    /// collateral and peg-out-only LPs are untouched. LPs still inside the grace window that
    /// starts at their peg-in registration are skipped. 100% of the taken amount is credited to
    /// protocol {getPenalties}; there is no punisher reward. Callers that must not block a user
    /// payment should wrap this in try/catch.
    /// @param total Aggregate penalty amount to distribute across eligible peg-in LPs
    function globalSlashPegIn(uint256 total) external;

    /// @notice Withdraws rewards from the contract. Sends to the caller. Use withdrawRewards(address payable to)
    /// to send to a different address (e.g. if the caller cannot receive ETH).
    function withdrawRewards() external;

    /// @notice Withdraws rewards from the contract to the given address. The caller must have
    /// accumulated rewards as a punisher. If the transfer fails, the call reverts and state is
    /// unchanged; the caller can retry with a different recipient (e.g. an EOA).
    /// @param to Must be non-zero; the address that will receive the withdrawn rewards.
    /// Reverts with Flyover.InvalidAddress(to) if to == address(0).
    function withdrawRewards(address payable to) external;

    /// @notice Withdraws collateral from the contract. Sends to the caller. Use withdrawCollateral(address payable to)
    /// to send to a different address (e.g. if the caller cannot receive ETH).
    function withdrawCollateral() external;

    /// @notice Withdraws collateral from the contract to the given address. Requires the caller
    /// to have resigned and the resignation delay to have passed. If the transfer fails, the call
    /// reverts and state is unchanged; the caller can retry with a different recipient.
    /// @param to Must be non-zero; the address that will receive the withdrawn collateral.
    /// Reverts with Flyover.InvalidAddress(to) if to == address(0).
    function withdrawCollateral(address payable to) external;

    /// @notice Resigns a liquidity provider
    function resign() external;

    /// @notice Gets the peg in collateral of an account
    /// @param addr The address of the account
    /// @return The amount of peg in collateral
    function getPegInCollateral(address addr) external view returns (uint256);

    /// @notice Gets the peg out collateral of an account
    /// @param addr The address of the account
    /// @return The amount of peg out collateral
    function getPegOutCollateral(address addr) external view returns (uint256);

    /// @notice Gets the block number at which a liquidity provider resigned
    function getResignationBlock(address addr) external view returns (uint256);

    /// @notice Gets the reward percentage from the penalty fee that the punisher will receive
    /// @return The reward percentage
    function getRewardPercentage() external view returns (uint256);

    /// @notice Gets the resignation delay in blocks
    /// @return The resignation delay in blocks
    function getResignDelayInBlocks() external view returns (uint256);

    /// @notice Gets the minimum collateral **per operation** required for a liquidity provider
    /// @return The minimum collateral required for a liquidity provider
    function getMinCollateral() external view returns (uint256);

    /// @notice Checks if an account is registered this means having added collateral to the
    /// contract and not having resigned
    /// @param providerType The type of provider
    /// @param addr The address of the account
    function isRegistered(Flyover.ProviderType providerType, address addr) external view returns (bool);

    /// @notice Checks if an account has sufficient collateral. This means having at least the minimum collateral
    /// for that operation and not having resigned.
    /// @param providerType The type of provider
    /// @param addr The address of the account
    function isCollateralSufficient(Flyover.ProviderType providerType, address addr) external view returns (bool);

    /// @notice Gets the rewards of an account accumulated from the punishments
    /// @param addr The address of the account
    /// @return The rewards of the account
    function getRewards(address addr) external view returns (uint256);

    /// @notice Gets the total penalties stored in the contract from the penalized liquidity providers
    /// @return The penalties amount
    function getPenalties() external view returns (uint256);
}
