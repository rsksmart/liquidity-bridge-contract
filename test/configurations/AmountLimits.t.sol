// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {ConfigurationsTestBase} from "./ConfigurationsTestBase.sol";
import {FlyoverConfigurations} from "../../src/FlyoverConfigurations.sol";
import {IFlyoverConfigurations} from "../../src/interfaces/IFlyoverConfigurations.sol";

/// @title AmountLimitsTest
/// @notice The minAmount and maxAmount checks of a configuration change
contract AmountLimitsTest is ConfigurationsTestBase {
    function setUp() public {
        _deploy();
    }

    function test_queueChange_rejects_minAmount_equal_to_fee() public {
        IFlyoverConfigurations.PegInConfiguration memory c = _altConfig();
        c.percentageFee = 0;
        c.minAmount = c.fixedFee;
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                FlyoverConfigurations.MinAmountDoesNotCoverFee.selector,
                c.minAmount,
                c.minAmount
            )
        );
        config.queueChange(c);
    }

    function test_queueChange_rejects_minAmount_not_whole_satoshi() public {
        IFlyoverConfigurations.PegInConfiguration memory c = _altConfig();
        c.minAmount = 0.002 ether + 1;
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                FlyoverConfigurations.NotWholeSatoshi.selector,
                FlyoverConfigurations.Field.MinAmount,
                c.minAmount
            )
        );
        config.queueChange(c);
    }

    function test_queueChange_rejects_maxAmount_not_whole_satoshi() public {
        IFlyoverConfigurations.PegInConfiguration memory c = _altConfig();
        c.maxAmount = 200 ether + 1;
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                FlyoverConfigurations.NotWholeSatoshi.selector,
                FlyoverConfigurations.Field.MaxAmount,
                c.maxAmount
            )
        );
        config.queueChange(c);
    }
}
