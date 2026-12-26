// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {KriyaMandate} from "./KriyaMandate.sol";
import {KriyaStrategyRegistry} from "./KriyaStrategyRegistry.sol";

interface IStrategy {
    function release(uint256 amount) external;
}

/// @title KriyaVault - custody and per-user capital accounting
/// @notice Funds can only ever flow between the vault and registered strategies that the user allowed in
///         their mandate, or back to the user who owns them. The vault checks this itself, so not even a
///         replaced executor or a newly registered strategy can send funds elsewhere.
contract KriyaVault is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable asset;
    KriyaMandate public immutable mandate;
    KriyaStrategyRegistry public immutable registry;
    address public executor;

    /// @dev Gas each strategy may use inside `emergencyExit`, so a stuck one cannot burn the whole transaction.
    uint256 public constant EXIT_GAS = 1_000_000;

    mapping(address => uint256) public idleOf;
    mapping(address => mapping(address => uint256)) public positionOf;
    mapping(address => uint256) public highWaterMark;

    event Deposited(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event MovedToStrategy(address indexed user, address indexed strategy, uint256 amount);
    event MovedFromStrategy(address indexed user, address indexed strategy, uint256 amount);
    event EmergencyExit(address indexed user, uint256 recovered);
    event ExitSkipped(address indexed user, address indexed strategy, uint256 amount);
    event HighWaterMarkReset(address indexed user, uint256 value);
    event ExecutorSet(address executor);

    error OnlyExecutor();
    error OnlySelf();
    error ZeroAmount();
    error InsufficientIdle(uint256 requested, uint256 available);
    error InsufficientPosition(address strategy, uint256 requested, uint256 available);
    error UnknownStrategy(address strategy);
    error StrategyNotAllowed(address user, address strategy);
    error ReleaseShortfall(address strategy, uint256 requested, uint256 received);
    error NotEnoughGas();

    constructor(IERC20 _asset, KriyaMandate _mandate, KriyaStrategyRegistry _registry) Ownable(msg.sender) {
        asset = _asset;
        mandate = _mandate;
        registry = _registry;
    }

    modifier onlyExecutor() {
        if (msg.sender != executor) revert OnlyExecutor();
        _;
    }

    function setExecutor(address _executor) external onlyOwner {
        executor = _executor;
        emit ExecutorSet(_executor);
    }

    // ------------------------------------------------------------------ user actions

    function deposit(uint256 amount) external nonReentrant {
        _deposit(msg.sender, amount);
    }

    /// @notice Deposit capital and program its objective in a single transaction.
    function openMandate(
        uint256 amount,
        KriyaMandate.Params calldata params,
        address[] calldata allowedStrategies
    ) external nonReentrant {
        mandate.setMandateFor(msg.sender, params, allowedStrategies);
        if (amount > 0) _deposit(msg.sender, amount);
    }

    function withdraw(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        uint256 idle = idleOf[msg.sender];
        if (amount > idle) revert InsufficientIdle(amount, idle);
        idleOf[msg.sender] = idle - amount;
        uint256 hwm = highWaterMark[msg.sender];
        highWaterMark[msg.sender] = hwm > amount ? hwm - amount : 0;
        asset.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    /// @notice Human override: suspend the agent and pull one position back into the reserve.
    function exitStrategy(address strategy) external nonReentrant {
        mandate.pauseFor(msg.sender);
        uint256 pos = positionOf[msg.sender][strategy];
        if (pos == 0) revert ZeroAmount();
        _fromStrategy(msg.sender, strategy, pos);
    }

    /// @notice Human override: suspend the agent and pull every position back into the reserve.
    ///         A strategy that fails is skipped (`ExitSkipped`) and its position stays on the books, so the
    ///         user can take the rest out now and retry that one with `exitStrategy`.
    function emergencyExit() external nonReentrant {
        mandate.pauseFor(msg.sender);
        address[] memory list = registry.strategies();
        uint256 recovered;
        for (uint256 i = 0; i < list.length; i++) {
            uint256 pos = positionOf[msg.sender][list[i]];
            if (pos == 0) continue;
            // Without this check a low gas limit would look like a stuck strategy and skip a healthy one.
            if (gasleft() < EXIT_GAS + EXIT_GAS / 32) revert NotEnoughGas();
            try this.releaseToReserve{gas: EXIT_GAS}(msg.sender, list[i], pos) {
                recovered += pos;
            } catch {
                emit ExitSkipped(msg.sender, list[i], pos);
            }
        }
        emit EmergencyExit(msg.sender, recovered);
    }

    /// @dev Only callable by the vault itself: an external call lets `emergencyExit` undo the accounting of
    ///      a strategy that fails without undoing the others.
    function releaseToReserve(address user, address strategy, uint256 amount) external {
        if (msg.sender != address(this)) revert OnlySelf();
        _fromStrategy(user, strategy, amount);
    }

    /// @notice After a loss past the mandate's limit, positions may only shrink. The user restarts growth by
    ///         accepting the current value as the new starting point. Nobody can do this for them.
    function resetHighWaterMark() external {
        uint256 value = totalValue(msg.sender);
        highWaterMark[msg.sender] = value;
        emit HighWaterMarkReset(msg.sender, value);
    }

    // ------------------------------------------------------------------ executor actions

    function moveToStrategy(address user, address strategy, uint256 amount) external onlyExecutor nonReentrant {
        if (!registry.isStrategy(strategy)) revert UnknownStrategy(strategy);
        if (!mandate.isAllowed(user, strategy)) revert StrategyNotAllowed(user, strategy);
        uint256 idle = idleOf[user];
        if (amount > idle) revert InsufficientIdle(amount, idle);
        idleOf[user] = idle - amount;
        positionOf[user][strategy] += amount;
        asset.safeTransfer(strategy, amount);
        emit MovedToStrategy(user, strategy, amount);
    }

    function moveFromStrategy(address user, address strategy, uint256 amount) external onlyExecutor nonReentrant {
        _fromStrategy(user, strategy, amount);
    }

    function syncHighWaterMark(address user) external onlyExecutor {
        uint256 value = totalValue(user);
        if (value > highWaterMark[user]) highWaterMark[user] = value;
    }

    // ------------------------------------------------------------------ views

    function totalValue(address user) public view returns (uint256 total) {
        total = idleOf[user];
        address[] memory list = registry.strategies();
        for (uint256 i = 0; i < list.length; i++) {
            total += positionOf[user][list[i]];
        }
    }

    function positionsOf(address user)
        external
        view
        returns (address[] memory strategies, uint256[] memory amounts, uint256 idle, uint256 total)
    {
        strategies = registry.strategies();
        amounts = new uint256[](strategies.length);
        idle = idleOf[user];
        total = idle;
        for (uint256 i = 0; i < strategies.length; i++) {
            amounts[i] = positionOf[user][strategies[i]];
            total += amounts[i];
        }
    }

    // ------------------------------------------------------------------ internal

    function _deposit(address user, uint256 amount) internal {
        if (amount == 0) revert ZeroAmount();
        asset.safeTransferFrom(user, address(this), amount);
        idleOf[user] += amount;
        highWaterMark[user] += amount;
        emit Deposited(user, amount);
    }

    function _fromStrategy(address user, address strategy, uint256 amount) internal {
        uint256 pos = positionOf[user][strategy];
        if (amount > pos) revert InsufficientPosition(strategy, amount, pos);
        positionOf[user][strategy] = pos - amount;
        idleOf[user] += amount;
        uint256 before = asset.balanceOf(address(this));
        IStrategy(strategy).release(amount);
        // never credit funds a strategy did not actually return: they would come out of other users' reserves
        uint256 received = asset.balanceOf(address(this)) - before;
        if (received < amount) revert ReleaseShortfall(strategy, amount, received);
        emit MovedFromStrategy(user, strategy, amount);
    }
}
