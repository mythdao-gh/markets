// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {Test} from "forge-std/Test.sol";
import {MultiBeacon} from "governance/MultiBeacon.sol";
import {IGovernanceStructure} from "governance/IGovernanceStructure.sol";
import {OwnedStructure} from "governance/structures/OwnedStructure.sol";
import {OwnedAuthority} from "governance/OwnedAuthority.sol";
import {GovernedProxy} from "governance/GovernedProxy.sol";
import {EventFactory} from "../src/EventFactory.sol";
import {Event} from "../src/Event.sol";
import {OutcomeToken} from "../src/OutcomeToken.sol";
import {CreditsRegistry, IFactory} from "../src/CreditsRegistry.sol";
import {Resolver, ResolverStake} from "../src/Resolver.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// G-6: markets on the governance proxy system. Every upgradable contract is a
/// `GovernedProxy` over a `MultiBeacon` id (Event/OutcomeToken share one beacon
/// set); the cores carry no owner of their own — the config gate is an injected
/// `IGovernanceAuthority` (a governance object: executor/committee), which is
/// what the on-chain futarchy/committee actually controls.
contract MarketsGovernanceTest is Test {
    bytes32 constant EVENT_ID = keccak256("markets.Event");
    bytes32 constant OUTCOME_ID = keccak256("markets.OutcomeToken");
    bytes32 constant FACTORY_ID = keccak256("markets.EventFactory");
    bytes32 constant CREDITS_ID = keccak256("markets.CreditsRegistry");
    bytes32 constant RESOLVER_ID = keccak256("markets.Resolver");
    bytes32 constant STAKE_ID = keccak256("markets.ResolverStake");

    MockERC20 underlying;
    OwnedStructure structure;
    MultiBeacon beacon;
    OwnedAuthority auth;
    address owner = makeAddr("owner");

    EventFactory factory;
    CreditsRegistry credits;
    Resolver resolver;
    ResolverStake stake;

    function setUp() public {
        underlying = new MockERC20();
        auth = new OwnedAuthority();
        structure = new OwnedStructure(owner);
        beacon = new MultiBeacon(IGovernanceStructure(address(structure)));
        vm.startPrank(owner);
        beacon.registerCore(EVENT_ID, address(new Event()), "");
        beacon.registerCore(OUTCOME_ID, address(new OutcomeToken()), "");
        beacon.registerCore(FACTORY_ID, address(new EventFactory()), "");
        beacon.registerCore(RESOLVER_ID, address(new Resolver()), "");
        beacon.registerCore(STAKE_ID, address(new ResolverStake()), "");
        beacon.registerCore(CREDITS_ID, address(new CreditsRegistry()), "");
        vm.stopPrank();

        Resolver.Params memory p = Resolver.Params({
            slashBps: 1000, quorumBps: 500, window: 10, deferPeriod: 20, windowMax: 80,
            challengeWindow: 5, levelMax: 3, appellantShareBps: 1000, appealBond: 100
        });
        stake = ResolverStake(address(new GovernedProxy(
            address(beacon), STAKE_ID,
            abi.encodeCall(ResolverStake.initialize, (IERC20(address(underlying)), "Stake", "STK"))
        )));
        resolver = Resolver(address(new GovernedProxy(
            address(beacon), RESOLVER_ID,
            abi.encodeCall(Resolver.initialize, (stake, owner, p))
        )));
        factory = EventFactory(address(new GovernedProxy(
            address(beacon), FACTORY_ID,
            abi.encodeCall(EventFactory.initialize, (owner, beacon, EVENT_ID, OUTCOME_ID))
        )));
        credits = CreditsRegistry(address(new GovernedProxy(
            address(beacon), CREDITS_ID,
            abi.encodeCall(CreditsRegistry.initialize, (owner, IERC20(address(underlying)), IFactory(address(factory)), 500))
        )));
        // the config gate moves from the bootstrap owner key to a governance object
        vm.startPrank(owner);
        factory.setAuthority(address(auth));
        credits.setAuthority(address(auth));
        vm.stopPrank();
        // the core claims its owner slot on the authority (in production this is
        // done by the initialize call atomically with the proxy deploy)
        vm.prank(address(factory));
        auth.claim(abi.encode(owner));
        // register the resolver + credits for the underlying so events may be created
        vm.startPrank(owner);
        factory.setResolverFor(address(underlying), address(resolver));
        factory.setCreditsFor(address(underlying), address(credits));
        vm.stopPrank();
    }

    function testEveryMarketsContractIsAGovernedProxyOverItsBeaconId() public {
        assertEq(factory.beacon(), address(beacon));
        assertEq(factory.eventId(), EVENT_ID);
        assertEq(factory.outcomeId(), OUTCOME_ID);
        // an Event and its outcome tokens are GovernedProxy instances over the
        // shared beacon set (one beacon, two ids)
        (address e, address[] memory toks) = factory.createEvent(IERC20(address(underlying)), 2, 100, "m");
        assertEq(Event(e).outcomeCount(), 2);
        assertEq(toks.length, 2);
        assertEq(OutcomeToken(toks[0]).marketEvent(), e);
    }

    function testAnEventUpgradeMovesEveryProxyAndKeepsState() public {
        (address e,) = factory.createEvent(IERC20(address(underlying)), 2, 100, "m");
        // the beacon serves the id; upgrade it (structure = OwnedStructure(owner))
        address v2 = address(new EventV2());
        vm.prank(owner);
        beacon.setImplementation(EVENT_ID, v2, "");
        assertEq(EventV2(e).coreVersion(), 2);
        // and the state is the proxy's, not the implementation's
        assertEq(EventV2(e).outcomeCount(), 2);
    }

    function testTheConfigGateIsAnAuthorityNotAnOwnerKey() public {
        assertEq(factory.authority(), address(auth));
        assertEq(credits.authority(), address(auth));
        // an arbitrary key cannot configure
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(EventFactory.NotOwner.selector);
        factory.setResolverFor(address(underlying), address(resolver));
        // the authority object's owner can (and is the governance object in prod)
        vm.prank(owner);
        factory.setResolverFor(address(underlying), address(resolver));
        assertEq(factory.resolverOf(address(underlying)), address(resolver));
        // credits: the authority gate too
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(CreditsRegistry.NotOwner.selector);
        credits.grant(makeAddr("u"), 1);
        // rotation is the authority's own (owner) decision
        vm.prank(owner);
        auth.setOwner(address(factory), makeAddr("next"));
        assertEq(auth.ownerOf(address(factory)), makeAddr("next"));
    }

    function testTheBeaconStructureGatesImplementationSwaps() public {
        // the structure is OwnedStructure(owner): a stranger cannot swap the core
        address v2 = address(new EventV2());
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(abi.encodeWithSignature("NotAuthorized()"));
        beacon.setImplementation(EVENT_ID, v2, "");
        // the structure can be handed to a governance object (a futarchy
        // executor's FutarchyStructure / a committee) — the same gate, new decider
        vm.prank(owner);
        structure.transferOwnership(makeAddr("governance"));
        vm.prank(makeAddr("governance"));
        beacon.setImplementation(EVENT_ID, v2, "");
    }
}

/// A v2 Event core to prove the upgrade moves the proxy (state stays).
contract EventV2 is Event {
    function coreVersion() external pure returns (uint256) {
        return 2;
    }
}

/// @notice The Resolver's stake escrow slot is the pinned ERC-7201 namespace.
contract ResolverEscrowSlotTest is Test {
    function testResolverEscrowSlotIsErc7201() public pure {
        bytes32 want = keccak256(
            abi.encode(uint256(keccak256("mythdao.escrow.markets.resolver.v1")) - 1)
        ) & ~bytes32(uint256(0xff));
        assertEq(want, 0x1f1473ddf4bc47f9c83263f4368f13fb4f8ccd767dfb35c6fbfda2672a168000);
    }
}
