// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IXOG is IERC20 {
    function burnForDeal(address from, uint256 amount, address deal) external;
}

interface IMembershipRegistry {
    function isActiveMember(address account) external view returns (bool);
}

interface IKYCRegistry {
    function isVerified(address account) external view returns (bool);
    function isAccredited(address account) external view returns (bool);
}

interface IPositionNFT {
    function mintPosition(address holder, uint256 usdContributed, uint256 xogBurned)
        external
        returns (uint256 tokenId);
    function addContribution(uint256 tokenId, uint256 additionalUsd, uint256 additionalXogBurned)
        external;
    function burnPosition(uint256 tokenId, string calldata reason) external;
    function ownerOf(uint256 tokenId) external view returns (address);
    function usdContributedOf(uint256 tokenId) external view returns (uint256);
    function isActive(uint256 tokenId) external view returns (bool);
    function totalSupply() external view returns (uint256);
    function tokenByIndex(uint256 index) external view returns (uint256);
}
