// One admin event, many depositors: arms N positions, queues a single upgrade and records how the
// reactive contract empties the vault in batches of five, each batch triggered by the guard's
// answer to the previous one.
//
//   DEPLOYER_KEY=0x... node tools/run-batch.mjs [N=7]
import { ethers } from "ethers";
import fs from "node:fs";
import { load, signer, guardAbi, reactiveAbi, govAbi, usdAbi, POLICY, blockTimeMs, waitForLog, topicId, sleep } from "./lib.mjs";

const N = Number(process.argv[2] || 7);
const { d, dest, lasna } = load();
const v = d.vaults.local;
const guardI = new ethers.Interface(guardAbi);
const reactiveI = new ethers.Interface(reactiveAbi);
const s = signer(dest);
const me = await s.getAddress();
const guard = new ethers.Contract(d.destination.ExitClauseGuard, guardAbi, s);
const usd = new ethers.Contract(d.destination.MockUSD, usdAbi, s);
const gov = new ethers.Contract(v.DemoGovernance, govAbi, s);
const fee = await guard.ARM_FEE();
const AMOUNT = 25_000000n;

const lasnaFrom = (await lasna.getBlockNumber()) - 5;
await (await usd.mint(me, AMOUNT * BigInt(N))).wait();
const ids = [];
const armTxs = [];
for (let i = 0; i < N; i++) {
  const rc = await (await guard.arm(v.DemoVault, AMOUNT, v.governanceChainId, v.TimelockController, POLICY.UPGRADE_QUEUED, { value: fee })).wait();
  const armed = rc.logs.map((l) => { try { return guardI.parseLog(l); } catch { return null; } }).find((p) => p?.name === "Armed");
  ids.push(armed.args.id);
  armTxs.push(rc.hash);
  console.log(`armed position ${armed.args.id}`);
}
const last = ids[ids.length - 1];
if (!(await waitForLog(lasna, reactiveI, { address: d.reactive.ExitClauseReactive, event: "WatchOpened", topics: [topicId(last)], fromBlock: lasnaFrom }))) throw new Error("not mirrored");
await sleep(1500);

const destFrom = await dest.getBlockNumber();
const lasnaFrom2 = (await lasna.getBlockNumber()) - 2;
const originRc = await (await gov.queueUpgrade()).wait();
const t0 = (await blockTimeMs(dest, originRc.blockNumber)).ms;
console.log(`one upgrade queued: ${originRc.hash}`);

const exits = [];
for (const id of ids) {
  const hit = await waitForLog(dest, guardI, { address: guard.target, event: "Exited", topics: [topicId(id)], fromBlock: destFrom, pollMs: 250, timeoutMs: 240_000 });
  if (!hit) throw new Error(`position ${id} did not exit`);
  exits.push({ id: Number(id), tx: hit.log.transactionHash, block: hit.log.blockNumber });
}
const callbacks = [];
for (const tx of [...new Set(exits.map((e) => e.tx))]) {
  const e = exits.find((x) => x.tx === tx);
  callbacks.push({ tx, block: e.block, positions: exits.filter((x) => x.tx === tx).map((x) => x.id), msAfterOrigin: (await blockTimeMs(dest, e.block)).ms - t0 });
}
callbacks.sort((a, b) => a.block - b.block);
await sleep(3000);
const requests = (await lasna.getLogs({ address: d.reactive.ExitClauseReactive, topics: [reactiveI.getEvent("ExitRequested").topicHash], fromBlock: lasnaFrom2, toBlock: "latest" }))
  .map((l) => ({ tx: l.transactionHash, block: l.blockNumber, positions: reactiveI.parseLog(l).args.ids.map(Number) }))
  .filter((r) => r.positions.some((p) => ids.map(Number).includes(p)));

const record = { scenario: `local:batch${N}`, startedAt: new Date().toISOString(), positions: ids.map(Number), armTxs, origin: { chainId: v.governanceChainId, tx: originRc.hash, block: originRc.blockNumber, timeMs: t0 }, reactiveRequests: requests, callbacks };
const OUT = "evidence/batch.json";
const all = fs.existsSync(OUT) ? JSON.parse(fs.readFileSync(OUT, "utf8")) : [];
all.push(record);
fs.writeFileSync(OUT, JSON.stringify(all, null, 2) + "\n");
console.log(JSON.stringify({ requests, callbacks }, null, 2));
