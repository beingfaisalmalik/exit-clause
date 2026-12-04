// Picks real queued calls out of the mainnet scan and saves the raw logs as test fixtures.
//
// For every way a timelock call can reach a contract (directly, through a ProxyAdmin, through each
// bridge, a change to the timelock itself, an unknown wrapper) this takes the first events found in
// research/mainnet-timelocks.json, downloads the transaction receipt, and writes the untouched log
// (topics and data) to test/fixtures/mainnet-queued-calls.json together with what this script, an
// independent JavaScript reading of the same rules, expects the contract to conclude.
// test/Replay.t.sol then feeds those logs to ExitClauseReactive.
//
//   node tools/replay-fixtures.mjs [perRoute=2] [rpc=https://rpc.mevblocker.io]
import { ethers } from "ethers";
import fs from "node:fs";

const PER_ROUTE = Number(process.argv[2] || 2);
const RPC = process.argv[3] || "https://rpc.mevblocker.io";
const provider = new ethers.JsonRpcProvider(RPC, undefined, { staticNetwork: true, batchMaxCount: 1 });
const sel = (sig) => ethers.id(sig).slice(0, 10);
const coder = ethers.AbiCoder.defaultAbiCoder();
const TOPIC = ethers.id("CallScheduled(bytes32,uint256,address,uint256,bytes,bytes32,uint256)");

// Reason bits and routes, as in src/ExitReasons.sol and src/QueuedCalls.sol.
const UPGRADE = 1, OWNER = 2, OTHER = 4, TIMELOCK = 32;
const ROUTE = { direct: 1, proxyAdmin: 2, bridge: 3, mention: 4, timelock: 5 };

const UPGRADES = [sel("upgradeTo(address)"), sel("upgradeToAndCall(address,bytes)")];
const OWNERS = [sel("transferOwnership(address)"), sel("renounceOwnership()"), sel("grantRole(bytes32,address)"), sel("changeAdmin(address)")];
const ADMIN_UPGRADES = [sel("upgrade(address,address)"), sel("upgradeAndCall(address,address,bytes)")];
const ADMIN_OWNERS = [sel("changeProxyAdmin(address,address)")];
const BRIDGES = {
  [sel("depositTransaction(address,uint256,uint64,bool,bytes)")]: ["OP Stack portal", ["address", "uint256", "uint64", "bool", "bytes"], 4],
  [sel("sendMessage(address,bytes,uint32)")]: ["OP Stack messenger", ["address", "bytes", "uint32"], 1],
  [sel("createRetryableTicket(address,uint256,uint256,address,address,uint256,uint256,bytes)")]: ["Arbitrum inbox", ["address", "uint256", "uint256", "address", "address", "uint256", "uint256", "bytes"], 7],
  [sel("unsafeCreateRetryableTicket(address,uint256,uint256,address,address,uint256,uint256,bytes)")]: ["Arbitrum inbox", ["address", "uint256", "uint256", "address", "address", "uint256", "uint256", "bytes"], 7],
  [sel("sendMessageToChild(address,bytes)")]: ["Polygon FxRoot", ["address", "bytes"], 1],
};
const kindOf = (s) => (UPGRADES.includes(s) ? UPGRADE : OWNERS.includes(s) ? OWNER : OTHER);

/// What should a depositor of `vault`, watching `timelock`, be told about this queued call?
function expectation(timelock, target, data) {
  if (target.toLowerCase() === timelock.toLowerCase()) return { label: "timelock changes itself", vault: null, reason: TIMELOCK, route: ROUTE.timelock };
  const s = data.slice(0, 10);
  if (ADMIN_UPGRADES.includes(s) || ADMIN_OWNERS.includes(s)) {
    return { label: "ProxyAdmin", vault: ethers.getAddress("0x" + data.slice(34, 74)), reason: ADMIN_UPGRADES.includes(s) ? UPGRADE : OWNER, route: ROUTE.proxyAdmin };
  }
  if (BRIDGES[s]) {
    const [label, types, slot] = BRIDGES[s];
    const args = coder.decode(types, "0x" + data.slice(10));
    return { label, vault: ethers.getAddress(args[0]), reason: kindOf(args[slot].slice(0, 10)), route: ROUTE.bridge };
  }
  return { label: kindOf(s) === OTHER ? "direct, other call" : "direct", vault: ethers.getAddress(target), reason: kindOf(s), route: ROUTE.direct };
}

