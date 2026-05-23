// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";

/**
 * @title KYCRegistry
 * @notice Identity verification registry for the Black Token platform.
 *
 * Two-stage gating to subscribe to a deal:
 *  1. Active membership (paid, via MembershipRegistry)
 *  2. KYC verification (here) — with accreditation flag set for accredited-only deals
 *
 * Off-chain KYC happens via Persona / Sumsub / Onfido. After verification
 * confirms identity and accreditation status, the VERIFIER_ROLE pushes the
 * result here.
 */
contract KYCRegistry is AccessControl {
    bytes32 public constant VERIFIER_ROLE = keccak256("VERIFIER_ROLE");

    struct Verification {
        bool verified;
        bool accredited;
        bytes32 jurisdiction;  // ISO country code as bytes32 ("US", "GB", etc.)
        uint48 verifiedAt;
        uint48 expiresAt;
    }

    mapping(address => Verification) public verifications;
    mapping(bytes32 => bool) public blockedJurisdictions;

    event Verified(address indexed account, bool accredited, bytes32 jurisdiction, uint48 expiresAt);
    event Revoked(address indexed account, string reason);
    event JurisdictionBlocked(bytes32 indexed jurisdiction, bool blocked);

    constructor(address admin) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(VERIFIER_ROLE, admin);
    }

    function setVerification(
        address account,
        bool accredited,
        bytes32 jurisdiction,
        uint48 expiresAt
    ) external onlyRole(VERIFIER_ROLE) {
        require(expiresAt > block.timestamp, "KYC: bad expiry");
        verifications[account] = Verification({
            verified: true,
            accredited: accredited,
            jurisdiction: jurisdiction,
            verifiedAt: uint48(block.timestamp),
            expiresAt: expiresAt
        });
        emit Verified(account, accredited, jurisdiction, expiresAt);
    }

    function revoke(address account, string calldata reason) external onlyRole(VERIFIER_ROLE) {
        delete verifications[account];
        emit Revoked(account, reason);
    }

    function setBlockedJurisdiction(bytes32 jurisdiction, bool isBlocked)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        blockedJurisdictions[jurisdiction] = isBlocked;
        emit JurisdictionBlocked(jurisdiction, isBlocked);
    }

    function isVerified(address account) public view returns (bool) {
        Verification memory v = verifications[account];
        return v.verified
            && v.expiresAt > block.timestamp
            && !blockedJurisdictions[v.jurisdiction];
    }

    function isAccredited(address account) external view returns (bool) {
        return isVerified(account) && verifications[account].accredited;
    }
}
