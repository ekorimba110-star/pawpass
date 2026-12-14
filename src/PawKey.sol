// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import "@openzeppelin/contracts/access/Ownable2Step.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/Base64.sol";
import "@openzeppelin/contracts/utils/Strings.sol";

/// @title Paw Key — gate pass for Paw Pass paid mints
/// @notice 1 Key = 10 paid-mint charges. Charges live on the tokenId, so a
///         transferred Key carries its remaining charges with it. A Key with
///         0 charges stays as a collectible and no longer opens paid mints.
/// @dev Agent ID gate: caller must hold >= 1 token of the Space ID Agent ID
///      registry (mainnet 0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F).
///      That registry does not exist on BSC testnet: deploy
///      MockAgentIdRegistry and pass its address instead. Mainnet MUST use
///      the real registry address, never a mock.
import "./IAgentIdRegistry.sol";

contract PawKey is ERC721, Ownable2Step, Pausable, ReentrancyGuard {
    uint256 public constant MAX_SUPPLY = 1000;
    uint256 public constant KEY_PRICE = 0.002 ether;
    uint8 public constant CHARGES_PER_KEY = 10;

    IAgentIdRegistry public immutable agentIdRegistry;

    uint256 public totalMinted;
    mapping(uint256 => uint8) public chargesRemaining;
    address public passContract;

    event KeyPurchased(address indexed buyer, uint256 indexed tokenId);
    event ChargesUsed(uint256 indexed tokenId, address indexed user, uint8 amount, uint8 remaining);
    event PassContractSet(address indexed passContract);
    event Withdrawn(address indexed to, uint256 amount);

    error NotAgentIdHolder();
    error MaxSupplyReached();
    error WrongPayment();
    error PassContractAlreadySet();
    error NotPassContract();
    error InsufficientCharges();
    error NotKeyOwner();
    error RenounceDisabled();

    constructor(address registry_, address initialOwner_)
        ERC721("Paw Key", "PAWKEY")
        Ownable(initialOwner_)
    {
        agentIdRegistry = IAgentIdRegistry(registry_);
    }

    /// @notice Ownership can never be renounced: renouncing would brick
    ///         withdraw() + pause() forever and lock all contract funds.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    /// @notice One-time wiring: only the Paw Pass contract may consume charges.
    function setPassContract(address pass_) external onlyOwner {
        if (passContract != address(0)) revert PassContractAlreadySet();
        passContract = pass_;
        emit PassContractSet(pass_);
    }

    /// @notice Buy one Key. Requires holding an Agent ID. No per-wallet cap.
    function buyKey() external payable nonReentrant whenNotPaused {
        if (agentIdRegistry.balanceOf(msg.sender) == 0) revert NotAgentIdHolder();
        if (msg.value != KEY_PRICE) revert WrongPayment();
        if (totalMinted >= MAX_SUPPLY) revert MaxSupplyReached();
        totalMinted += 1;
        uint256 tokenId = totalMinted;
        chargesRemaining[tokenId] = CHARGES_PER_KEY;
        _safeMint(msg.sender, tokenId);
        emit KeyPurchased(msg.sender, tokenId);
    }

    /// @notice Called by the Paw Pass contract when a paid mint consumes charges.
    ///         whenNotPaused: pausing the Key must also stop paid mints from
    ///         consuming charges, so the emergency pause is consistent
    ///         across both contracts (auditor INFO).
    function useCharges(uint256 tokenId, uint8 amount, address user) external whenNotPaused {
        if (msg.sender != passContract) revert NotPassContract();
        if (_ownerOf(tokenId) != user) revert NotKeyOwner();
        uint8 remaining = chargesRemaining[tokenId];
        if (remaining < amount) revert InsufficientCharges();
        chargesRemaining[tokenId] = remaining - amount;
        emit ChargesUsed(tokenId, user, amount, remaining - amount);
    }

    function chargesOf(uint256 tokenId) external view returns (uint8) {
        return chargesRemaining[tokenId];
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

    /// @notice Fully on-chain metadata. Art is a SIMPLE placeholder SVG
    ///         (gold key + live charge counter), not the sample .webp art.
    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        if (_ownerOf(tokenId) == address(0)) revert ERC721NonexistentToken(tokenId);
        uint8 charges = chargesRemaining[tokenId];
        string memory svg = string(
            abi.encodePacked(
                "<svg xmlns='http://www.w3.org/2000/svg' width='400' height='560' viewBox='0 0 400 560'>",
                "<rect width='400' height='560' fill='#0D0D0D'/>",
                "<rect x='12' y='12' width='376' height='536' fill='none' stroke='#C9A227' stroke-width='4'/>",
                "<text x='200' y='90' font-family='serif' font-size='36' fill='#C9A227' text-anchor='middle'>PAW KEY</text>",
                "<circle cx='200' cy='240' r='55' fill='none' stroke='#C9A227' stroke-width='10'/>",
                "<rect x='192' y='290' width='16' height='130' fill='#C9A227'/>",
                "<rect x='208' y='360' width='30' height='14' fill='#C9A227'/>",
                "<rect x='208' y='392' width='30' height='14' fill='#C9A227'/>",
                "<text x='200' y='480' font-family='serif' font-size='28' fill='#C9A227' text-anchor='middle'>CHARGES: ",
                Strings.toString(charges),
                "/10</text></svg>"
            )
        );
        string memory json = Base64.encode(
            bytes(
                string(
                    abi.encodePacked(
                        '{"name":"Paw Key #',
                        Strings.toString(tokenId),
                        '","description":"Paw Key - opens 10 Paw Pass paid mints. Charges live on the token and travel with it when transferred.","image":"data:image/svg+xml;base64,',
                        Base64.encode(bytes(svg)),
                        '","attributes":[{"trait_type":"Charges Remaining","value":',
                        Strings.toString(charges),
                        "}]}"
                    )
                )
            )
        );
        return string(abi.encodePacked("data:application/json;base64,", json));
    }
}
