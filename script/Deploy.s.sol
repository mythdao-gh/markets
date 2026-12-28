// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {Script} from "forge-std/Script.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MultiBeacon} from "governance/MultiBeacon.sol";
import {IGovernanceStructure} from "governance/IGovernanceStructure.sol";
import {OwnedStructure} from "governance/structures/OwnedStructure.sol";
import {GovernedProxy} from "governance/GovernedProxy.sol";
import {EventFactory} from "../src/EventFactory.sol";
import {Event} from "../src/Event.sol";
import {OutcomeToken} from "../src/OutcomeToken.sol";
import {Resolver, ResolverStake} from "../src/Resolver.sol";
import {CreditsRegistry, IFactory} from "../src/CreditsRegistry.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

/// Deploys the whole markets stack for one underlying and writes the dApp config.
///
/// G-6 shape: every upgradable contract is a `GovernedProxy` over a `MultiBeacon`
/// id; the beacon's structure is an `OwnedStructure(owner)` during bootstrap (the
/// deployer hands it to a governance object at launch — a `FutarchyStructure` on
/// the executor or a `CommitteeStructure`). The cores carry no owner of their own:
/// their config gate is the `authority` seam, set to a governance object.
contract Deploy is Script {
    bytes32 constant EVENT_ID = keccak256("markets.Event");
    bytes32 constant OUTCOME_ID = keccak256("markets.OutcomeToken");
    bytes32 constant FACTORY_ID = keccak256("markets.EventFactory");
    bytes32 constant RESOLVER_ID = keccak256("markets.Resolver");
    bytes32 constant STAKE_ID = keccak256("markets.ResolverStake");
    bytes32 constant CREDITS_ID = keccak256("markets.CreditsRegistry");

    function run() external {
        address underlying = vm.envAddress("UNDERLYING");
        uint256 welcomeGrant = vm.envOr("WELCOME_GRANT", uint256(500));
        vm.startBroadcast();
        address owner = msg.sender;

        // ── one MultiBeacon for the whole markets set ──────────────────────
        OwnedStructure structure = new OwnedStructure(owner);
        MultiBeacon beacon = new MultiBeacon(IGovernanceStructure(address(structure)));

        // ── the cores (plain implementations; no owner, init-only) ─────────
        address eventImpl = address(new Event());
        address outcomeImpl = address(new OutcomeToken());
        address factoryImpl = address(new EventFactory());
        address resolverImpl = address(new Resolver());
        address stakeImpl = address(new ResolverStake());
        address creditsImpl = address(new CreditsRegistry());

        beacon.registerCore(EVENT_ID, eventImpl, "");
        beacon.registerCore(OUTCOME_ID, outcomeImpl, "");
        beacon.registerCore(FACTORY_ID, factoryImpl, "");
        beacon.registerCore(RESOLVER_ID, resolverImpl, "");
        beacon.registerCore(STAKE_ID, stakeImpl, "");
        beacon.registerCore(CREDITS_ID, creditsImpl, "");

        // ── the proxies (the addresses consumers use) ──────────────────────
        Resolver.Params memory p = Resolver.Params({
            slashBps: 1000, quorumBps: 500, window: 7200, deferPeriod: 7200, windowMax: 50400,
            challengeWindow: 3600, levelMax: 3, appellantShareBps: 1000, appealBond: 0 // set per-deployment
        });
        ResolverStake stakeToken = ResolverStake(
            address(new GovernedProxy(
                address(beacon), STAKE_ID,
                abi.encodeCall(ResolverStake.initialize, (IERC20(underlying), "Stake", "STK"))
            ))
        );
        Resolver resolver = Resolver(
            address(new GovernedProxy(
                address(beacon), RESOLVER_ID,
                abi.encodeCall(Resolver.initialize, (stakeToken, owner, p))
            ))
        );
        EventFactory factory = EventFactory(
            address(new GovernedProxy(
                address(beacon), FACTORY_ID,
                abi.encodeCall(EventFactory.initialize, (owner, beacon, EVENT_ID, OUTCOME_ID))
            ))
        );
        CreditsRegistry credits = CreditsRegistry(
            address(new GovernedProxy(
                address(beacon), CREDITS_ID,
                abi.encodeCall(CreditsRegistry.initialize, (owner, IERC20(underlying), IFactory(address(factory)), welcomeGrant))
            ))
        );

        factory.setResolverFor(underlying, address(resolver));
        factory.setCreditsFor(underlying, address(credits));
        vm.stopBroadcast();

        string memory json = string.concat(
            '{\n  "chainId": ', vm.toString(block.chainid),
            ',\n  "factory": "', vm.toString(address(factory)),
            '",\n  "beacon": "', vm.toString(address(beacon)),
            '",\n  "eventId": "', vm.toString(EVENT_ID),
            '",\n  "outcomeId": "', vm.toString(OUTCOME_ID),
            '",\n  "trustedEventImpl": "', vm.toString(eventImpl),
            '",\n  "trustedOutcomeImpl": "', vm.toString(outcomeImpl),
            '",\n  "underlying": "', vm.toString(underlying),
            '",\n  "stakeToken": "', vm.toString(address(stakeToken)),
            '",\n  "resolver": "', vm.toString(address(resolver)),
            '",\n  "credits": "', vm.toString(address(credits)),
            '"\n}'
        );
        vm.writeFile("site/public/config.deployed.json", json);
    }
}
