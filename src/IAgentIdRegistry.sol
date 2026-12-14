// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Minimal interface of the Space ID Agent ID registry (ERC-721):
///         the gate only needs balanceOf. Mainnet registry:
///         0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F.
interface IAgentIdRegistry {
    function balanceOf(address owner) external view returns (uint256);
}
