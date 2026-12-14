// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC721/ERC721.sol";

/// @notice TEST-ONLY mock of the Space ID Agent ID registry.
/// @dev The real registry (0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F)
///      exists only on BSC mainnet. This mock is deployed ONLY on BSC
///      testnet (and in forge tests) so the Agent ID gate can be exercised.
///      Mainnet MUST use the real registry address, never this mock.
contract MockAgentIdRegistry is ERC721 {
    uint256 public nextId;

    constructor() ERC721("Mock Agent ID", "MOCKAI") {
        // HARD GUARD: this mock must NEVER exist on mainnet — anyone can
        // mint a fake Agent ID from it, which would bypass the free-mint
        // gate entirely. Forge tests run on chain 31337, testnet on 97.
        require(block.chainid != 56, "Mock: never on mainnet");
    }

    function mint(address to) external returns (uint256) {
        nextId += 1;
        _safeMint(to, nextId);
        return nextId;
    }
}
