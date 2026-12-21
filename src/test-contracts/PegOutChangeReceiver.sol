// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {IPegOut} from "../interfaces/IPegOut.sol";
import {Quotes} from "../libraries/Quotes.sol";


contract PegOutChangeReceiver {

    Quotes.PegOutQuote private _quote;
    bytes private _signature;
    bool private _fail;
    bool private _acceptFunds;

    error SomeError();

    constructor() {
        _fail = false;
    }

    // Test receiver: its receive() is the behavior under test, so it is complex and not in an interface.
    // solhint-disable-next-line comprehensive-interface, no-complex-fallback
    receive() external payable {
        if (_acceptFunds) {
            return;
        }
        if (_fail) {
            revert SomeError();
        }
        IPegOut(msg.sender).depositPegOut{value: 0}(_quote, _signature);
    }

    // Test contract: its functions exist only for tests, so they are not declared in an interface.
    // solhint-disable-next-line comprehensive-interface
    function setFail(bool fail) external {
        _fail = fail;
    }

    /// @notice When true, receive() accepts ETH without reverting or reentering (for withdraw-to-self tests)
    // Test contract: its functions exist only for tests, so they are not declared in an interface.
    // solhint-disable-next-line comprehensive-interface
    function setAcceptFunds(bool accept) external {
        _acceptFunds = accept;
    }

    // Test contract: its functions exist only for tests, so they are not declared in an interface.
    // solhint-disable-next-line comprehensive-interface
    function setPegOut(
        Quotes.PegOutQuote calldata quote,
        bytes calldata signature
    ) external {
        _quote = quote;
        _signature = signature;
    }
}
