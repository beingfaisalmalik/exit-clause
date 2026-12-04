// Runs real Exit Clause loops on the live testnets and records every transaction hash.
//
//   DEPLOYER_KEY=0x... node tools/run-loops.mjs <scenario> [more scenarios...]
//
// Scenarios (vault:action), for example:
//   local:queueUpgrade        timelock on Base Sepolia queues an upgrade -> position exits
//   local:queueOwnershipTransfer, local:queueParameterChange
//   local:queueUpgradeThenCancel   the operation is cancelled -> the guard refuses, funds stay
//   bridged:queueUpgrade      timelock on Ethereum Sepolia queues an upgrade of the Base vault
//   local:executeUpgrade      the queued upgrade executes -> positions with the "upgraded" policy exit
//
// Results are appended to evidence/loops.json.
import { ethers } from "ethers";
import fs from "node:fs";
import { load, signer, guardAbi, reactiveAbi, govAbi, usdAbi, POLICY, REASONS, blockTimeMs, waitForLog, findLastLog, topicId, sleep } from "./lib.mjs";

const { d, dest, lasna, govProviders } = load();
const guardI = new ethers.Interface(guardAbi);
const reactiveI = new ethers.Interface(reactiveAbi);
const OUT = "evidence/loops.json";
const AMOUNT = 100_000000n; // 100 mUSD

const destSigner = signer(dest);
const me = await destSigner.getAddress();
const guard = new ethers.Contract(d.destination.ExitClauseGuard, guardAbi, destSigner);
const usd = new ethers.Contract(d.destination.MockUSD, usdAbi, destSigner);
const reactiveAddr = d.reactive.ExitClauseReactive;
const fee = await guard.ARM_FEE();

const ACTIONS = {
  queueUpgrade: { policy: POLICY.UPGRADE_QUEUED, call: (g) => g.queueUpgrade(), expect: "Exited" },
  queueOwnershipTransfer: { policy: POLICY.OWNER_CHANGE_QUEUED, call: (g) => g.queueOwnershipTransfer(), expect: "Exited" },
  queueParameterChange: { policy: POLICY.OTHER_CALL_QUEUED, call: (g) => g.queueParameterChange(BigInt(Date.now())), expect: "Exited" },
  queueDelayChange: { policy: POLICY.TIMELOCK_CHANGE_QUEUED, call: (g) => g.queueDelayChange(), expect: "Exited" },
  queueUpgradeThenCancel: { policy: POLICY.UPGRADE_QUEUED, call: (g) => g.queueUpgradeThenCancel(), expect: "ExitSkipped" },
  // Queue an upgrade nobody leaves for, wait out the timelock, execute it: the "upgraded" policy fires.
  executeUpgrade: { policy: POLICY.UPGRADED, call: (g) => g.executeLast(), expect: "Exited", prepare: "queueUpgrade" },
};

async function ensureAllowance() {
  if ((await usd.allowance(me, guard.target)) < AMOUNT * 100n) {
    await (await usd.approve(guard.target, ethers.MaxUint256)).wait();
  }
}

