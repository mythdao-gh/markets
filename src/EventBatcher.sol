// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Event} from "./Event.sol";
import {OutcomeToken} from "./OutcomeToken.sol";
import {EventBatcherBatchExec} from "./generated/EventBatcherBatchExec.sol";

/// EventBatcher — reference consumer #2 (batchcalls B-6): deposit-many and
/// redeem through one packed batch. Called directly by users (msg.sender is
/// the user inside hooks; only the outbound calls shift it).
contract EventBatcher is EventBatcherBatchExec {
    Event public immutable event_;
    IERC20 public immutable underlying;

    constructor(Event e) {
        event_ = e;
        underlying = e.underlying();
    }

    function run(bytes calldata program) external {
        _runBatch(program);
    }

    function _opDeposit(uint8 outcome, uint256 amount) internal override {
        require(underlying.transferFrom(msg.sender, address(this), amount), "pull failed");
        underlying.approve(address(event_), amount);
        event_.deposit(outcome, amount);
        // The event minted the position to us; forward to the user.
        require(event_.outcomeToken(outcome).transfer(msg.sender, amount), "forward failed");
    }

    function _opRedeem(uint8 outcome) internal override {
        OutcomeToken token = event_.outcomeToken(outcome);
        uint256 bal = token.balanceOf(msg.sender);
        require(token.transferFrom(msg.sender, address(this), bal), "pull failed");
        uint256 before = underlying.balanceOf(address(this));
        event_.redeem(outcome);
        uint256 got = underlying.balanceOf(address(this)) - before;
        if (got > 0) require(underlying.transfer(msg.sender, got), "payout failed");
    }
}
