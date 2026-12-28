// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {EventFactory} from "./EventFactory.sol";
import {FutarchyDecision} from "./FutarchyDecision.sol";

/// @title FutarchyFactory — deploys a decision's two conditional markets.
///
/// It reuses `EventFactory.createEvent` for both markets, so the beacons, the
/// pinned implementations and the trustless-verification story the dApp already
/// relies on apply unchanged to futarchy markets.
contract FutarchyFactory {
    EventFactory public immutable factory;

    event FutarchyCreated(
        address indexed decision,
        address indexed passEvent,
        address indexed failEvent,
        address underlying,
        uint256 resolutionBlock,
        uint256 minPool
    );

    constructor(EventFactory factory_) {
        factory = factory_;
    }

    struct Params {
        IERC20 underlying;
        uint64 resolutionBlock;
        uint256 minPool;
        address target;
        uint256 value;
        bytes data;
        string passMetadataURI;
        string failMetadataURI;
        bytes32 payloadHash; // G-3: the GovernanceExecutor batch this decision authorizes (0 = unbound)
    }

    /// @notice Create a decision: two 2-outcome Events ("GOOD"/"BAD" each) plus the
    ///         FutarchyDecision that will compare their frozen odds.
    function create(Params calldata p) external returns (address decision) {
        (, address[] memory passTokens) = factory.createEvent(
            p.underlying, 2, p.resolutionBlock, p.passMetadataURI
        );
        (, address[] memory failTokens) = factory.createEvent(
            p.underlying, 2, p.resolutionBlock, p.failMetadataURI
        );
        address passEvent = _eventOf(passTokens[0]);
        address failEvent = _eventOf(failTokens[0]);

        decision = address(
            new FutarchyDecision(
                FutarchyDecision.Config({
                    passEvent: passEvent,
                    failEvent: failEvent,
                    resolutionBlock: p.resolutionBlock,
                    minPool: p.minPool,
                    target: p.target,
                    value: p.value,
                    data: p.data,
                    payloadHash: p.payloadHash
                }),
                msg.sender
            )
        );

        emit FutarchyCreated(
            decision, passEvent, failEvent, address(p.underlying), p.resolutionBlock, p.minPool
        );
    }

    /// OutcomeToken carries the event address; read it rather than threading a
    /// second return value through `createEvent`.
    function _eventOf(address token) internal view returns (address e) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSignature("marketEvent()"));
        require(ok && ret.length >= 32, "marketEvent()");
        e = abi.decode(ret, (address));
    }
}
