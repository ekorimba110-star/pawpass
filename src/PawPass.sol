// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import "@openzeppelin/contracts/token/common/ERC2981.sol";
import "@openzeppelin/contracts/access/Ownable2Step.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/Base64.sol";
import "@openzeppelin/contracts/utils/Strings.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/utils/cryptography/EIP712.sol";

/// @title Paw Pass — Agent ID-gated NFT, sequential tiers, Key-gated paid mints
/// @notice Free mint: 1 per wallet holding an Agent ID (tier STANDARD).
///         Paid mints: only while the minter holds a Paw Key with remaining
///         charges; TIERED pricing per tier (Bronze 0.001, Silver 0.001,
///         Gold 0.001, Platinum 0.002, Diamond 0.002, Ruby 0.003,
///         Sapphire 0.003, Emerald 0.005, Amethyst 0.005, Obsidian 0.008
///         BNB); mintPaid(n) mints n = 1..10 in ONE tx and charges the sum
///         of the next n tier prices (bulk 10 = 0.031 BNB).
///         Tiers are SEQUENTIAL per wallet and cannot be chosen:
///         paid #1 Bronze, #2 Silver, #3 Gold, #4 Platinum, #5 Diamond,
///         #6 Ruby, #7 Sapphire, #8 Emerald, #9 Amethyst, #10 Obsidian.
///         Merge: two same-tier Passes + MERGE_FEE (0.001 BNB) burn into
///         ONE of the next tier (Obsidian cannot merge). The merged token
///         counts toward supply and the wallet's paid-mint count, but
///         consumes NO Key charges and is NOT a free mint.
///         No redeem, no token, no hidden mint path — every mint path here
///         is open, priced, and enforced on-chain.
import "./IAgentIdRegistry.sol";

interface IPawKey {
    function useCharges(uint256 tokenId, uint8 amount, address user) external;
}

