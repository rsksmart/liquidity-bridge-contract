// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {PegInTestBase} from "./PegInTestBase.sol";
import {FlyoverConfigurationsMock} from "./FlyoverConfigurationsMock.sol";
import {PegInContract} from "../../src/PegInContract.sol";
import {PegInAddressRegistryHarness} from "../pegin-registry/PegInAddressRegistryHarness.sol";
import {IFlyoverConfigurations} from "../../src/interfaces/IFlyoverConfigurations.sol";
import {IPegInCommitFirst} from "../../src/interfaces/IPegInCommitFirst.sol";
import {PegInDerivation} from "../../src/libraries/PegInDerivation.sol";
import {Flyover} from "../../src/libraries/Flyover.sol";
import {WalletMock} from "../../src/test-contracts/WalletMock.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {BtcUtils} from "@rsksmart/btc-transaction-solidity-helper/contracts/BtcUtils.sol";

/// @title Base for commit-first requestPegIn tests
/// @notice Deploys and wires a PegInContract against a real PegInAddressRegistry (seeded through
/// its harness) and a settable FlyoverConfigurationsMock, and reads the claim record through
/// storage slots or getPegInClaim.
abstract contract RequestPegInTestBase is PegInTestBase {
    /// @dev Storage slot of PegInContract._pegInClaims under the lockfile-pinned OpenZeppelin
    /// 5.5.0 remapping in foundry.toml (contracts package under node_modules). OZ 5.5+ stores
    /// ReentrancyGuard in an ERC-7201 namespace, so claims sit at slot 10 (not 11). Verify with
    /// `forge inspect PegInContract storageLayout` after `npm ci`. A claim lives at
    /// keccak256(abi.encode(pegInId, PEGIN_CLAIMS_BASE_SLOT)); the `success` bool packs next to the
    /// 20-byte address, and each uint256 field starts a fresh slot after it.
    uint256 internal constant PEGIN_CLAIMS_BASE_SLOT = 10;

    uint256 internal constant BASIS_POINTS = 10000;

    uint256 internal constant DEFAULT_FIXED_FEE = 0.001 ether;
    uint256 internal constant DEFAULT_PERCENTAGE_FEE = 100; // 1%
    uint256 internal constant DEFAULT_MAX_AMOUNT = 100 ether;
    uint256 internal constant DEFAULT_TIER_CONFIRMATIONS = 10;
    uint256 internal constant DEFAULT_MAX_CALL_GAS = 300_000;
    uint256 internal constant DEFAULT_MAX_GAS_PRICE_ABOVE_BASE_FEE = 2_000;

    PegInAddressRegistryHarness internal registry;
    FlyoverConfigurationsMock internal configurations;

    address internal claimer;
    address internal rskUser;

    uint256 internal constant DEFAULT_AMOUNT = 5 ether;

    /// @dev Varies the deposit transaction's input outpoint, and therefore its txid, without
    /// touching the output being matched. Tests that need two distinct pegInIds for the same
    /// destination and amount pass different nonces.
    uint256 internal constant DEFAULT_TX_NONCE = 1;

    /// @notice The network flag both the PegInContract and the registry are deployed with here.
    /// @dev Kept as one constant because the two MUST agree: the BTC placeholders mixed into the
    /// deposit derivation are per-network, so a contract on one flag and a registry on the other
    /// would issue an address the claim path never matches.
    bool internal constant IS_MAINNET_DEPLOYMENT = false;

    function setUp() public virtual {
        pegInContract = deployPegInContract(IS_MAINNET_DEPLOYMENT);

        registry = _deployRegistryHarness();
        configurations = new FlyoverConfigurationsMock();
        _applyDefaultConfiguration();

        vm.prank(owner);
        pegInContract.setPegInDependencies(
            address(registry),
            address(configurations)
        );

        claimer = makeAddr("claimer");
        rskUser = makeAddr("rskUser");
        vm.deal(claimer, 100 ether);

        vm.prank(claimer, claimer);
        discovery.register{value: MIN_COLLATERAL}(
            "Commit First Claimer",
            "claimer.com",
            true,
            Flyover.ProviderType.PegIn
        );
        vm.prank(owner);
        discovery.approveRegistration(claimer);

        registry.harness_seedRegistration(rskUser, makeAddr("registrant"), 1);
        bridgeMock.setConfirmations(int256(DEFAULT_TIER_CONFIRMATIONS));
    }

    // ---- deployment helpers ----

    function _deployRegistryHarness()
        internal
        returns (PegInAddressRegistryHarness harness)
    {
        PegInAddressRegistryHarness implementation = new PegInAddressRegistryHarness();
        bytes memory initData = abi.encodeCall(
            implementation.initialize,
            (
                owner,
                uint48(0),
                address(bridgeMock),
                IS_MAINNET_DEPLOYMENT,
                address(0),
                pauseRegistry,
                2
            )
        );
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(implementation),
            initData
        );
        harness = PegInAddressRegistryHarness(payable(address(proxy)));
    }

    function _applyDefaultConfiguration() internal {
        configurations.setFee(DEFAULT_FIXED_FEE, DEFAULT_PERCENTAGE_FEE);
        configurations.setRegistrantFee(1e14);
        configurations.setAmountBounds(TEST_MIN_PEGIN, DEFAULT_MAX_AMOUNT);
        configurations.setMaxCallGas(DEFAULT_MAX_CALL_GAS);
        configurations.setMaxGasPriceAboveBaseFee(
            DEFAULT_MAX_GAS_PRICE_ABOVE_BASE_FEE
        );
        IFlyoverConfigurations.ConfirmationTier[]
            memory tiers = new IFlyoverConfigurations.ConfirmationTier[](1);
        tiers[0] = IFlyoverConfigurations.ConfirmationTier({
            maxAmount: type(uint256).max,
            confirmations: DEFAULT_TIER_CONFIRMATIONS
        });
        configurations.setConfirmationTiers(tiers);
    }

    /// @notice Replaces the single flat tier with a low tier up to `lowTierMaxAmount` and a high
    /// tier above it, so tests can prove the tier is chosen by the amount READ off the deposit.
    function _applyTwoTierConfiguration(
        uint256 lowTierMaxAmount,
        uint256 lowTierConfirmations,
        uint256 highTierConfirmations
    ) internal {
        IFlyoverConfigurations.ConfirmationTier[]
            memory tiers = new IFlyoverConfigurations.ConfirmationTier[](2);
        tiers[0] = IFlyoverConfigurations.ConfirmationTier({
            maxAmount: lowTierMaxAmount,
            confirmations: lowTierConfirmations
        });
        tiers[1] = IFlyoverConfigurations.ConfirmationTier({
            maxAmount: type(uint256).max,
            confirmations: highTierConfirmations
        });
        configurations.setConfirmationTiers(tiers);
    }

    /// @notice Deploys a second PegInContract with its dependencies left unset
    function _deployUnwiredPegInContract() internal returns (PegInContract) {
        return deployPegInContract(false);
    }

    // ---- claim helpers ----

    function _pegInId(
        address rskAddr,
        bytes32 btcTxHash
    ) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(rskAddr, btcTxHash));
    }

    /// @notice Exposes BtcUtils.hashBtcTx to the memory-held fixtures. The library takes
    /// calldata, so the tests reach it through an external self-call rather than
    /// re-implementing the txid.
    /// @dev Being an external self-call, this CONSUMES a pending vm.prank. Call it (and the
    /// helpers below that wrap it) before vm.prank, never inside a vm.expectRevert payload that
    /// follows one, or the call under test runs as the test contract instead of the pranked
    /// sender and the test silently stops asserting who claimed.
    function hashTx(bytes calldata btcTx) external pure returns (bytes32) {
        return BtcUtils.hashBtcTx(btcTx);
    }

    /// @notice The pegInId a claim of `btcTx` for `rskAddr` will be recorded under. The txid is
    /// hashed out of the transaction, mirroring what the contract does.
    function _pegInIdForTx(
        address rskAddr,
        bytes memory btcTx
    ) internal view returns (bytes32) {
        return _pegInId(rskAddr, this.hashTx(btcTx));
    }

    function _claimSlot(bytes32 pegInId) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(pegInId, PEGIN_CLAIMS_BASE_SLOT)));
    }

    function _readClaim(
        bytes32 pegInId
    )
        internal
        view
        returns (
            address claimerAddr,
            uint256 frontedAmount,
            uint256 feeAtClaim,
            uint256 requestBlock
        )
    {
        return _readClaimFrom(pegInContract, pegInId);
    }

    function _readClaimFrom(
        PegInContract target,
        bytes32 pegInId
    )
        internal
        view
        returns (
            address claimerAddr,
            uint256 frontedAmount,
            uint256 feeAtClaim,
            uint256 requestBlock
        )
    {
        uint256 base = _claimSlot(pegInId);
        claimerAddr = address(
            uint160(uint256(vm.load(address(target), bytes32(base))))
        );
        frontedAmount = uint256(vm.load(address(target), bytes32(base + 1)));
        feeAtClaim = uint256(vm.load(address(target), bytes32(base + 2)));
        requestBlock = uint256(vm.load(address(target), bytes32(base + 4)));
    }

    function _readGasFeeAtClaim(
        bytes32 pegInId
    ) internal view returns (uint256) {
        return
            uint256(
                vm.load(
                    address(pegInContract),
                    bytes32(_claimSlot(pegInId) + 3)
                )
            );
    }

    /// @notice Deploys a recipient that refuses RBTC, registers it, and builds a deposit to it.
    function _registerRefusingRecipient()
        internal
        returns (address recipient, bytes memory depositTx)
    {
        WalletMock wallet = new WalletMock();
        wallet.setRejectFunds(true);
        recipient = address(wallet);
        registry.harness_seedRegistration(recipient, makeAddr("registrant"), 1);
        depositTx = _depositTx(recipient, DEFAULT_AMOUNT);
    }

    /// @notice Writes a claimer directly into a claim slot, to set up ordering fixtures
    function _seedClaim(
        PegInContract target,
        bytes32 pegInId,
        address claimerAddr
    ) internal {
        vm.store(
            address(target),
            bytes32(_claimSlot(pegInId)),
            bytes32(uint256(uint160(claimerAddr)))
        );
    }

    // ---- deposit-transaction fixtures ----
    //
    // requestPegIn no longer takes an amount or a txid: it reads both out of the raw deposit
    // transaction. So every call site needs a transaction that really pays the address derived
    // for its destination, built against the SAME inputs the contract derives with — this proxy's
    // address and the bridge mock's powpeg script. A test that wants a bad claim builds a bad
    // transaction; it can no longer just pass a bad number.

    /// @notice The P2SH scriptPubkey a deposit for `rskAddr` must pay, derived exactly as
    /// PegInContract derives it.
    /// @dev Passes {IS_MAINNET_DEPLOYMENT}, the flag both the contract and the registry were
    /// deployed with. The BTC placeholders mixed into the derivation are per-network, so deriving
    /// with the other flag builds a script the contract never matches.
    function _depositPkScript(
        address rskAddr
    ) internal view returns (bytes memory) {
        return
            PegInDerivation.depositPkScript(
                rskAddr,
                address(pegInContract),
                bridgeMock.getActivePowpegRedeemScript(),
                IS_MAINNET_DEPLOYMENT
            );
    }

    /// @notice A one-input, one-output raw transaction paying `pkScript` `valueSats` satoshis.
    /// @param nonce Mixed into the input outpoint so otherwise identical deposits get distinct
    /// txids, and therefore distinct pegInIds.
    function _buildTx(
        bytes memory pkScript,
        uint64 valueSats,
        uint256 nonce
    ) internal pure returns (bytes memory) {
        bytes[] memory pkScripts = new bytes[](1);
        pkScripts[0] = pkScript;
        uint64[] memory valuesSats = new uint64[](1);
        valuesSats[0] = valueSats;
        return _buildTx(pkScripts, valuesSats, nonce);
    }

    /// @notice A one-input raw transaction with one output per entry, in the order given.
    function _buildTx(
        bytes[] memory pkScripts,
        uint64[] memory valuesSats,
        uint256 nonce
    ) internal pure returns (bytes memory) {
        bytes memory outputs;
        for (uint256 i = 0; i < pkScripts.length; ++i) {
            outputs = abi.encodePacked(
                outputs,
                _txOutput(pkScripts[i], valuesSats[i])
            );
        }
        return
            abi.encodePacked(
                hex"01000000", // version
                hex"01", // input count
                bytes32(nonce), // prevout txid
                hex"00000000", // prevout index
                hex"00", // empty scriptSig
                hex"ffffffff", // sequence
                bytes1(uint8(pkScripts.length)), // output count
                outputs,
                hex"00000000" // locktime
            );
    }

    function _txOutput(
        bytes memory pkScript,
        uint64 valueSats
    ) private pure returns (bytes memory) {
        bytes memory valueLe = new bytes(8);
        uint64 v = valueSats;
        for (uint256 i = 0; i < 8; ++i) {
            valueLe[i] = bytes1(uint8(v & 0xFF));
            v >>= 8;
        }
        return
            abi.encodePacked(valueLe, bytes1(uint8(pkScript.length)), pkScript);
    }

    /// @notice A deposit transaction paying `rskAddr`'s derived address `amount` wei worth of BTC.
    function _depositTx(
        address rskAddr,
        uint256 amount,
        uint256 nonce
    ) internal view returns (bytes memory) {
        return _buildTx(_depositPkScript(rskAddr), _toSats(amount), nonce);
    }

    function _depositTx(
        address rskAddr,
        uint256 amount
    ) internal view returns (bytes memory) {
        return _depositTx(rskAddr, amount, DEFAULT_TX_NONCE);
    }

    /// @notice A Flyover OP_RETURN payload:
    /// `magic:1 (0xF0) | version:1 (1) | destContract:20 | maxGasLimit:4 (big-endian) | callData`
    function _callPayload(
        address destination,
        uint32 maxGasLimit,
        bytes memory callData
    ) internal pure returns (bytes memory) {
        return
            abi.encodePacked(
                bytes1(0xF0),
                uint8(1),
                destination,
                maxGasLimit,
                callData
            );
    }

    /// @notice An OP_RETURN script that pushes `data` with a direct push, or with OP_PUSHDATA1
    /// when it is longer than 75 bytes.
    function _opReturnScript(
        bytes memory data
    ) internal pure returns (bytes memory) {
        if (data.length <= 75) {
            return abi.encodePacked(hex"6a", uint8(data.length), data);
        }
        return abi.encodePacked(hex"6a4c", uint8(data.length), data);
    }

    /// @notice A deposit to `rskAddr`'s derived address followed by an output with `script`.
    function _depositTxWithScript(
        address rskAddr,
        uint256 amount,
        bytes memory script
    ) internal view returns (bytes memory) {
        bytes[] memory pkScripts = new bytes[](2);
        pkScripts[0] = _depositPkScript(rskAddr);
        pkScripts[1] = script;
        uint64[] memory valuesSats = new uint64[](2);
        valuesSats[0] = _toSats(amount);
        valuesSats[1] = 0;
        return _buildTx(pkScripts, valuesSats, DEFAULT_TX_NONCE);
    }

    /// @notice A deposit to `rskAddr`'s derived address with a Flyover OP_RETURN after it.
    function _depositTxWithCall(
        address rskAddr,
        uint256 amount,
        address destination,
        uint32 maxGasLimit,
        bytes memory callData
    ) internal view returns (bytes memory) {
        return
            _depositTxWithScript(
                rskAddr,
                amount,
                _opReturnScript(
                    _callPayload(destination, maxGasLimit, callData)
                )
            );
    }

    /// @notice The default deposit fixture: DEFAULT_AMOUNT paid to rskUser's derived address.
    function _defaultTx() internal view returns (bytes memory) {
        return _depositTx(rskUser, DEFAULT_AMOUNT);
    }

    /// @notice A confirmed transaction that pays no address this protocol derives — the
    /// "any confirmed txid" an attacker would reach for.
    function _unrelatedTx() internal pure returns (bytes memory) {
        // Plain P2PKH to an arbitrary hash160, 1 BTC.
        bytes memory pkScript = abi.encodePacked(
            hex"76a914",
            bytes20(uint160(0xDEADBEEF)),
            hex"88ac"
        );
        return _buildTx(pkScript, 100_000_000, 7);
    }

    function _toSats(uint256 amountWei) internal pure returns (uint64) {
        require(
            amountWei % Flyover.SAT_TO_WEI_CONVERSION == 0,
            "fixture amount is not a whole number of satoshis"
        );
        return uint64(amountWei / Flyover.SAT_TO_WEI_CONVERSION);
    }

    // ---- call helpers ----

    function _emptyBranch() internal pure returns (bytes32[] memory) {
        return new bytes32[](0);
    }

    /// @notice Claims `btcTx`, which must already pay the address derived for `rskAddr`.
    function _requestPegInTx(
        address caller,
        address rskAddr,
        bytes memory btcTx,
        uint256 value
    ) internal returns (bytes32) {
        vm.prank(caller);
        return
            pegInContract.requestPegIn{value: value}(
                rskAddr,
                btcTx,
                bytes32(0),
                0,
                _emptyBranch()
            );
    }

    /// @notice What `caller` must front to claim `btcTx`, read as the LPS reads it: from the
    /// IncorrectFronting revert of a call with no value
    function _fronting(
        address caller,
        address rskAddr,
        bytes memory btcTx
    ) internal returns (uint256) {
        vm.prank(caller);
        try
            pegInContract.requestPegIn(
                rskAddr,
                btcTx,
                bytes32(0),
                0,
                _emptyBranch()
            )
        {
            revert("a claim with no value must revert");
        } catch (bytes memory reason) {
            return this.decodeIncorrectFronting(reason);
        }
    }

    /// @notice Returns `expected` from an IncorrectFronting revert, and fails on any other revert
    function decodeIncorrectFronting(
        bytes calldata reason
    ) external pure returns (uint256 expected) {
        require(
            bytes4(reason) == IPegInCommitFirst.IncorrectFronting.selector,
            "not IncorrectFronting"
        );
        (expected, ) = abi.decode(reason[4:], (uint256, uint256));
    }

    /// @notice Builds the deposit fixture for `amount` and claims it.
    function _requestPegIn(
        address caller,
        address rskAddr,
        uint256 amount,
        uint256 value
    ) internal returns (bytes32) {
        return
            _requestPegInTx(
                caller,
                rskAddr,
                _depositTx(rskAddr, amount),
                value
            );
    }

    function _expectedFee(uint256 amount) internal pure returns (uint256) {
        return
            DEFAULT_FIXED_FEE +
            (amount * DEFAULT_PERCENTAGE_FEE) /
            BASIS_POINTS;
    }

    struct Claim {
        address claimer;
        bool success;
        uint256 frontedAmount;
        uint256 feeAtClaim;
        uint256 gasFeeAtClaim;
        uint256 requestBlock;
    }

    function _getClaim(
        bytes32 pegInId
    ) internal view returns (Claim memory claim) {
        (
            claim.claimer,
            claim.success,
            claim.frontedAmount,
            claim.feeAtClaim,
            claim.gasFeeAtClaim,
            claim.requestBlock
        ) = IPegInCommitFirst(address(pegInContract)).getPegInClaim(pegInId);
    }

    function _assertNoLpClaim(
        Claim memory claim,
        address expectedClaimer
    ) internal pure {
        assertEq(claim.claimer, expectedClaimer, "claimer");
        assertFalse(claim.success, "no payment");
        assertEq(claim.frontedAmount, 0, "no fronted amount");
        assertEq(claim.feeAtClaim, 0, "no fee snapshot");
        assertEq(claim.gasFeeAtClaim, 0, "no gas fee snapshot");
        assertEq(claim.requestBlock, 0, "no claim block");
    }
}
