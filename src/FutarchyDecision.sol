// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Event} from "../src/Event.sol";
import {OutcomeToken} from "../src/OutcomeToken.sol";

/// @notice Minimal surface FutarchyDecision reads from an Event.
interface IFutarchyEvent {
    function outcomeToken(uint8 k) external view returns (OutcomeToken);
    function outcomeCount() external view returns (uint8);
}

/// @title FutarchyDecision — a decision made by comparing two conditional markets.
///
/// One proposal, two `Event`s over the same underlying at the same
/// `resolutionBlock` T:
///   - `passEvent`: "if the proposal passes, will the metric be >= threshold at T?"
///   - `failEvent`: "if the proposal fails, will the metric be >= threshold at T?"
/// Each is a 2-outcome event (0 = GOOD, 1 = BAD). The implied odds come from the
/// outcome tokens' real supplies, which are frozen at T because deposits close
/// there:
///
///     p_good(market) = realSupply(GOOD) / (realSupply(GOOD) + realSupply(BAD))
///
/// **Pass iff p_good(pass) > p_good(fail)**, compared by cross-multiplication in
/// integers (never floats).
///
/// Guards: each market must have at least `minPool` of real supply in total, or
/// the decision is `Undecided` — a thin market must not decide. `minPool` is the
/// anti-manipulation floor: moving a market costs capital and loses to arbitrage.
///
/// Execution is split from the decision: `decide()` records the verdict, and
/// `execute()` performs the single outflow (paying a bounty, or whatever the
/// configured call is) exactly once, after the verdict says pass.
contract FutarchyDecision {
    enum Status {
        Open,
        Undecided,
        Decided
    }

    struct Config {
        address passEvent;
        address failEvent;
        uint64 resolutionBlock; // the common T of both events
        uint256 minPool; // floor on (good+bad) real supply in each market
        address target; // the call to make when the decision passes
        uint256 value;
        bytes data;
        bytes32 payloadHash; // G-3: keccak256(abi.encode(calls)) of the GovernanceExecutor batch it authorizes; 0 = unbound
    }

    Config public config;
    Status public status;
    bool internal passedFlag;
    bool public executed;

    /// @notice Odds at decision time (numerator/denominator per market).
    uint256 public passGood;
    uint256 public passTotal;
    uint256 public failGood;
    uint256 public failTotal;

    address public owner;

    event Decided(bool passed, uint256 passGood, uint256 passTotal, uint256 failGood, uint256 failTotal);
    event Undecided(uint256 passTotal, uint256 failTotal);
    event Executed(address target, uint256 value, bytes data);

    error NotOwner();
    error InvalidConfig();
    error NotYetResolved(uint256 blockNumber, uint64 resolutionBlock);
    error AlreadyDecided();
    error MarketNotTwoOutcome();
    error NotPassed();
    error AlreadyExecuted();
    error ExecutionFailed();

    constructor(Config memory c, address owner_) {
        if (c.passEvent == address(0) || c.failEvent == address(0)) revert InvalidConfig();
        if (c.passEvent == c.failEvent) revert InvalidConfig();
        config = c;
        owner = owner_ == address(0) ? msg.sender : owner_;
    }

    /// @notice Read the odds of one 2-outcome market from its frozen supplies.
    function odds(address market) public view returns (uint256 good, uint256 total) {
        IFutarchyEvent e = IFutarchyEvent(market);
        if (e.outcomeCount() != 2) revert MarketNotTwoOutcome();
        good = e.outcomeToken(0).realSupply();
        uint256 bad = e.outcomeToken(1).realSupply();
        total = good + bad;
    }

    /// @notice Decide once `block.number > T`. Permissionless.
    ///
    /// Both markets must clear `minPool`; otherwise the status is `Undecided`.
    /// Undecided is terminal: deposits close at T, so a thin market cannot be
    /// topped up after the decision becomes possible. Fund the markets before T.
    function decide() external returns (bool passed_) {
        if (status == Status.Decided || status == Status.Undecided) revert AlreadyDecided();
        uint256 t = uint256(config.resolutionBlock);
        if (block.number <= t) revert NotYetResolved(block.number, config.resolutionBlock);

        (passGood, passTotal) = odds(config.passEvent);
        (failGood, failTotal) = odds(config.failEvent);

        if (passTotal < config.minPool || failTotal < config.minPool) {
            status = Status.Undecided;
            emit Undecided(passTotal, failTotal);
            return false;
        }

        // passGood/passTotal > failGood/failTotal  ⇔  passGood*failTotal > failGood*passTotal
        passedFlag = passGood * failTotal > failGood * passTotal;
        status = Status.Decided;
        emit Decided(passedFlag, passGood, passTotal, failGood, failTotal);
        return passedFlag;
    }

    /// @notice Perform the configured call exactly once, only after a pass.
    function execute() external {
        if (status != Status.Decided || !passedFlag) revert NotPassed();
        if (executed) revert AlreadyExecuted();
        executed = true;
        (bool ok,) = config.target.call{value: config.value}(config.data);
        if (!ok) revert ExecutionFailed();
        emit Executed(config.target, config.value, config.data);
    }

    /// @notice The batch hash this decision authorizes (0 = unbound). A
    ///         `GovernanceExecutor` compares it against its proposal's calls.
    function payloadHash() external view returns (bytes32) {
        return config.payloadHash;
    }

    /// @notice The verdict (false before a decision is made or on fail/undecided).
    function passed() external view returns (bool) {
        return status == Status.Decided && passedFlag;
    }

    /// @notice Owner is informational only: the decision is final once made and
    ///         `execute()` is the single outflow path.
    function ownerOf() external view returns (address) {
        return owner;
    }

    receive() external payable {}
}
