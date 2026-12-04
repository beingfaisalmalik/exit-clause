// Shared helpers for the evidence scripts: providers, contract handles and log lookups.
import { ethers } from "ethers";
import fs from "node:fs";

export const REASONS = {
  1: "upgrade queued",
  2: "owner change queued",
  4: "other call queued",
  8: "upgraded",
  16: "owner changed",
  32: "timelock change queued",
};
export const POLICY = { UPGRADE_QUEUED: 1, OWNER_CHANGE_QUEUED: 2, OTHER_CALL_QUEUED: 4, UPGRADED: 8, OWNER_CHANGED: 16, TIMELOCK_CHANGE_QUEUED: 32, ALL: 63 };

export const guardAbi = [
  "event Armed(uint256 indexed id, address indexed owner, address indexed vault, uint256 govChainId, address timelock, uint8 policy, uint256 shares)",
  "event Exited(uint256 indexed id, address indexed owner, uint256 assets, uint8 reason, bytes32 ref, bytes32 originTx)",
  "event ExitQueued(uint256 indexed id, address indexed owner, uint256 shares, uint8 reason, bytes32 ref, bytes32 originTx, uint256 requestId)",
  "event Disarmed(uint256 indexed id, address indexed owner, uint256 shares)",
  "event ExitFailed(uint256 indexed id, uint8 reason, bytes32 ref)",
  "event ExitSkipped(uint256 indexed id, uint8 reason, uint8 why)",
  "function arm(address vault, uint256 assets, uint256 govChainId, address timelock, uint8 policy) payable returns (uint256)",
  "function withdraw(uint256 id) returns (uint256)",
  "function disarm(uint256 id)",
  "function positions(uint256) view returns (address owner, uint64 govChainId, uint8 policy, uint8 status, address vault, address timelock, uint256 shares)",
  "function positionsOf(address) view returns (uint256[])",
  "function valueOf(uint256) view returns (uint256)",
  "function positionCount() view returns (uint256)",
  "function ARM_FEE() view returns (uint256)",
];
export const reactiveAbi = [
  "event WatchOpened(uint256 indexed id, address indexed vault, address timelock, uint8 policy)",
  "event WatchClosed(uint256 indexed id, address indexed vault)",
  "event WatchReopened(uint256 indexed id, address indexed vault)",
  "event VaultSubscribed(uint256 indexed chainId, address indexed vault)",
  "event VaultUnsubscribed(uint256 indexed chainId, address indexed vault)",
  "event TimelockSubscribed(uint256 indexed chainId, address indexed timelock)",
  "event TimelockUnsubscribed(uint256 indexed chainId, address indexed timelock)",
  "event Tripped(address indexed vault, uint8 reason, bytes32 ref, bytes32 originTx, uint256 trip, uint8 route)",
  "event BacklogLeft(uint256 vaults)",
  "event ExitRequested(address indexed vault, uint256 trip, uint8 reason, uint256[] ids)",
  "function vaultState(address) view returns (uint256 live, uint256 slots, uint256 trips, uint256 head)",
  "function retry(uint256 id)",
  "function poke()",
  "function backlog() view returns (address[])",
];
export const govAbi = [
  "event Queued(bytes32 indexed id, string action)",
  "function queueUpgrade() returns (bytes32)",
  "function queueOwnershipTransfer() returns (bytes32)",
  "function queueParameterChange(uint256) returns (bytes32)",
  "function queueDelayChange() returns (bytes32)",
  "function queueUpgradeThenCancel() returns (bytes32)",
  "function executeLast()",
  "function secondsUntilReady() view returns (uint256)",
  "function lastId() view returns (bytes32)",
];
export const usdAbi = [
  "function mint(address to, uint256 amount)",
  "function approve(address spender, uint256 amount) returns (bool)",
  "function allowance(address owner, address spender) view returns (uint256)",
  "function balanceOf(address) view returns (uint256)",
];
export const vaultAbi = [
  "event Upgraded(address indexed implementation)",
  "function version() view returns (string)",
  "function owner() view returns (address)",
  "function totalAssets() view returns (uint256)",
];

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export function load(file = "deployments/testnet.json") {
  const d = JSON.parse(fs.readFileSync(file, "utf8"));
  const provider = (rpc, chainId) => new ethers.JsonRpcProvider(rpc, chainId, { staticNetwork: true, batchMaxCount: 1 });
  const dest = provider(d.destination.rpc, d.destination.chainId);
  const lasna = provider(d.reactive.rpc, d.reactive.chainId);
  const govProviders = { [d.destination.chainId]: dest };
  for (const v of Object.values(d.vaults)) {
    if (v && !govProviders[v.governanceChainId]) govProviders[v.governanceChainId] = provider(v.governanceRpc, v.governanceChainId);
  }
  return { d, dest, lasna, govProviders };
}

const signers = new Map();
/** One nonce-managed signer per chain, shared by every contract handle on that chain. */
export function signer(provider) {
  const key = process.env.DEPLOYER_KEY;
  if (!key) throw new Error("set DEPLOYER_KEY");
  if (!signers.has(provider)) signers.set(provider, new ethers.NonceManager(new ethers.Wallet(key, provider)));
  return signers.get(provider);
}

/** Block time in milliseconds. Base Sepolia reports `timestampMs`; other chains only whole seconds. */
export async function blockTimeMs(provider, blockNumber) {
  const b = await provider.send("eth_getBlockByNumber", [ethers.toQuantity(blockNumber), false]);
  if (b.timestampMs) return { ms: Number(BigInt(b.timestampMs)), exact: true };
  return { ms: Number(BigInt(b.timestamp)) * 1000, exact: false };
}

export const MAX_RANGE = 190; // sepolia.base.org caps eth_getLogs at 200 blocks, which is 40 seconds of chain

/** Polls `eth_getLogs` until a log matching `filter` passes `accept`, or the timeout expires. */
export async function waitForLog(provider, iface, { address, event, topics = [], fromBlock, accept = () => true, timeoutMs = 180_000, pollMs = 400 }) {
  const topic0 = iface.getEvent(event).topicHash;
  const deadline = Date.now() + timeoutMs;
  let from = fromBlock;
  while (Date.now() < deadline) {
    try {
      const latest = await provider.getBlockNumber();
      // Walk forward in bounded chunks so a long wait never asks for too wide a range.
      while (from <= latest) {
        const to = Math.min(latest, from + MAX_RANGE);
        const logs = await provider.getLogs({ address, topics: [topic0, ...topics], fromBlock: from, toBlock: to });
        for (const log of logs) {
          const parsed = iface.parseLog(log);
          if (accept(parsed, log)) return { log, args: parsed.args };
        }
        if (to === latest) break; // keep re-reading the newest chunk until something shows up
        from = to + 1;
      }
    } catch {
      /* transient RPC error: try again */
    }
    await sleep(pollMs);
  }
  return null;
}

export const topicId = (n) => ethers.zeroPadValue(ethers.toBeHex(n), 32);

/** Newest log matching the filter, searching backwards from `toBlock` in RPC-sized chunks. */
export async function findLastLog(provider, { address, topics, toBlock, maxBlocksBack = 6000 }) {
  for (let to = toBlock; to > toBlock - maxBlocksBack; to -= MAX_RANGE + 1) {
    const logs = await provider.getLogs({ address, topics, fromBlock: to - MAX_RANGE, toBlock: to });
    if (logs.length) return logs.at(-1);
  }
  return null;
}
