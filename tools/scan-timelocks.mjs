// How often do timelocks queue changes, and what do they queue?
//
// Reads every OpenZeppelin TimelockController `CallScheduled` event on a chain over the last N days
// from a public RPC, decodes the queued call the same way ExitClauseReactive does, and checks
// whether the affected contract is an ERC-4626 vault. No key needed.
//
//   node tools/scan-timelocks.mjs [days=30] [rpc=https://rpc.mevblocker.io] [out=research/mainnet-timelocks.json]
import { ethers } from "ethers";
import fs from "node:fs";

const DAYS = Number(process.argv[2] || 30);
const RPC = process.argv[3] || "https://rpc.mevblocker.io";
const OUT = process.argv[4] || "research/mainnet-timelocks.json";
const CHUNK = Number(process.env.CHUNK || 10_000);
const BLOCK_SECONDS = Number(process.env.BLOCK_SECONDS || 12);

const provider = new ethers.JsonRpcProvider(RPC, undefined, { staticNetwork: true, batchMaxCount: 1 });
const TOPIC = ethers.id("CallScheduled(bytes32,uint256,address,uint256,bytes,bytes32,uint256)");
const coder = ethers.AbiCoder.defaultAbiCoder();
const sel = (sig) => ethers.id(sig).slice(0, 10);

const DIRECT = {
  [sel("upgradeTo(address)")]: "upgrade",
  [sel("upgradeToAndCall(address,bytes)")]: "upgrade",
  [sel("transferOwnership(address)")]: "owner",
  [sel("renounceOwnership()")]: "owner",
  [sel("grantRole(bytes32,address)")]: "owner",
  [sel("changeAdmin(address)")]: "owner",
};
const VIA_FIRST_ARG = {
  [sel("upgrade(address,address)")]: ["upgrade", "ProxyAdmin"],
  [sel("upgradeAndCall(address,address,bytes)")]: ["upgrade", "ProxyAdmin"],
  [sel("changeProxyAdmin(address,address)")]: ["owner", "ProxyAdmin"],
};
const BRIDGES = {
  [sel("depositTransaction(address,uint256,uint64,bool,bytes)")]: "OP Stack portal",
  [sel("sendMessage(address,bytes,uint32)")]: "OP Stack messenger",
  [sel("createRetryableTicket(address,uint256,uint256,address,address,uint256,uint256,bytes)")]: "Arbitrum inbox",
  [sel("unsafeCreateRetryableTicket(address,uint256,uint256,address,address,uint256,uint256,bytes)")]: "Arbitrum inbox",
  [sel("sendMessageToChild(address,bytes)")]: "Polygon FxRoot",
  [sel("sendMessage(address,uint256,uint256,bytes,address)")]: "Scroll/Linea messenger",
};

function classify(target, data) {
  const s = data.slice(0, 10);
  if (DIRECT[s]) return { kind: DIRECT[s], affected: target, route: "direct" };
  if (VIA_FIRST_ARG[s] && data.length >= 74) return { kind: VIA_FIRST_ARG[s][0], affected: ethers.getAddress("0x" + data.slice(34, 74)), route: VIA_FIRST_ARG[s][1] };
  if (BRIDGES[s]) return { kind: "bridge", affected: data.length >= 74 ? ethers.getAddress("0x" + data.slice(34, 74)) : target, route: BRIDGES[s] };
  return { kind: "other", affected: target, route: "direct" };
}

const erc4626Abi = ["function asset() view returns (address)", "function totalAssets() view returns (uint256)", "function symbol() view returns (string)", "function decimals() view returns (uint8)"];
const cache = new Map();
async function describe(address) {
  if (cache.has(address)) return cache.get(address);
  const c = new ethers.Contract(address, erc4626Abi, provider);
  const info = { address, erc4626: false };
  try { info.symbol = await c.symbol(); } catch {}
  try {
    const asset = await c.asset();
    const total = await c.totalAssets();
    const a = new ethers.Contract(asset, erc4626Abi, provider);
    info.erc4626 = true;
    info.asset = asset;
    try { info.assetSymbol = await a.symbol(); } catch {}
    try { info.totalAssets = ethers.formatUnits(total, await a.decimals()); } catch { info.totalAssets = total.toString(); }
  } catch {}
  cache.set(address, info);
  return info;
}