async function runLoop(vaultName, actionName) {
  const v = d.vaults[vaultName];
  const action = ACTIONS[actionName];
  if (!v || !action) throw new Error(`unknown scenario ${vaultName}:${actionName}`);
  const govProvider = govProviders[v.governanceChainId];
  const gov = new ethers.Contract(v.DemoGovernance, govAbi, signer(govProvider));
  const record = { scenario: `${vaultName}:${actionName}`, vault: v.DemoVault, governanceChainId: v.governanceChainId, startedAt: new Date().toISOString() };
  const lasnaFrom = (await lasna.getBlockNumber()) - 5;

  // 1. Arm a position.
  await (await usd.mint(me, AMOUNT)).wait();
  const armTx = await guard.arm(v.DemoVault, AMOUNT, v.governanceChainId, v.TimelockController, action.policy, { value: fee });
  const armRc = await armTx.wait();
  const armed = armRc.logs.map((l) => { try { return guardI.parseLog(l); } catch { return null; } }).find((p) => p?.name === "Armed");
  const id = armed.args.id;
  record.positionId = Number(id);
  record.policy = action.policy;
  record.arm = { tx: armRc.hash, block: armRc.blockNumber };
  console.log(`[${record.scenario}] armed position ${id} (${armRc.hash})`);

  // 2. Wait until the reactive contract has mirrored it.
  const opened = await waitForLog(lasna, reactiveI, { address: reactiveAddr, event: "WatchOpened", topics: [topicId(id)], fromBlock: lasnaFrom });
  if (!opened) throw new Error("reactive contract did not mirror the position");
  record.mirrored = { reactiveTx: opened.log.transactionHash, block: opened.log.blockNumber };
  const armT = await blockTimeMs(dest, armRc.blockNumber);
  record.mirrored.msAfterArm = Date.now() - armT.ms; // upper bound: includes our polling
  console.log(`[${record.scenario}] mirrored on Lasna (${opened.log.transactionHash})`);

  // 3. Optional preparation (queue, then wait out the timelock).
  if (action.prepare) {
    const prep = await (await gov[action.prepare]()).wait();
    record.prepare = { action: action.prepare, tx: prep.hash };
    let wait = Number(await gov.secondsUntilReady());
    console.log(`[${record.scenario}] queued (${prep.hash}); waiting ${wait}s for the timelock`);
    while (wait > 0) {
      await sleep(Math.min(wait, 5) * 1000 + 1500);
      wait = Number(await gov.secondsUntilReady());
    }
    await sleep(2500);
  }

  // 4. The admin event.
  const destFrom = await dest.getBlockNumber();
  const lasnaFrom2 = (await lasna.getBlockNumber()) - 2;
  const sentAt = Date.now();
  const originRc = await (await action.call(gov)).wait();
  const originT = await blockTimeMs(govProvider, originRc.blockNumber);
  record.origin = { chainId: v.governanceChainId, tx: originRc.hash, block: originRc.blockNumber, timeMs: originT.ms, exactMs: originT.exact };
  console.log(`[${record.scenario}] origin tx ${originRc.hash} on chain ${v.governanceChainId}`);

  // 5. The guard's answer, delivered by the callback.
  const answer = await waitForLog(dest, guardI, { address: guard.target, event: action.expect, topics: [topicId(id)], fromBlock: destFrom, pollMs: 250, timeoutMs: action.prepare && vaultName === "bridged" ? 600_000 : 180_000 });
  if (!answer) throw new Error(`no ${action.expect} event from the guard`);
  const cbT = await blockTimeMs(dest, answer.log.blockNumber);
  record.callback = { chainId: d.destination.chainId, tx: answer.log.transactionHash, block: answer.log.blockNumber, timeMs: cbT.ms, event: action.expect };
  if (action.expect === "Exited") {
    record.callback.assets = answer.args.assets.toString();
    record.callback.reason = REASONS[Number(answer.args.reason)];
    record.callback.originTxInEvent = answer.args.originTx;
  } else {
    record.callback.why = Number(answer.args.why);
  }
  record.latencyMs = cbT.ms - originT.ms;
  record.latencyNote = originT.exact ? "block timestamps on the same chain, 200 ms resolution" : "origin block time is in whole seconds (Ethereum), so +/- 1 s";
  record.wallClockMs = Date.now() - sentAt;
  console.log(`[${record.scenario}] ${action.expect} in ${answer.log.transactionHash}: ${record.latencyMs} ms after the origin block`);

  // When the origin is on another chain and the trigger is the vault's own event, most of the
  // wait is the bridge delivering the admin call. Record the vault's event too, so the time
  // Reactive Network took can be read separately.
  if (action.prepare && v.governanceChainId !== d.destination.chainId) {
    record.vaultEvent = await findVaultEvent(v.DemoVault, answer.log.blockNumber);
    if (record.vaultEvent) record.latencyFromVaultEventMs = cbT.ms - record.vaultEvent.timeMs;
  }

  // 6. The reactive transaction that decided it.
  const tripped = await waitForLog(lasna, reactiveI, { address: reactiveAddr, event: "Tripped", fromBlock: lasnaFrom2, accept: (p) => p.args.originTx.toLowerCase() === originRc.hash.toLowerCase(), timeoutMs: 30_000 });
  if (tripped) record.reactive = { chainId: d.reactive.chainId, tx: tripped.log.transactionHash, block: tripped.log.blockNumber, reason: REASONS[Number(tripped.args.reason)] };
  // For "upgraded", the origin is the vault's own event; the tx hash seen by Lasna is the one that emitted it.
  if (!tripped) {
    const any = await waitForLog(lasna, reactiveI, { address: reactiveAddr, event: "ExitRequested", fromBlock: lasnaFrom2, accept: (p) => p.args.ids.some((x) => x === id), timeoutMs: 10_000 });
    if (any) record.reactive = { chainId: d.reactive.chainId, tx: any.log.transactionHash, block: any.log.blockNumber };
  }

  // 7. The loop closes: the reactive contract hears the guard's answer.
  const closing = await waitForLog(lasna, reactiveI, { address: reactiveAddr, event: action.expect === "Exited" ? "WatchClosed" : "WatchReopened", topics: [topicId(id)], fromBlock: lasnaFrom2, timeoutMs: 60_000 });
  if (closing) record.closed = { reactiveTx: closing.log.transactionHash, block: closing.log.blockNumber };

  // Clean up after a refused exit so the next run starts from a clean slate.
  if (action.expect === "ExitSkipped") {
    const w = await (await guard.withdraw(id)).wait();
    record.cleanup = { tx: w.hash };
  }
  return record;
}

/** The vault's most recent `Upgraded` event at or before `beforeBlock` on the destination chain. */
async function findVaultEvent(vault, beforeBlock) {
  const log = await findLastLog(dest, { address: vault, topics: [ethers.id("Upgraded(address)")], toBlock: beforeBlock });
  if (!log) return null;
  return { chainId: d.destination.chainId, tx: log.transactionHash, block: log.blockNumber, timeMs: (await blockTimeMs(dest, log.blockNumber)).ms };
}

