// Turns evidence/loops.json into the README proof table and refreshes the dashboard's data files.
//   node tools/report.mjs
import fs from "node:fs";

const EXPLORER = { 84532: "https://sepolia.basescan.org", 11155111: "https://sepolia.etherscan.io", 5318007: "https://lasna.reactscan.net" };
const CHAIN = { 84532: "Base Sepolia", 11155111: "Ethereum Sepolia", 5318007: "Lasna" };
const LABEL = {
  queueUpgrade: "Upgrade queued",
  queueOwnershipTransfer: "Owner change queued",
  queueParameterChange: "Parameter change queued",
  queueDelayChange: "Timelock queued a cut of its own delay",
  queueUpgradeThenCancel: "Upgrade queued, then cancelled",
  executeUpgrade: "Upgrade executed",
};
const link = (chain, tx) => `[\`${tx.slice(0, 10)}…\`](${EXPLORER[chain]}/tx/${tx})`;
const median = (xs) => { const s = [...xs].sort((a, b) => a - b); const m = s.length >> 1; return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2; };
const sec = (ms) => (ms / 1000).toFixed(1) + " s";

const loops = JSON.parse(fs.readFileSync("evidence/loops.json", "utf8")).filter((l) => l.callback);
const rows = loops.map((l, i) => {
  const [vault, action] = l.scenario.split(":");
  const outcome = l.callback.event === "Exited" ? `exited, ${Number(l.callback.assets) / 1e6} mUSD returned` : "refused by the guard (operation no longer pending), funds stay";
  if (l.vaultEvent) {
    // Cross-chain execution: the admin call first has to cross the bridge.
    const total = Math.round(l.latencyMs / 60000);
    return `| ${i + 1} | ${LABEL[action]} | ${CHAIN[l.governanceChainId]} | ${link(l.origin.chainId, l.origin.tx)} → arrives on Base in ${link(84532, l.vaultEvent.tx)} | ${l.reactive ? link(5318007, l.reactive.tx) : "n/a"} | ${link(l.callback.chainId, l.callback.tx)} | ${outcome} | ${sec(l.latencyFromVaultEventMs)} after the vault's \`Upgraded\` event (the bridge took about ${total} min to deliver the call) |`;
  }
  return `| ${i + 1} | ${LABEL[action]} | ${CHAIN[l.governanceChainId]} | ${link(l.origin.chainId, l.origin.tx)} | ${l.reactive ? link(5318007, l.reactive.tx) : "n/a"} | ${link(l.callback.chainId, l.callback.tx)} | ${outcome} | ${sec(l.latencyMs)} |`;
});
const table = ["| # | Admin event | Timelock on | Origin tx | Reactive tx (Lasna) | Callback tx (Base Sepolia) | Result | Origin block → callback block |", "|---|---|---|---|---|---|---|---|", ...rows].join("\n");

const group = (name, f) => {
  const xs = loops.filter(f).map((l) => l.latencyMs);
  if (!xs.length) return null;
  return `| ${name} | ${xs.length} | ${sec(Math.min(...xs))} | ${sec(median(xs))} | ${sec(Math.max(...xs))} |`;
};
const stats = ["| Path | Loops | Fastest | Median | Slowest |", "|---|---|---|---|---|",
  group("Timelock on Base Sepolia → exit on Base Sepolia", (l) => l.governanceChainId === 84532),
  group("Timelock on Ethereum Sepolia → exit on Base Sepolia (queued)", (l) => l.governanceChainId !== 84532 && !l.prepare),
].filter(Boolean).join("\n");

function inject(text, marker, body) {
  const a = `<!-- ${marker}:start -->`, b = `<!-- ${marker}:end -->`;
  const i = text.indexOf(a), j = text.indexOf(b);
  if (i < 0 || j < 0) return text;
  return text.slice(0, i + a.length) + "\n" + body + "\n" + text.slice(j);
}
let batchText = "";
if (fs.existsSync("evidence/batch.json")) {
  const b = JSON.parse(fs.readFileSync("evidence/batch.json", "utf8")).at(-1);
  const lines = b.callbacks.map((c, i) => `| ${i + 1} | ${b.reactiveRequests[i] ? link(5318007, b.reactiveRequests[i].tx) : "n/a"} | ${link(84532, c.tx)} | ${c.positions.map((p) => "#" + p).join(", ")} | ${sec(c.msAfterOrigin)} |`);
  batchText = [`One upgrade queued in ${link(b.origin.chainId, b.origin.tx)} with ${b.positions.length} positions armed:`, "", "| Batch | Reactive tx (Lasna) | Callback tx (Base Sepolia) | Positions closed | After the origin block |", "|---|---|---|---|---|", ...lines].join("\n");
}

let readme = fs.readFileSync("README.md", "utf8");
readme = inject(readme, "batch", batchText);
readme = inject(readme, "loops", table);
readme = inject(readme, "latency", stats);
fs.writeFileSync("README.md", readme);

fs.mkdirSync("docs/data", { recursive: true });
fs.writeFileSync("docs/data/loops.json", JSON.stringify(loops, null, 2) + "\n");
fs.copyFileSync("deployments/testnet.json", "docs/data/deployment.json");
console.log(`${loops.length} loops written to README.md and docs/data/`);
