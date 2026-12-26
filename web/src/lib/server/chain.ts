import "server-only";
import { createPublicClient, createWalletClient, http, keccak256, parseAbi, toBytes, type Hex } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { chain, deployment, PUBLIC_RPC_URL } from "../config";
import { KriyaStrategyRegistryAbi } from "../generated/abis";

const RPC_URL = process.env.RPC_URL ?? PUBLIC_RPC_URL;

// Public RPCs throttle bursts: fold parallel reads into one multicall and retry transient errors.
export const publicClient = createPublicClient({
  chain,
  batch: { multicall: true },
  transport: http(RPC_URL, { retryCount: 4, retryDelay: 400 }),
});

/**
 * Plain eth_call reads with no multicall batching, so msg.sender is not the Multicall3 contract.
 * Needed for oracles that only answer EOAs or allowlisted callers (some Atlas feeds revert with
 * `OnlyAuthorizedCallerAllowed` when read through Multicall3).
 */
export const directClient = createPublicClient({
  chain,
  transport: http(RPC_URL, { retryCount: 4, retryDelay: 400 }),
});

/**
 * Event-log reads. LOGS_RPC_URL points log queries at an archive/indexing RPC that serves large
 * block ranges in one call. Without it, BSC testnet uses PublicNode: the BNB Chain data-seed RPCs
 * answer eth_getLogs with "limit exceeded" for any useful range, which left the activity feed,
 * risk history and decision card empty on hosted deployments.
 */
const DEFAULT_LOGS_RPC: Record<number, string> = { 97: "https://bsc-testnet-rpc.publicnode.com" };
const LOGS_RPC_URL = process.env.LOGS_RPC_URL?.trim() || DEFAULT_LOGS_RPC[chain.id];
export const logsClient = LOGS_RPC_URL
  ? createPublicClient({ chain, transport: http(LOGS_RPC_URL, { retryCount: 3, retryDelay: 400 }) })
  : publicClient;
/** Max block span per eth_getLogs call, and how far back to look when the RPC is range-capped. */
export const LOG_RANGE = LOGS_RPC_URL
  ? { chunk: 50_000n, lookback: null }
  : chain.id === 31337
    ? { chunk: 9_000n, lookback: null }
    : { chunk: 4_999n, lookback: null }; // BSC public RPCs cap eth_getLogs at 5,000 blocks

function wallet(envName: string) {
  const pk = process.env[envName]?.trim();
  if (!pk) throw new Error(`${envName} is not set`);
  const account = privateKeyToAccount((pk.startsWith("0x") ? pk : `0x${pk}`) as Hex);
  return createWalletClient({ account, chain, transport: http(RPC_URL) });
}

/** Signer for the KRIYA agent role on KriyaExecutor (bounded: can only call executeAllocation). */
export const agentWallet = () => wallet("AGENT_PRIVATE_KEY");

const TIMELOCK_ABI = parseAbi(["function hasRole(bytes32 role, address account) view returns (bool)"]);
const PROPOSER_ROLE = keccak256(toBytes("PROPOSER_ROLE"));

/**
 * Signer that writes market-verified risk scores to KriyaStrategyRegistry. It must be an approved updater
 * (`setUpdater`) and nothing else: the protocol owner's key controls every contract, so it never
 * belongs on this server, and the keeper refuses to use it.
 */
export async function riskWallet() {
  const w = wallet("RISK_UPDATER_PRIVATE_KEY");
  const owner = await publicClient.readContract({ address: deployment.registry, abi: KriyaStrategyRegistryAbi, functionName: "owner" });
  // the contracts are owned by a timelock, so the owner's key is the one that may schedule its actions
  const schedules = deployment.timelock
    ? await publicClient.readContract({ address: deployment.timelock, abi: TIMELOCK_ABI, functionName: "hasRole", args: [PROPOSER_ROLE, w.account.address] })
    : false;
  if (schedules || owner.toLowerCase() === w.account.address.toLowerCase()) {
    throw new Error("RISK_UPDATER_PRIVATE_KEY is the protocol owner's key. Use a separate key approved with setUpdater.");
  }
  return w;
}