const latest = await provider.getBlockNumber();
const chainId = Number((await provider.getNetwork()).chainId);
const start = latest - Math.floor((DAYS * 86400) / BLOCK_SECONDS);
const events = [];
for (let from = start; from <= latest; from += CHUNK) {
  const to = Math.min(latest, from + CHUNK - 1);
  let logs;
  for (let attempt = 0; ; attempt++) {
    try { logs = await provider.getLogs({ topics: [TOPIC], fromBlock: from, toBlock: to }); break; }
    catch (e) { if (attempt >= 4) throw e; await new Promise((r) => setTimeout(r, 1500 * (attempt + 1))); }
  }
  for (const log of logs) {
    let target, value, data, delay;
    try { [target, value, data, , delay] = coder.decode(["address", "uint256", "bytes", "bytes32", "uint256"], log.data); } catch { continue; }
    events.push({ block: log.blockNumber, tx: log.transactionHash, timelock: log.address, operationId: log.topics[1], target, selector: data.slice(0, 10), dataBytes: (data.length - 2) / 2, delaySeconds: Number(delay), ...classify(target, data), data: data.length <= 2050 ? data : data.slice(0, 2050) });
  }
  process.stderr.write(`\r${Math.round(((to - start) / (latest - start)) * 100)}%  ${events.length} events`);
}
process.stderr.write("\n");

fs.mkdirSync("research", { recursive: true });
fs.writeFileSync(OUT, JSON.stringify({ events }, null, 1) + "\n"); // keep the raw scan even if the next step is interrupted

// Which of the affected contracts are ERC-4626 vaults? Checked once per contract, a few at a time.
const interesting = events.filter((e) => e.kind === "upgrade" || e.kind === "owner");
const unique = [...new Set(interesting.map((e) => e.affected))];
for (let i = 0; i < unique.length; i += 6) {
  await Promise.all(unique.slice(i, i + 6).map(describe));
  process.stderr.write(`\rchecked ${Math.min(i + 6, unique.length)} of ${unique.length} contracts`);
}
process.stderr.write("\n");
for (const e of interesting) e.affectedInfo = cache.get(e.affected);

const count = (xs, f) => xs.filter(f).length;
const timelocks = new Set(events.map((e) => e.timelock));
const delays = interesting.map((e) => e.delaySeconds).sort((a, b) => a - b);
const summary = {
  chainId, rpc: RPC, days: DAYS, fromBlock: start, toBlock: latest, readAt: new Date().toISOString(),
  callScheduledEvents: events.length,
  timelocks: timelocks.size,
  upgradesQueued: count(events, (e) => e.kind === "upgrade"),
  ownerChangesQueued: count(events, (e) => e.kind === "owner"),
  bridgedCallsQueued: count(events, (e) => e.kind === "bridge"),
  bridgedByRoute: Object.fromEntries([...new Set(events.filter((e) => e.kind === "bridge").map((e) => e.route))].map((r) => [r, count(events, (e) => e.route === r)])),
  upgradeRoutes: { direct: count(events, (e) => e.kind === "upgrade" && e.route === "direct"), proxyAdmin: count(events, (e) => e.kind === "upgrade" && e.route === "ProxyAdmin") },
  upgradesOfErc4626Vaults: count(interesting, (e) => e.kind === "upgrade" && e.affectedInfo.erc4626),
  ownerChangesOfErc4626Vaults: count(interesting, (e) => e.kind === "owner" && e.affectedInfo.erc4626),
  noticeForUpgradesAndOwnerChanges: delays.length ? { shortestSeconds: delays[0], medianSeconds: delays[delays.length >> 1], longestSeconds: delays.at(-1), underOneHour: count(interesting, (e) => e.delaySeconds < 3600), zero: count(interesting, (e) => e.delaySeconds === 0) } : null,
  erc4626VaultsAffected: [...new Map(interesting.filter((e) => e.affectedInfo.erc4626).map((e) => [e.affected, e.affectedInfo])).values()],
};
fs.writeFileSync(OUT, JSON.stringify({ summary, events }, null, 1) + "\n");
console.log(JSON.stringify(summary, null, 2));
