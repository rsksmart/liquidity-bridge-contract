// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

// Test contract: its functions exist only for tests, so they are not declared in an interface.
/* solhint-disable comprehensive-interface */
// Test contract: raw calls are how it re-enters the contract under test.
/* solhint-disable avoid-low-level-calls */
contract ReentrancyCaller {

    bytes public data;
    bytes private _reason;

    event ReentrancyReverted(bytes reason);

    function reentrantCall() external payable {
       (bool success, bytes memory reason) = msg.sender.call(data);
        if (!success) {
            emit ReentrancyReverted(reason);
            _reason = reason;
        }
    }

    function setData(bytes calldata data_) external {
        data = data_;
    }

    function getRevertReason() external view returns (bytes memory) {
        return _reason;
    }
}
/* solhint-enable comprehensive-interface */
/* solhint-enable avoid-low-level-calls */
