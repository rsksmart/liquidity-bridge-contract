// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {ICollateralManagement} from "../interfaces/ICollateralManagement.sol";
import {Flyover} from "../libraries/Flyover.sol";
import {Quotes} from "../libraries/Quotes.sol";

// Test contract: its helper functions exist only for tests, so they are not declared in an interface.
/* solhint-disable comprehensive-interface */
contract CollateralManagementMock is ICollateralManagement {

    uint256 private _balance;
    /// @dev When true, {globalSlash} reverts so callers can exercise skip paths.
    bool public globalSlashReverts = true;
    /// @dev Incremented on each successful {globalSlash} call.
    uint256 public globalSlashCalls;
    uint256 public lastGlobalSlashTotal;
    /// @dev Incremented on each successful {globalSlashPegIn} call.
    uint256 public globalSlashPegInCalls;
    uint256 public lastGlobalSlashPegInTotal;

    /// @dev Stub revert used by PegOutEscrow tests that expect GlobalSlashSkipped.
    error GlobalSlashStubReverts();

    function setGlobalSlashReverts(bool reverts_) external {
        globalSlashReverts = reverts_;
    }

    function addPegInCollateralTo(address) external payable {
        _balance += msg.value;
    }

    function addPegInCollateral() external payable {
        _balance += msg.value;
    }

    function addPegOutCollateralTo(address) external payable {
        _balance += msg.value;
    }

    function addPegOutCollateral() external payable {
        _balance += msg.value;
    }

    function slashPegInCollateral(address, Quotes.PegInQuote calldata, bytes32) external {
        emit Penalized(address(0), address(0), bytes32(0), Flyover.ProviderType.PegOut, 0, 0);
    }

    function slashPegOutCollateral(address, Quotes.PegOutQuote calldata, bytes32) external {
        emit Penalized(address(0), address(0), bytes32(0), Flyover.ProviderType.PegOut, 0, 0);
    }

    function globalSlash(uint256 total) external {
        if (globalSlashReverts) {
            revert GlobalSlashStubReverts();
        }
        ++globalSlashCalls;
        lastGlobalSlashTotal = total;
    }

    function globalSlashPegIn(uint256 total) external {
        if (globalSlashReverts) {
            revert GlobalSlashStubReverts();
        }
        ++globalSlashPegInCalls;
        lastGlobalSlashPegInTotal = total;
    }

    function withdrawRewards() external {
        emit RewardsWithdrawn(msg.sender, msg.sender, 0);
    }

    function withdrawRewards(address payable to) external {
        emit RewardsWithdrawn(msg.sender, to, 0);
    }

    function withdrawCollateral() external {
        emit WithdrawCollateral(msg.sender, msg.sender, 0);
    }

    function withdrawCollateral(address payable to) external {
        emit WithdrawCollateral(msg.sender, to, 0);
    }

    function resign() external {
        emit Resigned(address(0));
    }

    function getRewards(address) external pure returns (uint256) {
        return 0;
    }

    function getPenalties() external pure returns (uint256) {
        return 0;
    }

    function getPegInCollateral(address) external pure returns (uint256) {
        return 10 ether;
    }

    function getPegOutCollateral(address) external pure returns (uint256) {
        return 10 ether;
    }

    function getResignationBlock(address) external pure returns (uint256) {
        return 0;
    }

    function getRewardPercentage() external pure returns (uint256) {
        return 0;
    }

    function getResignDelayInBlocks() external pure returns (uint256) {
        return 0;
    }

    function getMinCollateral() external pure returns (uint256) {
        return 0.006 ether;
    }

    function isRegistered(Flyover.ProviderType, address) external pure returns (bool) {
        return true;
    }

    function isCollateralSufficient(Flyover.ProviderType, address) external pure returns (bool) {
        return true;
    }

    function pauseStatus()
        external
        pure
        returns (bool isPaused, string memory reason, uint64 since)
    {
        return (false, "", 0);
    }
}
/* solhint-enable comprehensive-interface */
