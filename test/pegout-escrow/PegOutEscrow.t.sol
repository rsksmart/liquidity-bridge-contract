// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {PegOutEscrow} from "../../src/PegOutEscrow.sol";
import {PegOutContract} from "../../src/PegOutContract.sol";
import {CollateralManagementContract} from "../../src/CollateralManagement.sol";
import {FlyoverDiscovery} from "../../src/FlyoverDiscovery.sol";
import {PauseRegistry} from "../../src/PauseRegistry.sol";
import {ICollateralManagement} from "../../src/interfaces/ICollateralManagement.sol";
import {IPegOut} from "../../src/interfaces/IPegOut.sol";
import {IPegOutEscrow} from "../../src/interfaces/IPegOutEscrow.sol";
import {IFlyoverConfigurations} from "../../src/interfaces/IFlyoverConfigurations.sol";
import {IPauseRegistry} from "../../src/interfaces/IPauseRegistry.sol";
import {Flyover} from "../../src/libraries/Flyover.sol";
import {Quotes} from "../../src/libraries/Quotes.sol";
import {SignatureValidator} from "../../src/libraries/SignatureValidator.sol";
import {BridgeMock} from "../../src/test-contracts/BridgeMock.sol";
import {CollateralManagementMock} from "../../src/test-contracts/CollateralManagementMock.sol";
import {FlyoverConfigurationsMock} from "../pegin/FlyoverConfigurationsMock.sol";

