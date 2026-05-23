// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";

/**
 * @title MembershipRegistry
 * @notice Paid platform membership. Members pay a one-time USDC fee to
 *         receive a non-transferable membership credential (ERC-5192-style
 *         soulbound NFT). Membership is required to subscribe to deals.
 *
 * Per Executive Summary:
 *  - Membership fee → non-transferable credential
 *  - Anyone may hold or trade XOG without membership
 *  - Only members may subscribe XOG into deals (combined with KYC check)
 *  - No token supply for membership — it's a fee, not a tradable instrument
 *
 * Implementation notes:
 *  - ERC-721 with soulbound enforcement (any transfer reverts except admin
 *    forceTransfer for estate/court orders)
 *  - One credential per address (mapping enforced)
 *  - Fee revenue routed to treasury per setMembershipFee
 *  - Tiered membership supported via tier field on the credential
 */
contract MembershipRegistry is ERC721, AccessControl {
    using SafeERC20 for IERC20;

    bytes32 public constant COMPLIANCE_ROLE = keccak256("COMPLIANCE_ROLE");
    bytes32 public constant TREASURY_ROLE = keccak256("TREASURY_ROLE");

    IERC20 public immutable usdc;
    address public treasury;

    uint256 public membershipFeeUsdc;  // e.g., 10_000e6 = $10,000

    /// @notice tier 1=standard, 2=premium, 3=institutional — informational
    struct Credential {
        uint64 issuedAt;
        uint64 expiresAt;     // 0 = never
        uint8 tier;
        bool revoked;
        string revocationReason;
    }

    uint256 private _nextTokenId = 1;
    mapping(uint256 => Credential) public credentials;
    mapping(address => uint256) public credentialOf;  // 0 = none

    event MembershipPurchased(address indexed member, uint256 tokenId, uint8 tier, uint256 feePaid);
    event MembershipRevoked(address indexed member, uint256 tokenId, string reason);
    event MembershipRestored(address indexed member, uint256 tokenId);
    event MembershipExpiryUpdated(uint256 indexed tokenId, uint64 expiresAt);
    event MembershipForceTransferred(address indexed from, address indexed to, uint256 tokenId, string reason);
    event FeeUpdated(uint256 newFeeUsdc);
    event TreasuryUpdated(address indexed newTreasury);

    error AlreadyMember();
    error NotEnoughUsdc();
    error NotTransferable();
    error MembershipNotFound();
    error MembershipExpired();
    error MembershipRevoked_();

    constructor(address admin, address treasury_, IERC20 usdc_, uint256 initialFeeUsdc)
        ERC721("Black Token Membership", "BTM")
    {
        require(treasury_ != address(0) && address(usdc_) != address(0), "zero addr");
        treasury = treasury_;
        usdc = usdc_;
        membershipFeeUsdc = initialFeeUsdc;

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(COMPLIANCE_ROLE, admin);
        _grantRole(TREASURY_ROLE, admin);
    }

    // ============ Membership purchase ============

    /// @notice Purchase membership. Caller must approve USDC to this contract.
    function purchaseMembership(uint8 tier) external returns (uint256 tokenId) {
        if (credentialOf[msg.sender] != 0) revert AlreadyMember();
        require(tier >= 1 && tier <= 3, "bad tier");

        usdc.safeTransferFrom(msg.sender, treasury, membershipFeeUsdc);

        tokenId = _nextTokenId++;
        credentials[tokenId] = Credential({
            issuedAt: uint64(block.timestamp),
            expiresAt: 0,  // perpetual by default
            tier: tier,
            revoked: false,
            revocationReason: ""
        });
        credentialOf[msg.sender] = tokenId;

        _safeMint(msg.sender, tokenId);
        emit MembershipPurchased(msg.sender, tokenId, tier, membershipFeeUsdc);
    }

    // ============ Eligibility check (used by Deal contracts) ============

    function isActiveMember(address account) public view returns (bool) {
        uint256 tokenId = credentialOf[account];
        if (tokenId == 0) return false;
        Credential memory c = credentials[tokenId];
        if (c.revoked) return false;
        if (c.expiresAt != 0 && c.expiresAt < block.timestamp) return false;
        return true;
    }

    function tierOf(address account) external view returns (uint8) {
        uint256 tokenId = credentialOf[account];
        if (tokenId == 0) return 0;
        return credentials[tokenId].tier;
    }

    // ============ Compliance: revoke / restore / force-transfer ============

    function revoke(address member, string calldata reason) external onlyRole(COMPLIANCE_ROLE) {
        uint256 tokenId = credentialOf[member];
        if (tokenId == 0) revert MembershipNotFound();
        Credential storage c = credentials[tokenId];
        c.revoked = true;
        c.revocationReason = reason;
        emit MembershipRevoked(member, tokenId, reason);
    }

    function restore(address member) external onlyRole(COMPLIANCE_ROLE) {
        uint256 tokenId = credentialOf[member];
        if (tokenId == 0) revert MembershipNotFound();
        credentials[tokenId].revoked = false;
        credentials[tokenId].revocationReason = "";
        emit MembershipRestored(member, tokenId);
    }

    function setExpiry(address member, uint64 expiresAt) external onlyRole(COMPLIANCE_ROLE) {
        uint256 tokenId = credentialOf[member];
        if (tokenId == 0) revert MembershipNotFound();
        credentials[tokenId].expiresAt = expiresAt;
        emit MembershipExpiryUpdated(tokenId, expiresAt);
    }

    /// @notice Force-transfer for estate / court order. Off-chain documentation required.
    /// Burns from `from`, mints to `to`, preserves credential data.
    function forceTransfer(address from, address to, string calldata reason)
        external
        onlyRole(COMPLIANCE_ROLE)
    {
        uint256 tokenId = credentialOf[from];
        if (tokenId == 0) revert MembershipNotFound();
        if (credentialOf[to] != 0) revert AlreadyMember();

        credentialOf[from] = 0;
        credentialOf[to] = tokenId;

        // Bypass soulbound restriction by performing burn+mint
        _burn(tokenId);
        _safeMint(to, tokenId);

        emit MembershipForceTransferred(from, to, tokenId, reason);
    }

    // ============ Treasury / admin ============

    function setMembershipFee(uint256 newFeeUsdc) external onlyRole(TREASURY_ROLE) {
        membershipFeeUsdc = newFeeUsdc;
        emit FeeUpdated(newFeeUsdc);
    }

    function setTreasury(address newTreasury) external onlyRole(TREASURY_ROLE) {
        require(newTreasury != address(0), "zero addr");
        treasury = newTreasury;
        emit TreasuryUpdated(newTreasury);
    }

    // ============ Soulbound enforcement ============

    /// @notice ERC-5192 interface
    function locked(uint256 tokenId) external view returns (bool) {
        return _ownerOf(tokenId) != address(0);  // all minted credentials are locked
    }

    /// @dev Blocks transfers but allows mint (from==0) and burn (to==0)
    function _update(address to, uint256 tokenId, address auth)
        internal
        override
        returns (address)
    {
        address from = _ownerOf(tokenId);
        if (from != address(0) && to != address(0)) revert NotTransferable();
        return super._update(to, tokenId, auth);
    }

    function supportsInterface(bytes4 interfaceId)
        public
        view
        override(ERC721, AccessControl)
        returns (bool)
    {
        return super.supportsInterface(interfaceId);
    }
}
