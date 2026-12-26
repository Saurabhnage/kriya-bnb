// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, stdStorage, StdStorage} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {MockUSDC} from "../src/mocks/MockUSDC.sol";
import {MockStrategy} from "../src/mocks/MockStrategy.sol";
import {MockAggregatorV3} from "../src/mocks/MockAggregatorV3.sol";
import {KriyaStrategyRegistry} from "../src/KriyaStrategyRegistry.sol";
import {KriyaMandate} from "../src/KriyaMandate.sol";
import {KriyaVault} from "../src/KriyaVault.sol";
import {KriyaExecutor} from "../src/KriyaExecutor.sol";

/// @dev A strategy that can be told to fail in different ways when funds are pulled out.
contract FaultyStrategy {
    enum Mode {
        OK,
        REVERT,
        KEEP_FUNDS,
        BURN_GAS
    }

    IERC20 immutable asset;
    address immutable vault;
    Mode public mode;

    constructor(IERC20 _asset, address _vault) {
        (asset, vault) = (_asset, _vault);
    }

    function setMode(Mode m) external {
        mode = m;
    }

    function release(uint256 amount) external {
        require(msg.sender == vault, "only vault");
        require(mode != Mode.REVERT, "stuck");
        if (mode == Mode.KEEP_FUNDS) return;
        if (mode == Mode.BURN_GAS) while (true) {}
        asset.transfer(vault, amount);
    }
}

/// @dev What an attacker with the owner key would install: an executor that moves money on command.
contract RogueExecutor {
    function send(KriyaVault vault, address user, address strategy, uint256 amount) external {
        vault.moveToStrategy(user, strategy, amount);
    }
}

contract BrokenFeed {
    function decimals() external pure returns (uint8) {
        revert("caller not allowed");
    }
}

