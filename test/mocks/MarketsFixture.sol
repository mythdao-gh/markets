// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {MultiBeacon} from "governance/MultiBeacon.sol";
import {IGovernanceStructure} from "governance/IGovernanceStructure.sol";
import {OwnedStructure} from "governance/structures/OwnedStructure.sol";
import {EventFactory} from "../../src/EventFactory.sol";
import {Event} from "../../src/Event.sol";
import {OutcomeToken} from "../../src/OutcomeToken.sol";

/// Shared G-6 test fixture: one `MultiBeacon` whose structure is
/// `OwnedStructure(owner)`, the two markets ids registered, and an
/// `EventFactory` initialized against it.
abstract contract MarketsFixture {
    bytes32 internal constant EVENT_ID = keccak256("markets.Event");
    bytes32 internal constant OUTCOME_ID = keccak256("markets.OutcomeToken");

    MultiBeacon internal beacon;
    OwnedStructure internal structure;
    EventFactory internal factory;

    function _setUpMarketsBeacon(address owner) internal {
        structure = new OwnedStructure(owner);
        beacon = new MultiBeacon(IGovernanceStructure(address(structure)));
        beacon.registerCore(EVENT_ID, address(new Event()), "");
        beacon.registerCore(OUTCOME_ID, address(new OutcomeToken()), "");
        factory = new EventFactory();
        factory.initialize(owner, beacon, EVENT_ID, OUTCOME_ID);
    }
}
