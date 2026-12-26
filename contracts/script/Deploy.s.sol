// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {MockUSDC} from "../src/mocks/MockUSDC.sol";
import {MockStrategy} from "../src/mocks/MockStrategy.sol";
import {KriyaStrategyRegistry} from "../src/KriyaStrategyRegistry.sol";
import {KriyaMandate} from "../src/KriyaMandate.sol";
import {KriyaVault} from "../src/KriyaVault.sol";
import {KriyaExecutor} from "../src/KriyaExecutor.sol";

/// @notice Deploys the full KRIYA protocol plus the controlled demo strategy universe.
/// Env:
///   PRIVATE_KEY          deployer. Has no rights left once this script finishes, unless it is also one of the keys below
///   OWNER_ADDRESS        schedules owner actions, which run after 48 hours (defaults to the deployer)
///   PAUSER_ADDRESS       can stop executions at once, and nothing else (defaults to the owner)
///   RISK_UPDATER_ADDRESS the web server's risk key: can only write risk scores. Optional, but adding it later
///                        takes 48 hours
///   AGENT_ADDRESS        KRIYA agent signer (fallback execution path)
///   CRE_FORWARDER        Chainlink forwarder (defaults on BSC testnet to the MockKeystoneForwarder used by
///                        `cre workflow simulate --broadcast`; elsewhere to the deployer)
///   ATLAS_PEG_FEED       optional Atlas Oracle stablecoin/USD feed for the executor's onchain peg guard
///   PEG_MAX_DEPEG_BPS    optional, default 100 (1%)
///   PEG_MAX_FEED_AGE     optional, seconds, default 86400
contract Deploy is Script {
    /// CRE simulation forwarder for BNB Chain testnet (chain-name `binance_smart_chain-testnet`).
    address constant BSC_TESTNET_MOCK_FORWARDER = 0xA238e42cb8782808DBb2F37E19859244ec4779B0;

    /// Every owner action on every contract is public this long before it runs, so users can leave first.
    uint256 public constant OWNER_DELAY = 48 hours;

    struct Keys {
        address owner;
        address pauser;
        address riskUpdater;
    }

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        address agent = vm.envOr("AGENT_ADDRESS", deployer);
        address forwarder = vm.envOr("CRE_FORWARDER", block.chainid == 97 ? BSC_TESTNET_MOCK_FORWARDER : deployer);
        Keys memory keys;
        keys.owner = vm.envOr("OWNER_ADDRESS", deployer);
        keys.pauser = vm.envOr("PAUSER_ADDRESS", keys.owner);
        keys.riskUpdater = vm.envOr("RISK_UPDATER_ADDRESS", address(0));
        address pegFeed = vm.envOr("ATLAS_PEG_FEED", address(0));
        uint16 maxDepegBps = uint16(vm.envOr("PEG_MAX_DEPEG_BPS", uint256(100)));
        uint32 maxFeedAge = uint32(vm.envOr("PEG_MAX_FEED_AGE", uint256(86_400)));

        vm.startBroadcast(pk);

        MockUSDC usdc = new MockUSDC();
        KriyaStrategyRegistry registry = new KriyaStrategyRegistry();
        KriyaMandate mandate = new KriyaMandate();
        KriyaVault vault = new KriyaVault(IERC20(address(usdc)), mandate, registry);
        KriyaExecutor executor = new KriyaExecutor(forwarder, mandate, vault, registry, agent);

        mandate.setVault(address(vault));
        vault.setExecutor(address(executor));
        registry.setUpdater(address(executor), true);
        if (keys.riskUpdater != address(0)) registry.setUpdater(keys.riskUpdater, true);
        executor.setPauser(keys.pauser);
        if (pegFeed != address(0)) executor.setPegGuard(pegFeed, maxDepegBps, maxFeedAge);

        address a = address(new MockStrategy(IERC20(address(usdc)), address(vault), "Strategy A"));
        address b = address(new MockStrategy(IERC20(address(usdc)), address(vault), "Strategy B"));
        address c = address(new MockStrategy(IERC20(address(usdc)), address(vault), "Strategy C"));
        registry.addStrategy(a, "Strategy A - Stable Lending", 840, 21);
        registry.addStrategy(b, "Strategy B - BNB/USDT LP Yield", 1120, 34);
        registry.addStrategy(c, "Strategy C - Tokenized T-Bill (RWA)", 680, 15);

        // last: from here on, only the 48-hour timelock owns the contracts
        address timelock = address(_timelock(keys.owner));
        registry.transferOwnership(timelock);
        mandate.transferOwnership(timelock);
        vault.transferOwnership(timelock);
        executor.transferOwnership(timelock);

        vm.stopBroadcast();

        string memory o = "deployment";
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeUint(o, "deployBlock", block.number);
        vm.serializeAddress(o, "usdc", address(usdc));
        vm.serializeAddress(o, "registry", address(registry));
        vm.serializeAddress(o, "mandate", address(mandate));
        vm.serializeAddress(o, "vault", address(vault));
        vm.serializeAddress(o, "executor", address(executor));
        vm.serializeAddress(o, "forwarder", forwarder);
        vm.serializeAddress(o, "pegFeed", pegFeed);
        vm.serializeAddress(o, "agent", agent);
        vm.serializeAddress(o, "timelock", timelock);
        vm.serializeAddress(o, "owner", keys.owner);
        vm.serializeAddress(o, "pauser", keys.pauser);
        vm.serializeAddress(o, "riskUpdater", keys.riskUpdater);
        vm.serializeAddress(o, "strategyA", a);
        vm.serializeAddress(o, "strategyB", b);
        string memory json = vm.serializeAddress(o, "strategyC", c);
        string memory path = string.concat(vm.projectRoot(), "/deployments/", vm.toString(block.chainid), ".json");
        vm.writeJson(json, path);
        console2.log("Deployment written to", path);
    }

    /// @dev Only `owner` can schedule, cancel and run actions. No admin, so the delay itself can only be changed
    ///      through the delay.
    function _timelock(address owner) internal returns (TimelockController) {
        address[] memory who = new address[](1);
        who[0] = owner;
        return new TimelockController(OWNER_DELAY, who, who, address(0));
    }
}
