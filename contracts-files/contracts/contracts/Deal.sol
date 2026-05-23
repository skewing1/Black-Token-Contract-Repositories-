// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {IXogPriceOracle} from "../interfaces/IXogPriceOracle.sol";
import {IXOG, IMembershipRegistry, IKYCRegistry, IPositionNFT} from "../interfaces/IDealDependencies.sol";

/**
 * @title Deal (v5)
 * @notice Per-well subscription, royalty distribution, and governance contract.
 *
 * Investor flow:
 *   1. Confirm active membership (paid fee via MembershipRegistry) and KYC.
 *   2. Subscribe: approve XOG, call subscribe(xogAmount).
 *      - XOG is PERMANENTLY BURNED (via XOG.burnForDeal).
 *      - Soulbound PositionNFT minted to the investor with USD-equivalent
 *        contribution recorded at the moment of subscribe (oracle snapshot).
 *      - No unstake function exists. The investor's value flows from:
 *         (a) Year 1 tax deductions (IDC, TDC bonus depreciation, depletion)
 *         (b) Royalty XOG distributions while the well produces
 *         (c) Sale proceeds if the well is voted to be sold
 *
 * Operator/treasury flow:
 *   3. Net well revenue (off-chain): operator pays the 20% promoted interest,
 *      operating expenses, then USD remainder is sent to treasury.
 *   4. Treasury (off-chain): executes OTC market buy of XOG with the USD.
 *   5. Treasury calls depositRoyaltyXog(amount) on this Deal, depositing XOG.
 *   6. Investors call claimRoyalty(tokenIds[]) to pull their pro-rata share.
 *
 * Governance:
 *   - PositionNFT holders vote on three types of proposals:
 *       WORKOVER  — open a capital-call window for additional XOG burning
 *       SALE      — sell the well to a third party (USD proceeds → buyback XOG → distribute)
 *       ABANDON   — terminate without sale; NFTs burned, no payout
 *   - Vote weight = USD contribution on each NFT
 *   - Configurable quorum + threshold; ABANDON/SALE require supermajority
 */
