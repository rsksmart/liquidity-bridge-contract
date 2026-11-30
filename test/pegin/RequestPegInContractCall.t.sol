// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {RequestPegInContractCallTestBase} from "./RequestPegInContractCallTestBase.sol";
import {IPegInCommitFirst} from "../../src/interfaces/IPegInCommitFirst.sol";
import {RevertingDestination, GasBurningDestination, ReentrantDestination, LargeReturnDestination} from "./CallDestinationMocks.sol";
import {Vm} from "forge-std/Vm.sol";

/// @title requestPegIn contract call and gas fee, and their settlement
/// @dev Each test reads the gas fee from a simulation right before the claim. The test EVM charges
/// less for an account or storage slot that the same test already used, and Rootstock does not,
/// so setup that touches the contracts requestPegIn uses must come before the simulation.
contract RequestPegInContractCallTest is RequestPegInContractCallTestBase {
    // ---- the call ----

    function test_call_deliversValueAndCallData_andRecordsTheFee() public {
        bytes memory depositTx = _callTx(address(recorder), CALL_GAS);
        bytes32 pegInId = _pegInIdForTx(rskUser, depositTx);
        uint256 gasFee = _gasFee(depositTx);
        uint256 netToUser = _expected() - gasFee;

        vm.expectEmit(true, true, true, true);
        emit IPegInCommitFirst.PegInRequested(
            pegInId,
            claimer,
            rskUser,
            DEFAULT_AMOUNT,
            netToUser,
            true,
            address(recorder),
            gasFee
        );
        _requestPegInTx(claimer, rskUser, depositTx, netToUser);

        assertEq(
            recorder.receivedValue(),
            netToUser,
            "destination gets what the LP fronts"
        );
        assertEq(
            recorder.receivedData(),
            CALL_DATA,
            "callData is delivered unchanged"
        );
        assertEq(
            rskUser.balance,
            0,
            "rskAddr is not paid when the call succeeds"
        );
        (, uint256 frontedAmount, uint256 feeAtClaim, ) = _readClaim(pegInId);
        assertEq(frontedAmount, netToUser);
        assertEq(feeAtClaim, _expectedFee(DEFAULT_AMOUNT));
        assertEq(_readGasFeeAtClaim(pegInId), gasFee);
        assertEq(_balance(claimer), 0, "the LP is repaid only at settlement");
        assertTrue(_claimSuccess(pegInId));
    }

    function test_call_destinationGetsAtLeastMaxGasLimit() public {
        bytes memory depositTx = _callTx(address(recorder), CALL_GAS);
        _requestPegInTx(claimer, rskUser, depositTx, _netToUser(depositTx));
        assertGe(recorder.gasAtEntry(), CALL_GAS);
    }

    // ---- the gas fee ----

    /// @notice The gas fee is the same amount of gas at any gas price
    function test_gasFee_isTheSameGasAtAnyPrice() public {
        bytes memory depositTx = _callTx(address(recorder), CALL_GAS);
        bytes32 pegInId = _pegInIdForTx(rskUser, depositTx);
        uint256 gasFee = _gasFee(depositTx);
        assertEq(gasFee % GAS_PRICE, 0);
        uint256 gas = gasFee / GAS_PRICE;

        vm.fee(1 gwei);
        vm.txGasPrice(1 gwei);
        _requestPegInTx(
            claimer,
            rskUser,
            depositTx,
            _expected() - gas * 1 gwei
        );

        assertEq(_readGasFeeAtClaim(pegInId), gas * 1 gwei);
    }

    function test_gasFee_includesTheRequestedGas() public {
        uint256 smallCall = _gasFee(_callTx(address(recorder), CALL_GAS));
        uint256 largeCall = _gasFee(_callTx(address(recorder), 2 * CALL_GAS));
        // The two OP_RETURNs differ in a few calldata bytes, so allow 100 gas
        assertApproxEqAbs(
            largeCall - smallCall,
            uint256(CALL_GAS) * GAS_PRICE,
            100 * GAS_PRICE
        );
    }

    /// @notice A larger deposit transaction costs the LP more gas, and the user pays for it
    function test_gasFee_growsWithTheDepositTransaction() public {
        uint256 smallTxFee = _gasFee(_depositTx(rskUser, DEFAULT_AMOUNT));
        uint256 largeTxFee = _gasFee(_depositTxWithExtraOutputs(30));
        assertGt(largeTxFee, smallTxFee);
    }

    /// @notice The bridge call costs more gas with each new BTC block, but the gas fee stays the
    /// same, so the LP's simulation still gives the right msg.value
    function test_gasFee_ignoresTheBridgeCallGas() public {
        bytes memory depositTx = _callTx(address(recorder), CALL_GAS);
        bytes32 pegInId = _pegInIdForTx(rskUser, depositTx);
        bridgeMock.setConfirmationsGasBurn(0);
        uint256 gasFee = _gasFee(depositTx);

        bridgeMock.setConfirmationsGasBurn(50_000);
        _requestPegInTx(claimer, rskUser, depositTx, _expected() - gasFee);

        assertEq(_readGasFeeAtClaim(pegInId), gasFee);
    }

    /// @notice Bytes after the arguments, which the ABI decoder ignores, do not raise the gas fee
    function test_gasFee_ignoresBytesAfterTheArguments() public {
        bytes memory depositTx = _depositTx(rskUser, DEFAULT_AMOUNT);
        bytes32 pegInId = _pegInIdForTx(rskUser, depositTx);
        bytes memory paddedCall = bytes.concat(
            _requestPegInCall(depositTx, _emptyBranch()),
            new bytes(10_000)
        );
        uint256 gasFee = _gasFee(depositTx);

        vm.prank(claimer);
        (bool success, ) = address(pegInContract).call{
            value: _expected() - gasFee
        }(paddedCall);

        assertTrue(success, "the padded claim needs the same msg.value");
        assertEq(_readGasFeeAtClaim(pegInId), gasFee);
    }

    /// @notice _FIXED_REQUEST_GAS covers the merkle hashes, so they do not change the gas fee
    function test_gasFee_doesNotChangeWithTheMerkleHashes() public {
        bytes memory depositTx = _depositTx(rskUser, DEFAULT_AMOUNT);
        assertEq(
            _gasFeeWithBranch(depositTx, new bytes32[](2)),
            _gasFeeWithBranch(depositTx, _emptyBranch())
        );
    }

    /// @notice The gas fee covers what the LP pays for the transaction, on the costliest paths
    function test_gasFee_coversTheLpGas_paymentToNewAccount() public {
        _assertCoversLpGas(rskUser, _depositTx(rskUser, DEFAULT_AMOUNT));
    }

    function test_gasFee_coversTheLpGas_refusedPayment() public {
        (
            address recipient,
            bytes memory depositTx
        ) = _registerRefusingRecipient();
        _assertCoversLpGas(recipient, depositTx);
    }

    function test_gasFee_coversTheLpGas_failedCall() public {
        _assertCoversLpGas(
            rskUser,
            _callTx(address(new RevertingDestination()), CALL_GAS)
        );
    }

    function test_gasFeeAboveExpected_reverts() public {
        uint256 gasPrice = _expected() / 100_000;
        vm.fee(gasPrice);
        vm.txGasPrice(gasPrice);
        bytes memory depositTx = _callTx(address(recorder), CALL_GAS);
        vm.expectPartialRevert(IPegInCommitFirst.GasFeeTooHigh.selector);
        _requestPegInTx(claimer, rskUser, depositTx, _expected());
    }

    function test_gasPriceAboveTheCap_chargesTheCap() public {
        bytes memory depositTx = _callTx(address(recorder), CALL_GAS);
        bytes32 pegInId = _pegInIdForTx(rskUser, depositTx);
        uint256 gas = _gasFee(depositTx) / GAS_PRICE;

        vm.txGasPrice(1 gwei);
        // 20% above the 0.06 gwei base fee
        uint256 gasFee = gas * 0.072 gwei;
        _requestPegInTx(claimer, rskUser, depositTx, _expected() - gasFee);
        assertEq(_readGasFeeAtClaim(pegInId), gasFee);
    }

    function test_zeroGasPriceAboveBaseFee_chargesTheBaseFee() public {
        configurations.setMaxGasPriceAboveBaseFee(0);
        bytes memory depositTx = _callTx(address(recorder), CALL_GAS);
        bytes32 pegInId = _pegInIdForTx(rskUser, depositTx);
        uint256 gas = _gasFee(depositTx) / GAS_PRICE;

        vm.txGasPrice(0.07 gwei);
        uint256 gasFee = gas * BASE_FEE;
        _requestPegInTx(claimer, rskUser, depositTx, _expected() - gasFee);
        assertEq(_readGasFeeAtClaim(pegInId), gasFee);
    }

    function test_tooLittleGas_revertsInsufficientCallGas() public {
        bytes memory depositTx = _callTx(address(recorder), CALL_GAS);
        uint256 value = _netToUser(depositTx);
        vm.prank(claimer);
        vm.expectPartialRevert(IPegInCommitFirst.InsufficientCallGas.selector);
        pegInContract.requestPegIn{value: value, gas: 400_000}(
            rskUser,
            depositTx,
            bytes32(0),
            0,
            _emptyBranch()
        );
    }

    /// @notice Without an OP_RETURN, the user pays for the gas by the same rule as for a contract
    /// call, with 2,300 as the requested gas
    function test_plainPayment_chargesTheGas() public {
        bytes memory depositTx = _depositTx(rskUser, DEFAULT_AMOUNT);
        bytes32 pegInId = _pegInIdForTx(rskUser, depositTx);
        uint256 gasFee = _gasFee(depositTx);
        uint256 balanceBefore = rskUser.balance;

        _requestPegInTx(claimer, rskUser, depositTx, _expected() - gasFee);

        assertGt(gasFee, 0);
        assertEq(rskUser.balance - balanceBefore, _expected() - gasFee);
        assertEq(_readGasFeeAtClaim(pegInId), gasFee);
    }

    // ---- the call fails ----

    function _assertFailedCall(address destination) internal {
        bytes memory depositTx = _callTx(destination, CALL_GAS);
        bytes32 pegInId = _pegInIdForTx(rskUser, depositTx);
        uint256 gasFee = _gasFee(depositTx);
        uint256 netToUser = _expected() - gasFee;

        vm.expectEmit(true, true, true, true);
        emit IPegInCommitFirst.PegInRequested(
            pegInId,
            claimer,
            rskUser,
            DEFAULT_AMOUNT,
            netToUser,
            false,
            destination,
            gasFee
        );
        _requestPegInTx(claimer, rskUser, depositTx, netToUser);

        assertFalse(_claimSuccess(pegInId));
        (, uint256 frontedAmount, , ) = _readClaim(pegInId);
        assertEq(frontedAmount, 0);
        assertEq(
            _readGasFeeAtClaim(pegInId),
            gasFee,
            "the LP is still owed the gas fee"
        );
        assertEq(_balance(claimer), netToUser, "the LP keeps all it fronted");
        assertEq(destination.balance, 0);
    }

    function test_revertingDestination_marksTheClaimFailed() public {
        _assertFailedCall(address(new RevertingDestination()));
    }

    function test_gasBurningDestination_marksTheClaimFailed() public {
        _assertFailedCall(address(new GasBurningDestination()));
    }

    /// @notice The destination re-enters during the call, and only the reentrancy guard stops
    /// it: the destination succeeds only when the re-entry fails with ReentrancyGuardReentrantCall
    function test_reentrantDestination_isBlockedByTheGuard() public {
        ReentrantDestination destination = new ReentrantDestination(
            address(pegInContract)
        );
        bytes memory depositTx = _callTx(address(destination), CALL_GAS);
        bytes32 pegInId = _pegInIdForTx(rskUser, depositTx);
        uint256 netToUser = _netToUser(depositTx);

        _requestPegInTx(claimer, rskUser, depositTx, netToUser);

        assertTrue(destination.reentryBlockedByGuard());
        assertTrue(_claimSuccess(pegInId));
        assertEq(address(destination).balance, netToUser);
    }

    function test_largeReturn_doesNotBreakTheClaim() public {
        LargeReturnDestination destination = new LargeReturnDestination();
        bytes memory depositTx = _callTx(address(destination), CALL_GAS);
        bytes32 pegInId = _pegInIdForTx(rskUser, depositTx);
        _requestPegInTx(claimer, rskUser, depositTx, _netToUser(depositTx));
        assertTrue(_claimSuccess(pegInId));
    }

    function test_addressOnlyPayload_sendsTheValue() public {
        address wallet = makeAddr("secondAddress");
        bytes memory depositTx = _depositTxWithCall(
            rskUser,
            DEFAULT_AMOUNT,
            wallet,
            2300,
            ""
        );
        uint256 netToUser = _netToUser(depositTx);
        _requestPegInTx(claimer, rskUser, depositTx, netToUser);
        assertEq(wallet.balance, netToUser);
    }

    // ---- settlement ----

    function test_settle_afterFailedCall_repaysOnlyTheFees_andPaysTheRestToRskAddr()
        public
    {
        RevertingDestination destination = new RevertingDestination();
        bytes memory depositTx = _callTx(address(destination), CALL_GAS);
        uint256 gasFee = _gasFee(depositTx);
        uint256 fees = _expectedFee(DEFAULT_AMOUNT) + gasFee;
        uint256 netToUser = _expected() - gasFee;
        bytes32 pegInId = _requestPegInTx(
            claimer,
            rskUser,
            depositTx,
            netToUser
        );
        bridgeMock.setPegin{value: DEFAULT_AMOUNT}(_derivationHash(rskUser));
        uint256 registrantFee = 1e14;

        _resolve(thirdPartyCaller(), rskUser, depositTx);

        assertTrue(_isSettled(pegInId));
        assertEq(_balance(claimer), netToUser + fees - registrantFee);
        assertEq(
            rskUser.balance,
            DEFAULT_AMOUNT - fees,
            "rskAddr, the refund address, gets the rest"
        );
    }

    // ---- helpers ----

    function thirdPartyCaller() internal returns (address) {
        return makeAddr("thirdParty");
    }

    /// @dev The deposit to rskUser followed by `count` outputs to another script
    function _depositTxWithExtraOutputs(
        uint256 count
    ) internal view returns (bytes memory) {
        bytes[] memory pkScripts = new bytes[](count + 1);
        uint64[] memory valuesSats = new uint64[](count + 1);
        pkScripts[0] = _depositPkScript(rskUser);
        valuesSats[0] = _toSats(DEFAULT_AMOUNT);
        for (uint256 i = 1; i <= count; ++i) {
            pkScripts[i] = hex"51";
            valuesSats[i] = 1000;
        }
        return _buildTx(pkScripts, valuesSats, DEFAULT_TX_NONCE);
    }

    function _requestPegInCall(
        bytes memory depositTx,
        bytes32[] memory merkleBranchHashes
    ) internal view returns (bytes memory) {
        return
            abi.encodeCall(
                pegInContract.requestPegIn,
                (rskUser, depositTx, bytes32(0), 0, merkleBranchHashes)
            );
    }

    /// @dev The gas fee read from a simulation that passes merkleBranchHashes
    function _gasFeeWithBranch(
        bytes memory depositTx,
        bytes32[] memory merkleBranchHashes
    ) internal returns (uint256) {
        vm.prank(claimer);
        (bool success, bytes memory reason) = address(pegInContract).call(
            _requestPegInCall(depositTx, merkleBranchHashes)
        );
        assertFalse(success, "a claim with no value must revert");
        return _expected() - this.decodeIncorrectFronting(reason);
    }

    /// @dev Claims depositTx and checks that the gas charged is at least the gas the LP paid: the
    /// 21,000 base cost, the calldata and the execution
    function _assertCoversLpGas(
        address rskAddr,
        bytes memory depositTx
    ) internal {
        uint256 netToUser = _fronting(claimer, rskAddr, depositTx);
        uint256 chargedGas = (_expected() - netToUser) / _cappedGasPrice();
        bytes memory callData = abi.encodeCall(
            pegInContract.requestPegIn,
            (rskAddr, depositTx, bytes32(0), 0, _emptyBranch())
        );

        vm.prank(claimer);
        (bool success, ) = address(pegInContract).call{value: netToUser}(
            callData
        );
        assertTrue(success, "the claim goes through");
        Vm.Gas memory gas = vm.lastCallGas();

        uint256 lpGas = 21_000 + _calldataGas(callData) + gas.gasTotalUsed;
        assertGe(chargedGas, lpGas, "the gas fee covers the LP's gas");
    }

    /// @dev Rootstock calldata cost: 16 gas per non-zero byte and 4 per zero byte
    function _calldataGas(
        bytes memory data
    ) internal pure returns (uint256 gas) {
        for (uint256 i; i < data.length; ++i) {
            gas += data[i] == 0 ? 4 : 16;
        }
    }
}