contract PawPass is ERC721, ERC2981, Ownable2Step, Pausable, ReentrancyGuard, EIP712 {
    uint256 public constant MAX_SUPPLY = 10000;
    uint8 public constant MAX_PAID_PER_WALLET = 10;
    uint256 public constant MERGE_FEE = 0.001 ether;

    // Tier 0 = free STANDARD; paid mints 1..10 map to tiers 1..10.

    // EIP-712 typehash for the social-gated free mint:
    // FreeMint(address wallet,uint256 nonce,uint256 deadline)
    bytes32 public constant FREE_MINT_TYPEHASH =
        keccak256("FreeMint(address wallet,uint256 nonce,uint256 deadline)");

    IAgentIdRegistry public immutable agentIdRegistry;
    IPawKey public immutable keyContract;

    uint256 public totalMinted;
    mapping(uint256 => uint8) public tierOf;
    mapping(address => bool) public hasFreeMinted;
    // uint256 (not uint8): repeated merges can push this past 255.
    mapping(address => uint256) public paidMintCount;

    /// @notice Merges performed per wallet (auditor M-2b: merges must NOT
    ///         inflate paidMintCount, or the tier ladder desyncs).
    mapping(address => uint256) public mergeCount;
    // Per-wallet replay nonce for the social-gated free mint.
    mapping(address => uint256) public nonces;
    // Backend signer that attests the minter did the X tasks (follow +
    // like + comment + repost on @PawPassNFT, all from ONE X account).
    // Rotatable by the owner; the key itself lives server-side only.
    address public socialVerifier;

    event FreeMinted(address indexed minter, uint256 indexed tokenId);
    event PaidMinted(
        address indexed minter, uint256 indexed keyTokenId, uint8 count, uint256 firstTokenId
    );
    event Merged(
        address indexed owner,
        uint256 indexed burnedTokenA,
        uint256 indexed burnedTokenB,
        uint256 newTokenId,
        uint8 newTier
    );
    event Withdrawn(address indexed to, uint256 amount);
    event SocialVerifierSet(address indexed verifier);

    error NotAgentIdHolder();
    error FreeMintAlreadyClaimed();
    error MaxSupplyReached();
    error WrongPayment();
    error InvalidMintCount();
    error PaidLimitExceeded();
    error NotTokenOwner();
    error MergeTierMismatch();
    error MergeTopTier();
    error MergeFreeTier();
    error SignatureExpired();
    error InvalidSignature();
    error RenounceDisabled();
    error ZeroVerifier();

    constructor(address registry_, address keyContract_, address initialOwner_, address socialVerifier_)
        ERC721("Paw Pass", "PAW")
        Ownable(initialOwner_)
        EIP712("Paw Pass", "1")
    {
        agentIdRegistry = IAgentIdRegistry(registry_);
        keyContract = IPawKey(keyContract_);
        if (socialVerifier_ == address(0)) revert ZeroVerifier();
        socialVerifier = socialVerifier_;
        // 5% secondary royalty to the owner/treasury (doc §5).
        _setDefaultRoyalty(initialOwner_, 500);
    }

    /// @notice Ownership can never be renounced: renouncing would brick
    ///         withdraw() + pause() forever and lock all contract funds.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    /// @notice Rotate the backend signer for the social-gated free mint.
    ///         Rejects address(0): a zero verifier would brick all free
    ///         mints until rotated back (auditor S-2).
    function setSocialVerifier(address verifier_) external onlyOwner {
        if (verifier_ == address(0)) revert ZeroVerifier();
        socialVerifier = verifier_;
        emit SocialVerifierSet(verifier_);
    }

    /// @notice The exact EIP-712 digest the backend signs for `wallet`'s
    ///         free mint (current nonce + deadline). The mint site backend
    ///         signs this with the socialVerifier key after verifying the
    ///         X tasks; the minter submits the signature to mintFree().
    function freeMintDigest(address wallet, uint256 deadline) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(abi.encode(FREE_MINT_TYPEHASH, wallet, nonces[wallet], deadline))
        );
    }

    /// @notice 1 free mint per wallet holding an Agent ID. Tier: STANDARD.
    ///         SOCIAL GATE (bos 22 Nov): the minter must ALSO prove they did
    ///         the X tasks — follow the Paw Pass X account + like + comment
    ///         + repost, all from ONE X account. Proof is an EIP-712 signature from
    ///         socialVerifier over (wallet, current nonce, deadline); the
    ///         backend signs only after verifying the X actions. The nonce
    ///         is consumed on mint, so a signature cannot be replayed.
    function mintFree(bytes calldata signature, uint256 deadline) external nonReentrant whenNotPaused {
        if (block.timestamp > deadline) revert SignatureExpired();
        if (signature.length != 65) revert InvalidSignature();
        address signer = ECDSA.recover(freeMintDigest(msg.sender, deadline), signature);
        if (signer != socialVerifier) revert InvalidSignature();
        nonces[msg.sender] += 1;
        if (agentIdRegistry.balanceOf(msg.sender) == 0) revert NotAgentIdHolder();
        if (hasFreeMinted[msg.sender]) revert FreeMintAlreadyClaimed();
        if (totalMinted >= MAX_SUPPLY) revert MaxSupplyReached();
        hasFreeMinted[msg.sender] = true;
        totalMinted += 1;
        uint256 tokenId = totalMinted;
        tierOf[tokenId] = 0; // STANDARD
        _safeMint(msg.sender, tokenId);
        emit FreeMinted(msg.sender, tokenId);
    }

    /// @notice Paid mint, n = 1..10 in one transaction, still sequential.
    ///         Charges the SUM of the next n tier prices for this wallet
    ///         (e.g. Bronze..Diamond = 0.007 ether; Bronze..Obsidian =
    ///         0.031 ether). Charges are consumed BEFORE the per-wallet cap
    ///         check, so a later revert rolls the consumption back.
    /// @param keyTokenId The caller's Paw Key whose charges pay for the mint.
    function mintPaid(uint256 keyTokenId, uint8 n) external payable nonReentrant whenNotPaused {
        if (n < 1 || n > MAX_PAID_PER_WALLET) revert InvalidMintCount();
        uint256 already = paidMintCount[msg.sender];
        if (msg.value != _paidMintPrice(already, n)) revert WrongPayment();
        if (agentIdRegistry.balanceOf(msg.sender) == 0) revert NotAgentIdHolder();
        // Consume charges first; reverts if caller does not own the Key
        // or the Key has fewer than n charges left. A later revert in this
        // call rolls the consumption back, so no charges are lost.
        keyContract.useCharges(keyTokenId, n, msg.sender);
        if (already + n > MAX_PAID_PER_WALLET) revert PaidLimitExceeded();
        if (totalMinted + n > MAX_SUPPLY) revert MaxSupplyReached();
        uint256 firstTokenId = totalMinted + 1;
        // Effects before interactions: record the new count before minting.
        paidMintCount[msg.sender] = already + n;
        for (uint8 i = 0; i < n; i++) {
            totalMinted += 1;
            uint256 tokenId = totalMinted;
            tierOf[tokenId] = uint8(1 + already + i); // 1=Bronze .. 10=Obsidian
            _safeMint(msg.sender, tokenId);
        }
        emit PaidMinted(msg.sender, keyTokenId, n, firstTokenId);
    }

    /// @notice Merge two same-tier Passes into ONE of the next tier.
    ///         Burns both inputs and mints tier+1 to the caller for
    ///         MERGE_FEE. Consumes NO Key charges and is NOT a free mint;
    ///         the new token counts toward MAX_SUPPLY and the caller's
    ///         merge count (NOT the paid-mint count — auditor M-2b: counting
    ///         merges toward paidMintCount desyncs the tier ladder).
    ///         The caller must hold an Agent ID (auditor M-2a): without it,
    ///         a wallet that never held one could buy Passes and climb to
    ///         Obsidian entirely outside the Agent ID system.
    ///         Obsidian (tier 10) cannot merge.
    ///         PAID tiers only (tier >= 1): merging two STANDARD (tier 0,
    ///         free-mint) tokens would bypass the Paw Key gate for the
    ///         first paid tier, so it reverts with MergeFreeTier.
    function merge(uint256 tokenIdA, uint256 tokenIdB) external payable nonReentrant whenNotPaused {
        if (msg.value != MERGE_FEE) revert WrongPayment();
        if (ownerOf(tokenIdA) != msg.sender || ownerOf(tokenIdB) != msg.sender) {
            revert NotTokenOwner();
        }
        if (agentIdRegistry.balanceOf(msg.sender) == 0) revert NotAgentIdHolder();
        uint8 tier = tierOf[tokenIdA];
        if (tierOf[tokenIdB] != tier) revert MergeTierMismatch();
        if (tier == 0) revert MergeFreeTier();
        if (tier >= 10) revert MergeTopTier();
        if (totalMinted >= MAX_SUPPLY) revert MaxSupplyReached();
        _burn(tokenIdA);
        _burn(tokenIdB);
        totalMinted += 1;
        uint256 newTokenId = totalMinted;
        tierOf[newTokenId] = tier + 1;
        mergeCount[msg.sender] += 1;
        _safeMint(msg.sender, newTokenId);
        emit Merged(msg.sender, tokenIdA, tokenIdB, newTokenId, tier + 1);
    }

    /// @notice Price of one paid mint at tier `tier` (1 = Bronze .. 10 =
    ///         Obsidian). Bulk mintPaid(10) on a fresh wallet costs the
    ///         full sum of these ten prices: 0.031 ether.
    function tierPrice(uint8 tier) public pure returns (uint256) {
        require(tier >= 1 && tier <= 10, "bad tier");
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
        return prices[tier - 1];
    }

    /// @notice Total price of the next `n` paid mints for `wallet`, in order.
    function nextPaidMintPrice(address wallet, uint8 n) external view returns (uint256) {
        return _paidMintPrice(paidMintCount[wallet], n);
    }

    /// @dev Sums the prices of the next n tiers after `already` paid mints.
    ///      Tiers past Obsidian have no price and contribute 0: such a call
    ///      reverts later at the per-wallet cap check, so the clamped sum
    ///      is never actually collected.
    function _paidMintPrice(uint256 already, uint8 n) internal pure returns (uint256 total) {
        for (uint8 i = 0; i < n; i++) {
            uint256 idx = already + i; // tier index 0..9 (tier = idx + 1)
            if (idx >= MAX_PAID_PER_WALLET) break;
            total += tierPrice(uint8(idx + 1));
        }
    }

    /// @notice The tier index (1..10) a wallet would get on its next paid
    ///         mint, and whether any paid mint is left for that wallet.
    function nextPaidTier(address wallet) external view returns (uint8 tier, bool available) {
        uint256 c = paidMintCount[wallet];
        if (c >= MAX_PAID_PER_WALLET) return (0, false);
        return (uint8(1 + c), true);
    }

    function tierName(uint8 tier) public pure returns (string memory) {
        string[11] memory names = [
            "STANDARD",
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
        require(tier < 11, "bad tier");
        return names[tier];
    }

    function tierColor(uint8 tier) public pure returns (string memory) {
        string[11] memory colors = [
            "#C9A227", // STANDARD gold
            "#CD7F32", // BRONZE
            "#C0C0C0", // SILVER
            "#FFD700", // GOLD
            "#E5E4E2", // PLATINUM
            "#B9F2FF", // DIAMOND
            "#E0115F", // RUBY
            "#0F52BA", // SAPPHIRE
            "#50C878", // EMERALD
            "#9966CC", // AMETHYST
            "#8A7CFF" // OBSIDIAN violet
        ];
        require(tier < 11, "bad tier");
        return colors[tier];
    }

    function withdraw() external onlyOwner nonReentrant {
        uint256 amount = address(this).balance;
        (bool ok, ) = owner().call{value: amount}("");
        require(ok, "withdraw failed");
        emit Withdrawn(owner(), amount);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function supportsInterface(bytes4 interfaceId)
        public
        view
        override(ERC721, ERC2981)
        returns (bool)
    {
        return super.supportsInterface(interfaceId);
    }

    /// @notice Fully on-chain metadata. Art is a SIMPLE placeholder SVG
    ///         (dark/gold card, gold paw, PAW PASS + tier name), not the
    ///         sample .webp art. Final generative SVG replaces this.
    /// @notice Per-token SVG: the serial number is printed ON the image
    ///         (#id under the title + "No. id / 10000" at the bottom) so a
    ///         screenshot of one token cannot pass as another. Split out
    ///         of tokenURI to keep the compiler stack shallow.
    function _svg(uint256 tokenId, uint8 tier) internal view returns (string memory) {
        string memory name = tierName(tier);
        string memory color = tierColor(tier);
        string memory id = Strings.toString(tokenId);
        string memory top = string(
            abi.encodePacked(
                "<svg xmlns='http://www.w3.org/2000/svg' width='400' height='560' viewBox='0 0 400 560'>",
                "<rect width='400' height='560' fill='#0D0D0D'/>",
                "<rect x='12' y='12' width='376' height='536' fill='none' stroke='#C9A227' stroke-width='4'/>",
                "<text x='200' y='90' font-family='serif' font-size='36' fill='#C9A227' text-anchor='middle'>PAW PASS</text>",
                "<text x='200' y='132' font-family='serif' font-size='30' fill='#C9A227' text-anchor='middle'>#",
                id,
                "</text>",
                "<g fill='",
                color,
                "'>",
                "<ellipse cx='200' cy='320' rx='55' ry='45'/>",
                "<ellipse cx='140' cy='250' rx='18' ry='26'/>",
                "<ellipse cx='180' cy='228' rx='18' ry='26'/>",
                "<ellipse cx='220' cy='228' rx='18' ry='26'/>",
                "<ellipse cx='260' cy='250' rx='18' ry='26'/>",
                "</g>"
            )
        );
        string memory bottom = string(
            abi.encodePacked(
                "<text x='200' y='480' font-family='serif' font-size='32' fill='#C9A227' text-anchor='middle'>",
                name,
                "</text>",
                "<text x='200' y='522' font-family='monospace' font-size='20' fill='#C9A227' text-anchor='middle'>No. ",
                id,
                " / ",
                Strings.toString(MAX_SUPPLY),
                "</text></svg>"
            )
        );
        return string(abi.encodePacked(top, bottom));
    }

    /// @notice Metadata attributes (Tier / Mint / Token ID / Serial) as a
    ///         separate helper so tokenURI stays shallow enough to compile.
    function _attributes(uint256 tokenId, uint8 tier, string memory name) internal view returns (string memory) {
        return
            string(
                abi.encodePacked(
                    '","attributes":[{"trait_type":"Tier","value":"',
                    name,
                    '"},{"trait_type":"Mint","value":"',
                    tier == 0 ? "Free" : "Paid",
                    '"},{"trait_type":"Token ID","value":"',
                    Strings.toString(tokenId),
                    '"},{"trait_type":"Serial","value":"',
                    Strings.toString(tokenId),
                    " / ",
                    Strings.toString(MAX_SUPPLY),
                    '"}]}'
                )
            );
    }

    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        if (_ownerOf(tokenId) == address(0)) revert ERC721NonexistentToken(tokenId);
        uint8 tier = tierOf[tokenId];
        string memory name = tierName(tier);
        string memory svg = _svg(tokenId, tier);
        string memory json = Base64.encode(
            bytes(
                string(
                    abi.encodePacked(
                        '{"name":"Paw Pass #',
                        Strings.toString(tokenId),
                        " - ",
                        name,
                        '","description":"Paw Pass - Agent ID-gated collectible. Tiers are sequential and cannot be chosen: free is STANDARD, paid mints run Bronze to Obsidian in order.","image":"data:image/svg+xml;base64,',
                        Base64.encode(bytes(svg)),
                        _attributes(tokenId, tier, name)
                    )
                )
            )
        );
        return string(abi.encodePacked("data:application/json;base64,", json));
    }
}