/// @notice The security rules: no protocol key can take a user's funds, and a user can always get out.
contract KriyaSecurityTest is Test {
    using stdStorage for StdStorage;

    MockUSDC usdc;
    KriyaStrategyRegistry registry;
    KriyaMandate mandate;
    KriyaVault vault;
    KriyaExecutor executor;
    TimelockController timelock;
    address stratA;
    address stratB;
    FaultyStrategy faulty;

    address owner = makeAddr("owner");
    address pauser = makeAddr("pauser");
    address agent = makeAddr("agent");
    address risk = makeAddr("risk");
    address user = makeAddr("user");
    address other = makeAddr("other");
    address thief = makeAddr("thief");

    uint256 constant CAPITAL = 1_000e6;
    uint256 constant DELAY = 48 hours;

    /// @dev Same wiring as script/Deploy.s.sol: every contract ends up owned by the 48-hour timelock.
    function setUp() public {
        usdc = new MockUSDC();
        registry = new KriyaStrategyRegistry();
        mandate = new KriyaMandate();
        vault = new KriyaVault(IERC20(address(usdc)), mandate, registry);
        executor = new KriyaExecutor(makeAddr("forwarder"), mandate, vault, registry, agent);
        mandate.setVault(address(vault));
        vault.setExecutor(address(executor));
        registry.setUpdater(address(executor), true);
        registry.setUpdater(risk, true);
        executor.setPauser(pauser);

        stratA = address(new MockStrategy(IERC20(address(usdc)), address(vault), "Strategy A"));
        stratB = address(new MockStrategy(IERC20(address(usdc)), address(vault), "Strategy B"));
        faulty = new FaultyStrategy(IERC20(address(usdc)), address(vault));
        registry.addStrategy(stratA, "Strategy A", 840, 21);
        registry.addStrategy(address(faulty), "Faulty", 700, 15);
        registry.addStrategy(stratB, "Strategy B", 1120, 34);

        address[] memory who = new address[](1);
        who[0] = owner;
        timelock = new TimelockController(DELAY, who, who, address(0));
        registry.transferOwnership(address(timelock));
        mandate.transferOwnership(address(timelock));
        vault.transferOwnership(address(timelock));
        executor.transferOwnership(address(timelock));

        _open(user);
        _open(other);
    }

    // ------------------------------------------------------------------ helpers

    function _open(address who) internal {
        address[] memory allowed = new address[](3);
        (allowed[0], allowed[1], allowed[2]) = (stratA, address(faulty), stratB);
        usdc.faucet(who, CAPITAL);
        vm.startPrank(who);
        usdc.approve(address(vault), CAPITAL);
        vault.openMandate(
            CAPITAL,
            KriyaMandate.Params({
                maxRisk: 40, maxExposureBps: 4000, maxDrawdownBps: 500, minReserveBps: 2500, autoRebalance: true, objective: "security"
            }),
            allowed
        );
        vm.stopPrank();
    }

    function _alloc(uint16 a, uint16 f, uint16 b) internal view returns (address[] memory s, uint16[] memory w) {
        s = new address[](3);
        w = new uint16[](3);
        (s[0], s[1], s[2]) = (stratA, address(faulty), stratB);
        (w[0], w[1], w[2]) = (a, f, b);
    }

    function _execute(uint16 a, uint16 f, uint16 b) internal {
        (address[] memory s, uint16[] memory w) = _alloc(a, f, b);
        vm.prank(agent);
        executor.executeAllocation(user, s, w, "test");
    }

    function _asOwner(address target, bytes memory data) internal {
        vm.prank(owner);
        timelock.schedule(target, 0, data, bytes32(0), bytes32(0), DELAY);
        vm.warp(block.timestamp + DELAY);
        vm.prank(owner);
        timelock.execute(target, 0, data, bytes32(0), bytes32(0));
    }

    /// @dev Principal-only accounting has no losses yet, so simulate one by raising the starting point.
    function _simulateLoss(uint256 highWaterMark) internal {
        stdstore.target(address(vault)).sig("highWaterMark(address)").with_key(user).checked_write(highWaterMark);
    }

    // ------------------------------------------------------------------ keys cannot take funds

    function test_OwnerCannotActWithoutDelay() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        vault.setExecutor(thief);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        executor.setAgent(thief);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        registry.addStrategy(thief, "Thief", 1, 1);

        bytes memory data = abi.encodeCall(KriyaVault.setExecutor, (thief));
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockInsufficientDelay.selector, DELAY - 1, DELAY));
        timelock.schedule(address(vault), 0, data, bytes32(0), bytes32(0), DELAY - 1);

        timelock.schedule(address(vault), 0, data, bytes32(0), bytes32(0), DELAY);
        vm.warp(block.timestamp + DELAY - 1);
        vm.expectRevert();
        timelock.execute(address(vault), 0, data, bytes32(0), bytes32(0));
        vm.stopPrank();
        assertEq(vault.executor(), address(executor));
    }

    function test_StolenOwnerKeyCannotTakeFundsEvenAfterDelay() public {
        RogueExecutor rogue = new RogueExecutor();
        _asOwner(address(registry), abi.encodeCall(KriyaStrategyRegistry.addStrategy, (thief, "Thief", 9999, 0)));
        _asOwner(address(vault), abi.encodeCall(KriyaVault.setExecutor, (address(rogue))));

        vm.expectRevert(abi.encodeWithSelector(KriyaVault.StrategyNotAllowed.selector, user, thief));
        rogue.send(vault, user, thief, CAPITAL);

        // the worst it can do is use a strategy the user allowed, and the user can still pull that out
        rogue.send(vault, user, stratA, CAPITAL);
        vm.startPrank(user);
        vault.emergencyExit();
        vault.withdraw(CAPITAL);
        vm.stopPrank();
        assertEq(usdc.balanceOf(user), CAPITAL);
        assertEq(usdc.balanceOf(thief), 0);
    }

    function test_VaultCannotBeSwappedToRewriteMandates() public {
        bytes memory data = abi.encodeCall(KriyaMandate.setVault, (thief));
        vm.prank(owner);
        timelock.schedule(address(mandate), 0, data, bytes32(0), bytes32(0), DELAY);
        vm.warp(block.timestamp + DELAY);
        vm.prank(owner);
        vm.expectRevert(KriyaMandate.VaultAlreadySet.selector);
        timelock.execute(address(mandate), 0, data, bytes32(0), bytes32(0));
        assertEq(mandate.vault(), address(vault));
    }

    function test_RevertWhen_VaultSetToZero() public {
        KriyaMandate m = new KriyaMandate();
        vm.expectRevert(KriyaMandate.ZeroAddress.selector);
        m.setVault(address(0));
    }

    function test_AgentRiskAndPauseKeysCannotTakeFunds() public {
        address[] memory s = new address[](1);
        uint16[] memory w = new uint16[](1);
        (s[0], w[0]) = (thief, 4000);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(KriyaExecutor.StrategyNotAllowed.selector, thief));
        executor.executeAllocation(user, s, w, "steal");

        address[2] memory keys = [risk, pauser];
        for (uint256 i = 0; i < keys.length; i++) {
            vm.startPrank(keys[i]);
            vm.expectRevert(KriyaExecutor.NotAgent.selector);
            executor.executeAllocation(user, s, w, "steal");
            vm.stopPrank();
        }

        address[4] memory all = [owner, agent, risk, pauser];
        for (uint256 i = 0; i < all.length; i++) {
            vm.startPrank(all[i]);
            vm.expectRevert(KriyaVault.OnlyExecutor.selector);
            vault.moveToStrategy(user, stratA, 1);
            vm.expectRevert(KriyaVault.OnlyExecutor.selector);
            vault.moveFromStrategy(user, stratA, 1);
            vm.expectRevert(KriyaVault.OnlySelf.selector);
            vault.releaseToReserve(user, stratA, 1);
            vm.expectRevert(abi.encodeWithSelector(KriyaVault.InsufficientIdle.selector, 1, 0));
            vault.withdraw(1);
            vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, all[i]));
            vault.setExecutor(all[i]);
            vm.stopPrank();
        }
        assertEq(vault.idleOf(user), CAPITAL);
    }

    // ------------------------------------------------------------------ fast pause

    function test_PauserStopsAtOnceButOnlyOwnerResumes() public {
        vm.prank(pauser);
        executor.pause();
        (address[] memory s, uint16[] memory w) = _alloc(3500, 0, 4000);
        vm.prank(agent);
        vm.expectRevert(KriyaExecutor.ProtocolPaused.selector);
        executor.executeAllocation(user, s, w, "paused");

        vm.prank(pauser);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, pauser));
        executor.setPaused(false);

        _asOwner(address(executor), abi.encodeCall(KriyaExecutor.setPaused, (false)));
        _execute(3500, 0, 4000);
        assertEq(vault.positionOf(user, stratB), 400e6);
    }

    function test_UserCanLeaveWhilePaused() public {
        _execute(3500, 0, 4000);
        vm.prank(pauser);
        executor.pause();
        vm.startPrank(user);
        vault.emergencyExit();
        vault.withdraw(CAPITAL);
        vm.stopPrank();
        assertEq(usdc.balanceOf(user), CAPITAL);
    }

    function test_RevertWhen_StrangerPauses() public {
        vm.prank(agent);
        vm.expectRevert(KriyaExecutor.NotPauser.selector);
        executor.pause();
    }

    // ------------------------------------------------------------------ exits that always work

    function test_EmergencyExitSkipsAStuckStrategy() public {
        _execute(2000, 2000, 3000);
        for (uint8 mode = 1; mode <= 3; mode++) {
            uint256 snap = vm.snapshotState();
            faulty.setMode(FaultyStrategy.Mode(mode));
            vm.expectEmit(address(vault));
            emit KriyaVault.ExitSkipped(user, address(faulty), 200e6);
            vm.expectEmit(address(vault));
            emit KriyaVault.EmergencyExit(user, 500e6);
            vm.startPrank(user);
            vault.emergencyExit{gas: 5_000_000}();
            assertFalse(mandate.isActive(user));
            assertEq(vault.positionOf(user, address(faulty)), 200e6, "stuck position stays on the books");
            assertEq(vault.totalValue(user), CAPITAL);
            vault.withdraw(800e6);

            // once the strategy works again, the rest comes out too
            faulty.setMode(FaultyStrategy.Mode.OK);
            vault.exitStrategy(address(faulty));
            vault.withdraw(200e6);
            vm.stopPrank();
            assertEq(usdc.balanceOf(user), CAPITAL);
            assertEq(usdc.balanceOf(address(vault)), CAPITAL, "the other user's reserve is untouched");
            vm.revertToState(snap);
        }
    }

    function test_LowGasNeverSkipsAHealthyStrategy() public {
        _execute(2000, 2000, 3000);
        vm.prank(user);
        vm.expectRevert(KriyaVault.NotEnoughGas.selector);
        vault.emergencyExit{gas: 900_000}();
        assertTrue(mandate.isActive(user));
    }

    function test_ExitStrategyPullsOneAndPausesAgent() public {
        _execute(2000, 2000, 3000);
        faulty.setMode(FaultyStrategy.Mode.REVERT); // another strategy being stuck does not matter
        vm.prank(user);
        vault.exitStrategy(stratB);
        assertEq(vault.positionOf(user, stratB), 0);
        assertEq(vault.positionOf(user, stratA), 200e6);
        assertEq(vault.idleOf(user), 600e6);
        assertFalse(mandate.isActive(user));
    }

    function test_RevertWhen_ExitStrategyWithoutPosition() public {
        vm.prank(user);
        vm.expectRevert(KriyaVault.ZeroAmount.selector);
        vault.exitStrategy(stratA);
    }

    function test_StrategyThatKeepsFundsIsNeverCredited() public {
        _execute(0, 2000, 0);
        faulty.setMode(FaultyStrategy.Mode.KEEP_FUNDS);
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(KriyaVault.ReleaseShortfall.selector, address(faulty), 200e6, 0));
        vault.exitStrategy(address(faulty));
    }

    // ------------------------------------------------------------------ max loss

    function test_MaxLossAllowsShrinkingAndRefusesGrowth() public {
        _execute(3500, 0, 4000);
        _simulateLoss(1_100e6); // 9% down, limit is 5%: floor 1,045

        (address[] memory s, uint16[] memory w) = _alloc(4000, 0, 1000); // shrinks B, but grows A
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(KriyaExecutor.DrawdownExceeded.selector, CAPITAL, 1_045e6));
        executor.executeAllocation(user, s, w, "grow A");

        _execute(2000, 0, 0);
        assertEq(vault.positionOf(user, stratA), 200e6);
        assertEq(vault.positionOf(user, stratB), 0);
    }

    function test_OnlyTheUserRestartsAfterMaxLoss() public {
        _simulateLoss(1_100e6);
        address[4] memory keys = [owner, agent, risk, pauser];
        for (uint256 i = 0; i < keys.length; i++) {
            vm.prank(keys[i]);
            vault.resetHighWaterMark(); // only ever touches the caller's own mark
        }
        assertEq(vault.highWaterMark(user), 1_100e6);

        vm.prank(user);
        vault.resetHighWaterMark();
        assertEq(vault.highWaterMark(user), CAPITAL);
        _execute(3500, 0, 4000);
        assertEq(vault.positionOf(user, stratB), 400e6);
    }

    // ------------------------------------------------------------------ peg feed trouble never blocks an exit

    function test_StaleOrBrokenPegFeedAllowsShrinkingOnly() public {
        _execute(3500, 0, 4000);
        address stale = address(new MockAggregatorV3(8, "USDT / USD", 1e8));
        address[2] memory feeds = [stale, address(new BrokenFeed())];
        for (uint256 i = 0; i < feeds.length; i++) {
            uint256 snap = vm.snapshotState();
            uint256 updated = i == 0 ? MockAggregatorV3(stale).updatedAt() : 0;
            _asOwner(address(executor), abi.encodeCall(KriyaExecutor.setPegGuard, (feeds[i], 100, 1 days)));

            (address[] memory s, uint16[] memory w) = _alloc(4000, 0, 0);
            vm.prank(agent);
            vm.expectRevert(abi.encodeWithSelector(KriyaExecutor.StalePegFeed.selector, updated, 1 days));
            executor.executeAllocation(user, s, w, "grow A");

            _execute(1000, 0, 0);
            assertEq(vault.positionOf(user, stratA), 100e6);
            vm.revertToState(snap);
        }
    }
}
