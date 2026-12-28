// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {SignatureChecker} from "openzeppelin-contracts/contracts/utils/cryptography/SignatureChecker.sol";

/// @notice EIP-712 authorizations for relayed votes and deposits (G-2).
///         One signature scheme for deposits (`Event`) and votes (`Resolver`):
///         the signer commits to the action, the amount, the window and a
///         random nonce; a relayer submits the transaction and cannot change
///         any of it. Verified with OZ `SignatureChecker`, so an EOA
///         (`ecrecover`) and an ERC-1271 smart account (WOTS+C, Safe, floret)
///         both work.
library SignedVote {
    /// keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)")
    bytes32 internal constant DOMAIN_TYPEHASH =
        0x8b73c3c69bb8fe3d512ecc4cf759cc79239f7b179b0ffacaa9a75d522b39400f;

    /// keccak256("DepositAuth(uint8 outcome,uint256 amount,uint256 validAfter,uint256 validBefore,bytes32 nonce)")
    bytes32 internal constant DEPOSIT_TYPEHASH =
        keccak256("DepositAuth(uint8 outcome,uint256 amount,uint256 validAfter,uint256 validBefore,bytes32 nonce)");

    /// keccak256("VoteAuth(bytes32 roundId,uint8 choice,uint256 stake,uint256 validAfter,uint256 validBefore,bytes32 nonce)")
    bytes32 internal constant VOTE_TYPEHASH =
        keccak256("VoteAuth(bytes32 roundId,uint8 choice,uint256 stake,uint256 validAfter,uint256 validBefore,bytes32 nonce)");

    struct DepositAuth {
        uint8 outcome;
        uint256 amount;
        uint256 validAfter;
        uint256 validBefore;
        bytes32 nonce;
    }

    struct VoteAuth {
        bytes32 roundId;
        uint8 choice;
        uint256 stake;
        uint256 validAfter;
        uint256 validBefore;
        bytes32 nonce;
    }

    function domainSeparator(string memory name, string memory version, uint256 chainId, address verifyingContract)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(
            abi.encode(DOMAIN_TYPEHASH, keccak256(bytes(name)), keccak256(bytes(version)), chainId, verifyingContract)
        );
    }

    function depositDigest(bytes32 domainSeparator, DepositAuth memory a) internal pure returns (bytes32) {
        bytes32 structHash = keccak256(abi.encode(DEPOSIT_TYPEHASH, a.outcome, a.amount, a.validAfter, a.validBefore, a.nonce));
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));
    }

    function voteDigest(bytes32 domainSeparator, VoteAuth memory a) internal pure returns (bytes32) {
        bytes32 structHash = keccak256(abi.encode(VOTE_TYPEHASH, a.roundId, a.choice, a.stake, a.validAfter, a.validBefore, a.nonce));
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));
    }

    /// @notice Verify + consume a one-shot authorization. Reverts on bad window,
    ///         used/cancelled nonce, or bad signature.
    function consume(
        mapping(address => mapping(bytes32 => uint8)) storage state,
        address authorizer,
        bytes32 digest,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata sig
    ) internal {
        require(block.timestamp > validAfter, "auth: not yet valid");
        require(block.timestamp < validBefore, "auth: expired");
        require(state[authorizer][nonce] == 0, "auth: used or canceled");
        state[authorizer][nonce] = 1;
        require(SignatureChecker.isValidSignatureNow(authorizer, digest, sig), "auth: bad signature");
    }

    /// @notice Permanently cancel a nonce (the authorizer only).
    function cancel(
        mapping(address => mapping(bytes32 => uint8)) storage state,
        address authorizer,
        bytes32 nonce
    ) internal {
        require(state[authorizer][nonce] == 0, "auth: used or canceled");
        state[authorizer][nonce] = 2;
    }
}
