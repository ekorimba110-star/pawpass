// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import "../src/PawKey.sol";
import "../src/PawPass.sol";

/// @notice Deploy Paw Pass + Paw Key to BSC MAINNET (chain 56) ONLY.
/// @dev Mainnet rules, enforced in code (not just comments):
///      - chainid MUST be 56 (reverts anywhere else).
///      - Uses the REAL Space ID Agent ID registry — the Mock registry is
///        NEVER deployed here (its constructor would revert on mainnet too).
///      - Owner = Sisi's wallet 0x110f0342d06bd5121F6B1A2089e5A596a1F4F067.
///      - socialVerifier = dedicated server-side key, passed via env
///        SOCIAL_VERIFIER (the backend that checks the X tasks). It must
///        NOT be the deployer key and must never be committed anywhere.
///      - After deploy: verify the wiring assertion passed, then verify
///        source on BscScan before announcing. Mainnet deploy needs bos's
///        explicit order per transaction (mint rule) + the no-loss
///        demand-signal rule (the Paw Pass X account shows demand first).
///      Run: SOCIAL_VERIFIER=0x... PRIVATE_KEY=0x... forge script
///      script/DeployMainnet.s.sol --rpc-url https://bsc.publicnode.com --broadcast
contract DeployMainnet is Script {
    address public constant REGISTRY = 0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F;
    address public constant OWNER = 0x110f0342d06bd5121F6B1A2089e5A596a1F4F067;

    function run() external {
        require(block.chainid == 56, "DeployMainnet: BSC mainnet (56) only");
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address verifier = vm.envAddress("SOCIAL_VERIFIER");
        require(verifier != address(0), "DeployMainnet: SOCIAL_VERIFIER unset");
        require(vm.addr(deployerKey) == OWNER, "DeployMainnet: deployer must be OWNER (setPassContract is onlyOwner)");
        require(verifier != OWNER, "DeployMainnet: verifier must differ from owner");

        vm.startBroadcast(deployerKey);

        PawKey key = new PawKey(REGISTRY, OWNER);
        PawPass pass = new PawPass(REGISTRY, address(key), OWNER, verifier);
        key.setPassContract(address(pass));
        require(key.passContract() == address(pass), "DeployMainnet: Key not wired to Pass");

        vm.stopBroadcast();

        console.log("Agent ID registry: ", REGISTRY);
        console.log("PawKey:            ", address(key));
        console.log("PawPass:           ", address(pass));
        console.log("Owner:             ", OWNER);
        console.log("Social verifier:   ", verifier);
    }
}
