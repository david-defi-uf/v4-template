// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface ILendingAdapter {
    function deposit(address token, uint256 amount) external;
    function withdraw(address token, uint256 amount) external returns (uint256 withdrawn);
    function balance(address token, address holder) external view returns (uint256 onAdapter);
}