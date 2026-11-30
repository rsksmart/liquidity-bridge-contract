// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {ResolvePegInTestBase} from "./ResolvePegInTestBase.sol";
import {RecordingDestination} from "./CallDestinationMocks.sol";

/// @notice Setup and helpers shared by the requestPegIn contract-call unit and fuzz tests
abstract contract RequestPegInContractCallTestBase is ResolvePegInTestBase {
    uint32 internal constant CALL_GAS = 100_000;
    uint256 internal constant GAS_PRICE = 0.06 gwei;
    uint256 internal constant BASE_FEE = 0.06 gwei;
    bytes internal constant CALL_DATA = hex"d0e30db0"; // deposit()

    RecordingDestination internal recorder;

    function setUp() public override {
        super.setUp();
        recorder = new RecordingDestination();
        vm.fee(BASE_FEE);
        vm.txGasPrice(GAS_PRICE);
    }

    // ---- helpers ----

    /// @dev min(amount, maxAmount) - pegInFee for the default deposit
    function _expected() internal pure returns (uint256) {
        return DEFAULT_AMOUNT - _expectedFee(DEFAULT_AMOUNT);
    }

    /// @dev What the LP fronts and the destination receives, read from a simulation
    function _netToUser(bytes memory depositTx) internal returns (uint256) {
        return _fronting(claimer, rskUser, depositTx);
    }

    /// @dev The gasFee for depositTx at the current gas price, read from a simulation
    function _gasFee(bytes memory depositTx) internal returns (uint256) {
        return _expected() - _netToUser(depositTx);
    }

    /// @dev tx.gasprice capped at DEFAULT_MAX_GAS_PRICE_ABOVE_BASE_FEE above block.basefee
    function _cappedGasPrice() internal view returns (uint256) {
        uint256 cap = (block.basefee *
            (10_000 + DEFAULT_MAX_GAS_PRICE_ABOVE_BASE_FEE)) / 10_000;
        return tx.gasprice < cap ? tx.gasprice : cap;
    }

    function _callTx(
        address destination,
        uint32 maxGasLimit
    ) internal view returns (bytes memory) {
        return
            _depositTxWithCall(
                rskUser,
                DEFAULT_AMOUNT,
                destination,
                maxGasLimit,
                CALL_DATA
            );
    }

    function _claimSuccess(bytes32 pegInId) internal view returns (bool) {
        return
            (uint256(
                vm.load(address(pegInContract), bytes32(_claimSlot(pegInId)))
            ) >> 160) &
                0xff ==
            1;
    }
}
