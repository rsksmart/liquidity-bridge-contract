// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {ILegacyLiquidityBridgeContract as LiquidityBridgeContract} from "../interfaces/ILegacy.sol";

// Test contract: its functions exist only for tests, so they are not declared in an interface.
// solhint-disable comprehensive-interface
contract Mock {
    int256 private _status;
    uint256 public balance;

    error MockError();

    function set(int256 s) external payable {
        _status = s;
    }

    function callRegister(address payable lbcAddress) external payable {
        LiquidityBridgeContract lbc = LiquidityBridgeContract(lbcAddress);
        lbc.register{value: msg.value}(
            "First contract",
            "http://localhost/api",
            true,
            "both"
        );
    }

    function check() external view returns (int256) {
        return _status;
    }

    function fail() external pure {
        revert MockError();
    }
}
