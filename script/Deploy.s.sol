// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import "../src/MockAgentIdRegistry.sol";
import "../src/PawKey.sol";
import "../src/PawPass.sol";

/// @notice Deploy Paw Pass + Paw Key to BSC TESTNET (chain 97) ONLY.
/// @dev Testnet-only: deploys a MockAgentIdRegistry because the real Space
///      ID registry does not exist on testnet. NEVER run this script on
///      mainnet — mainnet deploy is a separate step with the real registry
///      (0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F) and the production
///      owner (Sisi's wallet 0x110f0342d06bd5121F6B1A2089e5A596a1F4F067).
///      Run: forge script script/Deploy.s.sol --rpc-url bsctest --broadcast
contract Deploy is Script {
    function run() external {
        // HARD GUARD: this script deploys the MOCK registry — testnet only.
        require(block.chainid == 97, "Deploy: BSC testnet (97) only");
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);
        vm.startBroadcast(deployerKey);

        MockAgentIdRegistry registry = new MockAgentIdRegistry();
        PawKey key = new PawKey(address(registry), deployer);
        // Testnet: the deployer key is the social verifier, so the deploy
        // run can sign free-mint authorizations itself. Mainnet uses a
        // dedicated server-side verifier key (see DeployMainnet.s.sol).
        PawPass pass = new PawPass(address(registry), address(key), deployer, deployer);
        key.setPassContract(address(pass));
        require(key.passContract() == address(pass), "Deploy: Key not wired to Pass");

        // Give the deployer a mock Agent ID so flows can be exercised.
        registry.mint(deployer);

        vm.stopBroadcast();

        console.log("MockAgentIdRegistry:", address(registry));
        console.log("PawKey:             ", address(key));
        console.log("PawPass:            ", address(pass));
        console.log("Owner/deployer:     ", deployer);
    }
}
