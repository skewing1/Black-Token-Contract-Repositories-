// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";

import {Deal} from "./Deal.sol";
import {PositionNFT} from "./PositionNFT.sol";
import {IXogPriceOracle} from "../interfaces/IXogPriceOracle.sol";
import {IXOG, IMembershipRegistry, IKYCRegistry, IPositionNFT} from "../interfaces/IDealDependencies.sol";

/**
 * @title DealFactory
 * @notice Deploys a Deal + its dedicated PositionNFT in one transaction.
 *         The NFT contract is bound exclusively to its Deal — only that
 *         Deal can mint / burn / expand positions on it.
 */
contract DealFactory is AccessControl {
    bytes32 public constant DEAL_CREATOR_ROLE = keccak256("DEAL_CREATOR_ROLE");

    IXOG public immutable xog;
    IERC20 public immutable usdc;
    IMembershipRegistry public immutable membership;
    IKYCRegistry public immutable kyc;
    IXogPriceOracle public immutable priceOracle;

    address public defaultTreasury;

    address[] public deals;
    mapping(string => address) public dealByListingId;
    mapping(address => address) public nftByDeal;

    event DealCreated(
        address indexed deal,
        address indexed positionNft,
        string listingId,
        address operator,
        uint256 fundingGoalUsdc,
        uint64 fundingDeadline
    );
    event DefaultTreasuryUpdated(address indexed newTreasury);

    struct CreateDealParams {
        address operator;
        string listingId;
        string positionNftName;
        string positionNftSymbol;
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

    constructor(
        address admin,
        address treasury_,
        IXOG xog_,
        IERC20 usdc_,
        IMembershipRegistry membership_,
        IKYCRegistry kyc_,
        IXogPriceOracle priceOracle_
    ) {
        require(treasury_ != address(0), "zero treasury");
        defaultTreasury = treasury_;
        xog = xog_;
        usdc = usdc_;
        membership = membership_;
        kyc = kyc_;
        priceOracle = priceOracle_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(DEAL_CREATOR_ROLE, admin);
    }

    function setDefaultTreasury(address newTreasury) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(newTreasury != address(0), "zero treasury");
        defaultTreasury = newTreasury;
        emit DefaultTreasuryUpdated(newTreasury);
    }

    function createDeal(CreateDealParams calldata p)
        external
        onlyRole(DEAL_CREATOR_ROLE)
        returns (address dealAddr, address nftAddr)
    {
        require(dealByListingId[p.listingId] == address(0), "Factory: listingId exists");

        // 1) Deploy NFT with this factory temporarily holding DEAL_ROLE
        PositionNFT nft = new PositionNFT(
            msg.sender,
            address(this),  // re-bound in step 3
            p.listingId,
            p.positionNftName,
            p.positionNftSymbol
        );

        // 2) Deploy Deal
        Deal deal = new Deal(_buildInitParams(p, address(nft)));
        dealAddr = address(deal);

        // 3) Re-bind NFT DEAL_ROLE to the real Deal address
        bytes32 dealRole = nft.DEAL_ROLE();
        nft.grantRole(dealRole, dealAddr);
        nft.revokeRole(dealRole, address(this));

        nftAddr = address(nft);
        deals.push(dealAddr);
        dealByListingId[p.listingId] = dealAddr;
        nftByDeal[dealAddr] = nftAddr;

        emit DealCreated(
            dealAddr, nftAddr, p.listingId,
            p.operator, p.fundingGoalUsdc, p.fundingDeadline
        );
    }

    function _buildInitParams(CreateDealParams calldata p, address nftAddr)
        internal
        view
        returns (Deal.InitParams memory)
    {
        return Deal.InitParams({
            admin: msg.sender,
            factory: address(this),
            operator: p.operator,
            treasury: defaultTreasury,
            xog: xog,
            usdc: usdc,
            positionNft: IPositionNFT(nftAddr),
            membership: membership,
            kyc: kyc,
            priceOracle: priceOracle,
            listingId: p.listingId,
            fundingGoalUsdc: p.fundingGoalUsdc,
            minimumFundingUsdc: p.minimumFundingUsdc,
            minSubscriptionUsdc: p.minSubscriptionUsdc,
            maxSubscriptionUsdc: p.maxSubscriptionUsdc,
            fundingDeadline: p.fundingDeadline,
            accreditedOnly: p.accreditedOnly,
            idcPercent: p.idcPercent,
            tdcPercent: p.tdcPercent,
            quorumBps: p.quorumBps,
            ordinaryThresholdBps: p.ordinaryThresholdBps,
            superThresholdBps: p.superThresholdBps,
            votingPeriod: p.votingPeriod
        });
    }

    function dealCount() external view returns (uint256) {
        return deals.length;
    }

    function allDeals() external view returns (address[] memory) {
        return deals;
    }
}
