// Is what is deployed what is in this repository?
//
// Compiles nothing itself: run `forge build` first. For every contract in deployments/testnet.json
// this downloads the runtime bytecode from the chain and compares it byte for byte with the build
// in out/, ignoring only the slots the compiler leaves for constructor-set immutables. It also
// checks the wiring a reader has to trust: which reactive contract the guard obeys, which guard
// the reactive contract listens to, who owns the demo vaults.
//
//   forge build && node tools/verify-deployment.mjs
import { ethers } from "ethers";
import fs from "node:fs";

const d = JSON.parse(fs.readFileSync("deployments/testnet.json", "utf8"));
const rpc = (url) => new ethers.JsonRpcProvider(url, undefined, { staticNetwork: true, batchMaxCount: 1 });
const lasna = rpc(d.reactive.rpc), dest = rpc(d.destination.rpc);
const gov = d.vaults.bridged ? rpc(d.vaults.bridged.governanceRpc) : null;
let failed = 0;
const ok = (cond, text) => { console.log(`${cond ? "ok  " : "FAIL"} ${text}`); if (!cond) failed++; };

async function sameCode(provider, chain, address, artifact) {
  const a = JSON.parse(fs.readFileSync(`out/${artifact}`, "utf8"));
  let built = a.deployedBytecode.object.slice(2), onchain = (await provider.getCode(address)).slice(2);
  const holes = Object.values(a.deployedBytecode.immutableReferences || {}).flat();
  const blank = (hex) => { const b = hex.split(""); for (const { start, length } of holes) for (let i = start * 2; i < (start + length) * 2; i++) b[i] = "0"; return b.join(""); };
  ok(onchain.length > 0 && blank(built) === blank(onchain), `${artifact.split("/")[1].replace(".json", "")} at ${address} on ${chain}: ${onchain.length / 2} bytes match the build${holes.length ? ` (${holes.length} immutable slots ignored)` : ""}`);
}

await sameCode(lasna, "Lasna", d.reactive.ExitClauseReactive, "ExitClauseReactive.sol/ExitClauseReactive.json");
await sameCode(dest, "Base Sepolia", d.destination.ExitClauseGuard, "ExitClauseGuard.sol/ExitClauseGuard.json");
await sameCode(dest, "Base Sepolia", d.destination.MockUSD, "MockUSD.sol/MockUSD.json");
await sameCode(dest, "Base Sepolia", d.destination.DemoVaultImplA, "DemoVault.sol/DemoVault.json");
await sameCode(dest, "Base Sepolia", d.destination.DemoVaultImplB, "DemoVault.sol/DemoVaultB.json");
await sameCode(dest, "Base Sepolia", d.vaults.local.DemoGovernance, "DemoGovernance.sol/DemoGovernance.json");
if (gov) await sameCode(gov, "Ethereum Sepolia", d.vaults.bridged.DemoGovernance, "DemoGovernance.sol/DemoGovernance.json");

// Wiring.
const reactive = new ethers.Contract(d.reactive.ExitClauseReactive, ["function guard() view returns (address)", "function guardChainId() view returns (uint256)"], lasna);
ok((await reactive.guard()) === d.destination.ExitClauseGuard, "the reactive contract listens to this guard");
ok(Number(await reactive.guardChainId()) === d.destination.chainId, "…on the destination chain");
// The guard keeps the reactive contract it obeys and the callback proxy as immutables: read them
// out of the deployed code at the positions the compiler reports.
{
  const a = JSON.parse(fs.readFileSync("out/ExitClauseGuard.sol/ExitClauseGuard.json", "utf8"));
  const code = (await dest.getCode(d.destination.ExitClauseGuard)).slice(2).toLowerCase();
  const values = new Set(Object.values(a.deployedBytecode.immutableReferences).map((refs) => code.slice(refs[0].start * 2, (refs[0].start + refs[0].length) * 2)));
  const word = (addr) => addr.toLowerCase().slice(2).padStart(64, "0");
  ok(values.has(word(d.reactive.ExitClauseReactive)), "the guard accepts callbacks requested by this reactive contract only");
  ok(values.has(word(d.destination.callbackProxy)), "…delivered by Reactive Network's callback proxy for this chain");
}
const IMPL_SLOT = "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc";
for (const [name, v] of Object.entries(d.vaults)) {
  if (!v) continue;
  const impl = ethers.getAddress("0x" + (await dest.getStorage(v.DemoVault, IMPL_SLOT)).slice(26));
  ok([d.destination.DemoVaultImplA, d.destination.DemoVaultImplB].includes(impl), `${name} vault is a proxy for one of the two verified implementations`);
  const owner = await new ethers.Contract(v.DemoVault, ["function owner() view returns (address)"], dest).owner();
  ok(owner === v.owner, `${name} vault is owned by ${name === "local" ? "its timelock" : "the L2 alias of its timelock on Ethereum Sepolia"}`);
}
console.log(failed ? `\n${failed} check(s) failed` : "\nall checks passed");
process.exit(failed ? 1 : 0);
