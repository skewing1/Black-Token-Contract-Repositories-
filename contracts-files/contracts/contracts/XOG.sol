// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

/**
 * @title XOG — Black Token platform token
 * @notice The freely-tradable platform token. Burned permanently when an
 *         investor subscribes to a deal; never re-minted to redeem investors.
 *
 * Economics:
 *  - 1B hard cap, immutable
 *  - 200M minted at deployment to platform treasury for liquidity, market
 *    making, and incentive programs
 *  - Remaining 800M mintable subject to a per-epoch rate limit (default
 *    50M / 30 days). Limit can be reduced via governance but never raised.
 *  - Subscription to deals BURNS XOG. Net long-term supply trends down as
 *    deal flow accelerates.
 *  - Royalty distributions are funded by treasury market-buys (existing
 *    XOG redistributed via OTC and airdrop), not new mint.
 *
 * Compliance posture:
 *  - ERC-20 with permits (gasless approvals)
 *  - ERC-1404-style transfer restrictions: address-level sanctions
 *    blocklist + global pause + emergency force-transfer
 *  - No on-chain governance via XOG holdings. Platform decisions are
 *    founder-led per Executive Summary. Per-deal governance lives in the
 *    Deal contract and is weighted by USD contribution (PositionNFT).
 */
contract XOG is ERC20, ERC20Permit, ERC20Burnable, AccessControl, Pausable {
    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant COMPLIANCE_ROLE = keccak256("COMPLIANCE_ROLE");
    bytes32 public constant GOVERNANCE_ROLE = keccak256("GOVERNANCE_ROLE");

    uint256 public constant CAP = 1_000_000_000 * 1e18;

    // --- Mint rate limiting ---
    uint256 public mintLimitPerEpoch;
    uint256 public mintEpoch;
    uint256 public currentEpochMinted;
    uint256 public currentEpochStart;

    // --- Sanctions blocklist ---
    mapping(address => bool) public blocked;

    // ERC-1404 codes
    uint8 public constant SUCCESS = 0;
    uint8 public constant FAIL_PAUSED = 1;
    uint8 public constant FAIL_BLOCKED_SENDER = 2;
    uint8 public constant FAIL_BLOCKED_RECIPIENT = 3;

    event AddressBlocked(address indexed account, bool isBlocked, string reason);
    event ForcedTransfer(address indexed from, address indexed to, uint256 amount, string reason);
    event BurnedForDeal(address indexed from, address indexed deal, uint256 amount);
    event MintLimitReduced(uint256 newLimitPerEpoch, uint256 newEpochSeconds);

    error TransferRestricted(uint8 code, string message);
    error CapExceeded();
    error MintLimitExceeded(uint256 attempted, uint256 limit);

    constructor(address admin, address treasury, uint256 initialTreasuryMint)
        ERC20("Black Token XOG", "XOG")
        ERC20Permit("Black Token XOG")
    {
        require(initialTreasuryMint <= CAP, "XOG: initial > cap");

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(MINTER_ROLE, admin);
        _grantRole(PAUSER_ROLE, admin);
        _grantRole(COMPLIANCE_ROLE, admin);
        _grantRole(GOVERNANCE_ROLE, admin);

        mintLimitPerEpoch = 50_000_000 * 1e18;
        mintEpoch = 30 days;
        currentEpochStart = block.timestamp;

        if (initialTreasuryMint > 0) {
            _mint(treasury, initialTreasuryMint);
        }
    }

    // ============ Mint ============

    function mint(address to, uint256 amount) external onlyRole(MINTER_ROLE) {
        if (totalSupply() + amount > CAP) revert CapExceeded();

        if (block.timestamp >= currentEpochStart + mintEpoch) {
            currentEpochStart = block.timestamp;
            currentEpochMinted = 0;
        }
        if (currentEpochMinted + amount > mintLimitPerEpoch) {
            revert MintLimitExceeded(currentEpochMinted + amount, mintLimitPerEpoch);
        }
        currentEpochMinted += amount;

        _mint(to, amount);
    }

    /// @notice Burns msg.sender's XOG and emits an event tagging the deal it's burned for.
    /// Called by the Deal contract during subscribe() — the Deal pulls XOG via burnFrom().
    function burnForDeal(address from, uint256 amount, address deal) external {
        // Anyone can call but the burn comes from `from`'s allowance to msg.sender
        _spendAllowance(from, msg.sender, amount);
        _burn(from, amount);
        emit BurnedForDeal(from, deal, amount);
    }

    // ============ Governance: can only TIGHTEN mint limit, never loosen ============

    function tightenMintLimit(uint256 newLimitPerEpoch, uint256 newEpochSeconds)
        external
        onlyRole(GOVERNANCE_ROLE)
    {
        require(newLimitPerEpoch <= mintLimitPerEpoch, "XOG: only tighten");
        require(newEpochSeconds >= 1 days && newEpochSeconds <= 365 days, "XOG: bad epoch");
        mintLimitPerEpoch = newLimitPerEpoch;
        mintEpoch = newEpochSeconds;
        emit MintLimitReduced(newLimitPerEpoch, newEpochSeconds);
    }

    function remainingMintInEpoch() external view returns (uint256) {
        if (block.timestamp >= currentEpochStart + mintEpoch) return mintLimitPerEpoch;
        return mintLimitPerEpoch > currentEpochMinted
            ? mintLimitPerEpoch - currentEpochMinted
            : 0;
    }

    function remainingCap() external view returns (uint256) {
        return CAP - totalSupply();
    }

    // ============ ERC-1404 restriction surface ============

    function detectTransferRestriction(address from, address to, uint256 /*amount*/)
        public
        view
        returns (uint8)
    {
        if (paused()) return FAIL_PAUSED;
        if (blocked[from]) return FAIL_BLOCKED_SENDER;
        if (blocked[to]) return FAIL_BLOCKED_RECIPIENT;
        return SUCCESS;
    }

    function messageForTransferRestriction(uint8 code) external pure returns (string memory) {
        if (code == FAIL_PAUSED) return "XOG: transfers paused";
        if (code == FAIL_BLOCKED_SENDER) return "XOG: sender blocked (sanctions)";
        if (code == FAIL_BLOCKED_RECIPIENT) return "XOG: recipient blocked (sanctions)";
        return "";
    }

    function setBlocked(address account, bool isBlocked, string calldata reason)
        external
        onlyRole(COMPLIANCE_ROLE)
    {
        blocked[account] = isBlocked;
        emit AddressBlocked(account, isBlocked, reason);
    }

    function pause() external onlyRole(PAUSER_ROLE) { _pause(); }
    function unpause() external onlyRole(PAUSER_ROLE) { _unpause(); }

    function forceTransfer(address from, address to, uint256 amount, string calldata reason)
        external
        onlyRole(COMPLIANCE_ROLE)
    {
        _update(from, to, amount);
        emit ForcedTransfer(from, to, amount, reason);
    }

    // ============ ERC-20 hook ============

    function _update(address from, address to, uint256 amount) internal override {
        if (from != address(0) && to != address(0)) {
            uint8 code = detectTransferRestriction(from, to, amount);
            if (code != SUCCESS) {
                revert TransferRestricted(code, this.messageForTransferRestriction(code));
            }
        }
        super._update(from, to, amount);
    }
}