/// @title PegOutEscrow S11.1 state machine + claim gates
/// @dev Test names map to S11.1 transition / race / B-scenario ids where applicable.
/// TODO: rename tests that embed user-story ids (e.g. S13.1) once those ids are no longer needed for review.
contract PegOutEscrowTest is Test {
    /// @dev Mirrors impl-only {PegOutEscrow.EscrowPegOutChangePaid} for expectEmit.
    event EscrowPegOutChangePaid(
        bytes32 indexed requestHash,
        address indexed refundAddress,
        uint256 indexed change
    );

    uint256 internal constant FIXED_FEE = 0.001 ether;
    uint256 internal constant PERCENTAGE_FEE = 100; // 1%
    uint256 internal constant MIN_AMOUNT = 0.01 ether;
    uint256 internal constant MAX_AMOUNT = 50 ether;
    uint256 internal constant DUST = 0.001 ether;
    uint256 internal constant CLAIM_WINDOW = 1 hours;
    uint256 internal constant CLAIM_WINDOW_BLOCKS = 100;
    uint256 internal constant CALL_TIME = 2 hours;
    uint256 internal constant EXPIRE_TIME = 1 hours;
    uint256 internal constant EXPIRE_BLOCKS = 50;
    uint256 internal constant PENALTY_FEE = 0.01 ether;
    uint256 internal constant TIER_CONFIRMATIONS = 6;
    uint256 internal constant BASIS = 10_000;
    uint256 internal constant BTC_BLOCK_TIME = 3600;

    /// @dev msg.value that yields a serviceable principal near 1 ether under the seed config.
    uint256 internal constant DEFAULT_VALUE = 1.012 ether;

    /// @dev ERC-7201 PegOutEscrow storage root (matches PegOutEscrow._PEGOUT_ESCROW_STORAGE).
    bytes32 internal constant PEGOUT_ESCROW_STORAGE =
        0xb99c8d82bac3ff4ec6a3e7ff5aa17dda321aa2a152ae7dc22fe007bc5dcb3000;

    PegOutEscrow internal escrow;
    PegOutContract internal pegOut;
    FlyoverConfigurationsMock internal configurations;
    CollateralManagementMock internal collateral;
    PauseRegistry internal pauseRegistry;
    BridgeMock internal bridge;

    address internal owner;
    address internal user;
    address internal other;
    address internal lp;
    uint256 internal lpKey;
    address internal otherLp;
    uint256 internal otherLpKey;

    bytes32 internal constant BLOCK_HEADER_HASH = bytes32(uint256(1));
    uint256 internal constant PARTIAL_MERKLE_TREE = 0;
    bytes32[] internal merkleHashes;

    /// @dev Seed config maxMinerFee (snapshotted per request).
    uint256 internal constant MAX_MINER_FEE = 0.001 ether;

    bytes internal constant DEST =
        hex"0014deadbeefdeadbeefdeadbeefdeadbeefdeadbeef";

    function setUp() public {
        owner = makeAddr("owner");
        user = makeAddr("user");
        other = makeAddr("other");
        (lp, lpKey) = makeAddrAndKey("lp");
        (otherLp, otherLpKey) = makeAddrAndKey("otherLp");
        vm.deal(user, 100 ether);
        vm.deal(other, 100 ether);
        vm.deal(lp, 100 ether);
        vm.deal(otherLp, 100 ether);

        merkleHashes = new bytes32[](1);
        merkleHashes[0] = bytes32(uint256(1));

        PauseRegistry prImpl = new PauseRegistry();
        pauseRegistry = PauseRegistry(
            payable(
                address(
                    new ERC1967Proxy(
                        address(prImpl),
                        abi.encodeCall(prImpl.initialize, (0, owner))
                    )
                )
            )
        );

        configurations = new FlyoverConfigurationsMock();
        collateral = new CollateralManagementMock();

        bridge = new BridgeMock();
        PegOutContract pegOutImpl = new PegOutContract();
        pegOut = PegOutContract(
            payable(
                address(
                    new ERC1967Proxy(
                        address(pegOutImpl),
                        abi.encodeCall(
                            pegOutImpl.initialize,
                            (
                                owner,
                                payable(address(bridge)),
                                DUST,
                                address(collateral),
                                BTC_BLOCK_TIME,
                                pauseRegistry
                            )
                        )
                    )
                )
            )
        );

        PegOutEscrow impl = new PegOutEscrow();
        escrow = PegOutEscrow(
            payable(
                address(
                    new ERC1967Proxy(
                        address(impl),
                        abi.encodeCall(
                            PegOutEscrow.initialize,
                            (
                                owner,
                                uint48(0),
                                pauseRegistry,
                                address(pegOut),
                                address(collateral),
                                address(configurations)
                            )
                        )
                    )
                )
            )
        );

        vm.prank(owner);
        pegOut.setPegOutEscrow(address(escrow));

        _seedPegOutConfig();
    }

    // -------------------------------------------------------------------------
    // T0 — requestPegOut
    // -------------------------------------------------------------------------

    function test_T0_Request_NoneToRequested() public {
        (uint256 amount, uint256 callFee, uint256 change) = _expectedSplit(
            DEFAULT_VALUE
        );
        assertGt(amount, 0);
        assertEq(
            amount % Quotes.SAT_TO_WEI_CONVERSION,
            0,
            "amount sat-floored"
        );
        assertTrue(amount >= MIN_AMOUNT && amount <= MAX_AMOUNT);

        uint256 userBefore = user.balance;
        uint256 nonce = 1;
        bytes32 expectedHash = _expectedRequestHash(
            nonce,
            user,
            DEST,
            amount,
            callFee,
            MAX_MINER_FEE
        );

        vm.expectEmit(true, true, true, true, address(escrow));
        emit IPegOutEscrow.PegOutRequested(expectedHash, user, amount, DEST);

        vm.prank(user);
        bytes32 requestHash = escrow.requestPegOut{value: DEFAULT_VALUE}(
            DEST,
            user
        );

        assertEq(requestHash, expectedHash);
        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.REQUESTED)
        );
        assertEq(escrow.totalRequests(), 1);
        assertEq(escrow.requestIdAt(1), requestHash);

        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(requestHash);
        assertEq(q.value, amount);
        assertEq(q.callFee, callFee);
        assertEq(q.gasFee, MAX_MINER_FEE);
        assertEq(q.depositConfirmations, 0);
        assertEq(q.penaltyFee, PENALTY_FEE);
        assertEq(q.rskRefundAddress, user);
        assertEq(q.lbcAddress, address(pegOut));
        assertEq(q.lpRskAddress, address(0));
        assertEq(q.nonce, int64(uint64(nonce)));
        assertEq(q.depositDateLimit, uint32(block.timestamp + CLAIM_WINDOW));
        assertEq(q.transferTime, uint32(CALL_TIME));
        assertEq(
            q.expireDate,
            uint32(block.timestamp + CLAIM_WINDOW + EXPIRE_TIME)
        );
        assertEq(
            q.expireBlock,
            uint32(block.number + CLAIM_WINDOW_BLOCKS + EXPIRE_BLOCKS)
        );
        assertEq(q.transferConfirmations, uint16(TIER_CONFIRMATIONS));
        assertEq(q.depositScript, DEST);

        // Change below dust is folded into callFee (DEFAULT_VALUE residual is small).
        if (change == 0) {
            assertEq(user.balance, userBefore - DEFAULT_VALUE);
            assertEq(address(escrow).balance, amount + callFee + MAX_MINER_FEE);
        } else {
            assertEq(user.balance, userBefore - DEFAULT_VALUE + change);
            assertEq(address(escrow).balance, DEFAULT_VALUE - change);
        }
    }

    function test_requestPegOut_zeroRefundAddress_reverts() public {
        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(Flyover.InvalidAddress.selector, address(0))
        );
        escrow.requestPegOut{value: DEFAULT_VALUE}(DEST, address(0));
    }

    function test_B7_Unserviceable_EmptyDestination_StaysNone() public {
        vm.prank(user);
        vm.expectRevert(IPegOutEscrow.InvalidDestination.selector);
        escrow.requestPegOut{value: DEFAULT_VALUE}("", user);
    }

    function test_RequestPegOut_StoresEachSupportedScriptType() public {
        bytes20 h20 = hex"fdcf5430f5da7d951ff0b477ea4104f0ccafed81";
        bytes32 h32 = keccak256("program");
        bytes[5] memory scripts = [
            abi.encodePacked(hex"76a914", h20, hex"88ac"), // P2PKH
            abi.encodePacked(hex"a914", h20, hex"87"), // P2SH
            abi.encodePacked(hex"0014", h20), // P2WPKH
            abi.encodePacked(hex"0020", h32), // P2WSH
            abi.encodePacked(hex"5120", h32) // P2TR
        ];

        for (uint256 i = 0; i < scripts.length; i++) {
            vm.prank(user);
            bytes32 requestHash = escrow.requestPegOut{value: DEFAULT_VALUE}(
                scripts[i],
                user
            );
            assertEq(
                escrow.getPegOutQuote(requestHash).depositScript,
                scripts[i]
            );
        }
    }

    /// @dev An unknown length is covered by the empty-destination test. These cases have a
    /// supported length but fail the `BtcUtils` check for that length.
    function test_RequestPegOut_RevertsForUnsupportedScript() public {
        bytes20 h20 = hex"fdcf5430f5da7d951ff0b477ea4104f0ccafed81";
        bytes32 h32 = keccak256("program");
        bytes[4] memory scripts = [
            abi.encodePacked(hex"76a914", h20, hex"88ad"), // P2PKH length, wrong last opcode
            abi.encodePacked(hex"a914", h20, hex"88"), // P2SH length, wrong last opcode
            abi.encodePacked(hex"0013", h20), // P2WPKH length, wrong push length
            abi.encodePacked(hex"5220", h32) // witness version 2
        ];

        for (uint256 i = 0; i < scripts.length; i++) {
            vm.prank(user);
            vm.expectRevert(IPegOutEscrow.InvalidDestination.selector);
            escrow.requestPegOut{value: DEFAULT_VALUE}(scripts[i], user);
        }
    }

    function test_B7_Unserviceable_AmountBelowMin_StaysNone() public {
        // Tiny payment → principal below MIN_AMOUNT after fee split (includes gasFee).
        uint256 tiny = FIXED_FEE + MAX_MINER_FEE + 0.001 ether;
        (uint256 amount, , ) = _expectedSplit(tiny);
        assertLt(amount, MIN_AMOUNT);

        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.NotServiceable.selector,
                amount,
                MIN_AMOUNT,
                MAX_AMOUNT
            )
        );
        escrow.requestPegOut{value: tiny}(DEST, user);
    }

    /// @dev Unserviceable request never enters escrow, so nothing can arm a slash.
    function test_B7_Unserviceable_DoesNotArmGlobalSlash() public {
        collateral.setGlobalSlashReverts(false);
        uint256 requestsBefore = escrow.totalRequests();

        vm.prank(user);
        vm.expectRevert(IPegOutEscrow.InvalidDestination.selector);
        escrow.requestPegOut{value: DEFAULT_VALUE}("", user);

        uint256 tiny = FIXED_FEE + MAX_MINER_FEE + 0.001 ether;
        (uint256 amount, , ) = _expectedSplit(tiny);
        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.NotServiceable.selector,
                amount,
                MIN_AMOUNT,
                MAX_AMOUNT
            )
        );
        escrow.requestPegOut{value: tiny}(DEST, user);

        assertEq(escrow.totalRequests(), requestsBefore);
        assertEq(collateral.globalSlashCalls(), 0);
    }

    function test_requestPegOut_changeAtOrAboveDust_isRefunded() public {
        vm.prank(owner);
        pegOut.setDustThreshold(1 wei);

        // Pick a value whose residual after split is clearly >= 1 wei.
        uint256 value = 2 ether;
        (uint256 amount, uint256 callFee, uint256 change) = _expectedSplit(
            value
        );
        // With dust=1, residual above required is returned (not folded).
        assertGt(change, 0);

        uint256 userBefore = user.balance;
        bytes32 expectedHash = _expectedRequestHash(
            1,
            user,
            DEST,
            amount,
            callFee,
            MAX_MINER_FEE
        );

        vm.expectEmit(true, true, true, true, address(escrow));
        emit IPegOutEscrow.PegOutRequested(expectedHash, user, amount, DEST);
        vm.expectEmit(true, true, true, true, address(escrow));
        emit EscrowPegOutChangePaid(expectedHash, user, change);

        vm.prank(user);
        bytes32 requestHash = escrow.requestPegOut{value: value}(DEST, user);

        assertEq(user.balance, userBefore - value + change);
        assertEq(address(escrow).balance, amount + callFee + MAX_MINER_FEE);
        assertEq(escrow.getPegOutQuote(requestHash).callFee, callFee);
    }

    function test_requestPegOut_changeBelowDust_foldedIntoCallFee() public {
        vm.prank(owner);
        pegOut.setDustThreshold(type(uint256).max);

        uint256 value = 2 ether;
        (
            uint256 amount,
            uint256 baseCallFee,
            uint256 residual
        ) = _expectedSplitBeforeDust(value);
        assertGt(residual, 0);

        uint256 userBefore = user.balance;

        vm.prank(user);
        bytes32 requestHash = escrow.requestPegOut{value: value}(DEST, user);

        // No change refunded; residual absorbed into callFee.
        assertEq(user.balance, userBefore - value);
        assertEq(address(escrow).balance, value);

        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(requestHash);
        assertEq(q.value, amount);
        assertEq(q.callFee, baseCallFee + residual);
    }

    // -------------------------------------------------------------------------
    // T1 / B6 — cancelPegOut
    // -------------------------------------------------------------------------

    function test_T1_Cancel_RequestedToCancelled() public {
        vm.prank(user);
        bytes32 requestHash = escrow.requestPegOut{value: DEFAULT_VALUE}(
            DEST,
            user
        );

        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(requestHash);
        uint256 payout = q.value + q.callFee + q.gasFee;
        uint256 userBefore = user.balance;
        uint256 escrowBefore = address(escrow).balance;

        vm.expectEmit(true, false, false, true, address(escrow));
        emit IPegOutEscrow.PegOutCancelled(requestHash);

        vm.prank(user);
        escrow.cancelPegOut(requestHash);

        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.CANCELLED)
        );
        assertEq(user.balance, userBefore + payout);
        assertEq(address(escrow).balance, escrowBefore - payout);

        // Quote storage is cleared; state is CANCELLED (not NONE), so getter still returns.
        Quotes.PegOutQuote memory cleared = escrow.getPegOutQuote(requestHash);
        assertEq(cleared.value, 0);
        assertEq(cleared.callFee, 0);
        assertEq(cleared.rskRefundAddress, address(0));
    }

    function test_cancelPegOut_wrongCaller_reverts() public {
        vm.prank(user);
        bytes32 requestHash = escrow.requestPegOut{value: DEFAULT_VALUE}(
            DEST,
            user
        );

        vm.prank(other);
        vm.expectRevert(
            abi.encodeWithSelector(Flyover.InvalidSender.selector, user, other)
        );
        escrow.cancelPegOut(requestHash);
    }

    function test_cancelPegOut_notRequested_reverts() public {
        bytes32 missing = keccak256("missing");
        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.InvalidState.selector,
                missing,
                IPegOutEscrow.EscrowedPegOutState.REQUESTED,
                IPegOutEscrow.EscrowedPegOutState.NONE
            )
        );
        escrow.cancelPegOut(missing);
    }

    function test_Forbidden_CancelTwice_Reverts() public {
        vm.prank(user);
        bytes32 requestHash = escrow.requestPegOut{value: DEFAULT_VALUE}(
            DEST,
            user
        );

        vm.prank(user);
        escrow.cancelPegOut(requestHash);

        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.InvalidState.selector,
                requestHash,
                IPegOutEscrow.EscrowedPegOutState.REQUESTED,
                IPegOutEscrow.EscrowedPegOutState.CANCELLED
            )
        );
        escrow.cancelPegOut(requestHash);
    }

    // -------------------------------------------------------------------------
    // T2 — claimPegOut
    // -------------------------------------------------------------------------

    function test_T2_Claim_RequestedToClaimed() public {
        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(requestHash);
        uint256 payout = quote.value + quote.callFee + quote.gasFee;
        uint256 pegOutBefore = address(pegOut).balance;
        uint256 escrowBefore = address(escrow).balance;

        bytes memory signature = _signForLp(lpKey, quote, lp);
        uint256 claimTs = block.timestamp;

        Quotes.PegOutQuote memory completed = quote;
        completed.lpRskAddress = lp;
        bytes32 quoteHash = _settlementKey(completed);

        vm.expectEmit(true, true, true, true, address(escrow));
        emit IPegOutEscrow.PegOutRekeyed(requestHash, quoteHash);
        vm.expectEmit(true, true, false, true, address(escrow));
        emit IPegOutEscrow.PegOutClaimed(lp, quoteHash);
        // Claim timestamp is readable via PegOutDeposit (no public registry getter).
        vm.expectEmit(true, true, true, true, address(pegOut));
        emit IPegOut.PegOutDeposit(quoteHash, address(escrow), claimTs, payout);

        vm.prank(lp);
        escrow.claimPegOut(requestHash, signature);

        assertEq(
            uint256(escrow.getPegOutState(quoteHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.CLAIMED)
        );
        assertEq(escrow.getPegOutQuote(quoteHash).lpRskAddress, lp);
        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.NONE)
        );
        assertEq(address(pegOut).balance, pegOutBefore + payout);
        assertEq(address(escrow).balance, escrowBefore - payout);
    }

    /// @notice Claim-fed quote mirrored into PegOutContract passes today's validatePegout.
    /// TODO: rename off the S13.1 story id once review no longer needs the ticket tag.
    function test_S13_1_ClaimFedRecord_PassesValidatePegout() public {
        bytes memory dest = _btcScriptP2pkh();
        vm.prank(user);
        bytes32 requestHash = escrow.requestPegOut{value: DEFAULT_VALUE}(
            dest,
            user
        );

        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(requestHash);
        bytes memory signature = _signForLp(lpKey, quote, lp);
        vm.prank(lp);
        escrow.claimPegOut(requestHash, signature);

        quote.lpRskAddress = lp;
        bytes32 quoteHash = _settlementKey(quote);
        quote = escrow.getPegOutQuote(quoteHash);
        bytes memory btcTx = _generateBtcTx(quote, quoteHash);

        vm.prank(lp);
        Quotes.PegOutQuote memory returned = pegOut.validatePegout(
            quoteHash,
            btcTx
        );

        assertEq(returned.lpRskAddress, lp);
        assertEq(returned.value, quote.value);
        assertEq(returned.callFee, quote.callFee);
        assertEq(
            keccak256(returned.depositScript),
            keccak256(quote.depositScript)
        );
    }

    function test_R4_B1_SecondClaim_RevertsInvalidState() public {
        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(requestHash);
        bytes memory signature = _signForLp(lpKey, quote, lp);

        vm.prank(lp);
        escrow.claimPegOut(requestHash, signature);

        bytes memory otherSig = _signForLp(otherLpKey, quote, otherLp);
        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.InvalidState.selector,
                requestHash,
                IPegOutEscrow.EscrowedPegOutState.REQUESTED,
                IPegOutEscrow.EscrowedPegOutState.NONE
            )
        );
        vm.prank(otherLp);
        escrow.claimPegOut(requestHash, otherSig);
    }

    function test_R1_CancelVsClaim_CancelFirst_ClaimReverts() public {
        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(requestHash);
        bytes memory signature = _signForLp(lpKey, quote, lp);

        vm.prank(user);
        escrow.cancelPegOut(requestHash);

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.InvalidState.selector,
                requestHash,
                IPegOutEscrow.EscrowedPegOutState.REQUESTED,
                IPegOutEscrow.EscrowedPegOutState.CANCELLED
            )
        );
        vm.prank(lp);
        escrow.claimPegOut(requestHash, signature);
    }

    function test_Forbidden_ClaimAfterRefunded_Reverts() public {
        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(requestHash);
        bytes memory signature = _signForLp(lpKey, quote, lp);

        _forceEscrowState(
            requestHash,
            IPegOutEscrow.EscrowedPegOutState.REFUNDED
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.InvalidState.selector,
                requestHash,
                IPegOutEscrow.EscrowedPegOutState.REQUESTED,
                IPegOutEscrow.EscrowedPegOutState.REFUNDED
            )
        );
        vm.prank(lp);
        escrow.claimPegOut(requestHash, signature);
    }

    function test_claimPegOut_notRegistered_reverts() public {
        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(requestHash);
        bytes memory signature = _signForLp(lpKey, quote, lp);

        vm.mockCall(
            address(collateral),
            abi.encodeCall(
                ICollateralManagement.isRegistered,
                (Flyover.ProviderType.PegOut, lp)
            ),
            abi.encode(false)
        );

        vm.expectRevert(
            abi.encodeWithSelector(Flyover.ProviderNotRegistered.selector, lp)
        );
        vm.prank(lp);
        escrow.claimPegOut(requestHash, signature);
    }

    function test_claimPegOut_underCollateralized_reverts() public {
        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(requestHash);
        bytes memory signature = _signForLp(lpKey, quote, lp);

        uint256 lowCollateral = 0.1 ether;
        vm.mockCall(
            address(collateral),
            abi.encodeCall(
                ICollateralManagement.isCollateralSufficient,
                (Flyover.ProviderType.PegOut, lp)
            ),
            abi.encode(false)
        );
        vm.mockCall(
            address(collateral),
            abi.encodeCall(ICollateralManagement.getPegOutCollateral, (lp)),
            abi.encode(lowCollateral)
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOut.InsufficientCollateral.selector,
                lowCollateral
            )
        );
        vm.prank(lp);
        escrow.claimPegOut(requestHash, signature);
    }

    function test_claimPegOut_badSignature_reverts() public {
        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(requestHash);
        bytes memory badSignature = _signForLp(otherLpKey, quote, lp);

        quote.lpRskAddress = lp;
        bytes32 eip712Hash = pegOut.hashPegOutQuoteEIP712(quote);

        vm.expectRevert(
            abi.encodeWithSelector(
                SignatureValidator.IncorrectSignature.selector,
                lp,
                eip712Hash,
                badSignature
            )
        );
        vm.prank(lp);
        escrow.claimPegOut(requestHash, badSignature);
    }

    // -------------------------------------------------------------------------
    // T3 / T5 / R2 — deadline refunds
    // -------------------------------------------------------------------------

    function test_R2_RefundOnNoClaimWhileWindowOpen_Reverts() public {
        bytes32 requestHash = _requestDefault();
        uint256 depositDateLimit = escrow
            .getPegOutQuote(requestHash)
            .depositDateLimit;

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.ClaimWindowOpen.selector,
                depositDateLimit
            )
        );
        vm.prank(other);
        escrow.refundOnNoClaim(requestHash);
    }

    function test_refundUserPegOut_beforeExpire_reverts() public {
        bytes32 requestHash = _claimDefault();
        bytes32 settlementKey = _settlementKey(
            escrow.getPegOutQuote(requestHash)
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOut.QuoteNotExpired.selector,
                settlementKey
            )
        );
        vm.prank(other);
        pegOut.refundUserPegOut(settlementKey);
    }

    function test_T3_B2_RefundOnNoClaim_RequestedToRefunded() public {
        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(requestHash);
        uint256 payout = q.value + q.callFee + q.gasFee;
        uint256 userBefore = user.balance;

        vm.warp(uint256(q.depositDateLimit) + 1);

        vm.expectEmit(true, true, false, true, address(escrow));
        emit IPegOutEscrow.PegOutRefundedOnNoClaim(requestHash, user, payout);
        vm.expectEmit(true, false, false, true, address(escrow));
        emit IPegOutEscrow.GlobalSlashSkipped(requestHash);

        vm.prank(other);
        escrow.refundOnNoClaim(requestHash);

        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.REFUNDED)
        );
        assertEq(user.balance, userBefore + payout);
    }

    /// @dev Misconfigured CM (address(0)) must not trap escrowed user RBTC; slash is skipped.
    /// Slash is enabled first so a missed storage write would succeed slash and fail this test.
    function test_T3_RefundOnNoClaim_UnsetCM_RefundsAndSkipsSlash() public {
        collateral.setGlobalSlashReverts(false);

        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(requestHash);
        uint256 payout = q.value + q.callFee + q.gasFee;
        uint256 userBefore = user.balance;

        // Setter rejects address(0); simulate misconfig / upgrade storage by zeroing the slot.
        // collateralManagement is at struct offset 1 under the ERC-7201 root.
        bytes32 cmSlot = bytes32(uint256(PEGOUT_ESCROW_STORAGE) + 1);
        vm.store(address(escrow), cmSlot, bytes32(0));
        assertEq(vm.load(address(escrow), cmSlot), bytes32(0));

        vm.warp(uint256(q.depositDateLimit) + 1);

        vm.expectEmit(true, true, false, true, address(escrow));
        emit IPegOutEscrow.PegOutRefundedOnNoClaim(requestHash, user, payout);
        vm.expectEmit(true, false, false, true, address(escrow));
        emit IPegOutEscrow.GlobalSlashSkipped(requestHash);

        vm.prank(other);
        escrow.refundOnNoClaim(requestHash);

        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.REFUNDED)
        );
        assertEq(user.balance, userBefore + payout);
        assertEq(collateral.globalSlashCalls(), 0);
    }

    function test_B6_Cancel_DoesNotCallGlobalSlash() public {
        collateral.setGlobalSlashReverts(false);

        bytes32 requestHash = _requestDefault();
        vm.prank(user);
        escrow.cancelPegOut(requestHash);

        assertEq(collateral.globalSlashCalls(), 0);
        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.CANCELLED)
        );
    }

    function test_T5_B3_RefundUser_ClaimedToRefunded() public {
        bytes32 requestHash = _claimDefault();
        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(requestHash);
        bytes32 settlementKey = _settlementKey(q);
        uint256 payout = q.value + q.callFee + q.gasFee;
        uint256 userBefore = user.balance;

        _warpPastFulfillment(q);

        vm.expectEmit(true, true, false, true, address(pegOut));
        emit IPegOut.PegOutUserRefunded(settlementKey, user, payout);
        vm.expectEmit(true, true, true, true, address(collateral));
        emit ICollateralManagement.Penalized(
            address(0),
            address(0),
            bytes32(0),
            Flyover.ProviderType.PegOut,
            0,
            0
        );

        vm.prank(other);
        pegOut.refundUserPegOut(settlementKey);

        assertEq(user.balance, userBefore + payout);
        assertTrue(pegOut.isQuoteCompleted(settlementKey));
        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.REFUNDED)
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                Flyover.QuoteNotFound.selector,
                settlementKey
            )
        );
        vm.prank(other);
        pegOut.refundUserPegOut(settlementKey);
    }

    // -------------------------------------------------------------------------
    // S11.1 gaps — races, T4, forbidden CLAIMED exits, fee snapshot, B8
    // -------------------------------------------------------------------------

    function test_R1_CancelVsClaim_ClaimFirst_CancelReverts() public {
        bytes32 requestHash = _claimDefault();

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.InvalidState.selector,
                requestHash,
                IPegOutEscrow.EscrowedPegOutState.REQUESTED,
                IPegOutEscrow.EscrowedPegOutState.CLAIMED
            )
        );
        vm.prank(user);
        escrow.cancelPegOut(requestHash);
    }

    function test_R2_ClaimAtExactDepositDateLimit_Succeeds() public {
        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(requestHash);
        bytes memory signature = _signForLp(lpKey, quote, lp);

        vm.warp(uint256(quote.depositDateLimit));

        vm.prank(lp);
        escrow.claimPegOut(requestHash, signature);

        quote.lpRskAddress = lp;
        bytes32 quoteHash = _settlementKey(quote);
        assertEq(
            uint256(escrow.getPegOutState(quoteHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.CLAIMED)
        );
    }

    function test_R2_RefundOnNoClaimAtExactLimit_RevertsClaimWindowOpen()
        public
    {
        bytes32 requestHash = _requestDefault();
        uint256 depositDateLimit = escrow
            .getPegOutQuote(requestHash)
            .depositDateLimit;

        vm.warp(depositDateLimit);

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.ClaimWindowOpen.selector,
                depositDateLimit
            )
        );
        vm.prank(other);
        escrow.refundOnNoClaim(requestHash);
    }

    function test_R2_ClaimAfterDeadline_RevertsClaimWindowClosed() public {
        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(requestHash);
        bytes memory signature = _signForLp(lpKey, quote, lp);

        vm.warp(uint256(quote.depositDateLimit) + 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.ClaimWindowClosed.selector,
                quote.depositDateLimit
            )
        );
        vm.prank(lp);
        escrow.claimPegOut(requestHash, signature);
    }

    /// @dev T4 product path (refundPegOut → onSettlement(FULFILLED)) is an S13 gap;
    /// this asserts the escrow transition via the PegOut-only notify surface.
    function test_T4_OnSettlement_ClaimedToFulfilled() public {
        bytes32 requestHash = _claimDefault();
        bytes32 settlementKey = _settlementKey(
            escrow.getPegOutQuote(requestHash)
        );

        vm.prank(address(pegOut));
        escrow.onSettlement(
            settlementKey,
            IPegOutEscrow.EscrowedPegOutState.FULFILLED
        );

        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.FULFILLED)
        );
        Quotes.PegOutQuote memory cleared = escrow.getPegOutQuote(requestHash);
        assertEq(cleared.value, 0);
        assertEq(cleared.lpRskAddress, address(0));
    }

    function test_Forbidden_CancelFromClaimed_Reverts() public {
        bytes32 requestHash = _claimDefault();

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.InvalidState.selector,
                requestHash,
                IPegOutEscrow.EscrowedPegOutState.REQUESTED,
                IPegOutEscrow.EscrowedPegOutState.CLAIMED
            )
        );
        vm.prank(user);
        escrow.cancelPegOut(requestHash);
    }

    function test_Forbidden_RefundOnNoClaimFromClaimed_Reverts() public {
        bytes32 requestHash = _claimDefault();
        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(requestHash);
        vm.warp(uint256(q.depositDateLimit) + 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.InvalidState.selector,
                requestHash,
                IPegOutEscrow.EscrowedPegOutState.REQUESTED,
                IPegOutEscrow.EscrowedPegOutState.CLAIMED
            )
        );
        vm.prank(other);
        escrow.refundOnNoClaim(requestHash);
    }

    function test_Forbidden_OnSettlement_NotClaimed_Reverts() public {
        bytes32 requestHash = _requestDefault();

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.InvalidState.selector,
                requestHash,
                IPegOutEscrow.EscrowedPegOutState.CLAIMED,
                IPegOutEscrow.EscrowedPegOutState.REQUESTED
            )
        );
        vm.prank(address(pegOut));
        escrow.onSettlement(
            requestHash,
            IPegOutEscrow.EscrowedPegOutState.FULFILLED
        );
    }

    /// @dev R3 / B5 — late but valid fulfillment stays FULFILLED (not REFUNDED).
    function test_R3_B5_LateProof_FulfilledViaOnSettlement() public {
        bytes32 requestHash = _claimDefault();
        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(requestHash);
        bytes32 settlementKey = _settlementKey(q);
        // Past call window but before user-refund expiry is the late-delivery window;
        // escrow notify does not re-check time — settlement race is owned by PegOut.
        vm.warp(uint256(q.depositDateLimit) + uint256(q.transferTime) + 1);

        vm.prank(address(pegOut));
        escrow.onSettlement(
            settlementKey,
            IPegOutEscrow.EscrowedPegOutState.FULFILLED
        );

        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.FULFILLED)
        );
    }

    function test_R3_UserRefundWins_ThenOnSettlementReverts() public {
        bytes32 requestHash = _claimDefault();
        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(requestHash);
        bytes32 settlementKey = _settlementKey(q);
        _warpPastFulfillment(q);

        vm.prank(other);
        pegOut.refundUserPegOut(settlementKey);

        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.REFUNDED)
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.InvalidState.selector,
                settlementKey,
                IPegOutEscrow.EscrowedPegOutState.CLAIMED,
                IPegOutEscrow.EscrowedPegOutState.REFUNDED
            )
        );
        vm.prank(address(pegOut));
        escrow.onSettlement(
            settlementKey,
            IPegOutEscrow.EscrowedPegOutState.FULFILLED
        );
    }

    function test_FeeSnapshot_ConfigChangeMidFlight_UnchangedEconomics()
        public
    {
        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory before = escrow.getPegOutQuote(requestHash);
        uint256 snapshottedGasFee = before.gasFee;
        assertEq(snapshottedGasFee, MAX_MINER_FEE);

        IFlyoverConfigurations.ConfirmationTier[]
            memory tiers = new IFlyoverConfigurations.ConfirmationTier[](1);
        tiers[0] = IFlyoverConfigurations.ConfirmationTier({
            maxAmount: type(uint256).max,
            confirmations: TIER_CONFIRMATIONS
        });
        configurations.setPegOutConfiguration(
            IFlyoverConfigurations.PegOutConfiguration({
                fixedFee: FIXED_FEE * 5,
                percentageFee: PERCENTAGE_FEE * 2,
                minAmount: MIN_AMOUNT,
                maxAmount: MAX_AMOUNT,
                confirmationTiers: tiers,
                penaltyFee: PENALTY_FEE * 3,
                claimWindow: CLAIM_WINDOW / 2,
                claimWindowBlocks: CLAIM_WINDOW_BLOCKS,
                callTime: CALL_TIME,
                expireTime: EXPIRE_TIME,
                expireBlocks: EXPIRE_BLOCKS,
                maxMinerFee: 0.05 ether
            })
        );

        Quotes.PegOutQuote memory afterCfg = escrow.getPegOutQuote(requestHash);
        assertEq(afterCfg.callFee, before.callFee);
        assertEq(afterCfg.penaltyFee, before.penaltyFee);
        assertEq(afterCfg.value, before.value);
        assertEq(afterCfg.depositDateLimit, before.depositDateLimit);
        assertEq(afterCfg.expireDate, before.expireDate);
        assertEq(afterCfg.gasFee, snapshottedGasFee);
        assertEq(
            configurations.getPegOutConfiguration().maxMinerFee,
            0.05 ether
        );

        bytes memory signature = _signForLp(lpKey, afterCfg, lp);
        vm.prank(lp);
        escrow.claimPegOut(requestHash, signature);

        afterCfg.lpRskAddress = lp;
        bytes32 quoteHash = _settlementKey(afterCfg);
        assertEq(escrow.getPegOutQuote(quoteHash).callFee, before.callFee);
        assertEq(
            escrow.getPegOutQuote(quoteHash).penaltyFee,
            before.penaltyFee
        );
        assertEq(escrow.getPegOutQuote(quoteHash).gasFee, snapshottedGasFee);
        assertEq(
            uint256(escrow.getPegOutState(quoteHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.CLAIMED)
        );
    }

    /// @dev B8: delivery at quote.value settles with no RBTC top-up.
    function test_B8_AtQuoteValue_Settles() public {
        (
            bytes32 requestHash,
            bytes32 settlementKey,
            Quotes.PegOutQuote memory quote
        ) = _claimWithP2pkhDest();
        uint256 escrowed = quote.value + quote.callFee + quote.gasFee;

        bytes memory btcTx = _generateBtcTxWithAmount(
            quote,
            settlementKey,
            quote.value
        );
        _setupBridgeConfirmations(quote);

        uint256 userBefore = user.balance;
        uint256 lpBefore = lp.balance;

        vm.prank(lp);
        pegOut.refundPegOut(
            settlementKey,
            btcTx,
            BLOCK_HEADER_HASH,
            PARTIAL_MERKLE_TREE,
            merkleHashes
        );

        assertEq(user.balance, userBefore, "no top-up at quote value");
        assertEq(lp.balance, lpBefore + escrowed);
        assertTrue(pegOut.isQuoteCompleted(settlementKey));
        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.FULFILLED)
        );
    }

    /// @dev B8: delivery above quote.value settles with no RBTC top-up.
    function test_B8_AboveQuoteValue_Settles() public {
        (
            ,
            bytes32 settlementKey,
            Quotes.PegOutQuote memory quote
        ) = _claimWithP2pkhDest();
        uint256 escrowed = quote.value + quote.callFee + quote.gasFee;
        uint256 paid = quote.value + Quotes.SAT_TO_WEI_CONVERSION;

        bytes memory btcTx = _generateBtcTxWithAmount(
            quote,
            settlementKey,
            paid
        );
        _setupBridgeConfirmations(quote);

        uint256 userBefore = user.balance;
        uint256 lpBefore = lp.balance;

        vm.prank(lp);
        pegOut.refundPegOut(
            settlementKey,
            btcTx,
            BLOCK_HEADER_HASH,
            PARTIAL_MERKLE_TREE,
            merkleHashes
        );

        assertEq(user.balance, userBefore, "no top-up above quote value");
        assertEq(lp.balance, lpBefore + escrowed);
        assertTrue(pegOut.isQuoteCompleted(settlementKey));
    }

    /// @dev B8: under quote.value delivery reverts InsufficientAmount.
    function test_B8_UnderQuoteValue_RevertsInsufficientAmount() public {
        (
            ,
            bytes32 settlementKey,
            Quotes.PegOutQuote memory quote
        ) = _claimWithP2pkhDest();
        uint256 paid = quote.value - Quotes.SAT_TO_WEI_CONVERSION;
        uint256 paidWei = (paid / Quotes.SAT_TO_WEI_CONVERSION) *
            Quotes.SAT_TO_WEI_CONVERSION;

        bytes memory btcTx = _generateBtcTxWithAmount(
            quote,
            settlementKey,
            paid
        );
        _setupBridgeConfirmations(quote);

        vm.prank(lp);
        vm.expectRevert(
            abi.encodeWithSelector(
                Flyover.InsufficientAmount.selector,
                paidWei,
                quote.value
            )
        );
        pegOut.refundPegOut(
            settlementKey,
            btcTx,
            BLOCK_HEADER_HASH,
            PARTIAL_MERKLE_TREE,
            merkleHashes
        );
    }

    /// @dev B8: live maxMinerFee change after request does not move snapshotted gasFee.
    function test_B8_ConfigChangeAfterRequest_GasFeeUnchanged() public {
        bytes memory dest = _btcScriptP2pkh();
        vm.prank(user);
        bytes32 requestHash = escrow.requestPegOut{value: DEFAULT_VALUE}(
            dest,
            user
        );
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(requestHash);
        uint256 snapshottedGasFee = quote.gasFee;

        IFlyoverConfigurations.ConfirmationTier[]
            memory tiers = new IFlyoverConfigurations.ConfirmationTier[](1);
        tiers[0] = IFlyoverConfigurations.ConfirmationTier({
            maxAmount: type(uint256).max,
            confirmations: TIER_CONFIRMATIONS
        });
        configurations.setPegOutConfiguration(
            IFlyoverConfigurations.PegOutConfiguration({
                fixedFee: FIXED_FEE,
                percentageFee: PERCENTAGE_FEE,
                minAmount: MIN_AMOUNT,
                maxAmount: MAX_AMOUNT,
                confirmationTiers: tiers,
                penaltyFee: PENALTY_FEE,
                claimWindow: CLAIM_WINDOW,
                claimWindowBlocks: CLAIM_WINDOW_BLOCKS,
                callTime: CALL_TIME,
                expireTime: EXPIRE_TIME,
                expireBlocks: EXPIRE_BLOCKS,
                maxMinerFee: MAX_MINER_FEE * 20
            })
        );

        assertEq(escrow.getPegOutQuote(requestHash).gasFee, snapshottedGasFee);

        bytes memory signature = _signForLp(lpKey, quote, lp);
        vm.prank(lp);
        escrow.claimPegOut(requestHash, signature);
        quote.lpRskAddress = lp;
        bytes32 settlementKey = _settlementKey(quote);
        quote = escrow.getPegOutQuote(settlementKey);

        bytes memory btcTx = _generateBtcTx(quote, settlementKey);
        _setupBridgeConfirmations(quote);

        uint256 userBefore = user.balance;
        uint256 lpBefore = lp.balance;
        uint256 escrowed = quote.value + quote.callFee + quote.gasFee;

        vm.prank(lp);
        pegOut.refundPegOut(
            settlementKey,
            btcTx,
            BLOCK_HEADER_HASH,
            PARTIAL_MERKLE_TREE,
            merkleHashes
        );

        assertEq(user.balance, userBefore);
        assertEq(lp.balance, lpBefore + escrowed);
        assertTrue(pegOut.isQuoteCompleted(settlementKey));
    }

    // -------------------------------------------------------------------------
    // Claim-fail freeze / revoke
    // -------------------------------------------------------------------------

    function test_T5_RefundUser_BumpsFailCount() public {
        bytes32 requestHash = _claimDefault();
        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(requestHash);
        bytes32 settlementKey = _settlementKey(q);
        assertEq(escrow.claimFailCount(lp), 0);
        assertEq(escrow.restrictedUntil(lp), 0);

        _warpPastFulfillment(q);
        uint256 failTs = block.timestamp;
        vm.prank(other);
        pegOut.refundUserPegOut(settlementKey);

        assertEq(escrow.claimFailCount(lp), 1);
        assertEq(
            escrow.restrictedUntil(lp),
            failTs + (uint256(2) ** 1) * 1 days
        );
    }

    function test_T5_RefundUser_BumpTable_SecondAndThirdFail() public {
        // First fail → n=1, 2 days
        bytes32 id1 = _claimDefault();
        Quotes.PegOutQuote memory q1 = escrow.getPegOutQuote(id1);
        bytes32 sk1 = _settlementKey(q1);
        _warpPastFulfillment(q1);
        vm.prank(other);
        pegOut.refundUserPegOut(sk1);
        assertEq(escrow.claimFailCount(lp), 1);
        uint256 until1 = escrow.restrictedUntil(lp);

        // Clear timed freeze so LP can claim again (count preserved).
        vm.expectEmit(true, true, true, true, address(escrow));
        emit IPegOutEscrow.LpUnrevoked(lp);
        vm.prank(owner);
        escrow.unrevoke(lp);
        assertEq(escrow.claimFailCount(lp), 1);
        assertEq(escrow.restrictedUntil(lp), 0);

        bytes32 id2 = _claimDefault();
        Quotes.PegOutQuote memory q2 = escrow.getPegOutQuote(id2);
        bytes32 sk2 = _settlementKey(q2);
        _warpPastFulfillment(q2);
        uint256 failTs2 = block.timestamp;
        vm.expectEmit(true, true, true, true, address(escrow));
        emit IPegOutEscrow.LpClaimFailed(lp, 2, failTs2 + 4 days);
        vm.prank(other);
        pegOut.refundUserPegOut(sk2);
        assertEq(escrow.claimFailCount(lp), 2);
        assertEq(
            escrow.restrictedUntil(lp),
            failTs2 + (uint256(2) ** 2) * 1 days
        );
        assertGt(escrow.restrictedUntil(lp), until1);

        vm.prank(owner);
        escrow.unrevoke(lp);

        bytes32 id3 = _claimDefault();
        Quotes.PegOutQuote memory q3 = escrow.getPegOutQuote(id3);
        bytes32 sk3 = _settlementKey(q3);
        _warpPastFulfillment(q3);
        uint256 failTs3 = block.timestamp;
        vm.expectEmit(true, true, true, true, address(escrow));
        emit IPegOutEscrow.LpClaimFailed(lp, 3, failTs3 + 8 days);
        vm.prank(other);
        pegOut.refundUserPegOut(sk3);
        assertEq(escrow.claimFailCount(lp), 3);
        assertEq(
            escrow.restrictedUntil(lp),
            failTs3 + (uint256(2) ** 3) * 1 days
        );
    }

    function test_T4_Fulfill_DoesNotBump() public {
        (
            ,
            bytes32 settlementKey,
            Quotes.PegOutQuote memory quote
        ) = _claimWithP2pkhDest();
        bytes memory btcTx = _generateBtcTxWithAmount(
            quote,
            settlementKey,
            quote.value
        );
        _setupBridgeConfirmations(quote);

        vm.prank(lp);
        pegOut.refundPegOut(
            settlementKey,
            btcTx,
            BLOCK_HEADER_HASH,
            PARTIAL_MERKLE_TREE,
            merkleHashes
        );

        assertEq(escrow.claimFailCount(lp), 0);
        assertEq(escrow.restrictedUntil(lp), 0);
    }

    function test_T1_Cancel_DoesNotBump() public {
        bytes32 requestHash = _requestDefault();
        vm.prank(user);
        escrow.cancelPegOut(requestHash);

        assertEq(escrow.claimFailCount(lp), 0);
        assertEq(escrow.restrictedUntil(lp), 0);
    }

    function test_T3_RefundOnNoClaim_DoesNotBump() public {
        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(requestHash);
        vm.warp(uint256(q.depositDateLimit) + 1);
        vm.prank(other);
        escrow.refundOnNoClaim(requestHash);

        assertEq(escrow.claimFailCount(lp), 0);
        assertEq(escrow.restrictedUntil(lp), 0);
    }

    function test_T2_Claim_LpRestricted_Reverts() public {
        bytes32 id1 = _claimDefault();
        Quotes.PegOutQuote memory q1 = escrow.getPegOutQuote(id1);
        bytes32 sk1 = _settlementKey(q1);
        _warpPastFulfillment(q1);
        vm.prank(other);
        pegOut.refundUserPegOut(sk1);
        uint256 until = escrow.restrictedUntil(lp);
        assertTrue(block.timestamp < until);

        bytes32 id2 = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(id2);
        bytes memory signature = _signForLp(lpKey, quote, lp);

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.LpRestricted.selector,
                lp,
                until
            )
        );
        vm.prank(lp);
        escrow.claimPegOut(id2, signature);
    }

    function test_T2_Claim_AtRestrictedUntil_Succeeds() public {
        bytes32 id1 = _claimDefault();
        Quotes.PegOutQuote memory q1 = escrow.getPegOutQuote(id1);
        bytes32 sk1 = _settlementKey(q1);
        _warpPastFulfillment(q1);
        vm.prank(other);
        pegOut.refundUserPegOut(sk1);
        uint256 until = escrow.restrictedUntil(lp);

        vm.warp(until);
        bytes32 id2 = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(id2);
        // Request clocks are pinned at request; claim window must still be open.
        bytes memory signature = _signForLp(lpKey, quote, lp);
        vm.prank(lp);
        escrow.claimPegOut(id2, signature);
        quote.lpRskAddress = lp;
        bytes32 quoteHash = _settlementKey(quote);
        assertEq(
            uint256(escrow.getPegOutState(quoteHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.CLAIMED)
        );
    }

    function test_T5_RevokeAfterClaim_DoesNotBlockUserRefund() public {
        bytes32 requestHash = _claimDefault();
        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(requestHash);
        bytes32 settlementKey = _settlementKey(q);

        vm.expectEmit(true, true, true, true, address(escrow));
        emit IPegOutEscrow.LpRevoked(lp);
        vm.prank(owner);
        escrow.revoke(lp);
        assertEq(escrow.restrictedUntil(lp), type(uint256).max);
        assertEq(escrow.claimFailCount(lp), 0);

        _warpPastFulfillment(q);
        vm.expectEmit(true, true, true, true, address(escrow));
        emit IPegOutEscrow.LpClaimFailed(lp, 1, type(uint256).max);
        vm.expectEmit(true, true, true, true, address(escrow));
        emit IPegOutEscrow.PegOutSettled(
            settlementKey,
            IPegOutEscrow.EscrowedPegOutState.REFUNDED
        );
        vm.prank(other);
        pegOut.refundUserPegOut(settlementKey);

        assertTrue(pegOut.isQuoteCompleted(settlementKey));
        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.REFUNDED)
        );
        // Escrow applies claim-fail on REFUNDED settlement; admin revoke takes precedence:
        // fail count bumps, ban stays permanent.
        assertEq(escrow.claimFailCount(lp), 1);
        assertEq(escrow.restrictedUntil(lp), type(uint256).max);

        bytes32 id2 = _requestDefault();
        Quotes.PegOutQuote memory quote2 = escrow.getPegOutQuote(id2);
        bytes memory signature = _signForLp(lpKey, quote2, lp);
        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.LpRestricted.selector,
                lp,
                type(uint256).max
            )
        );
        vm.prank(lp);
        escrow.claimPegOut(id2, signature);
    }

    function test_T4_RevokeAfterClaim_DoesNotBlockFulfill() public {
        (
            bytes32 requestHash,
            bytes32 settlementKey,
            Quotes.PegOutQuote memory quote
        ) = _claimWithP2pkhDest();

        vm.prank(owner);
        escrow.revoke(lp);

        bytes memory btcTx = _generateBtcTxWithAmount(
            quote,
            settlementKey,
            quote.value
        );
        _setupBridgeConfirmations(quote);

        vm.prank(lp);
        pegOut.refundPegOut(
            settlementKey,
            btcTx,
            BLOCK_HEADER_HASH,
            PARTIAL_MERKLE_TREE,
            merkleHashes
        );

        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.FULFILLED)
        );
        assertEq(escrow.claimFailCount(lp), 0);
        assertEq(escrow.restrictedUntil(lp), type(uint256).max);
    }

    function test_Revoke_SetsMax_DoesNotChangeFailCount() public {
        assertEq(escrow.claimFailCount(lp), 0);
        vm.prank(owner);
        escrow.revoke(lp);
        assertEq(escrow.restrictedUntil(lp), type(uint256).max);
        assertEq(escrow.claimFailCount(lp), 0);

        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(requestHash);
        bytes memory signature = _signForLp(lpKey, quote, lp);
        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.LpRestricted.selector,
                lp,
                type(uint256).max
            )
        );
        vm.prank(lp);
        escrow.claimPegOut(requestHash, signature);
    }

    function test_Unrevoke_ClearsUntil_DoesNotChangeFailCount() public {
        bytes32 id1 = _claimDefault();
        Quotes.PegOutQuote memory q1 = escrow.getPegOutQuote(id1);
        bytes32 sk1 = _settlementKey(q1);
        _warpPastFulfillment(q1);
        vm.prank(other);
        pegOut.refundUserPegOut(sk1);
        assertEq(escrow.claimFailCount(lp), 1);
        assertTrue(escrow.restrictedUntil(lp) > 0);

        vm.prank(owner);
        escrow.unrevoke(lp);
        assertEq(escrow.restrictedUntil(lp), 0);
        assertEq(escrow.claimFailCount(lp), 1);

        bytes32 id2 = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(id2);
        bytes memory signature = _signForLp(lpKey, quote, lp);
        vm.prank(lp);
        escrow.claimPegOut(id2, signature);
        quote.lpRskAddress = lp;
        bytes32 quoteHash = _settlementKey(quote);
        assertEq(
            uint256(escrow.getPegOutState(quoteHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.CLAIMED)
        );
    }

    function test_Revoke_Unrevoke_NonAdmin_Reverts() public {
        bytes32 adminRole = escrow.DEFAULT_ADMIN_ROLE();
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector,
                other,
                adminRole
            )
        );
        vm.prank(other);
        escrow.revoke(lp);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector,
                other,
                adminRole
            )
        );
        vm.prank(other);
        escrow.unrevoke(lp);
    }

    function test_OnSettlement_NonPegOut_Reverts() public {
        bytes32 requestHash = _claimDefault();
        bytes32 settlementKey = _settlementKey(
            escrow.getPegOutQuote(requestHash)
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOutEscrow.OnlyPegOutContract.selector,
                other
            )
        );
        vm.prank(other);
        escrow.onSettlement(
            settlementKey,
            IPegOutEscrow.EscrowedPegOutState.FULFILLED
        );
    }

    function test_OnSettlement_Refunded_EmitsClaimFailedThenSettled() public {
        bytes32 quoteHash = _claimDefault();
        _warpPastFulfillment(escrow.getPegOutQuote(quoteHash));

        vm.expectEmit(true, true, true, true, address(escrow));
        emit IPegOutEscrow.LpClaimFailed(lp, 1, block.timestamp + 2 days);
        vm.expectEmit(true, true, true, true, address(escrow));
        emit IPegOutEscrow.PegOutSettled(
            quoteHash,
            IPegOutEscrow.EscrowedPegOutState.REFUNDED
        );
        vm.prank(other);
        pegOut.refundUserPegOut(quoteHash);
    }

    function test_OnSettlement_Fulfilled_EmitsOnlySettled() public {
        (
            ,
            bytes32 settlementKey,
            Quotes.PegOutQuote memory quote
        ) = _claimWithP2pkhDest();
        bytes memory btcTx = _generateBtcTxWithAmount(
            quote,
            settlementKey,
            quote.value
        );
        _setupBridgeConfirmations(quote);

        vm.recordLogs();
        vm.prank(lp);
        pegOut.refundPegOut(
            settlementKey,
            btcTx,
            BLOCK_HEADER_HASH,
            PARTIAL_MERKLE_TREE,
            merkleHashes
        );

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 escrowLogs;
        Vm.Log memory settled;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(escrow)) {
                ++escrowLogs;
                settled = logs[i];
            }
        }
        assertEq(escrowLogs, 1);
        assertEq(settled.topics.length, 2);
        assertEq(settled.topics[0], IPegOutEscrow.PegOutSettled.selector);
        assertEq(settled.topics[1], settlementKey);
        assertEq(
            abi.decode(settled.data, (uint256)),
            uint256(IPegOutEscrow.EscrowedPegOutState.FULFILLED)
        );
    }

    function test_Revoke_EmitsLpRevoked_AlsoWhenAlreadyRevoked() public {
        vm.expectEmit(true, true, true, true, address(escrow));
        emit IPegOutEscrow.LpRevoked(lp);
        vm.prank(owner);
        escrow.revoke(lp);

        vm.expectEmit(true, true, true, true, address(escrow));
        emit IPegOutEscrow.LpRevoked(lp);
        vm.prank(owner);
        escrow.revoke(lp);
        assertEq(escrow.restrictedUntil(lp), type(uint256).max);
    }

    function test_Unrevoke_EmitsLpUnrevoked_AlsoWhenNotRestricted() public {
        assertEq(escrow.restrictedUntil(lp), 0);

        vm.expectEmit(true, true, true, true, address(escrow));
        emit IPegOutEscrow.LpUnrevoked(lp);
        vm.prank(owner);
        escrow.unrevoke(lp);
        assertEq(escrow.restrictedUntil(lp), 0);
    }

    function test_Events_RebuildRestrictionAndFinalStates() public {
        vm.recordLogs();
        bytes32[] memory keys = new bytes32[](4);
        Quotes.PegOutQuote memory fulfilledQuote;
        (, keys[0], fulfilledQuote) = _claimWithP2pkhDest();
        bytes memory btcTx = _generateBtcTxWithAmount(
            fulfilledQuote,
            keys[0],
            fulfilledQuote.value
        );
        _setupBridgeConfirmations(fulfilledQuote);
        vm.prank(lp);
        pegOut.refundPegOut(
            keys[0],
            btcTx,
            BLOCK_HEADER_HASH,
            PARTIAL_MERKLE_TREE,
            merkleHashes
        );
        keys[1] = _claimDefault();
        keys[2] = _claimDefault();
        keys[3] = _claimDefault();
        _warpPastFulfillment(escrow.getPegOutQuote(keys[3]));

        vm.prank(other);
        pegOut.refundUserPegOut(keys[1]);
        vm.prank(owner);
        escrow.revoke(lp);
        vm.prank(other);
        pegOut.refundUserPegOut(keys[2]);
        vm.prank(owner);
        escrow.unrevoke(lp);
        vm.prank(other);
        pegOut.refundUserPegOut(keys[3]);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(
            _countEscrowLogs(logs, IPegOutEscrow.LpClaimFailed.selector),
            3
        );
        assertEq(
            _countEscrowLogs(logs, IPegOutEscrow.PegOutSettled.selector),
            4
        );
        assertEq(_countEscrowLogs(logs, IPegOutEscrow.LpRevoked.selector), 1);
        assertEq(_countEscrowLogs(logs, IPegOutEscrow.LpUnrevoked.selector), 1);
        (
            uint256 failCount,
            uint256 until,
            IPegOutEscrow.EscrowedPegOutState[] memory states
        ) = _rebuildFromEvents(logs, keys);

        assertEq(failCount, 3);
        assertEq(until, block.timestamp + 8 days);
        assertEq(failCount, escrow.claimFailCount(lp));
        assertEq(until, escrow.restrictedUntil(lp));
        assertEq(
            uint256(states[0]),
            uint256(IPegOutEscrow.EscrowedPegOutState.FULFILLED)
        );
        for (uint256 i; i < keys.length; ++i) {
            assertEq(
                uint256(states[i]),
                uint256(escrow.getPegOutState(keys[i]))
            );
        }
        for (uint256 i = 1; i < keys.length; ++i) {
            assertEq(
                uint256(states[i]),
                uint256(IPegOutEscrow.EscrowedPegOutState.REFUNDED)
            );
        }
    }

    function test_Events_FollowRequestToFinalState() public {
        vm.recordLogs();
        bytes32 quoteHash = _claimDefault();
        _warpPastFulfillment(escrow.getPegOutQuote(quoteHash));
        vm.prank(other);
        pegOut.refundUserPegOut(quoteHash);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(
            _countEscrowLogs(logs, IPegOutEscrow.PegOutRequested.selector),
            1
        );
        assertEq(
            _countEscrowLogs(logs, IPegOutEscrow.PegOutRekeyed.selector),
            1
        );
        bytes32 requestHash;
        bytes32 rekeyedTo;
        uint256 finalState;
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory log = logs[i];
            if (log.emitter != address(escrow)) continue;
            bytes32 topic = log.topics[0];
            if (topic == IPegOutEscrow.PegOutRequested.selector) {
                requestHash = log.topics[1];
            } else if (
                topic == IPegOutEscrow.PegOutRekeyed.selector &&
                log.topics[1] == requestHash
            ) {
                rekeyedTo = log.topics[2];
            } else if (
                topic == IPegOutEscrow.PegOutSettled.selector &&
                rekeyedTo != bytes32(0) &&
                log.topics[1] == rekeyedTo
            ) {
                finalState = abi.decode(log.data, (uint256));
            }
        }

        assertNotEq(requestHash, bytes32(0));
        assertNotEq(requestHash, quoteHash);
        assertEq(rekeyedTo, quoteHash);
        assertEq(
            finalState,
            uint256(IPegOutEscrow.EscrowedPegOutState.REFUNDED)
        );
        assertEq(finalState, uint256(escrow.getPegOutState(quoteHash)));
        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.NONE)
        );
    }

    function _countEscrowLogs(
        Vm.Log[] memory logs,
        bytes32 selector
    ) internal view returns (uint256 count) {
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(escrow) &&
                logs[i].topics[0] == selector
            ) {
                ++count;
            }
        }
    }

    function _rebuildFromEvents(
        Vm.Log[] memory logs,
        bytes32[] memory keys
    )
        internal
        view
        returns (
            uint256 failCount,
            uint256 until,
            IPegOutEscrow.EscrowedPegOutState[] memory states
        )
    {
        states = new IPegOutEscrow.EscrowedPegOutState[](keys.length);
        bytes32 lpTopic = bytes32(uint256(uint160(lp)));
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory log = logs[i];
            if (log.emitter != address(escrow)) continue;
            bytes32 topic = log.topics[0];
            if (topic == IPegOutEscrow.PegOutSettled.selector) {
                for (uint256 k; k < keys.length; ++k) {
                    if (keys[k] == log.topics[1]) {
                        states[k] = abi.decode(
                            log.data,
                            (IPegOutEscrow.EscrowedPegOutState)
                        );
                    }
                }
            } else if (log.topics.length > 1 && log.topics[1] == lpTopic) {
                if (topic == IPegOutEscrow.LpRevoked.selector) {
                    until = type(uint256).max;
                } else if (topic == IPegOutEscrow.LpUnrevoked.selector) {
                    until = 0;
                } else if (topic == IPegOutEscrow.LpClaimFailed.selector) {
                    (failCount, until) = abi.decode(
                        log.data,
                        (uint256, uint256)
                    );
                }
            }
        }
    }

    // -------------------------------------------------------------------------
    // helpers
    // -------------------------------------------------------------------------

    string constant HELPER_SCRIPT_GENERATE_BTC_TX =
        "script/helpers/generate-btc-tx.ts";
    string constant HELPER_SCRIPT_GET_BTC_ADDRESS_BYTES =
        "script/helpers/get-btc-address-bytes.ts";

    function _requestDefault() internal returns (bytes32 requestHash) {
        vm.prank(user);
        requestHash = escrow.requestPegOut{value: DEFAULT_VALUE}(DEST, user);
    }

    function _claimDefault() internal returns (bytes32 quoteHash) {
        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(requestHash);
        bytes memory signature = _signForLp(lpKey, quote, lp);
        vm.prank(lp);
        escrow.claimPegOut(requestHash, signature);
        // After claim escrow is rekeyed to the completed-quote hash.
        quote.lpRskAddress = lp;
        quoteHash = pegOut.hashPegOutQuote(quote);
    }

    function _settlementKey(
        Quotes.PegOutQuote memory quote
    ) internal view returns (bytes32) {
        return pegOut.hashPegOutQuote(quote);
    }

    function _claimWithP2pkhDest()
        internal
        returns (
            bytes32 requestHash,
            bytes32 settlementKey,
            Quotes.PegOutQuote memory quote
        )
    {
        bytes memory dest = _btcScriptP2pkh();
        vm.prank(user);
        bytes32 incompleteHash = escrow.requestPegOut{value: DEFAULT_VALUE}(
            dest,
            user
        );
        quote = escrow.getPegOutQuote(incompleteHash);
        bytes memory signature = _signForLp(lpKey, quote, lp);
        vm.prank(lp);
        escrow.claimPegOut(incompleteHash, signature);
        quote.lpRskAddress = lp;
        settlementKey = _settlementKey(quote);
        requestHash = settlementKey; // escrow rekeyed to completed hash at claim
        quote = escrow.getPegOutQuote(requestHash);
    }

    function _setupBridgeConfirmations(
        Quotes.PegOutQuote memory quote
    ) internal {
        bytes memory header = new bytes(80);
        uint32 ts = uint32(block.timestamp + 100);
        header[68] = bytes1(uint8(ts));
        header[69] = bytes1(uint8(ts >> 8));
        header[70] = bytes1(uint8(ts >> 16));
        header[71] = bytes1(uint8(ts >> 24));
        bridge.setHeaderByHash(BLOCK_HEADER_HASH, header);
        bridge.setConfirmations(int256(uint256(quote.transferConfirmations)));
    }

    function _warpPastFulfillment(Quotes.PegOutQuote memory q) internal {
        vm.warp(uint256(q.expireDate) + 1);
        vm.roll(uint256(q.expireBlock) + 1);
    }

    function _signForLp(
        uint256 privateKey,
        Quotes.PegOutQuote memory quote,
        address lpAddress
    ) internal view returns (bytes memory) {
        quote.lpRskAddress = lpAddress;
        bytes32 eip712Hash = pegOut.hashPegOutQuoteEIP712(quote);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, eip712Hash);
        return abi.encodePacked(r, s, v);
    }

    function _btcScriptP2pkh() internal returns (bytes memory) {
        string[] memory inputs = new string[](5);
        inputs[0] = "npx";
        inputs[1] = "ts-node";
        inputs[2] = HELPER_SCRIPT_GET_BTC_ADDRESS_BYTES;
        inputs[3] = "p2pkh";
        inputs[4] = "script";
        return vm.ffi(inputs);
    }

    function _generateBtcTx(
        Quotes.PegOutQuote memory quote,
        bytes32 quoteHash
    ) internal returns (bytes memory) {
        return _generateBtcTxWithAmount(quote, quoteHash, quote.value);
    }

    function _generateBtcTxWithAmount(
        Quotes.PegOutQuote memory quote,
        bytes32 quoteHash,
        uint256 amountWei
    ) internal returns (bytes memory) {
        string[] memory inputs = new string[](7);
        inputs[0] = "npx";
        inputs[1] = "ts-node";
        inputs[2] = HELPER_SCRIPT_GENERATE_BTC_TX;
        inputs[3] = vm.toString(quoteHash);
        inputs[4] = vm.toString(quote.depositScript);
        inputs[5] = vm.toString(amountWei);
        inputs[6] = "raw";
        return vm.ffi(inputs);
    }

    /// @dev `state` mapping is at struct offset 4 under the ERC-7201 root.
    function _forceEscrowState(
        bytes32 requestHash,
        IPegOutEscrow.EscrowedPegOutState newState
    ) internal {
        bytes32 mappingSlot = bytes32(uint256(PEGOUT_ESCROW_STORAGE) + 4);
        bytes32 loc = keccak256(abi.encode(requestHash, mappingSlot));
        vm.store(address(escrow), loc, bytes32(uint256(uint8(newState))));
    }

    function _seedPegOutConfig() internal {
        IFlyoverConfigurations.ConfirmationTier[]
            memory tiers = new IFlyoverConfigurations.ConfirmationTier[](1);
        tiers[0] = IFlyoverConfigurations.ConfirmationTier({
            maxAmount: type(uint256).max,
            confirmations: TIER_CONFIRMATIONS
        });

        configurations.setPegOutConfiguration(
            IFlyoverConfigurations.PegOutConfiguration({
                fixedFee: FIXED_FEE,
                percentageFee: PERCENTAGE_FEE,
                minAmount: MIN_AMOUNT,
                maxAmount: MAX_AMOUNT,
                confirmationTiers: tiers,
                penaltyFee: PENALTY_FEE,
                claimWindow: CLAIM_WINDOW,
                claimWindowBlocks: CLAIM_WINDOW_BLOCKS,
                callTime: CALL_TIME,
                expireTime: EXPIRE_TIME,
                expireBlocks: EXPIRE_BLOCKS,
                maxMinerFee: MAX_MINER_FEE
            })
        );
    }

    function _expectedSplitBeforeDust(
        uint256 value
    )
        internal
        view
        returns (uint256 amount, uint256 callFee, uint256 residual)
    {
        amount =
            ((value - FIXED_FEE - MAX_MINER_FEE) * BASIS) /
            (BASIS + PERCENTAGE_FEE);
        amount -= amount % Quotes.SAT_TO_WEI_CONVERSION;
        callFee = configurations.calculatePegOutFee(amount);
        residual = value - (amount + callFee + MAX_MINER_FEE);
    }

    function _expectedSplit(
        uint256 value
    ) internal view returns (uint256 amount, uint256 callFee, uint256 change) {
        uint256 residual;
        (amount, callFee, residual) = _expectedSplitBeforeDust(value);
        uint256 dust = pegOut.dustThreshold();
        if (dust > residual) {
            callFee += residual;
            change = 0;
        } else {
            change = residual;
        }
    }

    function _incompleteQuote(
        address refundTo,
        bytes memory destination,
        uint256 amount,
        uint256 callFee,
        uint256 gasFee,
        uint256 nonce,
        uint16 confirmations
    ) internal view returns (Quotes.PegOutQuote memory quote) {
        quote = Quotes.PegOutQuote({
            chainId: block.chainid,
            callFee: callFee,
            penaltyFee: PENALTY_FEE,
            value: amount,
            gasFee: gasFee,
            lbcAddress: address(pegOut),
            lpRskAddress: address(0),
            rskRefundAddress: refundTo,
            nonce: int64(uint64(nonce)),
            agreementTimestamp: uint32(block.timestamp),
            depositDateLimit: uint32(block.timestamp + CLAIM_WINDOW),
            transferTime: uint32(CALL_TIME),
            expireDate: uint32(block.timestamp + CLAIM_WINDOW + EXPIRE_TIME),
            expireBlock: uint32(
                block.number + CLAIM_WINDOW_BLOCKS + EXPIRE_BLOCKS
            ),
            depositConfirmations: 0,
            transferConfirmations: confirmations,
            depositScript: destination,
            btcRefundAddress: "",
            lpBtcAddress: ""
        });
    }

    function _expectedRequestHash(
        uint256 nonce,
        address refundTo,
        bytes memory destination,
        uint256 amount,
        uint256 callFee,
        uint256 gasFee
    ) internal view returns (bytes32) {
        return
            pegOut.hashPegOutQuote(
                _incompleteQuote(
                    refundTo,
                    destination,
                    amount,
                    callFee,
                    gasFee,
                    nonce,
                    uint16(TIER_CONFIRMATIONS)
                )
            );
    }
}