contract Deal is AccessControl, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ Roles ============
    bytes32 public constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");
    bytes32 public constant TREASURY_ROLE = keccak256("TREASURY_ROLE");
    bytes32 public constant FACTORY_ROLE = keccak256("FACTORY_ROLE");

    // ============ Immutable contract refs ============
    IXOG public immutable xog;
    IERC20 public immutable usdc;
    IPositionNFT public immutable positionNft;
    IMembershipRegistry public immutable membership;
    IKYCRegistry public immutable kyc;
    IXogPriceOracle public immutable priceOracle;

    // ============ Immutable deal config ============
    string public listingId;
    uint256 public immutable fundingGoalUsdc;
    uint256 public immutable minimumFundingUsdc;
    uint256 public immutable minSubscriptionUsdc;
    uint256 public immutable maxSubscriptionUsdc;  // 0 = no cap
    uint64 public immutable fundingDeadline;
    bool public immutable accreditedOnly;

    /// @notice Tax allocation for K-1 event emission (sum must equal 100)
    uint8 public immutable idcPercent;
    uint8 public immutable tdcPercent;

    /// @notice Max oracle staleness accepted at subscribe
    uint256 public constant MAX_ORACLE_AGE = 1 hours;
    uint256 private constant ACC_PRECISION = 1e30;

    // ============ Lifecycle state ============
    enum DealState {
        FUNDING,              // open for subscriptions
        FAILED_TO_FUND,       // funding deadline passed without hitting minimum
        OPERATING,            // funded; receiving royalty distributions
        WORKOVER_FUNDING,     // workover capital call open
        TERMINATED_ABANDONED, // abandoned by vote, no payout
        TERMINATED_SOLD       // sold to third party, proceeds distributed
    }
    DealState public state;

    // ============ Subscription totals ============
    uint256 public totalUsdContributed;
    uint256 public totalXogBurned;

    // ============ Distribution accumulator (Synthetix pattern) ============
    /// @notice Royalty XOG distributed per 1 USDC of contribution, scaled by ACC_PRECISION
    uint256 public accXogPerUsd;
    mapping(uint256 => uint256) public tokenDebt;        // tokenId → snapshot of acc at last sync
    mapping(uint256 => uint256) public tokenUnclaimed;
    uint256 public totalRoyaltyXogDistributed;
    uint256 public totalRoyaltyXogClaimed;

    // ============ Sale proceeds (filled after a SALE proposal executes) ============
    uint256 public salePerUsdShare;   // XOG payable per 1 USDC of contribution
    bool public salePayoutActive;

    // ============ Governance ============
    enum ProposalType { WORKOVER, SALE, ABANDON }
    enum ProposalState_ { PENDING, EXECUTED, REJECTED, EXPIRED }

    struct Proposal {
        ProposalType ptype;
        address proposer;
        bytes data;            // type-specific encoded params
        uint256 votesFor;       // weighted by USD contribution
        uint256 votesAgainst;
        uint64 deadline;
        ProposalState_ pstate;
    }

    /// @notice quorum in basis points of totalUsdContributed
    uint16 public quorumBps;
    /// @notice threshold in basis points for ordinary proposals (WORKOVER)
    uint16 public ordinaryThresholdBps;
    /// @notice threshold in basis points for major proposals (SALE/ABANDON)
    uint16 public superThresholdBps;
    uint64 public votingPeriod;

    uint256 public nextProposalId;
    mapping(uint256 => Proposal) public proposals;
    /// @notice proposalId → tokenId → hasVoted
    mapping(uint256 => mapping(uint256 => bool)) public hasVoted;

    /// @notice Workover state
    uint256 public workoverGoalUsdc;
    uint64 public workoverDeadline;
    uint256 public workoverRaisedUsdc;

    // ============ Events ============
    event Subscribed(
        address indexed investor,
        uint256 indexed tokenId,
        uint256 xogBurned,
        uint256 usdContributed,
        int256 xogPriceAtSub
    );
    event ContributionAdded(
        uint256 indexed tokenId,
        uint256 additionalXog,
        uint256 additionalUsd,
        int256 xogPriceAtAdd
    );
    event RoyaltyDeposited(address indexed depositor, uint256 xogAmount, uint256 newAcc);
    event RoyaltyClaimed(uint256 indexed tokenId, address indexed holder, uint256 xogAmount);
    event StateChanged(DealState oldState, DealState newState);
    event TaxAllocation(uint256 indexed tokenId, uint256 usdcContribution, uint8 idcPct, uint8 tdcPct);

    event ProposalCreated(
        uint256 indexed proposalId,
        ProposalType ptype,
        address indexed proposer,
        uint64 deadline
    );
    event Voted(uint256 indexed proposalId, uint256 indexed tokenId, address indexed voter, bool support, uint256 weight);
    event ProposalExecuted(uint256 indexed proposalId, ProposalType ptype);
    event ProposalRejected(uint256 indexed proposalId);

    event WorkoverOpened(uint256 indexed proposalId, uint256 goalUsdc, uint64 deadline);
    event SaleExecuted(uint256 saleProceedsXog, uint256 perUsdShare);
    event AbandonExecuted();

    // ============ Errors ============
    error NotMember();
    error NotVerified();
    error NotAccredited();
    error WrongState(DealState current, DealState expected);
    error FundingDeadlinePassed();
    error BelowMinimumSubscription(uint256 attempted, uint256 minimum);
    error AboveMaximumSubscription(uint256 attempted, uint256 maximum);
    error OverFundingGoal(uint256 attempted, uint256 remaining);
    error StaleOracle(uint256 age);
    error BadOraclePrice(int256 price);
    error NotPositionOwner();
    error PositionNotActive();
    error AlreadyVoted();
    error ProposalNotActive();
    error VotingPeriodNotEnded();
    error VotingPeriodEnded();
    error QuorumNotMet(uint256 turnoutBps, uint256 quorumBps);
    error ProposalDidNotPass();
    error WorkoverFundingClosed();
    error InvalidConstructorParams();
    error NotInSalePayout();

    // ============ Constructor params struct (avoids stack-too-deep) ============
    struct InitParams {
        address admin;
        address factory;
        address operator;
        address treasury;
        IXOG xog;
        IERC20 usdc;
        IPositionNFT positionNft;
        IMembershipRegistry membership;
        IKYCRegistry kyc;
        IXogPriceOracle priceOracle;
        string listingId;
        uint256 fundingGoalUsdc;
        uint256 minimumFundingUsdc;
        uint256 minSubscriptionUsdc;
        uint256 maxSubscriptionUsdc;
        uint64 fundingDeadline;
        bool accreditedOnly;
        uint8 idcPercent;
        uint8 tdcPercent;
        uint16 quorumBps;
        uint16 ordinaryThresholdBps;
        uint16 superThresholdBps;
        uint64 votingPeriod;
    }

    constructor(InitParams memory p) {
        if (
            p.minimumFundingUsdc > p.fundingGoalUsdc ||
            p.fundingDeadline <= block.timestamp ||
            p.idcPercent + p.tdcPercent != 100 ||
            p.quorumBps > 10_000 ||
            p.ordinaryThresholdBps > 10_000 ||
            p.superThresholdBps > 10_000 ||
            (p.maxSubscriptionUsdc != 0 && p.maxSubscriptionUsdc < p.minSubscriptionUsdc)
        ) revert InvalidConstructorParams();

        xog = p.xog;
        usdc = p.usdc;
        positionNft = p.positionNft;
        membership = p.membership;
        kyc = p.kyc;
        priceOracle = p.priceOracle;
        listingId = p.listingId;
        fundingGoalUsdc = p.fundingGoalUsdc;
        minimumFundingUsdc = p.minimumFundingUsdc;
        minSubscriptionUsdc = p.minSubscriptionUsdc;
        maxSubscriptionUsdc = p.maxSubscriptionUsdc;
        fundingDeadline = p.fundingDeadline;
        accreditedOnly = p.accreditedOnly;
        idcPercent = p.idcPercent;
        tdcPercent = p.tdcPercent;
        quorumBps = p.quorumBps;
        ordinaryThresholdBps = p.ordinaryThresholdBps;
        superThresholdBps = p.superThresholdBps;
        votingPeriod = p.votingPeriod;

        state = DealState.FUNDING;

        _grantRole(DEFAULT_ADMIN_ROLE, p.admin);
        _grantRole(FACTORY_ROLE, p.factory);
        _grantRole(OPERATOR_ROLE, p.operator);
        _grantRole(TREASURY_ROLE, p.treasury);
    }

    // ============ Eligibility ============

    function _requireEligibleSubscriber(address account) internal view {
        if (!membership.isActiveMember(account)) revert NotMember();
        if (accreditedOnly) {
            if (!kyc.isAccredited(account)) revert NotAccredited();
        } else {
            if (!kyc.isVerified(account)) revert NotVerified();
        }
    }

    // ============ Price helpers ============

    function _xogToUsdc(uint256 xogAmount) internal view returns (uint256, int256) {
        (int256 price, uint256 updatedAt) = priceOracle.latestPrice();
        if (price <= 0) revert BadOraclePrice(price);
        uint256 age = block.timestamp - updatedAt;
        if (age > MAX_ORACLE_AGE) revert StaleOracle(age);
        // XOG (18) * price (8) / 1e20 = USDC (6)
        return ((xogAmount * uint256(price)) / 1e20, price);
    }

    /// @notice View: how many XOG are needed to subscribe `usdcAmount`?
    function xogRequiredFor(uint256 usdcAmount) external view returns (uint256) {
        (int256 price, ) = priceOracle.latestPrice();
        if (price <= 0) revert BadOraclePrice(price);
        return (usdcAmount * 1e20) / uint256(price);
    }

    function xogToUsdcView(uint256 xogAmount) external view returns (uint256 usdcEquiv, int256 price) {
        (price, ) = priceOracle.latestPrice();
        if (price <= 0) revert BadOraclePrice(price);
        usdcEquiv = (xogAmount * uint256(price)) / 1e20;
    }

    // ============ Subscribe (PERMANENT XOG BURN) ============

    /**
     * @notice Subscribe XOG into this deal. XOG is burned forever; a soulbound
     * PositionNFT is minted to the caller representing the working-interest
     * claim. There is no unstake function.
     */
    function subscribe(uint256 xogAmount) external whenNotPaused nonReentrant {
        if (state != DealState.FUNDING) revert WrongState(state, DealState.FUNDING);
        if (block.timestamp >= fundingDeadline) revert FundingDeadlinePassed();
        _requireEligibleSubscriber(msg.sender);
        require(xogAmount > 0, "Deal: amount=0");

        (uint256 usdcEquiv, int256 price) = _xogToUsdc(xogAmount);

        if (usdcEquiv < minSubscriptionUsdc) revert BelowMinimumSubscription(usdcEquiv, minSubscriptionUsdc);
        if (maxSubscriptionUsdc != 0 && usdcEquiv > maxSubscriptionUsdc) {
            revert AboveMaximumSubscription(usdcEquiv, maxSubscriptionUsdc);
        }

        uint256 remaining = fundingGoalUsdc - totalUsdContributed;
        if (usdcEquiv > remaining) revert OverFundingGoal(usdcEquiv, remaining);

        // BURN XOG permanently (caller must have approved this contract)
        xog.burnForDeal(msg.sender, xogAmount, address(this));

        // Mint position NFT
        uint256 tokenId = positionNft.mintPosition(msg.sender, usdcEquiv, xogAmount);

        // Snapshot accumulator debt — accXogPerUsd is 0 at this stage (no royalties yet),
        // but we set it explicitly in case royalties were deposited before funding closed
        // (which shouldn't happen but we're safe by default).
        tokenDebt[tokenId] = (usdcEquiv * accXogPerUsd) / ACC_PRECISION;

        totalUsdContributed += usdcEquiv;
        totalXogBurned += xogAmount;

        emit Subscribed(msg.sender, tokenId, xogAmount, usdcEquiv, price);
        // Tax allocation event — consumed by off-chain K-1 generator
        emit TaxAllocation(tokenId, usdcEquiv, idcPercent, tdcPercent);
    }

    // ============ Finalize funding ============

    /**
     * @notice Anyone can call after the deadline to finalize. If minimum hit,
     * moves to OPERATING. If not, moves to FAILED_TO_FUND (no investor refund
     * needed — XOG already burned, NFTs already minted with their contributions).
     *
     * Note: under the burn-only design, FAILED_TO_FUND still leaves investors
     * with their NFTs. The team/operator must decide off-chain how to handle a
     * failed funding (return funds via treasury, void the offering, etc.).
     * The contract leaves the door open by setting state to FAILED_TO_FUND
     * — governance can then propose ABANDON to terminate cleanly.
     */
    function finalizeFunding() external {
        if (state != DealState.FUNDING) revert WrongState(state, DealState.FUNDING);
        require(block.timestamp >= fundingDeadline, "deadline not reached");

        DealState newState = totalUsdContributed >= minimumFundingUsdc
            ? DealState.OPERATING
            : DealState.FAILED_TO_FUND;

        DealState old = state;
        state = newState;
        emit StateChanged(old, newState);
    }

    // ============ Royalty distribution (treasury push, holder pull) ============

    /// @notice Treasury deposits royalty XOG. Caller must have approved this contract.
    function depositRoyaltyXog(uint256 xogAmount)
        external
        onlyRole(TREASURY_ROLE)
        nonReentrant
    {
        require(
            state == DealState.OPERATING || state == DealState.WORKOVER_FUNDING,
            "not operating"
        );
        require(xogAmount > 0, "amount=0");
        require(totalUsdContributed > 0, "no positions");

        IERC20(address(xog)).safeTransferFrom(msg.sender, address(this), xogAmount);

        accXogPerUsd += (xogAmount * ACC_PRECISION) / totalUsdContributed;
        totalRoyaltyXogDistributed += xogAmount;
        emit RoyaltyDeposited(msg.sender, xogAmount, accXogPerUsd);
    }

    /// @notice Claim accumulated royalty XOG for one or more positions.
    function claimRoyalty(uint256[] calldata tokenIds) external nonReentrant {
        uint256 totalOut;
        for (uint256 i = 0; i < tokenIds.length; i++) {
            uint256 id = tokenIds[i];
            if (positionNft.ownerOf(id) != msg.sender) revert NotPositionOwner();
            uint256 owedAmount = _settle(id);
            if (owedAmount > 0) {
                tokenUnclaimed[id] = 0;
                totalOut += owedAmount;
                emit RoyaltyClaimed(id, msg.sender, owedAmount);
            }
        }
        if (totalOut > 0) {
            totalRoyaltyXogClaimed += totalOut;
            IERC20(address(xog)).safeTransfer(msg.sender, totalOut);
        }
    }

    function pendingRoyalty(uint256 tokenId) external view returns (uint256) {
        uint256 usd = positionNft.usdContributedOf(tokenId);
        uint256 owed = (usd * accXogPerUsd) / ACC_PRECISION;
        return tokenUnclaimed[tokenId] + owed - tokenDebt[tokenId];
    }

    function _settle(uint256 tokenId) internal returns (uint256 totalOwed) {
        uint256 usd = positionNft.usdContributedOf(tokenId);
        uint256 owed = (usd * accXogPerUsd) / ACC_PRECISION;
        if (owed > tokenDebt[tokenId]) {
            tokenUnclaimed[tokenId] += owed - tokenDebt[tokenId];
        }
        tokenDebt[tokenId] = owed;
        totalOwed = tokenUnclaimed[tokenId];
    }

    // ============ Governance ============

    /**
     * @notice Propose a deal-level action. Only PositionNFT holders may propose.
     */
    function propose(ProposalType ptype, bytes calldata data)
        external
        returns (uint256 proposalId)
    {
        require(
            state == DealState.OPERATING || state == DealState.FAILED_TO_FUND,
            "wrong state for propose"
        );
        require(_holdsAnyPosition(msg.sender), "must hold position");

        proposalId = nextProposalId++;
        Proposal storage p = proposals[proposalId];
        p.ptype = ptype;
        p.proposer = msg.sender;
        p.data = data;
        p.deadline = uint64(block.timestamp + votingPeriod);
        p.pstate = ProposalState_.PENDING;

        emit ProposalCreated(proposalId, ptype, msg.sender, p.deadline);
    }

    /// @notice Vote on a proposal with a single position. Vote weight = position's USD contribution.
    function vote(uint256 proposalId, uint256 tokenId, bool support) external {
        Proposal storage p = proposals[proposalId];
        if (p.pstate != ProposalState_.PENDING) revert ProposalNotActive();
        if (block.timestamp >= p.deadline) revert VotingPeriodEnded();

        if (positionNft.ownerOf(tokenId) != msg.sender) revert NotPositionOwner();
        if (!positionNft.isActive(tokenId)) revert PositionNotActive();
        if (hasVoted[proposalId][tokenId]) revert AlreadyVoted();

        uint256 weight = positionNft.usdContributedOf(tokenId);
        hasVoted[proposalId][tokenId] = true;

        if (support) p.votesFor += weight;
        else p.votesAgainst += weight;

        emit Voted(proposalId, tokenId, msg.sender, support, weight);
    }

    /// @notice Execute a proposal after the voting window closes.
    function executeProposal(uint256 proposalId) external nonReentrant {
        Proposal storage p = proposals[proposalId];
        if (p.pstate != ProposalState_.PENDING) revert ProposalNotActive();
        if (block.timestamp < p.deadline) revert VotingPeriodNotEnded();

        uint256 totalVotes = p.votesFor + p.votesAgainst;
        uint256 turnoutBps = (totalVotes * 10_000) / totalUsdContributed;

        if (turnoutBps < quorumBps) {
            p.pstate = ProposalState_.EXPIRED;
            emit ProposalRejected(proposalId);
            return;
        }

        uint16 thresholdBps = (p.ptype == ProposalType.WORKOVER)
            ? ordinaryThresholdBps
            : superThresholdBps;
        uint256 forBps = (p.votesFor * 10_000) / totalVotes;
        if (forBps < thresholdBps) {
            p.pstate = ProposalState_.REJECTED;
            emit ProposalRejected(proposalId);
            return;
        }

        p.pstate = ProposalState_.EXECUTED;

        if (p.ptype == ProposalType.WORKOVER) {
            _executeWorkover(proposalId, p.data);
        } else if (p.ptype == ProposalType.SALE) {
            _executeSale(proposalId, p.data);
        } else {
            _executeAbandon();
        }

        emit ProposalExecuted(proposalId, p.ptype);
    }

    // ============ Workover ============

    function _executeWorkover(uint256 proposalId, bytes memory data) internal {
        (uint256 goalUsdc, uint64 durationSec) = abi.decode(data, (uint256, uint64));
        require(goalUsdc > 0 && durationSec >= 7 days, "bad workover params");

        DealState old = state;
        state = DealState.WORKOVER_FUNDING;
        workoverGoalUsdc = goalUsdc;
        workoverDeadline = uint64(block.timestamp + durationSec);
        workoverRaisedUsdc = 0;

        emit StateChanged(old, state);
        emit WorkoverOpened(proposalId, goalUsdc, workoverDeadline);
    }

    /**
     * @notice During a WORKOVER window, existing position holders can burn
     * additional XOG to expand their position. Non-contributors are diluted.
     */
    function workoverContribute(uint256 tokenId, uint256 xogAmount) external nonReentrant {
        if (state != DealState.WORKOVER_FUNDING) revert WrongState(state, DealState.WORKOVER_FUNDING);
        if (block.timestamp >= workoverDeadline) revert WorkoverFundingClosed();
        if (positionNft.ownerOf(tokenId) != msg.sender) revert NotPositionOwner();
        if (!positionNft.isActive(tokenId)) revert PositionNotActive();
        _requireEligibleSubscriber(msg.sender);

        (uint256 usdcEquiv, int256 price) = _xogToUsdc(xogAmount);
        require(usdcEquiv > 0, "zero usd equiv");

        uint256 remaining = workoverGoalUsdc - workoverRaisedUsdc;
        if (usdcEquiv > remaining) revert OverFundingGoal(usdcEquiv, remaining);

        // Settle existing royalties before changing the share
        _settle(tokenId);

        xog.burnForDeal(msg.sender, xogAmount, address(this));
        positionNft.addContribution(tokenId, usdcEquiv, xogAmount);

        // Re-anchor debt to new contribution level
        uint256 newUsd = positionNft.usdContributedOf(tokenId);
        tokenDebt[tokenId] = (newUsd * accXogPerUsd) / ACC_PRECISION;

        totalUsdContributed += usdcEquiv;
        totalXogBurned += xogAmount;
        workoverRaisedUsdc += usdcEquiv;

        emit ContributionAdded(tokenId, xogAmount, usdcEquiv, price);
        emit TaxAllocation(tokenId, usdcEquiv, idcPercent, tdcPercent);

        // If goal hit, close workover window early
        if (workoverRaisedUsdc >= workoverGoalUsdc) {
            DealState old = state;
            state = DealState.OPERATING;
            emit StateChanged(old, state);
        }
    }

    /// @notice After workover deadline, return to OPERATING state regardless of raise level.
    function closeWorkover() external {
        if (state != DealState.WORKOVER_FUNDING) revert WrongState(state, DealState.WORKOVER_FUNDING);
        require(block.timestamp >= workoverDeadline, "deadline not reached");
        DealState old = state;
        state = DealState.OPERATING;
        emit StateChanged(old, state);
    }

    // ============ Sale to third party ============

    /**
     * @dev SALE proposal data encodes the XOG amount that treasury will
     * deposit on behalf of the buyer (from off-chain USD → XOG conversion).
     * After execution, holders can claimSaleProceeds() against their NFTs,
     * which burns the NFT and transfers their pro-rata XOG share.
     */
    function _executeSale(uint256 /*proposalId*/, bytes memory data) internal {
        uint256 saleProceedsXog = abi.decode(data, (uint256));
        require(saleProceedsXog > 0, "zero proceeds");

        // Treasury must have approved and pre-funded the contract with `saleProceedsXog`
        // before the SALE proposal is executed. We require the balance to be present.
        uint256 balance = IERC20(address(xog)).balanceOf(address(this));
        // Reserve unclaimed royalties before computing sale share
        uint256 royaltyOutstanding = totalRoyaltyXogDistributed - totalRoyaltyXogClaimed;
        require(balance >= royaltyOutstanding + saleProceedsXog, "insufficient sale balance");

        salePerUsdShare = (saleProceedsXog * ACC_PRECISION) / totalUsdContributed;
        salePayoutActive = true;

        DealState old = state;
        state = DealState.TERMINATED_SOLD;
        emit StateChanged(old, state);
        emit SaleExecuted(saleProceedsXog, salePerUsdShare);
    }

    /**
     * @notice After sale execution, holders call this to receive their share
     * of sale proceeds. Also settles any final royalty claim and burns the NFT.
     */
    function claimSaleProceeds(uint256[] calldata tokenIds) external nonReentrant {
        if (!salePayoutActive) revert NotInSalePayout();
        uint256 totalOut;
        for (uint256 i = 0; i < tokenIds.length; i++) {
            uint256 id = tokenIds[i];
            if (positionNft.ownerOf(id) != msg.sender) revert NotPositionOwner();
            if (!positionNft.isActive(id)) continue;

            uint256 royaltyOwed = _settle(id);
            tokenUnclaimed[id] = 0;

            uint256 usd = positionNft.usdContributedOf(id);
            uint256 saleShare = (usd * salePerUsdShare) / ACC_PRECISION;

            positionNft.burnPosition(id, "sale payout");
            totalOut += royaltyOwed + saleShare;

            if (royaltyOwed > 0) {
                emit RoyaltyClaimed(id, msg.sender, royaltyOwed);
            }
        }
        if (totalOut > 0) {
            IERC20(address(xog)).safeTransfer(msg.sender, totalOut);
        }
    }

    // ============ Abandon ============

    function _executeAbandon() internal {
        DealState old = state;
        state = DealState.TERMINATED_ABANDONED;
        emit StateChanged(old, state);
        emit AbandonExecuted();
        // NFTs are not auto-burned here for gas reasons. Holders can call
        // claimFinalRoyaltiesOnAbandonment() to settle any unclaimed royalties
        // and burn their NFTs cleanly.
    }

    /// @notice After abandonment, holders settle final royalties and burn NFT.
    function claimFinalRoyaltiesOnAbandonment(uint256[] calldata tokenIds)
        external
        nonReentrant
    {
        require(state == DealState.TERMINATED_ABANDONED, "not abandoned");
        uint256 totalOut;
        for (uint256 i = 0; i < tokenIds.length; i++) {
            uint256 id = tokenIds[i];
            if (positionNft.ownerOf(id) != msg.sender) revert NotPositionOwner();
            if (!positionNft.isActive(id)) continue;
            uint256 owed = _settle(id);
            tokenUnclaimed[id] = 0;
            positionNft.burnPosition(id, "abandonment");
            if (owed > 0) {
                totalOut += owed;
                emit RoyaltyClaimed(id, msg.sender, owed);
            }
        }
        if (totalOut > 0) {
            IERC20(address(xog)).safeTransfer(msg.sender, totalOut);
        }
    }

    // ============ Internal ============

    /// @dev Cheap-ish check: does this address hold at least one position?
    /// PositionNFT.totalSupply iteration is bounded by typical deal sizes (~100s).
    function _holdsAnyPosition(address account) internal view returns (bool) {
        uint256 supply = positionNft.totalSupply();
        for (uint256 i = 0; i < supply; i++) {
            uint256 id = positionNft.tokenByIndex(i);
            if (positionNft.ownerOf(id) == account && positionNft.isActive(id)) return true;
        }
        return false;
    }

    // ============ Admin ============

    function pause() external onlyRole(DEFAULT_ADMIN_ROLE) { _pause(); }
    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) { _unpause(); }
}
