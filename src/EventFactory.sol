// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {Initializable} from "openzeppelin-contracts-upgradeable/contracts/proxy/utils/Initializable.sol";
import {GovernedProxy} from "governance/GovernedProxy.sol";
import {IMultiBeacon} from "governance/IMultiBeacon.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Event} from "./Event.sol";
import {OutcomeToken} from "./OutcomeToken.sol";
import {MarketsSlots} from "./MarketsSlots.sol";
import {IGovernanceAuthority} from "governance/IGovernanceAuthority.sol";

/// EventFactory — deploys events (beacon proxies, one per event; the address is the
/// public handle) and their outcome tokens (beacon proxies over the outcome
/// beacon). Holds the per-underlying Resolver and CreditsRegistry registry. Events
/// are verified trustlessly by their beacon + implementation (the dApp pins them).
contract EventFactory is Initializable {
    struct FactoryStorage {
        address owner;
        IMultiBeacon beacon; // one MultiBeacon serving the Event + OutcomeToken set
        bytes32 eventId;
        bytes32 outcomeId;
        mapping(address => address) resolverOf; // underlying => resolver
        mapping(address => address) creditsOf; //  underlying => credits registry
        mapping(address => bool) isEvent;
        address[] events;
        // G-6 governance seam: an authority (GovernanceExecutor/Committee via
        // IGovernanceAuthority) may also exercise the owner-gated config. The
        // owner stays as the bootstrap key and may be handed over entirely.
        address authority;
    }

    event EventCreated(
        address indexed event_, address indexed underlying, uint8 outcomes, uint256 resolutionBlock, string metadataURI
    );
    event ResolverSet(address indexed underlying, address resolver);
    event CreditsSet(address indexed underlying, address credits);
    event AuthoritySet(address authority);

    error NotOwner();

    function _f() internal pure returns (FactoryStorage storage s) {
        bytes32 slot = MarketsSlots.FACTORY_SLOT;
        assembly {
            s.slot := slot
        }
    }

    function initialize(address owner_, IMultiBeacon beacon_, bytes32 eventId_, bytes32 outcomeId_)
        external
        initializer
    {
        FactoryStorage storage s = _f();
        s.owner = owner_;
        s.beacon = beacon_;
        s.eventId = eventId_;
        s.outcomeId = outcomeId_;
    }

    modifier onlyOwner() {
        FactoryStorage storage s = _f();
        if (msg.sender != s.owner) {
            address a = s.authority;
            if (a == address(0)) revert NotOwner();
            (bool ok, bytes memory ret) =
                a.staticcall(abi.encodeCall(IGovernanceAuthority.isAuthorized, (address(this), msg.sender, msg.sig, msg.data)));
            if (!ok || ret.length < 32 || !abi.decode(ret, (bool))) revert NotOwner();
        }
        _;
    }

    function authority() external view returns (address) {
        return _f().authority;
    }

    /// @notice Point the config gate at a governance authority (owner only).
    function setAuthority(address authority_) external onlyOwner {
        _f().authority = authority_;
        emit AuthoritySet(authority_);
    }

    function owner() external view returns (address) {
        return _f().owner;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        _f().owner = newOwner;
    }

    function beacon() external view returns (address) {
        return address(_f().beacon);
    }

    function eventId() external view returns (bytes32) {
        return _f().eventId;
    }

    function outcomeId() external view returns (bytes32) {
        return _f().outcomeId;
    }

    function resolverOf(address underlying) external view returns (address) {
        return _f().resolverOf[underlying];
    }

    function creditsOf(address underlying) external view returns (address) {
        return _f().creditsOf[underlying];
    }

    function isEvent(address e) external view returns (bool) {
        return _f().isEvent[e];
    }

    function eventCount() external view returns (uint256) {
        return _f().events.length;
    }

    function eventAt(uint256 i) external view returns (address) {
        return _f().events[i];
    }

    function setResolverFor(address underlying, address resolver) external onlyOwner {
        _f().resolverOf[underlying] = resolver;
        emit ResolverSet(underlying, resolver);
    }

    function setCreditsFor(address underlying, address credits) external onlyOwner {
        _f().creditsOf[underlying] = credits;
        emit CreditsSet(underlying, credits);
    }

    function createEvent(IERC20 underlying, uint8 outcomes, uint256 resolutionBlock, string memory metadataURI)
        external
        returns (address event_, address[] memory tokens)
    {
        FactoryStorage storage s = _f();
        address resolver = s.resolverOf[address(underlying)];
        address credits = s.creditsOf[address(underlying)];
        require(resolver != address(0) && credits != address(0), "underlying not registered");

        event_ = address(
            new GovernedProxy(
                address(s.beacon),
                s.eventId,
                abi.encodeCall(Event.initialize, (underlying, resolver, credits, outcomes, resolutionBlock, metadataURI))
            )
        );
        tokens = new address[](outcomes);
        for (uint8 k; k < outcomes; k++) {
            string memory name = string.concat(metadataURI, " #", _u8(k));
            tokens[k] = address(
                new GovernedProxy(
                    address(s.beacon),
                    s.outcomeId,
                    abi.encodeCall(OutcomeToken.initialize, (underlying, event_, credits, name, name))
                )
            );
        }
        OutcomeToken[] memory ts = new OutcomeToken[](outcomes);
        for (uint8 k; k < outcomes; k++) {
            ts[k] = OutcomeToken(tokens[k]);
        }
        Event(event_).wire(ts);
        s.isEvent[event_] = true;
        s.events.push(event_);
        emit EventCreated(event_, address(underlying), outcomes, resolutionBlock, metadataURI);
    }

    function _u8(uint8 k) internal pure returns (string memory) {
        bytes memory b = new bytes(3);
        uint256 n = k;
        uint256 len;
        do {
            b[2 - len] = bytes1(uint8(48 + (n % 10)));
            n /= 10;
            len++;
        } while (n != 0 && len < 3);
        bytes memory out = new bytes(len);
        for (uint256 i; i < len; i++) {
            out[i] = b[3 - len + i];
        }
        return string(out);
    }

    uint256[50] private __factoryGap;
}
