// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {
    AccessControlDefaultAdminRulesUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/extensions/AccessControlDefaultAdminRulesUpgradeable.sol";
import {EIP712Upgradeable} from "@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {BtcUtils} from "@rsksmart/btc-transaction-solidity-helper/contracts/BtcUtils.sol";
import {EmergencyPause} from "./EmergencyPause/EmergencyPause.sol";
import {IBridge} from "./interfaces/IBridge.sol";
import {ICollateralManagement, CollateralManagementSet} from "./interfaces/ICollateralManagement.sol";
import {IFlyoverConfigurations} from "./interfaces/IFlyoverConfigurations.sol";
import {IPauseRegistry} from "./interfaces/IPauseRegistry.sol";
import {IPegIn} from "./interfaces/IPegIn.sol";
import {IPegInAddressRegistry} from "./interfaces/IPegInAddressRegistry.sol";
import {IPegInCommitFirst} from "./interfaces/IPegInCommitFirst.sol";
import {BtcTransactionReader} from "./libraries/BtcTransactionReader.sol";
import {Flyover} from "./libraries/Flyover.sol";
import {PegInDerivation} from "./libraries/PegInDerivation.sol";

/// @title PegIn
/// @notice This contract is used to handle the peg in of the Bitcoin network to the Rootstock network
/// @dev All non pure/view functions in this contract should be marked as nonReentrant
/// @author Rootstock Labs
// solhint-disable-next-line max-states-count
contract PegInContract is
    AccessControlDefaultAdminRulesUpgradeable,
    EmergencyPause,
    ReentrancyGuard,
    EIP712Upgradeable,
    IPegIn,
    IPegInCommitFirst
{
    /// @notice The first deposit rule a deposit fails, or Accepted
    /// @dev The deposit rules are shared by requestPegIn and the unclaimed-settlement slash
    enum DepositRuleResult {
        Accepted,
        OutputNotFound,
        OutputBelowBridgeMinimum,
        AmountBelowMinimum,
        AmountBelowFee,
        InvalidOpReturn,
        CallGasOutOfRange
    }

    /// @notice This struct is used to store the information of a call on behalf of the user
    /// @param timestamp The timestamp of the call
    /// @param success Whether the call was successful or not
    struct Registry {
        uint256 timestamp;
        bool success;
    }

    /// @notice Claim record written by requestPegIn for later settlement
    /// @param claimer The account that fronted RBTC; address(0) means unset
    /// @param success Whether the RBTC payment to the user succeeded
    /// @param frontedAmount The net amount delivered to the user; 0 when the payment failed
    /// @param feeAtClaim The service fee snapshot at claim time
    /// @param gasFeeAtClaim The gas fee snapshot at claim time
    /// @param requestBlock The RSK block number of the claim
    struct PegInClaim {
        address claimer;
        bool success;
        uint256 frontedAmount;
        uint256 feeAtClaim;
        uint256 gasFeeAtClaim;
        uint256 requestBlock;
    }

    /// @notice Values read or computed while checking the deposit rules
    /// @param amount The first matching output, in wei
    /// @param cappedAmount min(amount, maxAmount)
    /// @param callFee The service fee on cappedAmount
    /// @param smallestOutputSats The smallest matching output, in satoshis
    /// @param opReturnFault Why the first OP_RETURN is invalid, when the result is InvalidOpReturn
    /// @param maxGasLimit The gas the OP_RETURN requests
    /// @param hasCall Whether the deposit carries a valid OP_RETURN contract call
    /// @param destination The contract to call; zero when hasCall is false
    /// @param opReturnData The whole OP_RETURN payload; callData starts at
    /// {BtcTransactionReader-FLYOVER_CALL_DATA_OFFSET}
    struct DepositTerms {
        uint256 amount;
        uint256 cappedAmount;
        uint256 callFee;
        uint256 smallestOutputSats;
        BtcTransactionReader.OpReturnFault opReturnFault;
        uint256 maxGasLimit;
        bool hasCall;
        address destination;
        bytes opReturnData;
    }

    /// @notice The version of the contract
    string constant public VERSION = "1.0.0";
    /// @notice The name of the contract (used for EIP712)
    string constant public NAME = "PegInContract";
    Flyover.ProviderType constant private _PEG_TYPE = Flyover.ProviderType.PegIn;
    /// @dev Gas sent with a plain payment to rskAddr. A contract choice that matches Solidity's
    /// transfer(): enough for a plain wallet to receive RBTC
    uint256 constant private _MAX_REFUND_GAS_LIMIT = 2300;
    /// @dev Gas that Rootstock adds on top of the requested gas when a call sends RBTC
    uint256 constant private _CALL_STIPEND = 2300;
    /// @dev The Rootstock calldata cost of a non-zero byte, charged before any code runs. A zero byte
    /// costs 4, but every byte is charged at 16
    uint256 constant private _CALLDATA_GAS_PER_BYTE = 16;
    /// @dev The gas of requestPegIn that is charged as a fixed amount instead of measured:
    /// - 21,000: the base cost of a Rootstock transaction, charged before any code runs
    /// - 66,000: the confirmations check, for a deposit up to 100 BTC blocks deep
    /// - 160,000: the gas before and after the measured part
    /// - 12,000: the calldata outside btcTxSerialized, which has a fixed size: 228 bytes, up to 31
    ///   bytes of padding and up to 14 merkle hashes
    uint256 constant private _FIXED_REQUEST_GAS = 259_000;
    uint256 constant private _BASIS_POINTS = 10_000;
    uint256 constant private _BTC_HEADER_LENGTH = 80;
    /// @dev Gas the contract call needs on top of maxGasLimit before the destination starts. On
    /// Rootstock the CALL costs 700, plus 9,000 for the value transfer, plus 25,000 when the
    /// destination account does not exist yet, plus memory expansion. The rest covers the few
    /// operations between the gas check and the CALL.
    uint256 constant private _CALL_GAS_RESERVE = 40_000;
    /// @dev Lower bound on the RSK block interval, used to estimate when an address was registered.
    /// Below the shortest 3-hour average seen on mainnet (22.7 s) and the usual 30 s average, so the
    /// estimate is never earlier than the real registration and LPs never get a shorter window.
    uint256 constant private _MIN_RSK_BLOCK_TIME = 20;
    /// @dev Parsing gas grows with the square of the transaction size. Above this size the slash
    /// check could need more gas than an RSK block allows and block the user's payout.
    uint256 constant private _MAX_SLASHABLE_TX_SIZE = 3_000;
    int256 constant private _BRIDGE_UNPROCESSABLE_TX_VALIDATIONS_ERROR = -303;
    int256 constant private _BRIDGE_REFUNDED_USER_ERROR_CODE = -100;
    int256 constant private _BRIDGE_REFUNDED_LP_ERROR_CODE = -200;
    /// @notice The bridge's minimum peg-in value, in satoshis. The bridge refuses a smaller
    /// deposit only at resolvePegIn, after the provider has paid.
    /// @dev Immutable, so only a new implementation can change it, through the timelocked
    /// upgrade. The constructor runs on every new implementation, so an upgrade of a live proxy
    /// sets it too, which initialize would not.
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    uint256 private immutable _BRIDGE_MIN_DEPOSIT_SATS;

    IBridge private _bridge;
    ICollateralManagement private _collateralManagement;

    mapping(address => uint256) private _balances;
    mapping(bytes32 => PegInStates) private _processedQuotes;
    mapping(bytes32 => Registry) private _callRegistry;

    uint256 private _minPegIn;
    bool private _mainnet;
    /// @notice The dust threshold for the peg in. If the difference between the amount paid and the amount required
    /// is more than this value, the difference goes back to the user's wallet
    uint256 public dustThreshold;

    /// @notice Commit-first address registry (appended after dustThreshold for proxy safety)
    IPegInAddressRegistry private _pegInAddressRegistry;
    /// @notice Shared peg-in fee and confirmation configuration
    IFlyoverConfigurations private _configurations;
    /// @notice Commit-first claims keyed by keccak256(rskAddr ++ btcTxHash)
    mapping(bytes32 => PegInClaim) private _pegInClaims;
    /// @notice Whether the registrant fee was already paid for a destination address
    mapping(address => bool) private _registrantPaid;
    /// @notice Whether a peg-in id was already settled
    mapping(bytes32 => bool) private _pegInSettled;

    /// @notice Emitted when the dust threshold is set
    /// @param oldThreshold The old dust threshold
    /// @param newThreshold The new dust threshold
    event DustThresholdSet(uint256 indexed oldThreshold, uint256 indexed newThreshold);

    /// @notice Emitted when the minimum peg in amount is set
    /// @param oldMinPegIn The old minimum peg in amount
    /// @param newMinPegIn The new minimum peg in amount
    event MinPegInSet(uint256 indexed oldMinPegIn, uint256 indexed newMinPegIn);

    /// @notice Emitted when commit-first dependency contracts are set
    /// @param oldRegistry The previous PegInAddressRegistry address
    /// @param newRegistry The new PegInAddressRegistry address
    /// @param oldConfigurations The previous FlyoverConfigurations address
    /// @param newConfigurations The new FlyoverConfigurations address
    event PegInDependenciesSet(
        address indexed oldRegistry,
        address indexed newRegistry,
        address oldConfigurations,
        address newConfigurations
    );

    /// @notice Reverts when the PegInAddressRegistry dependency has not been set
    error PegInAddressRegistryNotSet();
    /// @notice Reverts when the FlyoverConfigurations dependency has not been set
    error FlyoverConfigurationsNotSet();

    /// @param bridgeMinDepositSats the bridge's minimum peg-in value (500,000 sats since RSKIP219)
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(uint256 bridgeMinDepositSats) {
        _BRIDGE_MIN_DEPOSIT_SATS = bridgeMinDepositSats;
        _disableInitializers();
    }

    // solhint-disable-next-line comprehensive-interface
    receive() external payable {
        if (msg.sender != address(_bridge)) {
            revert Flyover.PaymentNotAllowed();
        }
    }

    /// @notice This function is used to initialize the contract
    /// @param defaultAdmin the default admin of the contract
    /// @param bridge the address of the Rootstock bridge
    /// @param dustThreshold_ the dust threshold for the peg in
    /// @param minPegIn the minimum peg in amount supported by the bridge
    /// @param collateralManagement the address of the Collateral Management contract
    /// @param mainnet whether the contract is on the mainnet or not
    /// @param pauseRegistry_ the central PauseRegistry for pause state
    // solhint-disable-next-line comprehensive-interface
    function initialize(
        address defaultAdmin,
        address payable bridge,
        uint256 dustThreshold_,
        uint256 minPegIn,
        address collateralManagement,
        bool mainnet,
        IPauseRegistry pauseRegistry_
    ) external initializer {
        if (collateralManagement.code.length == 0) revert Flyover.NoContract(collateralManagement);
        if (address(pauseRegistry_).code.length == 0) revert Flyover.NoContract(address(pauseRegistry_));
        __AccessControlDefaultAdminRules_init(0, defaultAdmin);
        __EIP712_init(NAME, VERSION);
        __EmergencyPause_init(pauseRegistry_);
        _bridge = IBridge(bridge);
        _collateralManagement = ICollateralManagement(collateralManagement);
        _mainnet = mainnet;
        dustThreshold = dustThreshold_;
        _minPegIn = minPegIn;
    }

    /// @notice This function is used to set the collateral management contract
    /// @param collateralManagement the address of the Collateral Management contract
    /// @dev This function is only callable by the owner of the contract
    // solhint-disable-next-line comprehensive-interface
    function setCollateralManagement(address collateralManagement) external onlyRole(DEFAULT_ADMIN_ROLE) nonReentrant {
        if (collateralManagement.code.length == 0) revert Flyover.NoContract(collateralManagement);
        emit CollateralManagementSet(address(_collateralManagement), collateralManagement);
        _collateralManagement = ICollateralManagement(collateralManagement);
    }

    /// @notice This function is used to set the dust threshold
    /// @param threshold the new dust threshold
    /// @dev This function is only callable by the owner of the contract
    // solhint-disable-next-line comprehensive-interface
    function setDustThreshold(uint256 threshold) external onlyRole(DEFAULT_ADMIN_ROLE) nonReentrant {
        emit DustThresholdSet(dustThreshold, threshold);
        dustThreshold = threshold;
    }

    /// @notice This function is used to set the minimum peg in amount
    /// @param minPegIn the new minimum peg in amount
    /// @dev This function is only callable by the owner of the contract
    // solhint-disable-next-line comprehensive-interface
    function setMinPegIn(uint256 minPegIn) external onlyRole(DEFAULT_ADMIN_ROLE) nonReentrant {
        emit MinPegInSet(_minPegIn, minPegIn);
        _minPegIn = minPegIn;
    }

    /// @notice Wires the commit-first PegInAddressRegistry and FlyoverConfigurations dependencies
    /// @param registry The PegInAddressRegistry contract address
    /// @param configurations The FlyoverConfigurations contract address
    /// @dev Only callable by DEFAULT_ADMIN_ROLE. Both addresses must have code.
    // solhint-disable-next-line comprehensive-interface
    function setPegInDependencies(address registry, address configurations)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
        nonReentrant
    {
        if (registry.code.length == 0) revert Flyover.NoContract(registry);
        if (configurations.code.length == 0) revert Flyover.NoContract(configurations);
        address oldRegistry = address(_pegInAddressRegistry);
        address oldConfigurations = address(_configurations);
        _pegInAddressRegistry = IPegInAddressRegistry(registry);
        _configurations = IFlyoverConfigurations(configurations);
        emit PegInDependenciesSet(oldRegistry, registry, oldConfigurations, configurations);
    }

    /// @inheritdoc IPegIn
    function deposit() external payable nonReentrant whenNotSoftPaused override {
        if(!_collateralManagement.isRegistered(_PEG_TYPE, msg.sender)) {
            revert Flyover.ProviderNotRegistered(msg.sender);
        }
        _increaseBalance(msg.sender, msg.value);
    }

    /// @inheritdoc IPegIn
    function withdraw(uint256 amount) external nonReentrant whenNotHardPaused override {
        uint256 balance = _balances[msg.sender];
        if (balance < amount) {
            revert Flyover.NoBalance(amount, balance);
        }
        _decreaseBalance(msg.sender, amount);
        emit Withdrawal(msg.sender, amount);
        (bool success, bytes memory reason) = msg.sender.call{value: amount}("");
        if (!success) {
            revert Flyover.PaymentFailed(msg.sender, amount, reason);
        }
    }

    /// @inheritdoc IPegInCommitFirst
    function requestPegIn(
        address rskAddr,
        bytes calldata btcTxSerialized,
        bytes32 btcBlockHash,
        uint256 merkleBranchPath,
        bytes32[] calldata merkleBranchHashes
    ) external payable nonReentrant whenNotHardPaused override returns (bytes32 pegInId) {
        uint256 gasStart = gasleft();
        if(!_collateralManagement.isRegistered(_PEG_TYPE, msg.sender)) {
            revert Flyover.ProviderNotRegistered(msg.sender);
        }
        // Before the hash, never after: hashBtcTx would return a wtxid for the witness form, and
        // pegInId is derived from it. See {BtcTransactionReader-WitnessSerializedTxNotAccepted}.
        BtcTransactionReader.requireWitnessStripped(btcTxSerialized);
        bytes32 btcTxHash = BtcUtils.hashBtcTx(btcTxSerialized);
        pegInId = keccak256(abi.encodePacked(rskAddr, btcTxHash));
        if (_pegInClaims[pegInId].claimer != address(0)) {
            revert PegInAlreadyProcessed(pegInId);
        }

        _requirePegInDepsSet();
        if (!_pegInAddressRegistry.isRegistered(rskAddr)) {
            revert AddressNotRegistered(rskAddr);
        }
        IFlyoverConfigurations.PegInConfiguration memory configuration = _configurations.getPegInConfiguration();
        DepositTerms memory terms = _requireClaimableDeposit(rskAddr, btcTxSerialized, btcTxHash, configuration);
        uint256 bridgeGas = gasleft();
        _requirePegInConfirmations(terms.amount, btcTxHash, btcBlockHash, merkleBranchPath, merkleBranchHashes);
        // The bridge call costs more gas with each new BTC block, so it is charged as a fixed amount
        bridgeGas -= gasleft();

        uint256 requestGas = _requestGas(gasStart, bridgeGas, btcTxSerialized.length);
        _recordClaimAndPay(pegInId, rskAddr, terms, requestGas, configuration.maxGasPriceAboveBaseFee);
    }

    /// @inheritdoc IPegInCommitFirst
    function resolvePegIn(
        address rskAddr,
        bytes calldata btcRawTransaction,
        bytes calldata partialMerkleTree,
        uint256 height
    ) external override nonReentrant whenNotHardPaused returns (int256 registerResult) {
        bytes32 pegInId = _resolvePegInId(rskAddr, btcRawTransaction);
        PegInClaim memory claim = _requireUnsettled(pegInId);
        _requirePegInDepsSet();

        registerResult = _registerCommitFirstBridge(
            rskAddr, btcRawTransaction, partialMerkleTree, height, claim.success
        );

        bool btcRefunded = registerResult == _BRIDGE_REFUNDED_USER_ERROR_CODE ||
            registerResult == _BRIDGE_REFUNDED_LP_ERROR_CODE;
        if (registerResult == _BRIDGE_UNPROCESSABLE_TX_VALIDATIONS_ERROR) {
            revert BridgeValidationFailed();
        } else if (!btcRefunded && registerResult < 1) {
            revert UnexpectedBridgeError(registerResult);
        }

        // The bridge marks a refunded transaction as processed, so a retry could never succeed
        if (btcRefunded) {
            _pegInSettled[pegInId] = true;
            if (claim.claimer == address(0)) {
                // A stored claimer makes requestPegIn revert, so no LP fronts RBTC for a deposit
                // the bridge already refunded
                _pegInClaims[pegInId].claimer = msg.sender;
            }
            emit BridgeCapExceeded(pegInId, registerResult);
            return registerResult;
        }

        if (claim.claimer == address(0)) {
            _settleUnclaimedPegIn(pegInId, rskAddr, btcRawTransaction, height, uint256(registerResult));
        } else {
            _creditResolvedPegIn(pegInId, rskAddr, claim, uint256(registerResult));
        }
    }

    /// @notice Returns the wired PegInAddressRegistry address
    // solhint-disable-next-line comprehensive-interface
    function getPegInAddressRegistry() external view returns (address) {
        return address(_pegInAddressRegistry);
    }

    /// @notice Returns the wired FlyoverConfigurations address
    // solhint-disable-next-line comprehensive-interface
    function getFlyoverConfigurations() external view returns (address) {
        return address(_configurations);
    }

    /// @inheritdoc IPegInCommitFirst
    function getBridgeMinDepositSats() external view override returns (uint256) {
        return _BRIDGE_MIN_DEPOSIT_SATS;
    }

    /// @inheritdoc IPegIn
    function getMinPegIn() external view override returns (uint256) {
        return _minPegIn;
    }

    /// @inheritdoc IPegIn
    function getBalance(address addr) external view override returns (uint256) {
        if (_reentrancyGuardEntered()) revert ReentrancyGuardReentrantCall();
        return _balances[addr];
    }

    /// @inheritdoc IPegInCommitFirst
    function getPegInClaim(
        bytes32 pegInId
    )
        external
        view
        override
        returns (
            address claimer,
            bool success,
            uint256 frontedAmount,
            uint256 feeAtClaim,
            uint256 gasFeeAtClaim,
            uint256 requestBlock
        )
    {
        PegInClaim storage claim = _pegInClaims[pegInId];
        return (
            claim.claimer,
            claim.success,
            claim.frontedAmount,
            claim.feeAtClaim,
            claim.gasFeeAtClaim,
            claim.requestBlock
        );
    }

    /// @dev Bridge fast-register with per-network BTC placeholder addresses. The bridge reads
    /// userPaid only when it rejects the deposit over the locking cap: true refunds the BTC to
    /// the LP address, false to the user refund address.
    function _registerCommitFirstBridge(
        address rskAddr,
        bytes calldata btcRawTransaction,
        bytes calldata partialMerkleTree,
        uint256 height,
        bool userPaid
    ) private returns (int256) {
        return _bridge.registerFastBridgeBtcTransaction(
            btcRawTransaction,
            height,
            partialMerkleTree,
            PegInDerivation.derivationArgumentsHash(rskAddr),
            PegInDerivation.getRefundPlaceholderBtcAddress(_mainnet),
            payable(address(this)),
            PegInDerivation.getLpPlaceholderBtcAddress(_mainnet),
            userPaid
        );
    }

    /// @dev released is the cap. If the bridge releases less than the claimer is owed, the
    /// claimer loses the difference, and other balances lose nothing. Dust goes to the claimer,
    /// so no RBTC stays in the contract with no owner. A remainder the user does not accept is
    /// credited to the user's balance, so the user can withdraw it.
    function _creditResolvedPegIn(
        bytes32 pegInId,
        address rskAddr,
        PegInClaim memory claim,
        uint256 released
    ) private {
        _pegInSettled[pegInId] = true;
        uint256 providerPot = _min(released, claim.frontedAmount + claim.feeAtClaim + claim.gasFeeAtClaim);

        (address registrant, uint256 registrantFeePaid) =
            _payRegistrantOnce(rskAddr, claim.feeAtClaim, providerPot);

        uint256 claimerPayout = providerPot - registrantFeePaid;
        _increaseBalance(claim.claimer, claimerPayout);

        uint256 remaining = released - providerPot;
        uint256 userPayout = 0;
        if (remaining > dustThreshold) {
            (bool success,) = rskAddr.call{gas: _MAX_REFUND_GAS_LIMIT, value: remaining}("");
            emit UserRemainderRefunded(pegInId, rskAddr, remaining, success);
            if (success) {
                userPayout = remaining;
            } else {
                _increaseBalance(rskAddr, remaining);
            }
        } else {
            _increaseBalance(claim.claimer, remaining);
            claimerPayout += remaining;
        }

        emit PegInResolved(
            pegInId, claim.claimer, registrant, released, claimerPayout, registrantFeePaid, userPayout
        );
    }

    /// @dev No LP fronted anything, so the whole release belongs to the user and no fee is taken.
    /// A release the user does not accept is credited to the user's balance, so the user can
    /// withdraw it. Peg-in LPs are slashed first when they had a fair chance to claim the deposit.
    function _settleUnclaimedPegIn(
        bytes32 pegInId,
        address rskAddr,
        bytes calldata btcRawTransaction,
        uint256 height,
        uint256 released
    ) private {
        _pegInSettled[pegInId] = true;
        // A stored claimer makes requestPegIn revert, so no LP fronts RBTC that settlement cannot repay
        _pegInClaims[pegInId].claimer = msg.sender;

        (bool slashable, uint256 penalty) = _isSlashableUnclaimedPegIn(rskAddr, btcRawTransaction, height);
        if (slashable) {
            // The slash must never block the user's payout
            // solhint-disable-next-line no-empty-blocks
            try _collateralManagement.globalSlashPegIn(penalty) {} catch {
                emit GlobalSlashSkipped(pegInId);
            }
        }

        bool success = _payPegInUser(rskAddr, released, _MAX_REFUND_GAS_LIMIT);
        emit UserRemainderRefunded(pegInId, rskAddr, released, success);
        uint256 userPayout = 0;
        if (success) {
            userPayout = released;
        } else {
            _increaseBalance(rskAddr, released);
        }

        emit UnclaimedPegInSettled(pegInId, rskAddr, msg.sender, released);
        emit PegInResolved(pegInId, address(0), address(0), released, 0, 0, userPayout);
    }

    /// @dev The registrant is paid once per registered address, on the first peg-in that settles
    /// to it.
    function _payRegistrantOnce(
        address rskAddr,
        uint256 feeAtClaim,
        uint256 providerPot
    ) private returns (address registrant, uint256 paid) {
        if (_registrantPaid[rskAddr]) {
            return (address(0), 0);
        }
        _registrantPaid[rskAddr] = true;
        registrant = _pegInAddressRegistry.getRegistrant(rskAddr);
        uint256 feeDue = _min(
            _min(_configurations.getPegInConfiguration().registrantFee, feeAtClaim),
            providerPot
        );
        if (feeDue > 0 && registrant != address(0)) {
            paid = feeDue;
            _increaseBalance(registrant, paid);
        }
    }

    /// @notice This function is used to increase the balance of an account
    /// @dev This function must remain private. Any exposure can lead to a loss of funds.
    /// It is responsibility of the caller to ensure that the account is a liquidity provider
    /// @param dest The address of account
    /// @param amount The amount of balance to increase
    function _increaseBalance(address dest, uint256 amount) private {
        if (amount > 0) {
            _balances[dest] += amount;
            emit BalanceIncrease(dest, amount);
        }
    }

    /// @dev Loads a not-yet-settled peg-in or reverts. The claim is empty when no LP claimed.
    function _requireUnsettled(bytes32 pegInId) private view returns (PegInClaim memory claim) {
        if (_pegInSettled[pegInId]) {
            revert PegInAlreadyProcessed(pegInId);
        }
        claim = _pegInClaims[pegInId];
    }

    /// @notice Reverts unless commit-first registry and configurations are wired
    function _requirePegInDepsSet() private view {
        if (address(_pegInAddressRegistry) == address(0)) revert PegInAddressRegistryNotSet();
        if (address(_configurations) == address(0)) revert FlyoverConfigurationsNotSet();
    }

    /// @notice Checks the deposit rules of requestPegIn in order and returns the first that fails
    /// @dev Two different operations, and only the first is a derivation: the deposit
    /// scriptPubkey for rskAddr is DERIVED (a formula over this proxy's address and the live
    /// powpeg script), and the outputs paying that script are then READ. The first one sets the
    /// peg-in amount.
    /// Both go through the same helpers the registry uses at registration —
    /// {PegInDerivation-depositPkScript} for the script, {BtcTransactionReader} for the lookup.
    /// docs/PEGIN_DEPOSIT_OUTPUTS.md records why the amount is the first output and not the sum,
    /// and why every matching output is also checked against the bridge minimum.
    /// The derivation inputs come from state and the matched output from the SPV-proven bytes,
    /// so there is no argument a caller can move to change the answer.
    ///
    /// The powpeg script is read fresh from the bridge on every call, so a federation change
    /// rotates the expected script here exactly as it rotates the issued address. In-flight
    /// deposits to a pre-rotation address stop matching, which is the drain-then-rotate cost
    /// PegInDerivation documents, not a new failure mode.
    ///
    /// The network flag comes from this contract's own `_mainnet`, set at initialization. It must
    /// agree with the flag the registry was initialized with: the BTC placeholders mixed into the
    /// derivation are per-network, so a disagreement derives a script no deposit pays and every
    /// claim reverts DepositOutputNotFound.
    ///
    /// Returns a result instead of reverting, so the unclaimed settlement can use the same rules
    /// without blocking the user's payout.
    ///
    /// The first OP_RETURN is checked last. A deposit whose OP_RETURN is invalid, or asks for gas
    /// outside 1..maxCallGas, does not return Accepted: requestPegIn reverts on it, and
    /// {_isSlashableUnclaimedPegIn} does not slash LPs for a deposit they could not claim.
    /// @param rskAddr The RSK destination address of the peg-in
    /// @param btcTxSerialized The witness-stripped raw deposit transaction
    /// @param configuration The active peg-in configuration
    /// @return result The first rule the deposit fails, or Accepted
    /// @return terms The values read or computed up to that rule
    function _checkDepositRules(
        address rskAddr,
        bytes calldata btcTxSerialized,
        IFlyoverConfigurations.PegInConfiguration memory configuration
    ) private view returns (DepositRuleResult result, DepositTerms memory terms) {
        bytes memory pkScript = PegInDerivation.depositPkScript(
            rskAddr, address(this), _bridge.getActivePowpegRedeemScript(), _mainnet
        );
        BtcUtils.TxRawOutput[] memory outputs = BtcUtils.getOutputs(btcTxSerialized);
        (uint256 firstSats, uint256 smallestOutputSats, bool found) =
            BtcTransactionReader.findOutputsPaying(outputs, pkScript);
        if (!found) return (DepositRuleResult.OutputNotFound, terms);
        terms.smallestOutputSats = smallestOutputSats;
        if (smallestOutputSats < _BRIDGE_MIN_DEPOSIT_SATS) return (DepositRuleResult.OutputBelowBridgeMinimum, terms);
        terms.amount = firstSats * Flyover.SAT_TO_WEI_CONVERSION;
        if (terms.amount < configuration.minAmount) return (DepositRuleResult.AmountBelowMinimum, terms);
        terms.cappedAmount = _min(terms.amount, configuration.maxAmount);
        terms.callFee = _configurations.calculatePegInFee(terms.cappedAmount);
        if (terms.cappedAmount < terms.callFee) return (DepositRuleResult.AmountBelowFee, terms);
        BtcTransactionReader.FlyoverOpReturn memory opReturn = BtcTransactionReader.readFlyoverOpReturn(outputs);
        if (!opReturn.found) return (DepositRuleResult.Accepted, terms);
        if (opReturn.fault != BtcTransactionReader.OpReturnFault.None) {
            terms.opReturnFault = opReturn.fault;
            return (DepositRuleResult.InvalidOpReturn, terms);
        }
        terms.maxGasLimit = opReturn.maxGasLimit;
        if (opReturn.maxGasLimit == 0 || opReturn.maxGasLimit > configuration.maxCallGas) {
            return (DepositRuleResult.CallGasOutOfRange, terms);
        }
        terms.hasCall = true;
        terms.destination = opReturn.destination;
        terms.opReturnData = opReturn.data;
        return (DepositRuleResult.Accepted, terms);
    }

    /// @notice Reverts with the error of the first deposit rule the deposit fails; returns its terms
    /// otherwise
    /// @param rskAddr The RSK destination address of the peg-in
    /// @param btcTxSerialized The witness-stripped raw deposit transaction
    /// @param btcTxHash The hash of btcTxSerialized
    /// @param configuration The active peg-in configuration
    /// @return terms The values read or computed by {_checkDepositRules}
    function _requireClaimableDeposit(
        address rskAddr,
        bytes calldata btcTxSerialized,
        bytes32 btcTxHash,
        IFlyoverConfigurations.PegInConfiguration memory configuration
    ) private view returns (DepositTerms memory terms) {
        DepositRuleResult result;
        (result, terms) = _checkDepositRules(rskAddr, btcTxSerialized, configuration);
        if (result == DepositRuleResult.OutputNotFound) revert DepositOutputNotFound(rskAddr, btcTxHash);
        if (result == DepositRuleResult.OutputBelowBridgeMinimum) {
            revert DepositBelowBridgeMinimum(terms.smallestOutputSats, _BRIDGE_MIN_DEPOSIT_SATS);
        }
        if (result == DepositRuleResult.AmountBelowMinimum) {
            revert PegInBelowMinimum(terms.amount, configuration.minAmount);
        }
        if (result == DepositRuleResult.AmountBelowFee) revert IncorrectFronting(0, msg.value);
        if (result == DepositRuleResult.InvalidOpReturn) revert InvalidOpReturn(terms.opReturnFault);
        if (result == DepositRuleResult.CallGasOutOfRange) {
            revert CallGasOutOfRange(terms.maxGasLimit, configuration.maxCallGas);
        }
    }

    /// @notice Reverts unless the bridge accepts the proof and its confirmations meet the configured tier for amount
    function _requirePegInConfirmations(
        uint256 amount,
        bytes32 btcTxHash,
        bytes32 btcBlockHash,
        uint256 merkleBranchPath,
        bytes32[] calldata merkleBranchHashes
    ) private view {
        int256 reportedConfirmations = _bridge.getBtcTransactionConfirmations(
            btcTxHash, btcBlockHash, merkleBranchPath, merkleBranchHashes
        );
        if (reportedConfirmations < 0) {
            revert UnableToGetConfirmations(reportedConfirmations);
        }
        uint256 requiredConfirmations = _configurations.getRequiredPegInBtcConfirmations(amount);
        if (uint256(reportedConfirmations) < requiredConfirmations) {
            revert InsufficientConfirmations(uint256(reportedConfirmations), requiredConfirmations);
        }
    }

    /// @notice Validates msg.value equals amount minus fee; returns the expected net
    function _requireCorrectFronting(uint256 amount, uint256 fee) private view returns (uint256 expected) {
        expected = amount - fee;
        if (msg.value != expected) {
            revert IncorrectFronting(expected, msg.value);
        }
    }

    /// @notice Sends RBTC to the peg-in destination address
    /// @dev Forwards gasLimit gas, plus the 2300-gas stipend when expected > 0:
    /// Rootstock has no 63/64 rule, so an unlimited call lets the destination spend all gas and
    /// revert the claim. Copies no return data, so a large return cannot spend the gas left after
    /// the call.
    /// @return success False when the destination refused the RBTC or ran out of gas
    // slither-disable-next-line arbitrary-send-eth,low-level-calls
    function _payPegInUser(address rskAddr, uint256 expected, uint256 gasLimit) private returns (bool success) {
        // solhint-disable-next-line no-inline-assembly
        assembly {
            success := call(gasLimit, rskAddr, expected, 0, 0, 0, 0)
        }
    }

    /// @notice Records the claim, then pays rskAddr or makes the OP_RETURN contract call
    /// @dev The LP fronts exactly what the destination receives. Settlement repays the LP callFee
    /// and gasFee through the claim record.
    /// @param pegInId The id of the claimed peg-in
    /// @param rskAddr The RSK destination address of the peg-in
    /// @param terms The deposit terms from {_checkDepositRules}
    /// @param requestGas The gas of requestPegIn without the forwarded gas, from {_requestGas}
    /// @param maxGasPriceAboveBaseFee The gas price cap of the active configuration
    function _recordClaimAndPay(
        bytes32 pegInId,
        address rskAddr,
        DepositTerms memory terms,
        uint256 requestGas,
        uint256 maxGasPriceAboveBaseFee
    ) private {
        uint256 gasLimit = terms.hasCall ? terms.maxGasLimit : _MAX_REFUND_GAS_LIMIT;
        uint256 gasPrice = _cappedGasPrice(tx.gasprice, block.basefee, maxGasPriceAboveBaseFee);
        uint256 gasFee = _gasFee(requestGas, gasLimit, gasPrice);
        uint256 remainingAmount = terms.cappedAmount - terms.callFee;
        if (gasFee > remainingAmount) revert GasFeeTooHigh(gasFee, remainingAmount);
        // Settlement pays rskAddr the part of the deposit above the cap, from the bridge release
        uint256 netToUser = _requireCorrectFronting(terms.cappedAmount, terms.callFee + gasFee);

        _pegInClaims[pegInId] = PegInClaim({
            claimer: msg.sender,
            success: true,
            frontedAmount: netToUser,
            feeAtClaim: terms.callFee,
            gasFeeAtClaim: gasFee,
            requestBlock: block.number
        });
        // Stored as paid before the call: a failed call also reverts anything the destination
        // did during it, so no re-entry can act on a paid claim that is later marked failed
        address destination = terms.hasCall ? terms.destination : rskAddr;
        bool success = terms.hasCall
            ? _callDestination(destination, netToUser, gasLimit, terms.opReturnData)
            : _payPegInUser(rskAddr, netToUser, gasLimit);
        if (!success) {
            PegInClaim storage claim = _pegInClaims[pegInId];
            claim.success = false;
            claim.frontedAmount = 0;
            // The LP keeps the RBTC it fronted, so settlement repays only callFee and gasFee
            _increaseBalance(msg.sender, msg.value);
        }
        emit PegInRequested(
            pegInId, msg.sender, rskAddr, terms.amount, netToUser, success, destination, gasFee
        );
    }

    /// @notice The gasFee: what the user pays for the LP's gas
    /// @dev Charges the gas forwarded to the destination, not the gas it used, because the value
    /// sent must be fixed before the call.
    /// @param requestGas The gas of requestPegIn without the forwarded gas, from {_requestGas}
    /// @param gasLimit The gas requested for the call, before the stipend
    /// @param gasPrice The price of one unit of gas, in wei
    /// @return The fee, in wei
    function _gasFee(uint256 requestGas, uint256 gasLimit, uint256 gasPrice) private pure returns (uint256) {
        return (requestGas + gasLimit + _CALL_STIPEND) * gasPrice;
    }

    /// @notice The gas of requestPegIn without the gas forwarded to the destination
    /// @param gasStart gasleft() at the start of requestPegIn
    /// @param bridgeGas The gas the confirmations check used
    /// @param btcTxLength The length of the raw deposit transaction, in bytes
    /// @return The gas, in gas units
    function _requestGas(uint256 gasStart, uint256 bridgeGas, uint256 btcTxLength)
        private
        view
        returns (uint256)
    {
        uint256 measured = gasStart - gasleft() - bridgeGas;
        return measured + _FIXED_REQUEST_GAS + _CALLDATA_GAS_PER_BYTE * btcTxLength;
    }

    /// @notice The gas price that gasFee uses
    /// @dev The LP chooses tx.gasprice and can pay more to be mined sooner. The cap limits how much
    /// of that the user pays.
    /// @param gasPrice The gas price of the LP's transaction, in wei
    /// @param baseFee The block's base fee, in wei; on Rootstock, the block's minimum gas price
    /// @param maxAboveBaseFee How far above baseFee the price may be, in basis points over 10,000
    /// @return The lower of gasPrice and the cap, in wei
    function _cappedGasPrice(uint256 gasPrice, uint256 baseFee, uint256 maxAboveBaseFee)
        private
        pure
        returns (uint256)
    {
        uint256 cap = baseFee * (_BASIS_POINTS + maxAboveBaseFee) / _BASIS_POINTS;
        return gasPrice < cap ? gasPrice : cap;
    }

    /// @notice Makes the contract call that the deposit's OP_RETURN asks for
    /// @dev Forwards gasLimit from the OP_RETURN, so the LP cannot change it. Reverts with
    /// {InsufficientCallGas} when less than gasLimit + _CALL_GAS_RESERVE is left, because Rootstock
    /// gives the destination only the gas that is left. Copies no return data, so a large return
    /// cannot use up the gas left after the call.
    /// @param destination The contract to call
    /// @param value The RBTC to send with the call
    /// @param gasLimit The gas to forward, before the stipend
    /// @param payload The OP_RETURN payload; callData starts at
    /// {BtcTransactionReader-FLYOVER_CALL_DATA_OFFSET}
    /// @return success False when the call reverted or ran out of gas
    // slither-disable-next-line arbitrary-send-eth,low-level-calls
    function _callDestination(address destination, uint256 value, uint256 gasLimit, bytes memory payload)
        private
        returns (bool success)
    {
        uint256 required = gasLimit + _CALL_GAS_RESERVE;
        if (gasleft() < required) revert InsufficientCallGas(gasleft(), required);
        uint256 offset = BtcTransactionReader.FLYOVER_CALL_DATA_OFFSET;
        // solhint-disable-next-line no-inline-assembly
        assembly {
            let callData := add(add(payload, 0x20), offset)
            let callDataLength := sub(mload(payload), offset)
            success := call(gasLimit, destination, value, callData, callDataLength, 0, 0)
        }
    }

    /// @notice This function is used to decrease the balance of an account
    /// @dev This function must remain private. Any exposure can lead to a loss of funds.
    /// It is responsibility of the caller to ensure that the account is a liquidity provider
    /// @param dest The address of account
    /// @param amount The amount of balance to decrease
    function _decreaseBalance(address dest, uint256 amount) private {
        if (amount > 0) {
            _balances[dest] -= amount;
            emit BalanceDecrease(dest, amount);
        }
    }

    /// @dev Derives pegInId from witness-stripped raw tx bytes.
    function _resolvePegInId(
        address rskAddr,
        bytes calldata btcRawTransaction
    ) private pure returns (bytes32 pegInId) {
        BtcTransactionReader.requireWitnessStripped(btcRawTransaction);
        pegInId = keccak256(abi.encodePacked(rskAddr, BtcUtils.hashBtcTx(btcRawTransaction)));
    }

    /// @dev True when LPs had a fair chance to claim this deposit: the transaction is at most
    /// _MAX_SLASHABLE_TX_SIZE bytes, the address is registered, the deposit passes the amount rules
    /// of requestPegIn, and claimWindow seconds plus hard-pause time have passed since the later of
    /// the tier time and the registration time. Never reverts, so settlement is never blocked.
    function _isSlashableUnclaimedPegIn(address rskAddr, bytes calldata btcRawTransaction, uint256 height)
        private
        view
        returns (bool slashable, uint256 penalty)
    {
        if (btcRawTransaction.length > _MAX_SLASHABLE_TX_SIZE) return (false, 0);
        uint256 registrationBlock = _pegInAddressRegistry.getRegistrationBlock(rskAddr);
        if (registrationBlock == 0) return (false, 0);
        IFlyoverConfigurations.PegInConfiguration memory configuration = _configurations.getPegInConfiguration();
        (DepositRuleResult result, DepositTerms memory terms) =
            _checkDepositRules(rskAddr, btcRawTransaction, configuration);
        if (result != DepositRuleResult.Accepted) return (false, 0);
        uint256 tier = _configurations.getRequiredPegInBtcConfirmations(terms.amount);
        bytes memory header = _bridge.getBtcBlockchainBlockHeaderByHeight(height + tier - 1);
        if (header.length != _BTC_HEADER_LENGTH) return (false, 0);
        uint256 start = _max(BtcUtils.getBtcBlockTimestamp(header), _estimatedRegistrationTime(registrationBlock));
        uint256 pauseTime = pauseRegistry().computePauseOverlap(start, block.timestamp);
        if (block.timestamp > start + configuration.claimWindow + pauseTime) {
            return (true, configuration.penaltyFee);
        }
        return (false, 0);
    }

    /// @dev Never earlier than the real registration time, because _MIN_RSK_BLOCK_TIME is below the
    /// real block interval
    function _estimatedRegistrationTime(uint256 registrationBlock) private view returns (uint256) {
        uint256 elapsed = (block.number - registrationBlock) * _MIN_RSK_BLOCK_TIME;
        return elapsed < block.timestamp ? block.timestamp - elapsed : 0;
    }

    /// @dev Utility function to return the minimum of two uint256 values
    function _min(uint a, uint b) private pure returns (uint) {
        return a < b ? a : b;
    }

    /// @dev Utility function to return the maximum of two uint256 values
    function _max(uint a, uint b) private pure returns (uint) {
        return a > b ? a : b;
    }
}
