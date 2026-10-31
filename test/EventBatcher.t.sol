// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {Test} from "forge-std/Test.sol";
import {UpgradeableBeacon} from "openzeppelin-contracts/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {EventFactory} from "../src/EventFactory.sol";
import {Event} from "../src/Event.sol";
import {EventBatcher} from "../src/EventBatcher.sol";
import {OutcomeToken} from "../src/OutcomeToken.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockCredits} from "./mocks/MockCredits.sol";

/// B-6 consumer #2: deposit-many + redeem through one packed batch program.
contract EventBatcherTest is Test {
    EventFactory factory;
    MockERC20 underlying;
    MockCredits credits;
    address resolver = makeAddr("resolver");
    address alice = makeAddr("alice");
    uint256 constant RB = 1000;

    Event evt;
    OutcomeToken t0;
    OutcomeToken t1;
    EventBatcher batcher;

    function setUp() public {
        underlying = new MockERC20();
        credits = new MockCredits();
        UpgradeableBeacon eventBeacon = new UpgradeableBeacon(address(new Event()), address(this));
        UpgradeableBeacon outcomeBeacon = new UpgradeableBeacon(address(new OutcomeToken()), address(this));
        factory = new EventFactory();
        factory.initialize(address(this), eventBeacon, outcomeBeacon);
        factory.setResolverFor(address(underlying), resolver);
        factory.setCreditsFor(address(underlying), address(credits));

        (address e, address[] memory tokens) =
            factory.createEvent(IERC20(address(underlying)), 2, RB, "ipfs://match-7");
        evt = Event(e);
        t0 = OutcomeToken(tokens[0]);
        t1 = OutcomeToken(tokens[1]);
        batcher = new EventBatcher(evt);

        underlying.mint(alice, 10_000);
        vm.prank(alice);
        underlying.approve(address(batcher), type(uint256).max);
    }

    /// deposit(0, 300) + deposit(1, 700) in ONE program.
    /// Wire: disc ‖ outcome(u8) ‖ amount(32B).
    function program(uint8 dDep) internal pure returns (bytes memory) {
        return bytes.concat(
            bytes1(dDep), bytes1(0x00), bytes32(uint256(300)),
            bytes1(dDep), bytes1(0x01), bytes32(uint256(700))
        );
    }

    function test_batch_deposit_many() public {
        bytes memory p = program(batcher.DISC_DEPOSIT());
        vm.prank(alice);
        batcher.run(p);
        assertEq(t0.balanceOf(alice), 300, "outcome 0");
        assertEq(t1.balanceOf(alice), 700, "outcome 1");
        assertEq(underlying.balanceOf(address(evt)), 1000, "pool");
    }

    function test_batch_redeem_after_resolution() public {
        // Deposit both outcomes directly, resolve outcome 0, then redeem via
        // a one-op batch program.
        vm.prank(alice);
        underlying.approve(address(evt), type(uint256).max);
        vm.startPrank(alice);
        evt.deposit(0, 400);
        evt.deposit(1, 600);
        vm.stopPrank();
        vm.roll(RB);
        vm.prank(resolver);
        evt.resolve(0);
        uint256 before = underlying.balanceOf(alice);
        // alice must approve the batcher to pull her winning tokens
        bytes memory p = bytes.concat(bytes1(batcher.DISC_REDEEM()), bytes1(0x00));
        vm.startPrank(alice);
        t0.approve(address(batcher), type(uint256).max);
        batcher.run(p);
        vm.stopPrank();
        // Winner rate: pooled 1000 over winning supply 400 -> 2.5x.
        assertEq(underlying.balanceOf(alice), before + 1000, "redeemed at rate");
    }

    function test_malformed_reverts() public {
        bytes memory truncated = bytes.concat(bytes1(batcher.DISC_DEPOSIT()), bytes1(0x00), bytes31(uint248(1)));
        vm.prank(alice);
        vm.expectRevert();
        batcher.run(truncated); // truncated amount
    }
}