/// @title CLAIMED timeout individual slash against live CollateralManagement
/// @dev Complements {PegOutEscrowTest} mock-CM state machine coverage.
contract PegOutEscrowIndividualSlashTest is Test {
    uint256 internal constant FIXED_FEE = 0.001 ether;
    uint256 internal constant PERCENTAGE_FEE = 100;
    uint256 internal constant MIN_AMOUNT = 0.01 ether;
    uint256 internal constant MAX_AMOUNT = 50 ether;
    uint256 internal constant DUST = 0.001 ether;
    uint256 internal constant CLAIM_WINDOW = 1 hours;
    uint256 internal constant CLAIM_WINDOW_BLOCKS = 100;
    uint256 internal constant CALL_TIME = 2 hours;
    uint256 internal constant EXPIRE_TIME = 1 hours;
    uint256 internal constant EXPIRE_BLOCKS = 50;
    uint256 internal constant PENALTY_FEE = 0.01 ether;
    uint256 internal constant TIER_CONFIRMATIONS = 6;
    uint256 internal constant BTC_BLOCK_TIME = 3600;
    uint256 internal constant MAX_MINER_FEE = 0.001 ether;
    uint256 internal constant DEFAULT_VALUE = 1.012 ether;
    uint256 internal constant MIN_COLLATERAL = 0.6 ether;
    uint256 internal constant REWARD_PERCENTAGE = 1000;
    uint256 internal constant RESIGN_DELAY_BLOCKS = 500;
    uint48 internal constant ADMIN_DELAY = 30;

    PegOutEscrow internal escrow;
    PegOutContract internal pegOut;
    CollateralManagementContract internal collateral;
    FlyoverDiscovery internal discovery;
    FlyoverConfigurationsMock internal configurations;
    PauseRegistry internal pauseRegistry;
    BridgeMock internal bridge;

    address internal owner;
    address internal user;
    address internal other;
    address internal lp;
    uint256 internal lpKey;
    address internal otherLp;
    uint256 internal otherLpKey;

    bytes32 internal constant BLOCK_HEADER_HASH = bytes32(uint256(1));
    uint256 internal constant PARTIAL_MERKLE_TREE = 0;
    bytes32[] internal merkleHashes;

    bytes internal constant DEST =
        hex"0014deadbeefdeadbeefdeadbeefdeadbeefdeadbeef";

    string constant HELPER_SCRIPT_GENERATE_BTC_TX =
        "script/helpers/generate-btc-tx.ts";
    string constant HELPER_SCRIPT_GET_BTC_ADDRESS_BYTES =
        "script/helpers/get-btc-address-bytes.ts";

    function setUp() public {
        owner = makeAddr("owner");
        user = makeAddr("user");
        other = makeAddr("other");
        (lp, lpKey) = makeAddrAndKey("lp");
        (otherLp, otherLpKey) = makeAddrAndKey("otherLp");
        vm.deal(user, 100 ether);
        vm.deal(other, 100 ether);
        vm.deal(lp, 100 ether);
        vm.deal(otherLp, 100 ether);
        vm.deal(owner, 100 ether);

        merkleHashes = new bytes32[](1);
        merkleHashes[0] = bytes32(uint256(1));

        PauseRegistry prImpl = new PauseRegistry();
        pauseRegistry = PauseRegistry(
            payable(
                address(
                    new ERC1967Proxy(
                        address(prImpl),
                        abi.encodeCall(prImpl.initialize, (0, owner))
                    )
                )
            )
        );

        CollateralManagementContract cmImpl = new CollateralManagementContract();
        collateral = CollateralManagementContract(
            payable(
                address(
                    new ERC1967Proxy(
                        address(cmImpl),
                        abi.encodeCall(
                            cmImpl.initialize,
                            (
                                owner,
                                ADMIN_DELAY,
                                MIN_COLLATERAL,
                                RESIGN_DELAY_BLOCKS,
                                REWARD_PERCENTAGE,
                                pauseRegistry
                            )
                        )
                    )
                )
            )
        );

        FlyoverDiscovery discoveryImpl = new FlyoverDiscovery();
        discovery = FlyoverDiscovery(
            payable(
                address(
                    new ERC1967Proxy(
                        address(discoveryImpl),
                        abi.encodeCall(
                            discoveryImpl.initialize,
                            (
                                owner,
                                uint48(5000),
                                address(collateral),
                                pauseRegistry
                            )
                        )
                    )
                )
            )
        );

        bytes32 adderRole = collateral.COLLATERAL_ADDER();
        bytes32 slasherRole = collateral.COLLATERAL_SLASHER();

        configurations = new FlyoverConfigurationsMock();

        bridge = new BridgeMock();
        PegOutContract pegOutImpl = new PegOutContract();
        pegOut = PegOutContract(
            payable(
                address(
                    new ERC1967Proxy(
                        address(pegOutImpl),
                        abi.encodeCall(
                            pegOutImpl.initialize,
                            (
                                owner,
                                payable(address(bridge)),
                                DUST,
                                address(collateral),
                                BTC_BLOCK_TIME,
                                pauseRegistry
                            )
                        )
                    )
                )
            )
        );

        PegOutEscrow escrowImpl = new PegOutEscrow();
        escrow = PegOutEscrow(
            payable(
                address(
                    new ERC1967Proxy(
                        address(escrowImpl),
                        abi.encodeCall(
                            PegOutEscrow.initialize,
                            (
                                owner,
                                uint48(0),
                                pauseRegistry,
                                address(pegOut),
                                address(collateral),
                                address(configurations)
                            )
                        )
                    )
                )
            )
        );

        vm.startPrank(owner);
        collateral.grantRole(adderRole, address(discovery));
        collateral.setFlyoverDiscovery(address(discovery));
        pegOut.setPegOutEscrow(address(escrow));
        collateral.grantRole(slasherRole, address(pegOut));
        collateral.grantRole(slasherRole, address(escrow));
        collateral.grantRole(adderRole, owner);
        vm.stopPrank();

        _seedPegOutConfig();
        _registerPegOutLp(lp, "Claimer LP", "claimer.lp");
        _registerPegOutLp(otherLp, "Other LP", "other.lp");
    }

    /// @dev Cancel (B6) slashes nobody; deadline no-claim refund (T3) slashes globally.
    function test_B6_Cancel_NoSlash_Vs_T3_DeadlineRefund_GlobalSlash() public {
        // --- B6: user cancel while REQUESTED ---
        bytes32 cancelId = _requestDefault();
        uint256 lpBeforeCancel = collateral.getPegOutCollateral(lp);
        uint256 otherBeforeCancel = collateral.getPegOutCollateral(otherLp);
        uint256 penaltiesBeforeCancel = collateral.getPenalties();

        vm.prank(user);
        escrow.cancelPegOut(cancelId);

        assertEq(
            uint256(escrow.getPegOutState(cancelId)),
            uint256(IPegOutEscrow.EscrowedPegOutState.CANCELLED)
        );
        assertEq(collateral.getPegOutCollateral(lp), lpBeforeCancel);
        assertEq(collateral.getPegOutCollateral(otherLp), otherBeforeCancel);
        assertEq(collateral.getPenalties(), penaltiesBeforeCancel);

        // --- T3: unserved request past claim deadline → global slash ---
        bytes32 refundId = _requestDefault();
        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(refundId);
        uint256 payout = q.value + q.callFee + q.gasFee;
        uint256 userBefore = user.balance;
        uint256 lpBefore = collateral.getPegOutCollateral(lp);
        uint256 otherBefore = collateral.getPegOutCollateral(otherLp);
        uint256 penaltiesBefore = collateral.getPenalties();
        uint256 totalPegOut = lpBefore + otherBefore;
        uint256 expectedLpShare = (q.penaltyFee * lpBefore) / totalPegOut;
        uint256 expectedOtherShare = q.penaltyFee - expectedLpShare;

        vm.warp(uint256(q.depositDateLimit) + 1);

        vm.prank(other);
        escrow.refundOnNoClaim(refundId);

        assertEq(
            uint256(escrow.getPegOutState(refundId)),
            uint256(IPegOutEscrow.EscrowedPegOutState.REFUNDED)
        );
        assertEq(user.balance, userBefore + payout);
        assertEq(
            collateral.getPegOutCollateral(lp),
            lpBefore - expectedLpShare
        );
        assertEq(
            collateral.getPegOutCollateral(otherLp),
            otherBefore - expectedOtherShare
        );
        assertEq(
            collateral.getPenalties(),
            penaltiesBefore + expectedLpShare + expectedOtherShare
        );
    }

    /// @dev LP deactivating right before the no-claim refund cannot escape the global slash.
    function test_T3_DeadlineRefund_DeactivatedLpInsideWindow_StillSlashed()
        public
    {
        bytes32 refundId = _requestDefault();
        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(refundId);
        uint256 payout = q.value + q.callFee + q.gasFee;
        uint256 userBefore = user.balance;
        uint256 lpBefore = collateral.getPegOutCollateral(lp);
        uint256 otherBefore = collateral.getPegOutCollateral(otherLp);
        uint256 expectedLpShare = (q.penaltyFee * lpBefore) /
            (lpBefore + otherBefore);

        vm.warp(uint256(q.depositDateLimit) + 1);
        uint256 otherLpId = discovery.getProvider(otherLp).id;
        vm.prank(otherLp);
        discovery.setProviderStatus(otherLpId, false);

        vm.prank(other);
        escrow.refundOnNoClaim(refundId);

        assertEq(user.balance, userBefore + payout);
        assertEq(
            collateral.getPegOutCollateral(lp),
            lpBefore - expectedLpShare
        );
        assertEq(
            collateral.getPegOutCollateral(otherLp),
            otherBefore - (q.penaltyFee - expectedLpShare),
            "deactivated LP inside window must be slashed"
        );
    }

    /// @dev LPs deactivated for longer than the window are skipped; user is still refunded.
    function test_T3_DeadlineRefund_AllLpsInactivePastWindow_SkipsSlashRefundsUser()
        public
    {
        bytes32 refundId = _requestDefault();
        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(refundId);
        uint256 payout = q.value + q.callFee + q.gasFee;
        uint256 userBefore = user.balance;
        uint256 lpBefore = collateral.getPegOutCollateral(lp);
        uint256 otherBefore = collateral.getPegOutCollateral(otherLp);

        uint256 lpId = discovery.getProvider(lp).id;
        vm.prank(lp);
        discovery.setProviderStatus(lpId, false);
        uint256 otherLpId = discovery.getProvider(otherLp).id;
        vm.prank(otherLp);
        discovery.setProviderStatus(otherLpId, false);
        vm.roll(block.number + RESIGN_DELAY_BLOCKS);
        vm.warp(uint256(q.depositDateLimit) + 1);

        vm.expectEmit(true, false, false, false, address(escrow));
        emit IPegOutEscrow.GlobalSlashSkipped(refundId);
        vm.prank(other);
        escrow.refundOnNoClaim(refundId);

        assertEq(user.balance, userBefore + payout);
        assertEq(collateral.getPegOutCollateral(lp), lpBefore);
        assertEq(collateral.getPegOutCollateral(otherLp), otherBefore);
    }

    function test_T5_RefundUser_SlashesOnlyClaimer() public {
        bytes32 requestHash = _claimDefault();
        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(requestHash);
        bytes32 settlementKey = _settlementKey(q);
        uint256 payout = q.value + q.callFee + q.gasFee;
        uint256 userBefore = user.balance;
        uint256 claimerBefore = collateral.getPegOutCollateral(lp);
        uint256 otherBefore = collateral.getPegOutCollateral(otherLp);
        uint256 expectedPenalty = q.penaltyFee < claimerBefore
            ? q.penaltyFee
            : claimerBefore;
        uint256 expectedReward = (expectedPenalty * REWARD_PERCENTAGE) / 10_000;

        _warpPastFulfillment(q);

        vm.expectEmit(true, true, false, true, address(pegOut));
        emit IPegOut.PegOutUserRefunded(settlementKey, user, payout);
        vm.expectEmit(true, true, true, true, address(collateral));
        emit ICollateralManagement.Penalized(
            lp,
            other,
            settlementKey,
            Flyover.ProviderType.PegOut,
            expectedPenalty,
            expectedReward
        );

        vm.prank(other);
        pegOut.refundUserPegOut(settlementKey);

        assertEq(user.balance, userBefore + payout);
        assertEq(
            collateral.getPegOutCollateral(lp),
            claimerBefore - expectedPenalty
        );
        assertEq(collateral.getPegOutCollateral(otherLp), otherBefore);
        assertTrue(pegOut.isQuoteCompleted(settlementKey));
        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.REFUNDED)
        );
    }

    function test_R3_LateProof_SlashViaShouldPenalize_TimeoutReverts() public {
        (
            bytes32 requestHash,
            bytes32 settlementKey,
            Quotes.PegOutQuote memory quote,
            uint256 claimTs
        ) = _claimWithP2pkhDest();
        uint256 claimerBefore = collateral.getPegOutCollateral(lp);
        uint256 expectedPenalty = quote.penaltyFee < claimerBefore
            ? quote.penaltyFee
            : claimerBefore;
        uint256 expectedReward = (expectedPenalty * REWARD_PERCENTAGE) / 10_000;

        uint32 lateTime = uint32(
            claimTs + quote.transferTime + BTC_BLOCK_TIME + 500
        );
        // Still inside the user-refund window (before expireDate / expireBlock).
        vm.warp(claimTs + quote.transferTime + 1);
        vm.roll(block.number + 1);

        bytes memory btcTx = _generateBtcTx(quote, settlementKey);
        _setupBridgeConfirmations(quote, lateTime);

        vm.expectEmit(true, true, true, true, address(collateral));
        emit ICollateralManagement.Penalized(
            lp,
            lp,
            settlementKey,
            Flyover.ProviderType.PegOut,
            expectedPenalty,
            expectedReward
        );

        vm.prank(lp);
        pegOut.refundPegOut(
            settlementKey,
            btcTx,
            BLOCK_HEADER_HASH,
            PARTIAL_MERKLE_TREE,
            merkleHashes
        );

        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.FULFILLED)
        );
        assertEq(
            collateral.getPegOutCollateral(lp),
            claimerBefore - expectedPenalty
        );

        _warpPastFulfillment(quote);
        vm.expectRevert(
            abi.encodeWithSelector(
                Flyover.QuoteNotFound.selector,
                settlementKey
            )
        );
        vm.prank(other);
        pegOut.refundUserPegOut(settlementKey);

        assertEq(
            collateral.getPegOutCollateral(lp),
            claimerBefore - expectedPenalty,
            "timeout must not slash again"
        );
    }

    function test_R3_TimeoutWins_ThenRefundPegOutReverts() public {
        (
            bytes32 requestHash,
            bytes32 settlementKey,
            Quotes.PegOutQuote memory quote,

        ) = _claimWithP2pkhDest();
        uint256 claimerBefore = collateral.getPegOutCollateral(lp);
        uint256 expectedPenalty = quote.penaltyFee < claimerBefore
            ? quote.penaltyFee
            : claimerBefore;

        bytes memory btcTx = _generateBtcTx(quote, settlementKey);
        _setupBridgeConfirmations(quote, uint32(block.timestamp + 100));

        _warpPastFulfillment(quote);

        vm.prank(other);
        pegOut.refundUserPegOut(settlementKey);

        assertEq(
            collateral.getPegOutCollateral(lp),
            claimerBefore - expectedPenalty
        );
        assertEq(
            uint256(escrow.getPegOutState(requestHash)),
            uint256(IPegOutEscrow.EscrowedPegOutState.REFUNDED)
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOut.QuoteAlreadyCompleted.selector,
                settlementKey
            )
        );
        vm.prank(lp);
        pegOut.refundPegOut(
            settlementKey,
            btcTx,
            BLOCK_HEADER_HASH,
            PARTIAL_MERKLE_TREE,
            merkleHashes
        );

        assertEq(
            collateral.getPegOutCollateral(lp),
            claimerBefore - expectedPenalty,
            "late proof must not slash again"
        );
    }

    function test_T5_PauseOverlap_UsesClaimAnchor() public {
        // Hard pause entirely before claim must not extend the T5 gate.
        vm.prank(owner);
        pauseRegistry.setPauseLevel(
            IPauseRegistry.PauseLevel.Hard,
            "pre-claim pause"
        );
        vm.roll(block.number + 20);
        vm.warp(block.timestamp + 30 minutes);
        vm.prank(owner);
        pauseRegistry.setPauseLevel(IPauseRegistry.PauseLevel.None, "");

        bytes32 requestHash = _claimDefault();
        Quotes.PegOutQuote memory q = escrow.getPegOutQuote(requestHash);
        bytes32 settlementKey = _settlementKey(q);

        _warpPastFulfillment(q);
        vm.prank(other);
        pegOut.refundUserPegOut(settlementKey);
        assertTrue(pegOut.isQuoteCompleted(settlementKey));

        // Restore claimer above min so a second claim is allowed.
        vm.prank(owner);
        collateral.addPegOutCollateralTo{value: PENALTY_FEE}(lp);

        // Clear claim-fail freeze from the prior T5 so the LP can claim again.
        vm.prank(owner);
        escrow.unrevoke(lp);

        // Fresh peg-out: pause after claim must extend expiry.
        bytes32 requestHash2 = _claimDefault();
        Quotes.PegOutQuote memory q2 = escrow.getPegOutQuote(requestHash2);
        bytes32 settlementKey2 = _settlementKey(q2);

        uint256 pauseSeconds = 1 hours;
        uint256 pauseBlocks = 25;
        vm.prank(owner);
        pauseRegistry.setPauseLevel(
            IPauseRegistry.PauseLevel.Hard,
            "post-claim pause"
        );
        vm.warp(block.timestamp + pauseSeconds);
        vm.roll(block.number + pauseBlocks);
        vm.prank(owner);
        pauseRegistry.setPauseLevel(IPauseRegistry.PauseLevel.None, "");

        // At signed expiry without pause extension: still locked.
        vm.warp(uint256(q2.expireDate) + 1);
        vm.roll(uint256(q2.expireBlock) + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                IPegOut.QuoteNotExpired.selector,
                settlementKey2
            )
        );
        vm.prank(other);
        pegOut.refundUserPegOut(settlementKey2);

        // Past expiry + post-claim pause overlap: refund + slash succeed.
        vm.warp(uint256(q2.expireDate) + pauseSeconds + 1);
        vm.roll(uint256(q2.expireBlock) + pauseBlocks + 1);
        vm.prank(other);
        pegOut.refundUserPegOut(settlementKey2);
        assertTrue(pegOut.isQuoteCompleted(settlementKey2));
        assertEq(
            uint256(escrow.getPegOutState(requestHash2)),
            uint256(IPegOutEscrow.EscrowedPegOutState.REFUNDED)
        );
    }

    function _registerPegOutLp(
        address provider,
        string memory name,
        string memory apiUrl
    ) internal {
        vm.prank(provider, provider);
        discovery.register{value: MIN_COLLATERAL}(
            name,
            apiUrl,
            true,
            Flyover.ProviderType.PegOut
        );
        vm.prank(owner);
        discovery.approveRegistration(provider);
    }

    function _requestDefault() internal returns (bytes32 requestHash) {
        vm.prank(user);
        requestHash = escrow.requestPegOut{value: DEFAULT_VALUE}(DEST, user);
    }

    function _claimDefault() internal returns (bytes32 quoteHash) {
        bytes32 requestHash = _requestDefault();
        Quotes.PegOutQuote memory quote = escrow.getPegOutQuote(requestHash);
        bytes memory signature = _signForLp(lpKey, quote, lp);
        vm.prank(lp);
        escrow.claimPegOut(requestHash, signature);
        // After claim escrow is rekeyed to the completed-quote hash.
        quote.lpRskAddress = lp;
        quoteHash = pegOut.hashPegOutQuote(quote);
    }

    function _settlementKey(
        Quotes.PegOutQuote memory quote
    ) internal view returns (bytes32) {
        return pegOut.hashPegOutQuote(quote);
    }

    function _claimWithP2pkhDest()
        internal
        returns (
            bytes32 requestHash,
            bytes32 settlementKey,
            Quotes.PegOutQuote memory quote,
            uint256 claimTs
        )
    {
        bytes memory dest = _btcScriptP2pkh();
        vm.prank(user);
        bytes32 incompleteHash = escrow.requestPegOut{value: DEFAULT_VALUE}(
            dest,
            user
        );
        quote = escrow.getPegOutQuote(incompleteHash);
        bytes memory signature = _signForLp(lpKey, quote, lp);
        vm.prank(lp);
        escrow.claimPegOut(incompleteHash, signature);
        claimTs = block.timestamp;
        quote.lpRskAddress = lp;
        settlementKey = _settlementKey(quote);
        requestHash = settlementKey;
        quote = escrow.getPegOutQuote(requestHash);
    }

    function _warpPastFulfillment(Quotes.PegOutQuote memory q) internal {
        vm.warp(uint256(q.expireDate) + 1);
        vm.roll(uint256(q.expireBlock) + 1);
    }

    function _signForLp(
        uint256 privateKey,
        Quotes.PegOutQuote memory quote,
        address lpAddress
    ) internal view returns (bytes memory) {
        quote.lpRskAddress = lpAddress;
        bytes32 eip712Hash = pegOut.hashPegOutQuoteEIP712(quote);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, eip712Hash);
        return abi.encodePacked(r, s, v);
    }

    function _btcScriptP2pkh() internal returns (bytes memory) {
        string[] memory inputs = new string[](5);
        inputs[0] = "npx";
        inputs[1] = "ts-node";
        inputs[2] = HELPER_SCRIPT_GET_BTC_ADDRESS_BYTES;
        inputs[3] = "p2pkh";
        inputs[4] = "script";
        return vm.ffi(inputs);
    }

    function _generateBtcTx(
        Quotes.PegOutQuote memory quote,
        bytes32 quoteHash
    ) internal returns (bytes memory) {
        string[] memory inputs = new string[](7);
        inputs[0] = "npx";
        inputs[1] = "ts-node";
        inputs[2] = HELPER_SCRIPT_GENERATE_BTC_TX;
        inputs[3] = vm.toString(quoteHash);
        inputs[4] = vm.toString(quote.depositScript);
        inputs[5] = vm.toString(quote.value);
        inputs[6] = "raw";
        return vm.ffi(inputs);
    }

    function _setupBridgeConfirmations(
        Quotes.PegOutQuote memory quote,
        uint32 headerTimestamp
    ) internal {
        bytes memory header = new bytes(80);
        header[68] = bytes1(uint8(headerTimestamp));
        header[69] = bytes1(uint8(headerTimestamp >> 8));
        header[70] = bytes1(uint8(headerTimestamp >> 16));
        header[71] = bytes1(uint8(headerTimestamp >> 24));
        bridge.setHeaderByHash(BLOCK_HEADER_HASH, header);
        bridge.setConfirmations(int256(uint256(quote.transferConfirmations)));
    }

    function _seedPegOutConfig() internal {
        IFlyoverConfigurations.ConfirmationTier[]
            memory tiers = new IFlyoverConfigurations.ConfirmationTier[](1);
        tiers[0] = IFlyoverConfigurations.ConfirmationTier({
            maxAmount: type(uint256).max,
            confirmations: TIER_CONFIRMATIONS
        });

        configurations.setPegOutConfiguration(
            IFlyoverConfigurations.PegOutConfiguration({
                fixedFee: FIXED_FEE,
                percentageFee: PERCENTAGE_FEE,
                minAmount: MIN_AMOUNT,
                maxAmount: MAX_AMOUNT,
                confirmationTiers: tiers,
                penaltyFee: PENALTY_FEE,
                claimWindow: CLAIM_WINDOW,
                claimWindowBlocks: CLAIM_WINDOW_BLOCKS,
                callTime: CALL_TIME,
                expireTime: EXPIRE_TIME,
                expireBlocks: EXPIRE_BLOCKS,
                maxMinerFee: MAX_MINER_FEE
            })
        );
    }
}