/**
 * Rebuilds the record of a loop from chain data alone, for a run whose watcher was interrupted.
 *   node tools/run-loops.mjs --rebuild <vault>:<action> <positionId> <armTx> <originTx> [prepareTx]
 * Every figure comes from block timestamps, exactly as in a live run.
 */
async function rebuild([scenario, idArg, armTx, originTx, prepareTx]) {
  const [vaultName, actionName] = scenario.split(":");
  const v = d.vaults[vaultName], action = ACTIONS[actionName], id = BigInt(idArg);
  const govProvider = govProviders[v.governanceChainId];
  const armRc = await dest.getTransactionReceipt(armTx);
  const originRc = await govProvider.getTransactionReceipt(originTx);
  const originT = await blockTimeMs(govProvider, originRc.blockNumber);
  const record = { scenario, vault: v.DemoVault, governanceChainId: v.governanceChainId, positionId: Number(id), policy: action.policy, rebuiltFromChain: true };
  record.arm = { tx: armRc.hash, block: armRc.blockNumber };
  if (prepareTx) record.prepare = { action: action.prepare, tx: prepareTx };
  record.origin = { chainId: v.governanceChainId, tx: originRc.hash, block: originRc.blockNumber, timeMs: originT.ms, exactMs: originT.exact };

  const answerLog = await findLastLog(dest, { address: guard.target, topics: [guardI.getEvent(action.expect).topicHash, topicId(id)], toBlock: await dest.getBlockNumber(), maxBlocksBack: 40000 });
  if (!answerLog) throw new Error("no answer from the guard found on chain");
  const args = guardI.parseLog(answerLog).args;
  const cbT = await blockTimeMs(dest, answerLog.blockNumber);
  record.callback = { chainId: d.destination.chainId, tx: answerLog.transactionHash, block: answerLog.blockNumber, timeMs: cbT.ms, event: action.expect };
  if (action.expect === "Exited") Object.assign(record.callback, { assets: args.assets.toString(), reason: REASONS[Number(args.reason)], originTxInEvent: args.originTx });
  record.latencyMs = cbT.ms - originT.ms;
  if (action.prepare && v.governanceChainId !== d.destination.chainId) {
    record.vaultEvent = await findVaultEvent(v.DemoVault, answerLog.blockNumber);
    if (record.vaultEvent) record.latencyFromVaultEventMs = cbT.ms - record.vaultEvent.timeMs;
  }
  // The reactive transactions, found from Lasna's own logs around the callback.
  const lasnaNow = await lasna.getBlockNumber();
  const span = { address: reactiveAddr, fromBlock: lasnaNow - 3000, toBlock: "latest" };
  const requested = (await lasna.getLogs({ ...span, topics: [reactiveI.getEvent("ExitRequested").topicHash] })).find((l) => reactiveI.parseLog(l).args.ids.some((x) => x === id));
  if (requested) record.reactive = { chainId: d.reactive.chainId, tx: requested.transactionHash, block: requested.blockNumber };
  const mirrored = (await lasna.getLogs({ ...span, topics: [reactiveI.getEvent("WatchOpened").topicHash, topicId(id)] }))[0];
  if (mirrored) record.mirrored = { reactiveTx: mirrored.transactionHash, block: mirrored.blockNumber };
  const closed = (await lasna.getLogs({ ...span, topics: [reactiveI.getEvent("WatchClosed").topicHash, topicId(id)] }))[0];
  if (closed) record.closed = { reactiveTx: closed.transactionHash, block: closed.blockNumber };
  return record;
}

if (process.argv[2] === "--rebuild") {
  const rec = await rebuild(process.argv.slice(3));
  const all = fs.existsSync(OUT) ? JSON.parse(fs.readFileSync(OUT, "utf8")) : [];
  all.push(rec);
  fs.writeFileSync(OUT, JSON.stringify(all, null, 2) + "\n");
  console.log(JSON.stringify(rec, null, 2));
  process.exit(0);
}

const scenarios = process.argv.slice(2);
if (scenarios.length === 0) {
  console.log("usage: node tools/run-loops.mjs local:queueUpgrade [bridged:queueUpgrade ...]");
  process.exit(1);
}
await ensureAllowance();
const all = fs.existsSync(OUT) ? JSON.parse(fs.readFileSync(OUT, "utf8")) : [];
for (const s of scenarios) {
  const [vaultName, actionName] = s.split(":");
  try {
    const rec = await runLoop(vaultName, actionName);
    all.push(rec);
  } catch (e) {
    console.error(`[${s}] FAILED: ${e.message}`);
    for (const p of Object.values(govProviders)) signer(p).reset();
    all.push({ scenario: s, failed: e.message, startedAt: new Date().toISOString() });
  }
  fs.writeFileSync(OUT, JSON.stringify(all, null, 2) + "\n");
}
