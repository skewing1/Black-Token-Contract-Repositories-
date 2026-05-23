// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {ERC721Enumerable} from "@openzeppelin/contracts/token/ERC721/extensions/ERC721Enumerable.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";

/**
 * @title PositionNFT
 * @notice Soulbound NFT representing an investor's working-interest position
 *         in a single oil & gas deal. One PositionNFT instance per Deal
 *         contract (the Deal is the only minter).
 *
 * Design:
 *  - Soulbound (no transfers, with compliance-role forceTransfer for estate/court)
 *  - Stores per-position metadata: USD contributed, original XOG burned at
 *    stake, subscription timestamp, and the corresponding deal ID
 *  - Burned on: (a) abandonment vote, (b) sale-to-third-party redemption
 *  - Capital-call expansion: an existing position can have its USD contribution
 *    field grown by addContribution(tokenId, additionalUsd) — only callable by
 *    the parent Deal contract during a workover window
 *  - Enumerable so the Deal can iterate positions for batch distribution if
 *    needed (though primary distribution uses the accumulator pattern)
 */
contract PositionNFT is ERC721Enumerable, AccessControl {
    bytes32 public constant DEAL_ROLE = keccak256("DEAL_ROLE");
    bytes32 public constant COMPLIANCE_ROLE = keccak256("COMPLIANCE_ROLE");

    struct Position {
        uint256 usdContributed;     // cumulative USD value at subscription time(s)
        uint256 xogBurned;          // cumulative XOG burned for this position
        uint64 subscribedAt;        // timestamp of original subscription
        uint64 lastContributionAt;  // updated on workover capital calls
        bool active;
    }

    /// @notice The single Deal that this PositionNFT serves
    address public immutable deal;
    string public dealListingId;

    uint256 private _nextTokenId = 1;
    mapping(uint256 => Position) public positions;

    event PositionMinted(
        uint256 indexed tokenId,
        address indexed holder,
        uint256 usdContributed,
        uint256 xogBurned
    );
    event PositionExpanded(
        uint256 indexed tokenId,
        uint256 additionalUsd,
        uint256 additionalXogBurned,
        uint256 newTotalUsd
    );
    event PositionBurned(uint256 indexed tokenId, address indexed holder, string reason);
    event PositionForceTransferred(
        address indexed from,
        address indexed to,
        uint256 indexed tokenId,
        string reason
    );

    error NotTransferable();
    error PositionInactive();
    error NotPositionHolder();

    constructor(
        address admin,
        address dealAddress,
        string memory listingId,
        string memory name_,
        string memory symbol_
    ) ERC721(name_, symbol_) {
        require(dealAddress != address(0), "zero deal");
        deal = dealAddress;
        dealListingId = listingId;

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(DEAL_ROLE, dealAddress);
        _grantRole(COMPLIANCE_ROLE, admin);
    }

    // ============ Mint / expand / burn (callable only by Deal) ============

    function mintPosition(
        address holder,
        uint256 usdContributed,
        uint256 xogBurned
    ) external onlyRole(DEAL_ROLE) returns (uint256 tokenId) {
        tokenId = _nextTokenId++;
        positions[tokenId] = Position({
            usdContributed: usdContributed,
            xogBurned: xogBurned,
            subscribedAt: uint64(block.timestamp),
            lastContributionAt: uint64(block.timestamp),
            active: true
        });
        _safeMint(holder, tokenId);
        emit PositionMinted(tokenId, holder, usdContributed, xogBurned);
    }

    /// @notice Used during workover capital calls — expands an existing
    /// position's contribution without minting a new NFT.
    function addContribution(
        uint256 tokenId,
        uint256 additionalUsd,
        uint256 additionalXogBurned
    ) external onlyRole(DEAL_ROLE) {
        Position storage p = positions[tokenId];
        if (!p.active) revert PositionInactive();
        p.usdContributed += additionalUsd;
        p.xogBurned += additionalXogBurned;
        p.lastContributionAt = uint64(block.timestamp);
        emit PositionExpanded(tokenId, additionalUsd, additionalXogBurned, p.usdContributed);
    }

    function burnPosition(uint256 tokenId, string calldata reason) external onlyRole(DEAL_ROLE) {
        address owner = ownerOf(tokenId);
        positions[tokenId].active = false;
        _burn(tokenId);
        emit PositionBurned(tokenId, owner, reason);
    }

    // ============ Views ============

    function isActive(uint256 tokenId) external view returns (bool) {
        return positions[tokenId].active;
    }

    function usdContributedOf(uint256 tokenId) external view returns (uint256) {
        return positions[tokenId].usdContributed;
    }

    function holderUsdContributedTotal(address holder) external view returns (uint256 total) {
        uint256 count = balanceOf(holder);
        for (uint256 i = 0; i < count; i++) {
            total += positions[tokenOfOwnerByIndex(holder, i)].usdContributed;
        }
    }

    // ============ Compliance: force-transfer for estate / court ============

    function forceTransfer(address from, address to, uint256 tokenId, string calldata reason)
        external
        onlyRole(COMPLIANCE_ROLE)
    {
        require(_ownerOf(tokenId) == from, "wrong owner");
        // Burn-mint pattern bypasses soulbound restriction
        _burn(tokenId);
        _safeMint(to, tokenId);
        // Position data persists (mapping not deleted on burn)
        positions[tokenId].active = true;
        emit PositionForceTransferred(from, to, tokenId, reason);
    }

    // ============ ERC-5192 soulbound interface ============

    function locked(uint256 tokenId) external view returns (bool) {
        return _ownerOf(tokenId) != address(0);
    }

    /// @dev Blocks all peer-to-peer transfers. Allows mint (from==0), burn
    /// (to==0), and force-transfers (which use _burn + _safeMint).
    function _update(address to, uint256 tokenId, address auth)
        internal
        override(ERC721Enumerable)
        returns (address)
    {
        address from = _ownerOf(tokenId);
        if (from != address(0) && to != address(0)) revert NotTransferable();
        return super._update(to, tokenId, auth);
    }

    function _increaseBalance(address account, uint128 value)
        internal
        override(ERC721Enumerable)
    {
        super._increaseBalance(account, value);
    }

    function supportsInterface(bytes4 interfaceId)
        public
        view
        override(ERC721Enumerable, AccessControl)
        returns (bool)
    {
        return super.supportsInterface(interfaceId);
    }
}
