# Exit Clause

**The warning is on Ethereum. Your money is on Base.** When an upgrade or a change of owner is queued against the vault you are in, on whichever chain its timelock lives, a reactive contract pulls your funds out about two seconds later. No bot, no server, no API key, nothing to keep running.

Reactive Omni Buildathon entry · track **Set It and Forget It** · built 3–5 December 2026, during the event.

| | |
|---|---|
| Reactive contract (Lasna, 5318007) | [`0xdA9a0C2CbD4B600E8EB0ADa73192Df92877d2Ff6`](https://lasna.reactscan.net/address/0xdA9a0C2CbD4B600E8EB0ADa73192Df92877d2Ff6) |
| Guard, the callback recipient (Base Sepolia, 84532) | [`0xdA9a0C2CbD4B600E8EB0ADa73192Df92877d2Ff6`](https://sepolia.basescan.org/address/0xdA9a0C2CbD4B600E8EB0ADa73192Df92877d2Ff6) |
| Live loops | [the table below](#proof-real-loops-on-chain), every hash clickable |
| Tests | `forge test`, 30 passing |

The two contracts share an address because each was the deployer's first transaction on its chain. They are different contracts on different chains.

## The problem

Most DeFi vaults can be changed by their admin: new code, a new owner, new parameters. A timelock is the standard protection. It forces the admin to announce a change and wait before executing it, so that depositors who disagree can leave first.

That protection only works for people who are watching the timelock. Almost nobody is. The announcement is an event in a contract most depositors have never opened, and the waiting period ends whether they saw it or not.

Exit Clause does the watching. You say once which kinds of change you are not willing to sit through, and your position is closed the moment one is queued.

## What it does

1. **Deposit and arm.** You deposit into any ERC-4626 vault through the guard and tick the changes that should pull you out: an upgrade queued, an owner or admin change queued, any call queued, the vault upgraded, the owner changed.
2. **Forget it.** The reactive contract on Reactive Network subscribes to that vault and to its timelock for you.
3. **Exit.** When the timelock emits `CallScheduled`, the reactive contract reads the queued call, works out which vault it targets and what kind of change it is, and calls the guard. The guard checks with the timelock that the operation is really pending and redeems your shares straight to your wallet.

You can withdraw by hand at any time. That path does not depend on Reactive Network at all.

### The case it is built around: governance on another chain

Protocols commonly keep their governance and timelock on Ethereum and administer their L2 deployments through the L2's bridge. The announcement is then an event on one chain and your money sits on another. No contract on either chain can connect the two by itself. A reactive contract can, and that is the reason this project needs Reactive Network.

Demo vault B lives on Base Sepolia and is owned by a TimelockController on **Ethereum Sepolia**, which administers it through Base's real `OptimismPortal`. When an upgrade is queued on Ethereum, the reactive contract unwraps the `depositTransaction` call, finds the vault and the nested `upgradeToAndCall`, and the position on Base is closed about two seconds later. For comparison, the bridge needed almost six minutes to deliver the executed upgrade from Ethereum to Base in the run recorded below.

## Proof: real loops on chain

Every row is one complete loop on the live testnets: an admin transaction on the origin chain, the reactive transaction on Lasna that decided to act, and the callback on Base Sepolia that moved the funds.

<!-- loops:start -->
| # | Admin event | Timelock on | Origin tx | Reactive tx (Lasna) | Callback tx (Base Sepolia) | Result | Origin block → callback block |
|---|---|---|---|---|---|---|---|
| 1 | Upgrade queued | Base Sepolia | [`0x76e865de…`](https://sepolia.basescan.org/tx/0x76e865de841401dfbc6dbcaf9ec3de807378fc11368d0312a4c75b97e7f193b2) | [`0xa972dd45…`](https://lasna.reactscan.net/tx/0xa972dd456e6209f15c0bf95b1bb7eac87d53a1af68a961a4b9e139ba9e6b49df) | [`0xd14e9bd6…`](https://sepolia.basescan.org/tx/0xd14e9bd64d66354e2899f4849a84e3f08bab3971f83336ebf5a4a98f693087d7) | exited, 100 mUSD returned | 1.6 s |
| 2 | Owner change queued | Base Sepolia | [`0xed576e2c…`](https://sepolia.basescan.org/tx/0xed576e2c4fef0e3331c65e1bd4e5d54e99977683c2f3169028e7fbdd320db158) | [`0xda79a822…`](https://lasna.reactscan.net/tx/0xda79a82250571c4c61151eee8c1510fe5b9c87ebf704ea6da64df7801c1dc6eb) | [`0x49ca4c4c…`](https://sepolia.basescan.org/tx/0x49ca4c4cdbf1f8dfbca257f6fb303e70c78f5b887002bb0406f05f142f4de617) | exited, 100 mUSD returned | 2.0 s |
| 3 | Upgrade queued, then cancelled | Base Sepolia | [`0xba0b441c…`](https://sepolia.basescan.org/tx/0xba0b441c4404f0810d72550acdb9d42e55c6f5c289d8103d1b9fa7641ed57d54) | [`0x05d8b0c8…`](https://lasna.reactscan.net/tx/0x05d8b0c8245d1a8cff2c7c894cb9ce8e87319ea862457502c8e4041bb470c7f1) | [`0xa6a653cc…`](https://sepolia.basescan.org/tx/0xa6a653cc84d7cd52709be678366a5a2a3cfe2769ebd25ab29df4a3b550604eea) | refused by the guard (operation no longer pending), funds stay | 1.8 s |
| 4 | Parameter change queued | Base Sepolia | [`0xfa7e9a69…`](https://sepolia.basescan.org/tx/0xfa7e9a69c6d19b70cf770bfec351fddaa1042a537f05e6f043baaba92647373c) | [`0x23e7beb0…`](https://lasna.reactscan.net/tx/0x23e7beb00c2a2425b7dd6a477313654c5539bbee683128774a0c5e8d515bfc66) | [`0x59ad39cf…`](https://sepolia.basescan.org/tx/0x59ad39cf0bc827a102aafd4463fd6eec07c365a598a783bc5e165314df4ebc9f) | exited, 100 mUSD returned | 1.4 s |
| 5 | Upgrade executed | Base Sepolia | [`0x9d10e75f…`](https://sepolia.basescan.org/tx/0x9d10e75f3b9dad73a2c131925fd2a529e6cffc03422821f161f1393678e769e8) | [`0x529f66b9…`](https://lasna.reactscan.net/tx/0x529f66b908072fcc0949fa05a948c2300b21714ffdd15918a189a79865202f94) | [`0xd98dd22f…`](https://sepolia.basescan.org/tx/0xd98dd22fa0f126eb0a1986b5ea332f49347831d28236806297ba530990e16c4a) | exited, 100 mUSD returned | 2.6 s |
| 6 | Upgrade queued | Ethereum Sepolia | [`0xfd6e5327…`](https://sepolia.etherscan.io/tx/0xfd6e53271e5352c8b4fbd6264aeeb712ea4dddfec05e194fad20882616f35d1d) | [`0x40015ff4…`](https://lasna.reactscan.net/tx/0x40015ff4f640e8ee25e9c7d90f2d0a43aada9552aff9b0831f3275becb148d0e) | [`0xdfd7a2c4…`](https://sepolia.basescan.org/tx/0xdfd7a2c4dcf9a90d82defe62877cf267bae32c079fbee32fd212b49906866c2f) | exited, 100 mUSD returned | 2.4 s |
| 7 | Owner change queued | Ethereum Sepolia | [`0xc19ea8c9…`](https://sepolia.etherscan.io/tx/0xc19ea8c9f0249a691ab162d0f2defe497a50ed8f1c87ba3292a12f6d60f58275) | [`0x44f48fdf…`](https://lasna.reactscan.net/tx/0x44f48fdf1b604af3b327e447d0b46993bf46e73b763d831e148419c0840cce5a) | [`0x1e55f12b…`](https://sepolia.basescan.org/tx/0x1e55f12b2bac4af3cecbec0a19e3cc3bd3c8eb5133d8330301f02cfba8c34120) | exited, 100 mUSD returned | 2.2 s |
| 8 | Upgrade queued | Base Sepolia | [`0xa2d5052a…`](https://sepolia.basescan.org/tx/0xa2d5052aa3d2873506206146fd5ca45a4ba0b859cab7886791d2c28acc191990) | [`0xc45ae7a2…`](https://lasna.reactscan.net/tx/0xc45ae7a25ba4feba2d7a05e0f6587070d8b3391a74033a142fbd9431b4e0001f) | [`0xd8e6d0c4…`](https://sepolia.basescan.org/tx/0xd8e6d0c4fa84a729c76791e0e058a0124cf49e251e258967bc6bdc3cf4fe7a7f) | exited, 100 mUSD returned | 1.6 s |
| 9 | Upgrade queued | Base Sepolia | [`0x4172f912…`](https://sepolia.basescan.org/tx/0x4172f9126eb9e7a6be081b77f959df4eb8651007cf1692bab4d0f89b34948eaf) | [`0x8ba99c49…`](https://lasna.reactscan.net/tx/0x8ba99c4968158e826e8e409b98ba8a21ab07031333acbf8c0badae54ad8c715b) | [`0x80293f3c…`](https://sepolia.basescan.org/tx/0x80293f3cceab54c62697e8937292f842e56d67a46b264b95dbf49e536b1bd575) | exited, 100 mUSD returned | 2.0 s |
| 10 | Owner change queued | Base Sepolia | [`0x80cd9e1f…`](https://sepolia.basescan.org/tx/0x80cd9e1fdf076899fae82feec14973a2bf7a8c939c6422244014203ccc68250d) | [`0x63d2024b…`](https://lasna.reactscan.net/tx/0x63d2024bdbca3468933f9785dc578fbdf79ac19e23b8f61842e4255dccf431cd) | [`0xfd79eb11…`](https://sepolia.basescan.org/tx/0xfd79eb11f74d82017b9734ed912010f28949651a40511f3870bd1988c0da3973) | exited, 100 mUSD returned | 1.8 s |
| 11 | Parameter change queued | Base Sepolia | [`0x860455c9…`](https://sepolia.basescan.org/tx/0x860455c90ba0f40a49026475f81d3145ece06b046681153889d56792f2c20a39) | [`0x1c3f9e53…`](https://lasna.reactscan.net/tx/0x1c3f9e53a08fd81dce0f6378e3b7ac8bebeee2927f2598a4b3a6691694bb6557) | [`0x61956a31…`](https://sepolia.basescan.org/tx/0x61956a31b683ba52ee442039de3bae8e78c91556202ec86675e93e043aa9162e) | exited, 100 mUSD returned | 1.8 s |
| 12 | Upgrade queued, then cancelled | Base Sepolia | [`0xc072b9e4…`](https://sepolia.basescan.org/tx/0xc072b9e4a512eb356a901d792651cc75a43c8cb82a731992e7e015696867cd34) | [`0x32e0289e…`](https://lasna.reactscan.net/tx/0x32e0289e4359bb5d6d23bb2417a786ec0e22ac4bc5c65638da2e4562540d0728) | [`0xd7d02879…`](https://sepolia.basescan.org/tx/0xd7d028790bc0d96450929eff50fac2d60b09b5fc9df5940f9d8ec6f9121f60f7) | refused by the guard (operation no longer pending), funds stay | 1.6 s |
| 13 | Upgrade queued | Ethereum Sepolia | [`0x4e6e4af8…`](https://sepolia.etherscan.io/tx/0x4e6e4af838e210198af1c331911e89dc0ef6126e279e94066e24a59675ad7b38) | [`0xd30d5ec0…`](https://lasna.reactscan.net/tx/0xd30d5ec0cf6e9d62ea77df87b27157af88d0f68203e0f9f6bf868d7de328f119) | [`0x0bb17a31…`](https://sepolia.basescan.org/tx/0x0bb17a3171ec4bff7b99a94a533fef030bfab94104d5463fff937190c0f84b53) | exited, 100 mUSD returned | 1.4 s |
| 14 | Parameter change queued | Ethereum Sepolia | [`0xaa87762d…`](https://sepolia.etherscan.io/tx/0xaa87762d4bc061de73825df0cd4972b6a87ce748d85c6dfd2eba22ad14267f57) | [`0x049549b1…`](https://lasna.reactscan.net/tx/0x049549b1eacdd4fb15899537347b2ab457ea5b68d7e259a3d7fac3f04b7f23e8) | [`0x644326b8…`](https://sepolia.basescan.org/tx/0x644326b8a58fe912bfa0c055f7bd7b56e4b5cd042c4c1d52b6e27bb11b8171b0) | exited, 100 mUSD returned | 2.0 s |
| 15 | Upgrade queued | Base Sepolia | [`0xcdb4bf76…`](https://sepolia.basescan.org/tx/0xcdb4bf763bf5ab7dc7042c2ec430fe00e844af7196f67d92031440172f8e8536) | [`0xd6c390fb…`](https://lasna.reactscan.net/tx/0xd6c390fb0fb6d9f9613246fd40c8cedd7bee10af78ba092ae222f87cfc677fba) | [`0xa4741cb8…`](https://sepolia.basescan.org/tx/0xa4741cb8ad64792880020fd61ae9c2d4d1b9c19b6429f1ca181b6d03df113976) | exited, 100 mUSD returned | 1.2 s |
| 16 | Upgrade queued | Base Sepolia | [`0x8c01aec6…`](https://sepolia.basescan.org/tx/0x8c01aec636b494f88503bb4c858382699964cfd026c92c15ed91771cd795b469) | [`0x79a0a74d…`](https://lasna.reactscan.net/tx/0x79a0a74de3addd56f5da081fa70d6f8da0281872621dacd6c85c47b1252fdeac) | [`0x99b46af0…`](https://sepolia.basescan.org/tx/0x99b46af0531ed80080f713765886c118652435672078585544846700cb9a44cb) | exited, 100 mUSD returned | 1.6 s |
| 17 | Upgrade executed | Ethereum Sepolia | [`0xb907e0f8…`](https://sepolia.etherscan.io/tx/0xb907e0f80e7c5ea46963b4805f337d060713de3b9ea4319026ffe40a48476f29) → arrives on Base in [`0xbd79e607…`](https://sepolia.basescan.org/tx/0xbd79e6078acbb5d7bac25ee0e61fb6bc42de8ed8c88ab511998e1d5d24d16855) | [`0xf0bc9292…`](https://lasna.reactscan.net/tx/0xf0bc92929987865ec0bd46beddeb9bf84568cd591a6ab58cee4ee1b4c0df50c2) | [`0xe30aebc0…`](https://sepolia.basescan.org/tx/0xe30aebc0c3c19d86ce97f0142a0692bf13fb8920bcc041ecff575c90415e99a4) | exited, 100 mUSD returned | 1.4 s after the vault's `Upgraded` event (the bridge took about 6 min to deliver the call) |
<!-- loops:end -->

Two rows deserve a second look:

- **"Upgrade queued, then cancelled"**: the timelock emits `CallScheduled` and cancels in the same transaction. The reactive contract still asks for an exit, because it has seen the event. The guard asks the timelock, finds nothing pending, and refuses. The funds stay in the vault. The callback is not trusted; it is checked.
- **"Upgrade executed"**: a position armed only for the after-the-fact trigger stays put while the upgrade is queued and leaves when the vault emits `Upgraded`. In the Ethereum-governed run the upgrade is executed on Ethereum, travels through the OptimismPortal, lands on Base as a deposit transaction, and the exit follows the vault's event.

### One event, many depositors

A vault has more than one depositor, and a single callback cannot close them all within its gas limit. The reactive contract sends five positions per callback and uses the guard's `Exited` events as the signal to send the next five.

<!-- batch:start -->
One upgrade queued in [`0xcfdc79f4…`](https://sepolia.basescan.org/tx/0xcfdc79f4ca0fd5d490e1be0beb6b58eb536e9729c4750f51fb7771b37e145123) with 7 positions armed:

| Batch | Reactive tx (Lasna) | Callback tx (Base Sepolia) | Positions closed | After the origin block |
|---|---|---|---|---|
| 1 | [`0x20b61a16…`](https://lasna.reactscan.net/tx/0x20b61a16ca825ba2b6ccd7d4abab919ced8d14af3a3503a4aec27221a8086e7d) | [`0xb253525d…`](https://sepolia.basescan.org/tx/0xb253525daffab5a694155e413ec989538463340c9f107147ed1a33a007542538) | #19, #20, #21, #22, #23 | 1.2 s |
| 2 | [`0x56ebb470…`](https://lasna.reactscan.net/tx/0x56ebb47029a0fbff900165dd4aaa7994b803debecf848e205c05c5c6439bfb9d) | [`0x3e692380…`](https://sepolia.basescan.org/tx/0x3e6923807e4d38ad323ce921a63bf44285ec8bb510ef6c386ad9b1da5130913f) | #24, #25 | 3.4 s |
<!-- batch:end -->

The full record of every run (arm transaction, mirror transaction on Lasna, closing transaction on Lasna, block numbers and timestamps) is in [`evidence/loops.json`](evidence/loops.json) and [`evidence/batch.json`](evidence/batch.json).

### How long a loop takes

<!-- latency:start -->
| Path | Loops | Fastest | Median | Slowest |
|---|---|---|---|---|
| Timelock on Base Sepolia → exit on Base Sepolia | 12 | 1.2 s | 1.7 s | 2.6 s |
| Timelock on Ethereum Sepolia → exit on Base Sepolia (queued) | 4 | 1.4 s | 2.1 s | 2.4 s |
<!-- latency:end -->

How this is measured: the timestamp of the block containing the callback, minus the timestamp of the block containing the admin transaction. Base Sepolia reports block times in milliseconds (`timestampMs`, 200 ms blocks), so same-chain figures have 200 ms resolution. Ethereum reports whole seconds, so cross-chain figures are accurate to about a second. Nothing is estimated from wall-clock time. `tools/run-loops.mjs` produces these numbers and anyone can re-run it.

The demo timelocks wait 60 seconds. Real ones wait hours or days. Either way the exit lands in the first seconds of the window.

## Verify it in two minutes

No wallet needed, only [Foundry](https://getfoundry.sh).

```bash
GUARD=0xdA9a0C2CbD4B600E8EB0ADa73192Df92877d2Ff6
REACTIVE=0xdA9a0C2CbD4B600E8EB0ADa73192Df92877d2Ff6

# 1. The guard only accepts callbacks relayed for this reactive contract.
cast call $GUARD "positionCount()(uint256)" --rpc-url https://sepolia.base.org

# 2. The reactive contract is bound to that guard.
cast call $REACTIVE "guard()(address)" --rpc-url https://lasna-rpc.rnk.dev/

# 3. Position 1 was closed (status 2 = Exited) by the callback in row 1 of the table.
cast call $GUARD "positions(uint256)(address,uint64,uint8,uint8,address,address,uint256)" 1 --rpc-url https://sepolia.base.org

# 4. Open any callback transaction from the table: it is sent by Reactive Network's callback
#    proxy 0x476F44b11F5C942c58f4c8E3d0300E5710743585, and the guard's Exited event carries
#    the hash of the origin transaction that caused it.
```

Source code is verified on Sourcify (exact match) for the [reactive contract](https://repo.sourcify.dev/5318007/0xdA9a0C2CbD4B600E8EB0ADa73192Df92877d2Ff6), the [guard](https://repo.sourcify.dev/84532/0xdA9a0C2CbD4B600E8EB0ADa73192Df92877d2Ff6) and all demo contracts.

## Try it

Open [`docs/index.html`](docs/index.html) (served with GitHub Pages, or `npx serve docs`). Connect a wallet holding a little Base Sepolia ETH, deposit demo dollars, then press one of the admin buttons and watch your position close. The page shows each step of the loop with links as it happens. Without a wallet the page still shows the recorded runs.

The demo vaults are deliberately open: anyone can queue a fixed set of harmless actions through `DemoGovernance`, so anyone can play the admin. The timelocks are unmodified OpenZeppelin `TimelockController`s and the vaults are ordinary UUPS ERC-4626 vaults.

## How it works

```mermaid
sequenceDiagram
    participant U as Depositor
    participant G as ExitClauseGuard (Base Sepolia)
    participant T as Timelock (Base or Ethereum)
    participant R as ExitClauseReactive (Reactive Network)
    U->>G: arm(vault, amount, timelock, policy)
    G-->>R: Armed event
    R->>R: mirror the position, subscribe to vault + timelock
    T-->>R: CallScheduled(target, calldata)
    R->>R: which vault? what kind of change? whose policy matches?
    R->>G: callback exit(ids, reason, operationId, originTx)
    G->>T: isOperationPending(operationId)? (same-chain timelocks)
    G->>U: redeemed assets
    G-->>R: Exited event
    R->>R: close the watch, unsubscribe if nobody is left
```

### What the reactive contract does

`ExitClauseReactive` is where the product lives. It is not a relay.

- **Keeps a mirror of every position**, built only from the guard's own events (`Armed`, `Exited`, `Disarmed`, `ExitFailed`, `ExitSkipped`). There is no off-chain indexer.
- **Manages its own subscriptions.** The first depositor in a vault makes it subscribe to that vault and its timelock, on whichever chain each lives. When the last one leaves, it unsubscribes. It pays for nothing it is not using.
- **Decodes and classifies queued calls.** From the raw `CallScheduled` data it recognises three shapes: a call made on the vault itself (UUPS, Ownable, AccessControl), an upgrade routed through a `ProxyAdmin` (transparent proxies), and a call wrapped in an OP Stack `depositTransaction` (L1 governance of an L2 vault). Calls to anything else the timelock controls are ignored.
- **Applies each depositor's policy.** One event can close some positions in a vault and leave others alone.
- **Batches.** Exits go out five positions per callback, and the guard's answer drives the next batch, so one event can empty a vault with many depositors without hitting gas limits.
- **Recovers.** If a callback is lost, anyone can call `retry(id)` after two minutes. If the guard refuses or the vault reverts, the watch re-opens so a later event can try again.
- **Never reverts on an unexpected log**, because a reverted reaction is still billed.

### What the guard guarantees

`ExitClauseGuard` holds the vault shares. It has no admin and is not upgradeable.

1. Shares and redeemed assets only ever go to the position's owner. A fuzz test checks this.
2. The owner can withdraw or disarm at any time, with or without Reactive Network.
3. A callback must come through Reactive Network's callback proxy **and** from this project's reactive contract.
4. A callback can only close a position for a reason its owner opted into.
5. For queued reasons with a timelock on the same chain, the guard asks the timelock whether the operation is still pending before it acts.
6. If the vault refuses the redemption, the position stays open and the owner keeps every option.
7. Each position prepays for its own callback (`ARM_FEE`), so the service does not run dry as it grows.

## Run it yourself

```bash
npm install          # OpenZeppelin contracts, ethers for the scripts
forge test           # 30 tests: unit, a fuzz test, and full event → react → callback loops
```

Deploy your own copy (needs lREACT on Lasna and test ETH on Base Sepolia and Ethereum Sepolia):

```bash
DEPLOYER_KEY=0x... ./script/deploy.sh                          # writes deployments/testnet.json
DEPLOYER_KEY=0x... node tools/run-loops.mjs local:queueUpgrade bridged:queueUpgrade
node tools/report.mjs                                          # rebuilds the tables above
```

### Deployed contracts

| Contract | Chain | Address |
|---|---|---|
| `ExitClauseReactive` | Lasna | `0xdA9a0C2CbD4B600E8EB0ADa73192Df92877d2Ff6` |
| `ExitClauseGuard` | Base Sepolia | `0xdA9a0C2CbD4B600E8EB0ADa73192Df92877d2Ff6` |
| Callback proxy (Reactive Network's) | Base Sepolia | `0x476F44b11F5C942c58f4c8E3d0300E5710743585` |
| `MockUSD` | Base Sepolia | `0xc376f9D300e7D0BC258CE6E33d4F72557b8778F2` |
| Vault A (proxy) | Base Sepolia | `0x6a845d9FDCA5C1e104DC93d73D79edCD12d48231` |
| Vault A timelock | Base Sepolia | `0x83C5f1CdF5B14838C8311FfB0B6148F4c1D698A0` |
| Vault A admin console (`DemoGovernance`) | Base Sepolia | `0xC4A0a159e39f4D00D6C4c2CCa674Ac31f96a8e70` |
| Vault B (proxy) | Base Sepolia | `0x2CE1A72D7E3271bC920CEdA8bfB3871c94A8Bffb` |
| Vault B timelock | Ethereum Sepolia | `0xfF1BFd8312B108EB50fC4535232e0d3B229978e1` |
| Vault B admin console (`DemoGovernance`) | Ethereum Sepolia | `0x077903ccFBB4d4fa6AEe7F21F918C141f9ceb178` |
| OptimismPortal (Base's) | Ethereum Sepolia | `0x49f53e41452C74589E85cA1677426Ba426459e85` |

### Repository layout

```
src/ExitClauseReactive.sol   reactive contract (Reactive Network)
src/ExitClauseGuard.sol      callback recipient that holds the shares (destination chain)
src/ExitReasons.sol          the trigger and policy bits both contracts share
src/demo/                    demo token, UUPS ERC-4626 vault, open admin console over a real timelock
test/                        30 Foundry tests; test/Base.t.sol plays Reactive Network end to end
script/deploy.sh             one-command deployment, one forge/cast call per step
tools/run-loops.mjs          runs live loops and records every hash and timestamp
tools/run-batch.mjs          one event, many positions: records the batched exits
tools/report.mjs             builds the README tables from the evidence
evidence/loops.json          the raw record of every live run
docs/                        the demo page
```

## Limits, stated plainly

- **Testnet only.** The contracts have not been audited. Do not use them with real funds.
- **Cross-chain calls are decoded for one route.** The reactive contract unwraps OP Stack `OptimismPortal.depositTransaction`. Governance that goes through `L1CrossDomainMessenger.sendMessage`, or through another bridge, needs its own small decoder and is not included yet.
- **It understands OpenZeppelin `TimelockController`.** Compound-style timelocks and Governor contracts that queue elsewhere emit different events and are not decoded yet. Adding one is a new topic and a decoder in the reactive contract.
- **It needs a warning to act on.** A vault whose admin is a plain multisig with no timelock gives none. The after-the-fact triggers (`Upgraded`, `OwnershipTransferred`) still fire, but by then the new code is already live and may refuse the redemption. They are a backstop, not protection.
- **Cross-chain timelocks cannot be re-checked by the guard.** When the timelock is on another chain, the guard cannot ask it whether the operation is still pending, so it relies on the reactive contract's reading of the event. The worst case is an unnecessary exit to the owner's own wallet, never a loss.
- **An exit is a redemption.** If the vault has no liquidity or charges an exit fee, the depositor bears that. If the redemption reverts, the position stays open and is retried on the next event.
- **Callbacks are not retried by the network.** A lost callback needs someone to call `retry(id)`, which is permissionless.
- **Running costs.** Each loop cost about 0.07 lREACT on Lasna in these runs (three reactive transactions: mirror the position, act on the admin event, close the watch), paid from the reactive contract's balance, which whoever operates it must keep funded. Callbacks on Base are prepaid by depositors through `ARM_FEE`.
- **The share-holding design means deposits go through the guard.** Shares already held elsewhere can be moved in with `armShares`.

## Related work in this buildathon

[Notice Period](https://github.com/bongbongcrypto/notice-period), another entry in this track, also leaves a vault when a change is scheduled. It watches curator changes on Morpho Vault V2, on the vault's own chain, and goes deep on that protocol. Exit Clause was built independently and covers different ground: OpenZeppelin timelocks, proxy upgrades and ownership changes on any ERC-4626 vault, timelocks that live on a different chain from the vault, and many depositors closed by one event in batches.

## Licence

MIT. `lib/reactive-lib` and `lib/forge-std` are vendored copies of their upstream repositories under their own licences. `docs/ethers.umd.min.js` is ethers v6 (MIT).