const { events } = JSON.parse(fs.readFileSync("research/mainnet-timelocks.json", "utf8"));
const picked = new Map();
for (const e of events) {
  let x;
  try { x = expectation(e.timelock, e.target, e.data); } catch { continue; }
  const key = `${x.label}/${x.reason}`;
  const list = picked.get(key) || [];
  // One event per transaction and per timelock, so the fixtures cover different protocols.
  if (list.length >= PER_ROUTE || list.some((p) => p.e.tx === e.tx || p.e.timelock === e.timelock)) continue;
  list.push({ e, x });
  picked.set(key, list);
}

// The upgrades of the three largest ERC-4626 vaults in the scan come first.
const vaults = new Map((JSON.parse(fs.readFileSync("research/mainnet-timelocks.json", "utf8")).summary?.erc4626VaultsAffected || []).map((v) => [v.address.toLowerCase(), v]));
const largest = events
  .filter((e) => e.kind === "upgrade" && vaults.has((e.affected || "").toLowerCase()))
  .map((e) => ({ e, v: vaults.get(e.affected.toLowerCase()) }))
  .sort((a, b) => Number(b.v.totalAssets) - Number(a.v.totalAssets));
const seenVault = new Set();
const vaultCases = [];
for (const { e, v } of largest) {
  if (seenVault.has(v.address) || vaultCases.length >= 3) continue;
  seenVault.add(v.address);
  const x = expectation(e.timelock, e.target, e.data);
  x.label = `ERC-4626 vault ${v.symbol} (${Math.round(Number(v.totalAssets)).toLocaleString("en-US")} ${v.assetSymbol})`;
  vaultCases.push({ e, x });
}
picked.set("vaults", vaultCases);
const ordered = new Map([["vaults", vaultCases], ...picked]);
picked.clear();
for (const [k, v] of ordered) picked.set(k, v);

const cases = [];
for (const [key, list] of picked) {
  for (const { e, x } of list) {
    const receipt = await provider.getTransactionReceipt(e.tx);
    const log = receipt.logs.find((l) => l.topics[0] === TOPIC && l.topics[1] === e.operationId && l.address.toLowerCase() === e.timelock.toLowerCase()
      && coder.decode(["address", "uint256", "bytes", "bytes32", "uint256"], l.data)[2] === e.data);
    if (!log) { console.error("log not found", e.tx); continue; }
    cases.push({
      label: x.label,
      block: e.block,
      txHash: e.tx,
      logIndex: log.index,
      timelock: ethers.getAddress(e.timelock),
      topics: log.topics,
      data: log.data,
      input: (await provider.getTransaction(e.tx)).data, // what was sent to produce it
      expectVault: x.vault || ethers.ZeroAddress,
      expectReason: x.reason,
      expectRoute: x.route,
    });
    console.error(`${key}  ${e.tx}`);
  }
}
fs.writeFileSync("test/fixtures/mainnet-queued-calls.json", JSON.stringify({ chainId: 1, count: cases.length, source: "Ethereum mainnet, OpenZeppelin TimelockController CallScheduled logs, taken unmodified from transaction receipts", cases }, null, 1) + "\n");
console.error(`wrote ${cases.length} cases`);

// Two of those transactions are replayed in full on a fork of Ethereum (test/fork/MainnetFork.t.sol):
// the test needs what was sent, by whom, and the log that came out.
const FORK = {
  bitwise: "0x786b0f75824a95effbe48e6e2920d31709e120f7a5788af3f135bf2a3f6b40d8",
  squill: "0x59888879f3d1a225fd63949a7305cd6882b108fcaefcb1f17f3f25c3b4a1ddf7",
};
const fork = {};
for (const [name, hash] of Object.entries(FORK)) {
  const tx = await provider.getTransaction(hash);
  const receipt = await provider.getTransactionReceipt(hash);
  const log = receipt.logs.find((l) => l.topics[0] === TOPIC);
  const [target, , data, , delay] = coder.decode(["address", "uint256", "bytes", "bytes32", "uint256"], log.data);
  fork[name] = {
    txHash: hash, block: receipt.blockNumber, sender: tx.from, to: tx.to, input: tx.data,
    timelock: log.address, operationId: log.topics[1], topics: log.topics, data: log.data,
    target, selector: data.slice(0, 10), delaySeconds: Number(delay),
  };
}
fs.writeFileSync("test/fixtures/mainnet-fork-cases.json", JSON.stringify(fork, null, 1) + "\n");
console.error("wrote fork cases", Object.keys(fork).join(", "));
