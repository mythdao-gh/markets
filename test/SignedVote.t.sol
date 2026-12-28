// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {Test} from "forge-std/Test.sol";
import {UpgradeableBeacon} from "openzeppelin-contracts/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Event} from "../src/Event.sol";
import {EventFactory} from "../src/EventFactory.sol";
import {OutcomeToken} from "../src/OutcomeToken.sol";
import {Resolver, ResolverStake} from "../src/Resolver.sol";
import {CreditsRegistry, IFactory} from "../src/CreditsRegistry.sol";
import {SignedVote} from "../src/SignedVote.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// A 1271 smart-account signer: delegates to an EOA key.
contract SmartSigner {
    address public immutable key;
    constructor(address k) { key = k; }
    function isValidSignature(bytes32 hash, bytes calldata sig) external view returns (bytes4) {
        (uint8 v, bytes32 r, bytes32 s) = abi.decode(sig, (uint8, bytes32, bytes32));
        return ecrecover(hash, v, r, s) == key ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }
}

/// G-2: signed votes and deposits — a relayer sends a transaction the signer
/// authorized by signature; the digest commits to choice/amount/round and a
/// nonce; replay, expiry and tampering are refused; EOA and 1271 signers work.
contract SignedVoteTest is Test {
    MockERC20 underlying;
    UpgradeableBeacon eventBeacon;
    UpgradeableBeacon outcomeBeacon;
    EventFactory factory;
    Resolver resolver;
    ResolverStake stake;
    CreditsRegistry credits;
    Event evt;

    uint256 alicePk = 0xA11CE;
    address alice; // EOA signer (the key's address)
    address bob = makeAddr("bob");
    address relayer = makeAddr("relayer");
    uint256 constant RB = 100;
    bytes32 constant NONCE = keccak256("n1");

    function setUp() public {
        alice = vm.addr(alicePk);
        underlying = new MockERC20();
        eventBeacon = new UpgradeableBeacon(address(new Event()), address(this));
        outcomeBeacon = new UpgradeableBeacon(address(new OutcomeToken()), address(this));
        factory = new EventFactory();
        factory.initialize(address(this), eventBeacon, outcomeBeacon);
        credits = CreditsRegistry(address(new CreditsRegistry()));
        credits.initialize(address(this), IERC20(address(underlying)), IFactory(address(factory)), 0);
        stake = ResolverStake(address(new ResolverStake()));
        stake.initialize(IERC20(address(underlying)), "Stake", "STK");
        resolver = Resolver(address(new Resolver()));
        resolver.initialize(stake, address(this), Resolver.Params({
            slashBps: 1000, quorumBps: 500, window: 10, deferPeriod: 20, windowMax: 80,
            challengeWindow: 5, levelMax: 3, appellantShareBps: 1000, appealBond: 100
        }));
        factory.setResolverFor(address(underlying), address(resolver));
        factory.setCreditsFor(address(underlying), address(credits));

        (address e, address[] memory toks) = factory.createEvent(IERC20(address(underlying)), 2, RB + 1, "m");
        evt = Event(e);
        toks;
        underlying.mint(alice, 10_000);
        underlying.mint(bob, 10_000);
        vm.prank(alice);
        underlying.approve(address(evt), type(uint256).max);
        vm.prank(alice);
        underlying.approve(address(stake), type(uint256).max);
    }

    function _depositDigest(Event e, uint8 k, uint256 amount, uint256 va, uint256 vb, bytes32 nonce)
        internal view returns (bytes32)
    {
        return SignedVote.depositDigest(
            SignedVote.domainSeparator("mythdao.markets.Event", "1", block.chainid, address(e)),
            SignedVote.DepositAuth({outcome: k, amount: amount, validAfter: va, validBefore: vb, nonce: nonce})
        );
    }

    function _voteDigest(Resolver r, bytes32 rid, uint8 choice, uint256 st, uint256 va, uint256 vb, bytes32 nonce)
        internal view returns (bytes32)
    {
        return SignedVote.voteDigest(
            SignedVote.domainSeparator("mythdao.markets.Resolver", "1", block.chainid, address(r)),
            SignedVote.VoteAuth({roundId: rid, choice: choice, stake: st, validAfter: va, validBefore: vb, nonce: nonce})
        );
    }

    function _sig(uint256 pk, bytes32 d) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, d);
        return abi.encodePacked(r, s, v);
    }

    // ---- depositBySig -------------------------------------------------------

    function testRelayedDepositCreditsTheSigner() public {
        uint256 va = block.timestamp + 1;
        uint256 vb = block.timestamp + 1000;
        vm.warp(va + 1);
        bytes memory sig = _sig(alicePk, _depositDigest(evt, 0, 500, va, vb, NONCE));
        // the relayer sends; alice is credited
        vm.prank(relayer);
        evt.depositBySig(0, 500, alice, va, vb, NONCE, sig);
        assertEq(evt.outcomeToken(0).realOf(alice), 500);
        assertEq(evt.authorizationState(alice, NONCE), 1);
    }

    function testDepositBySigRefusesReplayExpiryAndTampering() public {
        uint256 va = block.timestamp + 1;
        uint256 vb = block.timestamp + 1000;
        vm.warp(va + 1);
        bytes memory sig = _sig(alicePk, _depositDigest(evt, 0, 500, va, vb, NONCE));
        vm.prank(relayer);
        evt.depositBySig(0, 500, alice, va, vb, NONCE, sig);

        // replay: nonce used
        vm.prank(relayer);
        vm.expectRevert("auth: used or canceled");
        evt.depositBySig(0, 500, alice, va, vb, NONCE, sig);

        // tampered amount: bad signature
        bytes32 n2 = keccak256("n2");
        bytes memory sig2 = _sig(alicePk, _depositDigest(evt, 0, 500, va, vb, n2));
        vm.prank(relayer);
        vm.expectRevert("auth: bad signature");
        evt.depositBySig(0, 501, alice, va, vb, n2, sig2);

        // expired window (validBefore in the past)
        bytes32 n3 = keccak256("n3");
        uint256 past = block.timestamp - 1;
        bytes memory sig3 = _sig(alicePk, _depositDigest(evt, 0, 500, 0, past, n3));
        vm.prank(relayer);
        vm.expectRevert("auth: expired");
        evt.depositBySig(0, 500, alice, 0, past, n3, sig3);

        // canceled nonce
        bytes32 n4 = keccak256("n4");
        bytes memory sig4 = _sig(alicePk, _depositDigest(evt, 0, 500, va, vb, n4));
        vm.prank(alice);
        evt.cancelAuthorization(n4);
        vm.prank(relayer);
        vm.expectRevert("auth: used or canceled");
        evt.depositBySig(0, 500, alice, va, vb, n4, sig4);
    }

    function testSmartAccountSignerDepositsThrough1271() public {
        SmartSigner smart = new SmartSigner(alice);
        underlying.mint(address(smart), 10_000);
        vm.prank(address(smart));
        underlying.approve(address(evt), type(uint256).max);
        uint256 va = block.timestamp + 1;
        uint256 vb = block.timestamp + 1000;
        vm.warp(va + 1);
        bytes32 d = _depositDigest(evt, 1, 700, va, vb, NONCE);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(alicePk, d);
        vm.prank(relayer);
        evt.depositBySig(1, 700, address(smart), va, vb, NONCE, abi.encode(v, r, s));
        assertEq(evt.outcomeToken(1).realOf(address(smart)), 700);
    }

    function testDepositBySigRespectsTheResolutionCutoff() public {
        uint256 va = block.timestamp + 1;
        uint256 vb = block.timestamp + 100000;
        bytes memory sig = _sig(alicePk, _depositDigest(evt, 0, 500, va, vb, NONCE));
        vm.roll(RB + 1);
        vm.warp(va + 1);
        vm.prank(relayer);
        vm.expectRevert(Event.DepositsClosed.selector);
        evt.depositBySig(0, 500, alice, va, vb, NONCE, sig);
    }

    // ---- voteBySig + claimTo ------------------------------------------------

    function testRelayedVoteIsCastAndWinnerClaimsToAnAddress() public {
        // wrap some stake for alice (approval already set to the resolver)
        vm.prank(alice);
        stake.wrap(2000);
        vm.prank(alice);
        stake.approve(address(resolver), type(uint256).max);
        // bob backs outcome 1 so outcome 0 wins cleanly
        vm.prank(bob);
        underlying.approve(address(evt), type(uint256).max);
        vm.prank(bob);
        evt.deposit(1, 1000);

        vm.roll(RB + 1);
        vm.prank(relayer);
        bytes32 rid = resolver.openRound(address(evt));

        uint256 va = block.timestamp + 1;
        uint256 vb = block.timestamp + 1000;
        vm.warp(va + 1);
        bytes memory sig = _sig(alicePk, _voteDigest(resolver, rid, 0, 2000, va, vb, NONCE));
        vm.prank(relayer);
        resolver.voteBySig(rid, 0, 2000, alice, va, vb, NONCE, sig);
        assertEq(resolver.escrowOf(rid, alice), 2000);
        assertEq(resolver.choiceOf(rid, alice), 0);
        assertEq(resolver.authorizationState(alice, NONCE), 1);

        // replay refused
        vm.prank(relayer);
        vm.expectRevert("auth: used or canceled");
        resolver.voteBySig(rid, 0, 2000, alice, va, vb, NONCE, sig);

        vm.roll(block.number + 11);
        resolver.concludeRound(rid);
        vm.roll(block.number + 6);
        resolver.finalizeRound(rid);

        // claimTo: the relayer sends, alice's payout goes to `to`
        address to = makeAddr("aliceTreasury");
        vm.prank(relayer);
        resolver.claimTo(rid, alice, to);
        assertTrue(stake.balanceOf(to) > 0, "payout delivered to `to`");
        assertEq(resolver.escrowOf(rid, alice), 0);
    }

    function testVoteBySigWrongRoundOrSignerFails() public {
        vm.prank(alice);
        stake.wrap(2000);
        vm.prank(alice);
        stake.approve(address(resolver), type(uint256).max);
        vm.roll(RB + 1);
        bytes32 rid = resolver.openRound(address(evt));
        bytes32 other = keccak256("other-round");
        uint256 va = block.timestamp + 1;
        uint256 vb = block.timestamp + 1000;
        vm.warp(va + 1);

        // a signature for another round does not authorize this one
        bytes memory sig = _sig(alicePk, _voteDigest(resolver, other, 0, 2000, va, vb, NONCE));
        vm.prank(relayer);
        vm.expectRevert("auth: bad signature");
        resolver.voteBySig(rid, 0, 2000, alice, va, vb, NONCE, sig);

        // the wrong signer
        bytes32 n2 = keccak256("n2b");
        bytes memory sig2 = _sig(alicePk, _voteDigest(resolver, rid, 0, 2000, va, vb, n2));
        vm.prank(relayer);
        vm.expectRevert("auth: bad signature");
        resolver.voteBySig(rid, 0, 2000, bob, va, vb, n2, sig2);
    }

    function testClaimToRequiresTheEscrowOwner() public {
        // nobody has an escrow for this round: nothing to claim
        vm.roll(RB + 1);
        bytes32 rid = resolver.openRound(address(evt));
        vm.roll(block.number + 11);
        resolver.concludeRound(rid);
        vm.expectRevert("nothing to claim");
        resolver.claimTo(rid, alice, address(0xBEEF));
    }
}
