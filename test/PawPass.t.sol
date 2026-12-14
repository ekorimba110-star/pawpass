// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/PawPass.sol";
import "../src/PawKey.sol";
import "../src/MockAgentIdRegistry.sol";

/// @notice Forge tests for Paw Pass + Paw Key (testnet build).
/// @dev Covers: free mint, Key purchase, paid mint single + bulk (10 and 7),
///      sequential tier assignment, TIERED per-tier pricing (bulk 10 =
///      0.031 ether, bulk 5 = 0.007 ether), charge decrement, Key transfer
///      with charges, merge (success + all revert paths, no charge use),
///      and the Agent ID gate (incl. revert paths).
contract PawPassTest is Test {
    MockAgentIdRegistry registry;
    PawKey key;
    PawPass pass;

    address owner = address(0xA11CE);
    address alice = address(0xA11C3);
    address bob = address(0xB0B);

    // Backend key that signs free-mint authorizations after the X tasks
    // are verified. In tests this key is public; in production it lives
    // server-side only and is never committed.
    uint256 verifierKey = 0xBEEF;
    address verifier;

    function setUp() public {
        verifier = vm.addr(verifierKey);
        registry = new MockAgentIdRegistry();
        key = new PawKey(address(registry), owner);
        pass = new PawPass(address(registry), address(key), owner, verifier);
        vm.prank(owner);
        key.setPassContract(address(pass));

        // Agent IDs for the test users.
        registry.mint(alice);
        registry.mint(bob);

        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);
        vm.deal(owner, 100 ether);
    }

    // ---------- helpers ----------

    function _buyKey(address user) internal returns (uint256) {
        vm.prank(user);
        key.buyKey{value: 0.002 ether}();
        return key.totalMinted();
    }

    function _freeMint(address user) internal returns (uint256) {
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 digest = pass.freeMintDigest(user, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(verifierKey, digest);
        bytes memory sig = abi.encodePacked(r, s, v);
        vm.prank(user);
        pass.mintFree(sig, deadline);
        return pass.totalMinted();
    }

    function _freeMintSig(address user) internal returns (bytes memory sig, uint256 deadline) {
        deadline = block.timestamp + 1 hours;
        bytes32 digest = pass.freeMintDigest(user, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(verifierKey, digest);
        sig = abi.encodePacked(r, s, v);
    }

    // ---------- free mint ----------

    function testFreeMint() public {
        uint256 id = _freeMint(alice);
        assertEq(pass.ownerOf(id), alice);
        assertEq(pass.tierOf(id), 0); // STANDARD
        assertEq(pass.tierName(0), "STANDARD");
        assertTrue(pass.hasFreeMinted(alice));
        assertEq(pass.balanceOf(alice), 1);
    }

    function testFreeMintOnlyOnce() public {
        _freeMint(alice);
        (bytes memory sig, uint256 deadline) = _freeMintSig(alice);
        vm.prank(alice);
        vm.expectRevert(PawPass.FreeMintAlreadyClaimed.selector);
        pass.mintFree(sig, deadline);
    }

    function testFreeMintRequiresAgentId() public {
        address noId = makeAddr("noid");
        vm.deal(noId, 1 ether);
        (bytes memory sig, uint256 deadline) = _freeMintSig(noId);
        vm.prank(noId);
        vm.expectRevert(PawPass.NotAgentIdHolder.selector);
        pass.mintFree(sig, deadline);
    }

    function testFreeMintTokenUri() public {
        uint256 id = _freeMint(alice);
        string memory uri = pass.tokenURI(id);
        // Must be a base64 JSON data URI, non-trivial length.
        assertEq(bytes(uri).length > 100, true);
        assertEq(_startsWith(uri, "data:application/json;base64,"), true);
    }

    function testTokenUriSerialIsUniquePerToken() public {
        uint256 id1 = _freeMint(alice);
        uint256 id2 = _freeMint(bob);
        assertTrue(id1 != id2);
        string memory uri1 = pass.tokenURI(id1);
        string memory uri2 = pass.tokenURI(id2);
        // Different serial numbers must produce different metadata:
        // a copied image/name alone cannot pass as another token.
        assertTrue(keccak256(bytes(uri1)) != keccak256(bytes(uri2)));
    }

    // ---------- Paw Key purchase ----------

    function testBuyKey() public {
        uint256 id = _buyKey(alice);
        assertEq(key.ownerOf(id), alice);
        assertEq(key.chargesOf(id), 10);
        assertEq(key.totalMinted(), 1);
    }

    function testBuyKeyRequiresAgentId() public {
        address noId = makeAddr("noid");
        vm.deal(noId, 1 ether);
        vm.prank(noId);
        vm.expectRevert(PawKey.NotAgentIdHolder.selector);
        key.buyKey{value: 0.002 ether}();
    }

    function testBuyKeyWrongPaymentReverts() public {
        vm.prank(alice);
        vm.expectRevert(PawKey.WrongPayment.selector);
        key.buyKey{value: 0.001 ether}(); // old price, now wrong
        vm.prank(alice);
        vm.expectRevert(PawKey.WrongPayment.selector);
        key.buyKey{value: 0}();
    }

    function testBuyKeyMaxSupply() public {
        // 1000 Keys, each from a fresh Agent ID holder.
        for (uint256 i = 0; i < 1000; i++) {
            address buyer = address(uint160(0x1000 + i));
            registry.mint(buyer);
            vm.deal(buyer, 1 ether);
            vm.prank(buyer);
            key.buyKey{value: 0.002 ether}();
        }
        assertEq(key.totalMinted(), 1000);
        address late = address(0x1A73);
        registry.mint(late);
        vm.deal(late, 1 ether);
        vm.prank(late);
        vm.expectRevert(PawKey.MaxSupplyReached.selector);
        key.buyKey{value: 0.002 ether}();
    }

    // ---------- paid mint: single + sequential tiers ----------

    function testPaidMintSingle() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        vm.prank(alice);
        pass.mintPaid{value: 0.001 ether}(keyId, 1);
        uint256 id = pass.totalMinted();
        assertEq(pass.ownerOf(id), alice);
        assertEq(pass.tierOf(id), 1); // BRONZE
        assertEq(pass.tierName(1), "BRONZE");
        assertEq(pass.paidMintCount(alice), 1);
        assertEq(key.chargesOf(keyId), 9);
    }

    function testPaidMintSequentialOneByOne() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        // Bronze, Silver, Gold in three separate mints.
        vm.prank(alice);
        pass.mintPaid{value: 0.001 ether}(keyId, 1);
        vm.prank(alice);
        pass.mintPaid{value: 0.001 ether}(keyId, 1);
        vm.prank(alice);
        pass.mintPaid{value: 0.001 ether}(keyId, 1);
        assertEq(pass.tierOf(pass.totalMinted() - 2), 1);
        assertEq(pass.tierOf(pass.totalMinted() - 1), 2);
        assertEq(pass.tierOf(pass.totalMinted()), 3);
        assertEq(key.chargesOf(keyId), 7);
    }

    function testPaidMintBulk10() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        vm.prank(alice);
        pass.mintPaid{value: 0.031 ether}(keyId, 10); // tiered sum Bronze..Obsidian
        assertEq(pass.paidMintCount(alice), 10);
        assertEq(key.chargesOf(keyId), 0);
        // Tiers Bronze..Obsidian in order (tokenIds 2..11: 1 is the free mint).
        string[10] memory expected = [
            "BRONZE",
            "SILVER",
            "GOLD",
            "PLATINUM",
            "DIAMOND",
            "RUBY",
            "SAPPHIRE",
            "EMERALD",
            "AMETHYST",
            "OBSIDIAN"
        ];
        for (uint256 i = 0; i < 10; i++) {
            assertEq(pass.tierName(pass.tierOf(2 + i)), expected[i]);
        }
        // Key with 0 charges stays as a collectible.
        assertEq(key.ownerOf(keyId), alice);
    }

    function testPaidMintBulk7() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        vm.prank(alice);
        pass.mintPaid{value: 0.013 ether}(keyId, 7); // Bronze..Sapphire tiered sum
        assertEq(pass.paidMintCount(alice), 7);
        assertEq(key.chargesOf(keyId), 3);
        // Last minted tier is Sapphire (7th paid).
        assertEq(pass.tierName(pass.tierOf(pass.totalMinted())), "SAPPHIRE");
        // Next single mint continues the sequence: Emerald, 0.005 ether.
        vm.prank(alice);
        pass.mintPaid{value: 0.005 ether}(keyId, 1);
        assertEq(pass.tierName(pass.tierOf(pass.totalMinted())), "EMERALD");
        assertEq(key.chargesOf(keyId), 2);
    }

    function testPaidMintWithoutKeyReverts() public {
        _freeMint(alice);
        // Alice never bought a Key; keyTokenId 1 does not exist / not hers.
        vm.prank(alice);
        vm.expectRevert(); // NotKeyOwner from PawKey.useCharges
        pass.mintPaid{value: 0.001 ether}(1, 1);
    }

    function testPaidMintExceedsChargesReverts() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        vm.prank(alice);
        pass.mintPaid{value: 0.013 ether}(keyId, 7); // 3 charges left
        vm.prank(alice);
        vm.expectRevert(PawKey.InsufficientCharges.selector);
        // Price for 5 more from tier 8 is clamped to tiers 8..10
        // (0.005 + 0.005 + 0.008 = 0.018); payment passes, then the
        // charge check fires before the per-wallet cap check.
        pass.mintPaid{value: 0.018 ether}(keyId, 5);
    }

    function testPaidMintBeyond10Reverts() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        vm.prank(alice);
        pass.mintPaid{value: 0.031 ether}(keyId, 10);
        // Second Key for the 11th paid mint: still blocked by per-wallet cap.
        uint256 keyId2 = _buyKey(alice);
        vm.prank(alice);
        vm.expectRevert(PawPass.PaidLimitExceeded.selector);
        // Tiers past Obsidian have no price, so the expected payment is 0;
        // paying 0 passes the payment check and the cap check fires.
        pass.mintPaid{value: 0}(keyId2, 1);
    }

    function testPaidMintInvalidCountReverts() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        vm.prank(alice);
        vm.expectRevert(PawPass.InvalidMintCount.selector);
        pass.mintPaid{value: 0}(keyId, 0);
        vm.prank(alice);
        vm.expectRevert(PawPass.InvalidMintCount.selector);
        pass.mintPaid{value: 0.011 ether}(keyId, 11);
    }

    function testPaidMintWrongPaymentReverts() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        vm.prank(alice);
        vm.expectRevert(PawPass.WrongPayment.selector);
        pass.mintPaid{value: 0.0005 ether}(keyId, 1);
    }

    function testPaidMintRequiresAgentId() public {
        // Bob's Agent ID is mock token #2 (minted second in setUp).
        // Revoke it by transferring it away, then Bob has no Agent ID.
        vm.prank(bob);
        registry.transferFrom(bob, alice, 2);
        uint256 keyId = _buyKey(alice); // Alice's key, not Bob's
        vm.prank(bob);
        vm.expectRevert(PawPass.NotAgentIdHolder.selector);
        pass.mintPaid{value: 0.001 ether}(keyId, 1);
    }

    // ---------- Key transfer carries charges ----------

    function testKeyTransferWithCharges() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        // Alice uses 3 charges, then sells the Key to Bob.
        vm.prank(alice);
        pass.mintPaid{value: 0.003 ether}(keyId, 3);
        assertEq(key.chargesOf(keyId), 7);
        vm.prank(alice);
        key.transferFrom(alice, bob, keyId);
        assertEq(key.ownerOf(keyId), bob);
        assertEq(key.chargesOf(keyId), 7);
        // Bob (Agent ID holder) can paid-mint with the transferred Key.
        _freeMint(bob);
        vm.prank(bob);
        pass.mintPaid{value: 0.002 ether}(keyId, 2);
        assertEq(key.chargesOf(keyId), 5);
        assertEq(pass.paidMintCount(bob), 2);
        assertEq(pass.tierName(pass.tierOf(pass.totalMinted())), "SILVER");
    }

    function testKeyTransferZeroChargesStaysCollectible() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        vm.prank(alice);
        pass.mintPaid{value: 0.031 ether}(keyId, 10);
        assertEq(key.chargesOf(keyId), 0);
        vm.prank(alice);
        key.transferFrom(alice, bob, keyId);
        assertEq(key.ownerOf(keyId), bob);
        // Bob cannot mint with a 0-charge Key.
        vm.prank(bob);
        vm.expectRevert(PawKey.InsufficientCharges.selector);
        pass.mintPaid{value: 0.001 ether}(keyId, 1);
    }

    // ---------- nextPaidTier helper ----------

    function testNextPaidTier() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        (uint8 tier, bool available) = pass.nextPaidTier(alice);
        assertEq(tier, 1);
        assertTrue(available);
        vm.prank(alice);
        pass.mintPaid{value: 0.013 ether}(keyId, 7);
        (tier, available) = pass.nextPaidTier(alice);
        assertEq(tier, 8); // EMERALD next
        assertTrue(available);
    }

    // ---------- withdraw + pause ----------

    function testWithdraw() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        vm.prank(alice);
        pass.mintPaid{value: 0.003 ether}(keyId, 3);
        assertEq(address(pass).balance, 0.003 ether);
        assertEq(address(key).balance, 0.002 ether);
        uint256 before = owner.balance;
        vm.prank(owner);
        pass.withdraw();
        assertEq(owner.balance, before + 0.003 ether);
        vm.prank(owner);
        key.withdraw();
        assertEq(owner.balance, before + 0.005 ether);
    }

    function testPauseBlocksMints() public {
        vm.prank(owner);
        pass.pause();
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        pass.mintFree("", block.timestamp + 1 hours);
        vm.prank(owner);
        pass.unpause();
        _freeMint(alice); // works again
    }

    function testOnlyOwnerCanPause() public {
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice)
        );
        pass.pause();
    }

    // ---------- tiered pricing ----------

    function testTierPriceArray() public view {
        // Index 0 = Bronze (tier 1) .. index 9 = Obsidian (tier 10).
        uint256[10] memory expected = [
            uint256(0.001 ether),
            uint256(0.001 ether),
            uint256(0.001 ether),
            uint256(0.002 ether),
            uint256(0.002 ether),
            uint256(0.003 ether),
            uint256(0.003 ether),
            uint256(0.005 ether),
            uint256(0.005 ether),
            uint256(0.008 ether)
        ];
        for (uint256 i = 0; i < 10; i++) {
            assertEq(pass.tierPrice(uint8(i + 1)), expected[i]);
        }
    }

    function testPaidMintBulk10Price() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        uint256 before = address(pass).balance;
        vm.prank(alice);
        pass.mintPaid{value: 0.031 ether}(keyId, 10);
        assertEq(address(pass).balance - before, 0.031 ether);
        assertEq(pass.paidMintCount(alice), 10);
    }

    function testPaidMintBulk5Price() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        // Bronze..Diamond = 0.001+0.001+0.001+0.002+0.002 = 0.007 ether.
        vm.prank(alice);
        pass.mintPaid{value: 0.007 ether}(keyId, 5);
        assertEq(pass.paidMintCount(alice), 5);
        assertEq(key.chargesOf(keyId), 5);
        assertEq(pass.tierName(pass.tierOf(pass.totalMinted())), "DIAMOND");
        assertEq(pass.nextPaidMintPrice(alice, 1), 0.003 ether); // Ruby next
    }

    function testPaidMintSingleTierPrices() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        // One single mint per tier, exact tiered price each time.
        uint256[10] memory prices = [
            uint256(0.001 ether), // Bronze
            uint256(0.001 ether), // Silver
            uint256(0.001 ether), // Gold
            uint256(0.002 ether), // Platinum
            uint256(0.002 ether), // Diamond
            uint256(0.003 ether), // Ruby
            uint256(0.003 ether), // Sapphire
            uint256(0.005 ether), // Emerald
            uint256(0.005 ether), // Amethyst
            uint256(0.008 ether) // Obsidian
        ];
        for (uint256 i = 0; i < 10; i++) {
            vm.prank(alice);
            pass.mintPaid{value: prices[i]}(keyId, 1);
            assertEq(pass.tierOf(pass.totalMinted()), i + 1);
        }
        assertEq(address(pass).balance, 0.031 ether);
        assertEq(key.chargesOf(keyId), 0);
    }

    function testPaidMintWrongPaymentTiered() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        // First three tiers are 0.001 each; Platinum (4th) costs 0.002.
        vm.prank(alice);
        pass.mintPaid{value: 0.003 ether}(keyId, 3);
        vm.prank(alice);
        vm.expectRevert(PawPass.WrongPayment.selector);
        pass.mintPaid{value: 0.001 ether}(keyId, 1); // Platinum is 0.002
        // Flat old pricing no longer works for a bulk-10 either.
        vm.prank(alice);
        vm.expectRevert(PawPass.WrongPayment.selector);
        pass.mintPaid{value: 0.01 ether}(keyId, 7);
    }

    // ---------- merge ----------

    /// @dev Alice and Bob each hold one Bronze; Bob's Bronze is transferred
    ///      to Alice so she can merge two same-tier tokens.
    function _twoBronzesForAlice() internal returns (uint256 bronzeA, uint256 bronzeB) {
        _freeMint(alice);
        uint256 keyA = _buyKey(alice);
        vm.prank(alice);
        pass.mintPaid{value: 0.001 ether}(keyA, 1);
        bronzeA = pass.totalMinted();
        _freeMint(bob);
        uint256 keyB = _buyKey(bob);
        vm.prank(bob);
        pass.mintPaid{value: 0.001 ether}(keyB, 1);
        bronzeB = pass.totalMinted();
        vm.prank(bob);
        pass.transferFrom(bob, alice, bronzeB);
    }

    function testMergeSuccess() public {
        (uint256 bronzeA, uint256 bronzeB) = _twoBronzesForAlice();
        uint256 keyA = 1; // Alice's Key tokenId
        assertEq(key.chargesOf(keyA), 9); // 1 charge used for her Bronze
        uint256 passBalBefore = address(pass).balance; // 0.002 (two Bronzes)
        vm.prank(alice);
        pass.merge{value: 0.001 ether}(bronzeA, bronzeB);
        uint256 newId = pass.totalMinted();
        assertEq(pass.ownerOf(newId), alice);
        assertEq(pass.tierOf(newId), 2); // SILVER
        assertEq(pass.tierName(2), "SILVER");
        // Both inputs are burned.
        assertEq(pass.balanceOf(alice), 2); // STANDARD + merged SILVER
        vm.expectRevert();
        pass.ownerOf(bronzeA);
        vm.expectRevert();
        pass.ownerOf(bronzeB);
        // Fee collected; no Key charges consumed; merge counted in
        // mergeCount, NOT in paidMintCount (auditor M-2b).
        assertEq(address(pass).balance, passBalBefore + 0.001 ether);
        assertEq(key.chargesOf(keyA), 9);
        assertEq(pass.paidMintCount(alice), 1);
        assertEq(pass.mergeCount(alice), 1);
    }

    function testMergeDoesNotConsumeCharges() public {
        (uint256 bronzeA, uint256 bronzeB) = _twoBronzesForAlice();
        uint256 keyA = 1;
        uint8 before = key.chargesOf(keyA);
        vm.prank(alice);
        pass.merge{value: 0.001 ether}(bronzeA, bronzeB);
        assertEq(key.chargesOf(keyA), before);
        assertEq(pass.paidMintCount(alice), 1);
        assertEq(pass.mergeCount(alice), 1);
    }

    function testMergeDifferentTiersReverts() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        vm.prank(alice);
        pass.mintPaid{value: 0.001 ether}(keyId, 1); // Bronze
        uint256 bronze = pass.totalMinted();
        vm.prank(alice);
        pass.mintPaid{value: 0.001 ether}(keyId, 1); // Silver
        uint256 silver = pass.totalMinted();
        vm.prank(alice);
        vm.expectRevert(PawPass.MergeTierMismatch.selector);
        pass.merge{value: 0.001 ether}(bronze, silver);
    }

    function testMergeNonOwnerReverts() public {
        (uint256 bronzeA, uint256 bronzeB) = _twoBronzesForAlice();
        // bronzeB now belongs to Alice; Bob holds none of these. Alice
        // tries to merge her Bronze with Bob's free STANDARD (not hers).
        uint256 bobStandard = 3; // Bob's free mint tokenId
        vm.prank(alice);
        vm.expectRevert(PawPass.NotTokenOwner.selector);
        pass.merge{value: 0.001 ether}(bronzeA, bobStandard);
        // And Bob cannot merge Alice's tokens.
        vm.prank(bob);
        vm.expectRevert(PawPass.NotTokenOwner.selector);
        pass.merge{value: 0.001 ether}(bronzeA, bronzeB);
    }

    function testMergeWrongFeeReverts() public {
        (uint256 bronzeA, uint256 bronzeB) = _twoBronzesForAlice();
        vm.prank(alice);
        vm.expectRevert(PawPass.WrongPayment.selector);
        pass.merge{value: 0}(bronzeA, bronzeB);
        vm.prank(alice);
        vm.expectRevert(PawPass.WrongPayment.selector);
        pass.merge{value: 0.002 ether}(bronzeA, bronzeB);
    }

    function testMergeObsidianReverts() public {
        _freeMint(alice);
        uint256 keyA = _buyKey(alice);
        vm.prank(alice);
        pass.mintPaid{value: 0.031 ether}(keyA, 10);
        uint256 obsidianA = pass.totalMinted(); // tokenId 11
        _freeMint(bob);
        uint256 keyB = _buyKey(bob);
        vm.prank(bob);
        pass.mintPaid{value: 0.031 ether}(keyB, 10);
        uint256 obsidianB = pass.totalMinted(); // tokenId 22
        vm.prank(bob);
        pass.transferFrom(bob, alice, obsidianB);
        vm.prank(alice);
        vm.expectRevert(PawPass.MergeTopTier.selector);
        pass.merge{value: 0.001 ether}(obsidianA, obsidianB);
    }

    function testMergeStandardToBronze() public {
        // Two STANDARD (free, tier 0) tokens must NOT merge into a
        // Bronze: that would bypass the Paw Key gate for the first paid
        // tier (two free mints + 0.001 ether fee, no Key). Merge is
        // paid tiers only (tier >= 1); tier-0 input reverts.
        _freeMint(alice);
        uint256 stdA = pass.totalMinted();
        _freeMint(bob);
        uint256 stdB = pass.totalMinted();
        vm.prank(bob);
        pass.transferFrom(bob, alice, stdB);
        vm.prank(alice);
        vm.expectRevert(PawPass.MergeFreeTier.selector);
        pass.merge{value: 0.001 ether}(stdA, stdB);
        // Nothing was burned or minted; both STANDARDs still exist.
        assertEq(pass.ownerOf(stdA), alice);
        assertEq(pass.ownerOf(stdB), alice);
        assertEq(pass.balanceOf(alice), 2);
        assertEq(pass.paidMintCount(alice), 0);
        assertTrue(pass.hasFreeMinted(alice)); // still cannot free-mint again
    }

    // ---------- social gate (X tasks) + hardening regressions ----------

    function testFreeMintRequiresSocialSignature() public {
        // Empty signature: no signer, reverts.
        vm.prank(alice);
        vm.expectRevert(PawPass.InvalidSignature.selector);
        pass.mintFree("", block.timestamp + 1 hours);
        // Signature from a random key, not the verifier: reverts.
        uint256 attackerKey = 0xDEAD;
        bytes32 digest = pass.freeMintDigest(alice, block.timestamp + 1 hours);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(attackerKey, digest);
        vm.prank(alice);
        vm.expectRevert(PawPass.InvalidSignature.selector);
        pass.mintFree(abi.encodePacked(r, s, v), block.timestamp + 1 hours);
    }

    function testFreeMintExpiredSignatureReverts() public {
        (bytes memory sig, uint256 deadline) = _freeMintSig(alice);
        vm.warp(deadline + 1);
        vm.prank(alice);
        vm.expectRevert(PawPass.SignatureExpired.selector);
        pass.mintFree(sig, deadline);
    }

    function testFreeMintSignatureCannotReplay() public {
        (bytes memory sig, uint256 deadline) = _freeMintSig(alice);
        vm.prank(alice);
        pass.mintFree(sig, deadline);
        // Same signature again: the nonce moved, so the digest changed and
        // the recovered signer no longer matches the verifier.
        vm.prank(alice);
        vm.expectRevert(PawPass.InvalidSignature.selector);
        pass.mintFree(sig, deadline);
    }

    function testFreeMintSignatureBoundToWallet() public {
        (bytes memory sig, uint256 deadline) = _freeMintSig(alice);
        vm.prank(bob);
        vm.expectRevert(PawPass.InvalidSignature.selector);
        pass.mintFree(sig, deadline);
    }

    function testSetSocialVerifierRotates() public {
        // Old verifier's signature works before rotation.
        (bytes memory sig, uint256 deadline) = _freeMintSig(alice);
        uint256 newVerifierKey = 0xCAFE;
        address newVerifier = vm.addr(newVerifierKey);
        vm.prank(owner);
        pass.setSocialVerifier(newVerifier);
        assertEq(pass.socialVerifier(), newVerifier);
        // Old signature no longer valid.
        vm.prank(alice);
        vm.expectRevert(PawPass.InvalidSignature.selector);
        pass.mintFree(sig, deadline);
        // Signature from the new verifier works.
        bytes32 digest = pass.freeMintDigest(alice, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(newVerifierKey, digest);
        vm.prank(alice);
        pass.mintFree(abi.encodePacked(r, s, v), deadline);
        assertTrue(pass.hasFreeMinted(alice));
    }

    function testRenounceOwnershipBlocked() public {
        vm.prank(owner);
        vm.expectRevert(PawPass.RenounceDisabled.selector);
        pass.renounceOwnership();
        vm.prank(owner);
        vm.expectRevert(PawKey.RenounceDisabled.selector);
        key.renounceOwnership();
    }

    function testOwnable2StepTransfer() public {
        address newOwner = makeAddr("newOwner");
        vm.prank(owner);
        pass.transferOwnership(newOwner);
        // Ownership has NOT moved yet: old owner still controls, new
        // owner cannot pause until accepting.
        assertEq(pass.owner(), owner);
        assertEq(pass.pendingOwner(), newOwner);
        vm.prank(newOwner);
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, newOwner)
        );
        pass.pause();
        vm.prank(newOwner);
        pass.acceptOwnership();
        assertEq(pass.owner(), newOwner);
        vm.prank(newOwner);
        pass.pause(); // new owner works
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner)
        );
        pass.unpause();
    }

    function testMockRevertsOnMainnet() public {
        vm.chainId(56);
        vm.expectRevert("Mock: never on mainnet");
        new MockAgentIdRegistry();
    }

    function testMergeDoesNotInflatePaidMintCount() public {
        // Alice maxes her paid mints (10), then merges two Bronzes — her
        // own plus Bob's. The merge must NOT inflate paidMintCount (auditor
        // M-2b): her ladder stays at 10, and the merge is tracked in
        // mergeCount instead. Her next paid mint is still blocked by the
        // per-wallet cap, and her first paid mint was still Bronze.
        _freeMint(alice);
        uint256 keyA = _buyKey(alice);
        vm.prank(alice);
        pass.mintPaid{value: 0.031 ether}(keyA, 10);
        assertEq(pass.paidMintCount(alice), 10);
        uint256 bronzeA = 2; // Alice's Bronze
        _freeMint(bob);
        uint256 keyB = _buyKey(bob);
        vm.prank(bob);
        pass.mintPaid{value: 0.001 ether}(keyB, 1);
        uint256 bronzeB = pass.totalMinted();
        vm.prank(bob);
        pass.transferFrom(bob, alice, bronzeB);
        vm.prank(alice);
        pass.merge{value: 0.001 ether}(bronzeA, bronzeB);
        assertEq(pass.paidMintCount(alice), 10);
        assertEq(pass.mergeCount(alice), 1);
        (uint8 tier, bool available) = pass.nextPaidTier(alice);
        assertEq(tier, 0);
        assertFalse(available);
    }

    function testMergeRequiresAgentId() public {
        // Carol holds no Agent ID and no Key. Alice and Bob each sell her
        // a Bronze; she still cannot merge them (auditor M-2a).
        (uint256 bronzeA, uint256 bronzeB) = _twoBronzesForAlice();
        address carol = makeAddr("carol");
        vm.deal(carol, 1 ether);
        vm.prank(alice);
        pass.transferFrom(alice, carol, bronzeA);
        vm.prank(alice);
        pass.transferFrom(alice, carol, bronzeB);
        vm.prank(carol);
        vm.expectRevert(PawPass.NotAgentIdHolder.selector);
        pass.merge{value: 0.001 ether}(bronzeA, bronzeB);
    }

    function testSetSocialVerifierZeroReverts() public {
        vm.prank(owner);
        vm.expectRevert(PawPass.ZeroVerifier.selector);
        pass.setSocialVerifier(address(0));
    }

    function testKeyPauseBlocksPaidMint() public {
        _freeMint(alice);
        uint256 keyId = _buyKey(alice);
        vm.prank(owner);
        key.pause();
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        pass.mintPaid{value: 0.001 ether}(keyId, 1);
        vm.prank(owner);
        key.unpause();
        vm.prank(alice);
        pass.mintPaid{value: 0.001 ether}(keyId, 1);
        assertEq(pass.tierOf(pass.totalMinted()), 1);
    }

    // ---------- utils ----------

    function _startsWith(string memory s, string memory prefix) internal pure returns (bool) {
        bytes memory a = bytes(s);
        bytes memory b = bytes(prefix);
        if (a.length < b.length) return false;
        for (uint256 i = 0; i < b.length; i++) {
            if (a[i] != b[i]) return false;
        }
        return true;
    }
}
