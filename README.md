# Exit Clause

**The warning is on Ethereum. Your money is on Base.** When an upgrade, a change of owner, or a cut to the notice period itself is queued against the vault you are in, on whichever chain its timelock lives, a reactive contract gets you out about two seconds later. No bot, no server, no API key, nothing to keep running.

Reactive Omni Buildathon entry · track **Set It and Forget It** · built 3–5 December 2026, during the event.

[![ci](https://github.com/beingfaisalmalik/exit-clause/actions/workflows/ci.yml/badge.svg)](https://github.com/beingfaisalmalik/exit-clause/actions/workflows/ci.yml) builds, runs the tests, compares the deployed bytecode with the build, and replays the two mainnet transactions on a fork.

| | |
|---|---|
| Reactive contract (Lasna, 5318007) | [`0x6a845d9FDCA5C1e104DC93d73D79edCD12d48231`](https://lasna.reactscan.net/address/0x6a845d9FDCA5C1e104DC93d73D79edCD12d48231) |
| Guard, the callback recipient (Base Sepolia, 84532) | [`0xf2D88B13a61D4b31F352a9bcc2F211A4AbFd2A5b`](https://sepolia.basescan.org/address/0xf2D88B13a61D4b31F352a9bcc2F211A4AbFd2A5b) |
| Live loops | [the table below](#proof-real-loops-on-chain): every row is origin tx → reactive tx → callback tx |
| Real data | [3,884 queued calls from a month of Ethereum mainnet](#what-a-month-of-ethereum-looks-like), 16 of them [replayed through the contract](#tested-against-mainnet), 2 replayed on a fork against the real vaults |
| Demo video | [`docs/video/exit-clause-demo.mp4`](docs/video/exit-clause-demo.mp4), 2 min 34 s; [how it was made](docs/video/README.md) |
| Tests | `forge test`: 66 tests, including fuzzing and the 900,000-gas ceiling of a reactive transaction |
| Is the deployment this code? | `node tools/verify-deployment.mjs` compares on-chain bytecode with the build; Sourcify shows an exact match for all seven contracts |

## The problem

Most DeFi vaults can be changed by their admin: new code, a new owner, new parameters. A timelock is the standard protection. It forces the admin to announce a change and wait before executing it, so that depositors who disagree can leave first.

That protection only works for people who are watching the timelock. Almost nobody is. The announcement is an event in a contract most depositors have never opened, often on a different chain from their deposit, and the waiting period ends whether they saw it or not.

Exit Clause does the watching. You say once which kinds of change you are not willing to sit through, and your position is closed the moment one is queued.

## What a month of Ethereum looks like

Before deciding what the contract should understand, I read every `CallScheduled` event emitted by an OpenZeppelin `TimelockController` on Ethereum mainnet in the 30 days to 4 December 2026 ([`tools/scan-timelocks.mjs`](tools/scan-timelocks.mjs), public RPC, no key; raw result in [`research/mainnet-timelocks.json`](research/mainnet-timelocks.json), notes in [`research/README.md`](research/README.md)).

| | |
|---|---|
| Queued calls | **3,884**, from 248 timelocks |
| Upgrades queued | 177 (124 called on the contract itself, 53 through a `ProxyAdmin`) |
| Owner, admin or role changes queued | 219 |
| Calls a timelock queued **on itself** (its delay, its proposers) | 113, of which 30 change the delay |
| Calls sent to another chain through a bridge | 36: Arbitrum inbox 23, Polygon FxRoot 7, OP Stack messenger 5, OP Stack portal 1 |
| Upgrades or owner changes of **ERC-4626 vaults** | **45**, on 38 vaults, from 8 timelocks |
| USDC in those vaults today | **$61.9 million** across 29 vaults |
| Notice those vault depositors got | 12 hours (5 events), 24 hours (31), 48 hours (8), 72 hours (1) |

Three things in that table shaped the contract:

- **Bridges.** The first version only understood the OP Stack portal, which turned out to be the rarest route of the four. It now reads all of them.
- **Timelocks changing themselves.** A timelock that shortens its own delay is removing the protection you were relying on. It is its own trigger now.
- **Other timelock families.** In the last 70,000 blocks of the scan there were 827 `CallScheduled` events from 111 timelocks and 121 `QueueTransaction` events from 8 Compound-style timelocks. Those are understood too.

A fourth finding is a limit, and it is the first one listed under [Limits](#limits-stated-plainly): most of those real vaults do not pay out in a single transaction.

## What it does

1. **Deposit and arm.** You deposit into any ERC-4626 vault through the guard and tick the changes that should pull you out: an upgrade queued, an owner or admin change queued, the timelock changing its own rules, any call queued, the vault upgraded, the owner changed.
2. **Forget it.** The reactive contract on Reactive Network subscribes to that vault and to its timelock for you.
3. **Exit.** When the timelock announces a call, the reactive contract reads it, follows it through any ProxyAdmin or bridge to the contract it finally reaches, decides what kind of change it is, and calls the guard. The guard checks with the timelock that the operation is really pending and redeems your shares straight to your wallet.

You can withdraw by hand at any time. That path does not depend on Reactive Network at all.

### The case it is built around: governance on another chain

Protocols commonly keep their governance and timelock on Ethereum and administer their L2 deployments through the L2's bridge. The announcement is then an event on one chain and your money sits on another. No contract on either chain can connect the two by itself. A reactive contract can, and that is the reason this project needs Reactive Network.

Demo vault B lives on Base Sepolia and is owned by a TimelockController on **Ethereum Sepolia**, which administers it through Base's real `OptimismPortal`. When an upgrade is queued on Ethereum, the reactive contract unwraps the bridge call, finds the vault and the nested `upgradeToAndCall`, and the position on Base is closed about two seconds later. The bridge itself needs several minutes to carry a call from Ethereum to Base.

## Proof: real loops on chain

Every row is one complete loop on the live testnets: an admin transaction on the origin chain, the reactive transaction on Lasna that decided to act, and the callback on Base Sepolia that moved the funds.

<!-- loops:start -->
| # | Admin event | Timelock on | Origin tx | Reactive tx (Lasna) | Callback tx (Base Sepolia) | Result | Origin block → callback block |
|---|---|---|---|---|---|---|---|
| 1 | Upgrade queued | Base Sepolia | [`0xf9ed0a82…`](https://sepolia.basescan.org/tx/0xf9ed0a82e193b342923cc550f031b45ee1f4ea6cfb2fef275dc82cd7f5f76d06) | [`0x94bc0aca…`](https://lasna.reactscan.net/tx/0x94bc0acaf4cfcdd995eb8cc34d1bafac0c7a66f90cca6ed4b7a18b82c7cd6a67) | [`0x824ca54c…`](https://sepolia.basescan.org/tx/0x824ca54c0c37ce11841ac5e79e7588460f4e85c41ed6924017be6e5323d89e75) | exited, 100 mUSD returned | 2.0 s |
| 2 | Owner change queued | Base Sepolia | [`0x2a3bc472…`](https://sepolia.basescan.org/tx/0x2a3bc472cde3d78d5e4b61bee0618fc27dad9a7112acb04794b3402ed3ab10fa) | [`0xdb7127a9…`](https://lasna.reactscan.net/tx/0xdb7127a9ae45323389325a1721abb080b09228fafe8df6f7e7ac98ed8bb3364c) | [`0x71d7b681…`](https://sepolia.basescan.org/tx/0x71d7b681f0d90975e03cf9b0b8fe7098c1ecf84dae30d76be79bfc56a26f6610) | exited, 100 mUSD returned | 1.8 s |
| 3 | Parameter change queued | Base Sepolia | [`0x72a983f6…`](https://sepolia.basescan.org/tx/0x72a983f6d2f9f858c546d4a7eea4ecab6d24571ae2ddf6b099076f12fe0b254a) | [`0xb5f80ddd…`](https://lasna.reactscan.net/tx/0xb5f80ddd5ba45a9d89466c4ed5a54fcc510319c889394e93dd423e03a7815aec) | [`0x8dfa1a8d…`](https://sepolia.basescan.org/tx/0x8dfa1a8daa14996f0b750651974874f441e90318aa67665ded5ff3bf50e3c36d) | exited, 100 mUSD returned | 1.6 s |
| 4 | Timelock queued a cut of its own delay | Base Sepolia | [`0x1c60b015…`](https://sepolia.basescan.org/tx/0x1c60b015a94f9c77c057d7cdda758136c3a15bd262287bf1a9fcac50d25d36cd) | [`0x2fb26508…`](https://lasna.reactscan.net/tx/0x2fb26508066b509ca6107354e14874aafab7352ffdff7c2f617c64af34b70a13) | [`0x5b5897ad…`](https://sepolia.basescan.org/tx/0x5b5897ad3389876880b9e96257fcf24e6521a849cce910c7cc2ca46227aee29c) | exited, 100 mUSD returned | 2.2 s |
| 5 | Upgrade queued, then cancelled | Base Sepolia | [`0xfcccd70b…`](https://sepolia.basescan.org/tx/0xfcccd70bc8d257daf28833b69f8b9f3e6b7e17d7b4a8bd2fe73bed90559b89d7) | [`0xa49f1dff…`](https://lasna.reactscan.net/tx/0xa49f1dff128e7ddc9aafcac250258f1e78ae9089c620e141bacefa30ea71edad) | [`0xd3a96650…`](https://sepolia.basescan.org/tx/0xd3a96650092942f1b18c5d99e7e5c9caeb036c3e905e7c34a6d4425be3cd48d7) | refused by the guard (operation no longer pending), funds stay | 1.0 s |
| 6 | Upgrade queued | Ethereum Sepolia | [`0x597689b6…`](https://sepolia.etherscan.io/tx/0x597689b64dd3cfef1d245a15e791ce3cdc4ed68f21ae35049c7526763df8f3aa) | [`0x24582402…`](https://lasna.reactscan.net/tx/0x2458240200084da37cb9b4e21f5d74c31b9b05d108c6f35b17a4b461f06fefd5) | [`0x1008e109…`](https://sepolia.basescan.org/tx/0x1008e109ccbf330b55dd1b7d4acdf142aee663a39f078a848f231647442b9385) | exited, 100 mUSD returned | 1.8 s |
| 7 | Timelock queued a cut of its own delay | Ethereum Sepolia | [`0xe91d5fc8…`](https://sepolia.etherscan.io/tx/0xe91d5fc8ab26958d54f3b6b945b83bfa006eab757dc9945ade078b7c357994d2) | [`0x1022c71d…`](https://lasna.reactscan.net/tx/0x1022c71dbfff566d878c02ec9b0a299d50811d6614478f2f14fa5ddbbe4280ae) | [`0x9444d8de…`](https://sepolia.basescan.org/tx/0x9444d8dec3bfc4bc127e6579141ed50eab57365a4210a645e8213995f56642dc) | exited, 100 mUSD returned | 2.6 s |
| 8 | Owner change queued | Ethereum Sepolia | [`0xf768bc1c…`](https://sepolia.etherscan.io/tx/0xf768bc1cce485601861c55d498a3e4bba3cffe0e9353da11eaf5ab956d975c1e) | [`0xaa3c6ada…`](https://lasna.reactscan.net/tx/0xaa3c6ada4e79cb08bde67f4478b4cd1fa6b36749add5a8197ca78b4e5d3c7d3f) | [`0xbd5a4837…`](https://sepolia.basescan.org/tx/0xbd5a4837a7cd04b6adb3d9c05c21508a4d3742a4511f7eff14cfb9d215e321e7) | exited, 100 mUSD returned | 2.2 s |
| 9 | Upgrade executed | Base Sepolia | [`0x04f41bbd…`](https://sepolia.basescan.org/tx/0x04f41bbd3f8ebd696a1ba1a8744f5a89b0ddeaef72ee921c0779d35914e1fa43) | [`0xb98ec842…`](https://lasna.reactscan.net/tx/0xb98ec8426a6404cd3bb8a8665b8588b7eff62c34963a2dcef3fec26468a22b1a) | [`0xd869522c…`](https://sepolia.basescan.org/tx/0xd869522c2e9c95b67b098a358c71a44365b213f18de1ecc048325cf153ca653e) | exited, 100 mUSD returned | 2.4 s |
| 10 | Upgrade queued | Base Sepolia | [`0x8e3a63b6…`](https://sepolia.basescan.org/tx/0x8e3a63b62c325394d36271720ce73c5e32513ccfee8abe0bda664b626c0a3dff) | [`0xf48df145…`](https://lasna.reactscan.net/tx/0xf48df1459bd6b4499298ee284cf4bfe9f2c5e63518e6dd307b9eeed6fd7a450b) | [`0x6b433c84…`](https://sepolia.basescan.org/tx/0x6b433c8419202148df159290f5f4613b3614d89b0d880bcae0066f569e6242bf) | exited, 100 mUSD returned | 1.0 s |
| 11 | Parameter change queued | Ethereum Sepolia | [`0xa926813a…`](https://sepolia.etherscan.io/tx/0xa926813a04067c073a50a8779b1a2ff8af2bafd914ef426345938e07fd9962e4) | [`0x85170427…`](https://lasna.reactscan.net/tx/0x85170427fc0d255fe33285002c24539626f5d74ca403104a2caffd70d8af7631) | [`0x7d4e97e5…`](https://sepolia.basescan.org/tx/0x7d4e97e5d40f0ceb3cea13f9e67766b2f475082af44ae9299a9a18dc7c0fcb18) | exited, 100 mUSD returned | 3.0 s |
<!-- loops:end -->

Three rows deserve a second look:

- **"Timelock queued a cut of its own delay"**: nothing was queued against the vault at all. The timelock scheduled `updateDelay(0)` on itself. Positions that opted into that trigger left, in the second run from a timelock on another chain.
- **"Upgrade queued, then cancelled"**: the timelock emits `CallScheduled` and cancels in the same transaction. The reactive contract still asks for an exit, because it has seen the event. The guard asks the timelock, finds nothing pending, and refuses. The funds stay in the vault. The callback is not trusted; it is checked.
- **"Upgrade executed"**: a position armed only for the after-the-fact trigger stays put while the upgrade is queued and leaves when the vault emits `Upgraded`.

### One event, many depositors

<!-- batch:start -->
One upgrade queued in [`0xc7f19bae…`](https://sepolia.basescan.org/tx/0xc7f19bae677966d11cc42ee03f6941af37a0b417dc8334af46d625dc2a247fe5) with 7 positions armed:

| Batch | Reactive tx (Lasna) | Callback tx (Base Sepolia) | Positions closed | After the origin block |
|---|---|---|---|---|
| 1 | [`0xefa3bfd9…`](https://lasna.reactscan.net/tx/0xefa3bfd94d9909ae385a29adb04f291c4d644d2be69edab46000fd454f81619c) | [`0xacbfafeb…`](https://sepolia.basescan.org/tx/0xacbfafeb896a8e8d98f7aa6ed6b702aeefefd59b5d89d54fa95248d5762151d2) | #12, #13, #14, #15, #16 | 0.8 s |
| 2 | [`0xda861519…`](https://lasna.reactscan.net/tx/0xda861519f784c4101b6ad58ee400f7f6a8d3f4ad8c861cd9cbdfc7848b2f637b) | [`0x9a0bc382…`](https://sepolia.basescan.org/tx/0x9a0bc382101f51d6e0c936bb24a09d2dc4a02d3210c896764e3bfbf7f6b7f3f3) | #17, #18 | 2.0 s |
<!-- batch:end -->

The full record of every run (arm transaction, mirror transaction on Lasna, closing transaction on Lasna, block numbers and timestamps) is in [`evidence/loops.json`](evidence/loops.json) and [`evidence/batch.json`](evidence/batch.json).

### How long a loop takes

<!-- latency:start -->
| Path | Loops | Fastest | Median | Slowest |
|---|---|---|---|---|
| Timelock on Base Sepolia → exit on Base Sepolia | 7 | 1.0 s | 1.8 s | 2.4 s |
| Timelock on Ethereum Sepolia → exit on Base Sepolia (queued) | 4 | 1.8 s | 2.4 s | 3.0 s |
<!-- latency:end -->

How this is measured: the timestamp of the block containing the callback, minus the timestamp of the block containing the admin transaction. Base Sepolia reports block times in milliseconds (`timestampMs`, 200 ms blocks), so same-chain figures have 200 ms resolution. Ethereum reports whole seconds, so cross-chain figures are accurate to about a second. Nothing is estimated from wall-clock time. `tools/run-loops.mjs` produces these numbers and anyone can re-run it.

The demo timelocks wait 60 seconds. The real ones in the scan wait 12 to 72 hours. Either way the exit lands in the first seconds of the window.

## Tested against mainnet

The demo vaults are mine, so the question that matters is whether the contract reads what real governance actually emits. Two answers, both reproducible.

**1. Sixteen real logs, replayed.** [`tools/replay-fixtures.mjs`](tools/replay-fixtures.mjs) takes real `CallScheduled` logs out of the scan, untouched, from their transaction receipts: the upgrades of the three largest ERC-4626 vaults, and two examples of every route (direct, ProxyAdmin, Arbitrum, Polygon, OP Stack, a timelock changing itself). It also writes down, from an independent JavaScript reading of the rules, which contract each call concerns and why. [`test/Replay.t.sol`](test/Replay.t.sol) arms a position on that contract, delivers the log exactly as Reactive Network would, with 900,000 gas and cold storage, and requires the Solidity side to reach the same conclusion and get the depositor out. All sixteen pass.

**2. Two real transactions, replayed on a fork against the real contracts.** [`test/fork/MainnetFork.t.sol`](test/fork/MainnetFork.t.sol) forks Ethereum one block before a real governance transaction, deposits into the real vault through the guard, and has the real sender send the real calldata again. The vault, its timelock, its governor and its token are the deployed mainnet bytecode. Only Reactive Network's delivery is simulated. Recorded output: [`research/mainnet-fork-run.txt`](research/mainnet-fork-run.txt).

| Real event | What happened in the replay |
|---|---|
| Block 26,438,266: after a DAO vote, a Governor queues `transferOwnership` on the **vlSQUILL-OPEN** vote-lock vault with three days' notice ([tx](https://etherscan.io/tx/0x59888879f3d1a225fd63949a7305cd6882b108fcaefcb1f17f3f25c3b4a1ddf7)) | The position is redeemed in the same block. This vault pays through an unstaking escrow, so the redemption opens a 7-day lock **in the depositor's name**; the test waits it out and collects all 50,000 tokens. (That lock was the vault's setting at the time. By 4 December its unstaking delay reads zero.) |
| Block 26,399,428: the timelock that owns the **Bitwise Premium+** vault ($5.4M USDC then, $30.9M today) queues `upgradeToAndCall` with 24 hours' notice ([tx](https://etherscan.io/tx/0x786b0f75824a95effbe48e6e2920d31709e120f7a5788af3f135bf2a3f6b40d8)) | The upgrade is recognised and an exit is ordered. The vault refuses: it has no single-transaction redemption (`UseRedeemShares()`). The position is intact, still watched, and the owner takes the shares back with `disarm` to use the vault's own withdrawal process. |
| The same log, delivered two days later, after the upgrade executed | The guard asks the real timelock, finds the operation is no longer pending, and does nothing. |

```bash
MAINNET_RPC=https://eth.drpc.org forge test --match-contract MainnetFork -vv   # needs an archive RPC
```

The second row is not the result I was hoping for. It is in the table because it is what happens, and because it shows the failure path doing its job with real money at stake.

## Verify it in two minutes

No wallet needed, only [Foundry](https://getfoundry.sh) and Node.

```bash
npm install && forge build
node tools/verify-deployment.mjs
```

That downloads the runtime bytecode of all seven deployed contracts and compares it byte for byte with the build, then checks the wiring: which reactive contract the guard obeys, which guard the reactive contract listens to, who owns the demo vaults. By hand:

```bash
GUARD=0xf2D88B13a61D4b31F352a9bcc2F211A4AbFd2A5b
REACTIVE=0x6a845d9FDCA5C1e104DC93d73D79edCD12d48231

# The reactive contract is bound to that guard.
cast call $REACTIVE "guard()(address)" --rpc-url https://lasna-rpc.rnk.dev/

# Position 1 was closed (fourth value 2 = Exited) by the callback in row 1 of the table.
cast call $GUARD "positions(uint256)(address,uint64,uint8,uint8,address,address,uint256)" 1 --rpc-url https://sepolia.base.org

# Open any callback transaction from the table: it is sent by Reactive Network's callback proxy
# 0x476F44b11F5C942c58f4c8E3d0300E5710743585, and the guard's Exited event carries the hash of
# the origin transaction that caused it.
```

Source code is verified on Sourcify (exact match) for the [reactive contract](https://repo.sourcify.dev/5318007/0x6a845d9FDCA5C1e104DC93d73D79edCD12d48231), the [guard](https://repo.sourcify.dev/84532/0xf2D88B13a61D4b31F352a9bcc2F211A4AbFd2A5b) and all demo contracts.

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
    T-->>R: CallScheduled / QueueTransaction (target, calldata)
    R->>R: follow the call through ProxyAdmin or bridge: which vault? what kind of change? whose policy matches?
    R->>G: callback exit(ids, reason, operationId, originTx)
    G->>T: is the operation still pending? (same-chain timelocks)
    G->>U: redeemed assets
    G-->>R: Exited event
    R->>R: close the watch, unsubscribe if nobody is left
```

The full specification, with every event, state and limit, is in [`SPEC.md`](SPEC.md).

### What the reactive contract does

`ExitClauseReactive` is where the product lives. It is not a relay.

- **Keeps a mirror of every position**, built only from the guard's own events. There is no off-chain indexer.
- **Manages its own subscriptions.** The first depositor in a vault makes it subscribe to that vault and its timelock, on whichever chain each lives. When the last one leaves, it unsubscribes. It pays for nothing it is not using.
- **Reads two families of timelock**: OpenZeppelin `TimelockController` (`CallScheduled`) and Compound-style timelocks (`QueueTransaction`, with the function given as text or as calldata).
- **Follows a queued call to where it lands** ([`src/QueuedCalls.sol`](src/QueuedCalls.sol)): on the vault itself; through a `ProxyAdmin`; through an OP Stack portal or messenger, an Arbitrum retryable ticket, or Polygon's FxRoot to a vault or a ProxyAdmin on another chain. If the call is wrapped in something it has never seen, such as a DAO's executor contract, it looks for the vault's address in the arguments and treats an upgrade selector anywhere in the call as an upgrade.
- **Treats a timelock changing itself as an event for every vault behind it**, however many there are. One mainnet timelock in the scan queued upgrades for 29 vaults in under 40 minutes; a test runs 28 vaults behind one timelock.
- **Applies each depositor's policy.** One event can close some positions in a vault and leave others alone.
- **Batches.** Exits go out five positions per callback, and the guard's answer drives the next batch.
- **Cannot run out of gas by surprise.** A reactive transaction gets 900,000 gas. Every loop in the contract checks what is left, and when work remains it emits an event it is itself subscribed to, so the network calls it again with a fresh allowance. Tests run the heaviest cases with cold storage inside that limit.
- **Recovers.** If a callback is lost, anyone can call `retry(id)` after two minutes. If the guard refuses or the vault reverts, the watch re-opens so a later event can try again.
- **Never reverts on an unexpected log**, because a reverted reaction is still billed. Fuzz tests feed it arbitrary event data.

### What the guard guarantees

`ExitClauseGuard` holds the vault shares. It has no admin and is not upgradeable.

1. Shares and redeemed assets only ever go to the position's owner. A fuzz test checks this.
2. The owner can withdraw or disarm at any time, with or without Reactive Network.
3. A callback must come through Reactive Network's callback proxy **and** from this project's reactive contract. (A callback requested by a different contract was delivered to the first guard during testing and rejected: [`0xde391c00…`](https://sepolia.basescan.org/tx/0xde391c009497213e11132ba7c1d3f2f020de764a90a77a2c222d619242ada225).)
4. A callback can only close a position for a reason its owner opted into.
5. For queued reasons with a timelock on the same chain, the guard asks the timelock whether the operation is still pending before it acts. It can ask both timelock families.
6. If the vault refuses the redemption, the guard tries the vault's withdrawal queue (ERC-7540 `requestRedeem`) with the owner as controller of the request, and believes it only if the shares actually left. If that is refused too, the position stays open and the owner keeps every option.
7. Each position prepays for its own callback (`ARM_FEE`), so the service does not run dry as it grows.

### What was checked on the live network

- **Can a reactive contract request a callback outside `react()`?** `retry` depends on it and the documentation only shows the other case. [`test/probe/CallbackProbe.sol`](test/probe/CallbackProbe.sol) asked: requested in [`0x43c44263…`](https://lasna.reactscan.net/tx/0x43c44263d139dea7fac5d9d113f58b6e44e2b96b421cd69f7b3abd85e939b432) on Lasna from an ordinary transaction, delivered on Base Sepolia in [`0xde391c00…`](https://sepolia.basescan.org/tx/0xde391c009497213e11132ba7c1d3f2f020de764a90a77a2c222d619242ada225) a few seconds later. Yes.
- **What does a reaction cost?** Reading an upgrade and ordering five exits used 290,672 gas on Lasna ([`0xefa3bfd9…`](https://lasna.reactscan.net/tx/0xefa3bfd94d9909ae385a29adb04f291c4d644d2be69edab46000fd454f81619c)); the first deployment used 296,074 for the same job. The test double of the system contract is several times more expensive than the real one, so the gas ceilings asserted in the tests are upper bounds.

## Run it yourself

```bash
npm install          # OpenZeppelin contracts, ethers for the scripts
forge test           # unit, fuzz, gas-ceiling, mainnet-replay and full event → react → callback loops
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
| `ExitClauseReactive` | Lasna | `0x6a845d9FDCA5C1e104DC93d73D79edCD12d48231` |
| `ExitClauseGuard` | Base Sepolia | `0xf2D88B13a61D4b31F352a9bcc2F211A4AbFd2A5b` |
| Callback proxy (Reactive Network's) | Base Sepolia | `0x476F44b11F5C942c58f4c8E3d0300E5710743585` |
| `MockUSD` | Base Sepolia | `0x3f813027AEB0Dc7e0bc2a56Cc50a3fe5F96F3DF8` |
| Vault A (proxy) | Base Sepolia | `0x8eeAfb9c922640cAf371A8be2fbd5F30e0680531` |
| Vault A timelock | Base Sepolia | `0x881Ce6F09A2D0B04AA73Eb2e239595cA263AeD87` |
| Vault A admin console (`DemoGovernance`) | Base Sepolia | `0xFA1Ed065e5f17c5356C75C591d139Ef48A79c674` |
| Vault B (proxy) | Base Sepolia | `0x9fd08ce957F639772242Ae028A56D3fe15E09288` |
| Vault B timelock | Ethereum Sepolia | `0x4A539F400691DD8bB207238763036D2237b9052c` |
| Vault B admin console (`DemoGovernance`) | Ethereum Sepolia | `0xc180c1dF603833d7659aa4F5A71239018c3783fB` |
| OptimismPortal (Base's) | Ethereum Sepolia | `0x49f53e41452C74589E85cA1677426Ba426459e85` |

**First deployment.** The contracts were first deployed on 3 December and ran 17 recorded loops and a seven-position batch. After the mainnet scan the reactive contract and the guard were extended (more bridges, a second timelock family, the timelock-change trigger, the withdrawal-queue fallback, the gas guards) and deployed again at the addresses above, with a fresh set of loops. The first deployment is still on chain and verified: reactive contract and guard both at `0xdA9a0C2CbD4B600E8EB0ADa73192Df92877d2Ff6`, source at git tag `v1`, records in [`evidence/v1/`](evidence/v1/), addresses in [`deployments/v1-testnet.json`](deployments/v1-testnet.json).

### Repository layout

```
src/ExitClauseReactive.sol   reactive contract (Reactive Network)
src/ExitClauseGuard.sol      callback recipient that holds the shares (destination chain)
src/QueuedCalls.sol          reads queued calls: kinds of change, ProxyAdmins, bridges
src/ExitReasons.sol          the trigger and policy bits both contracts share
src/demo/                    demo token, UUPS ERC-4626 vault, open admin console over a real timelock
test/ExitClause.t.sol        the core loops; test/Base.t.sol plays Reactive Network end to end
test/Routes.t.sol            bridges, wrappers, timelock changes, Compound-style timelocks, fuzzing, gas ceilings
test/Replay.t.sol            sixteen real mainnet logs through the contract
test/fork/                   real transactions against real vaults on a fork; the redemption probe
script/deploy.sh             one-command deployment, one forge/cast call per step
tools/run-loops.mjs          runs live loops and records every hash and timestamp
tools/run-batch.mjs          one event, many positions: records the batched exits
tools/report.mjs             builds the README tables from the evidence
tools/verify-deployment.mjs  on-chain bytecode against the build, plus the wiring
tools/scan-timelocks.mjs     the mainnet scan
tools/replay-fixtures.mjs    turns scanned events into test fixtures
evidence/                    the raw record of every live run
research/                    the scan result, notes, and recorded fork runs
docs/                        the demo page, the demo video and its captions
SPEC.md                      the specification
```

## Limits, stated plainly

- **Most real vaults in the scan do not pay out in one transaction.** [`test/fork/RedemptionProbe.t.sol`](test/fork/RedemptionProbe.t.sol) gave a fresh address 1,000 units of the asset of each of the 19 scanned vaults that hold more than that, and tried to deposit and redeem at once on a fork. **Two paid out.** Nine accepted the deposit and then refused `redeem`, at once and again two days later; eight refused the stranger's deposit, so the probe says nothing about how they treat their real depositors (recorded run: [`research/redemption-probe.txt`](research/redemption-probe.txt)). For vaults that refuse, Exit Clause still sees the event the second it is announced, but what it can do is limited to the vault's own exit: a standard ERC-7540 queue is joined automatically (tested against a test vault, not against a real one); anything else leaves the position intact for its owner to act on. An instant exit needs a vault with instant redemption.
- **Testnet only.** The contracts have not been audited. Do not use them with real funds.
- **Bridges are recognised by function selector, not by address.** Any contract with a function shaped like `sendMessage(address,bytes,uint32)` is read as a bridge. A wrongly read call can only cause an unnecessary exit to the owner's own wallet.
- **Calls hidden inside unknown wrappers are found by the vault's address appearing in them**, at most three vaults per queued call, in the first 4 kB of calldata. A wrapper that refers to the vault indirectly (by an index, by a hash) is not seen at queue time; the after-the-fact triggers still fire.
- **Timelocks it does not read**: OpenZeppelin `AccessManager` schedules (19 events from 9 contracts in the same 70,000 blocks) and protocol-specific schemes such as Morpho's.
- **It needs a warning to act on.** A vault whose admin is a plain multisig with no timelock gives none: 34 of the 396 upgrades and owner changes in the scan were queued with a delay of zero. The after-the-fact triggers (`Upgraded`, `OwnershipTransferred`) still fire, but by then the new code is already live and may refuse the redemption. They are a backstop, not protection.
- **Cross-chain timelocks cannot be re-checked by the guard.** When the timelock is on another chain, the guard cannot ask it whether the operation is still pending, so it relies on the reactive contract's reading of the event. The worst case is an unnecessary exit to the owner's own wallet, never a loss.
- **An exit is a redemption.** If the vault has no liquidity or charges an exit fee, the depositor bears that.
- **Callbacks are not retried by the network.** A lost callback needs someone to call `retry(id)`, which is permissionless.
- **Running costs.** The 18 positions recorded above cost 1.35 lREACT on Lasna in total, about 0.075 each (three reactive transactions: mirror the position and subscribe, act on the admin event, close the watch and unsubscribe), paid from the reactive contract's balance, which whoever operates it must keep funded. Callbacks on Base are prepaid by depositors through `ARM_FEE`.
- **The share-holding design means deposits go through the guard.** Shares already held elsewhere can be moved in with `armShares`.

## Related work in this buildathon

[Notice Period](https://github.com/bongbongcrypto/notice-period), another entry in this track, also leaves a vault when a change is scheduled. It watches curator changes on Morpho Vault V2, on the vault's own chain, and goes deep on that protocol. Exit Clause was built independently and covers different ground: OpenZeppelin and Compound-style timelocks, proxy upgrades, ownership changes and timelock changes on any ERC-4626 vault, timelocks that live on a different chain from the vault, and many depositors closed by one event in batches.

## Licence

MIT. `lib/reactive-lib` and `lib/forge-std` are vendored copies of their upstream repositories under their own licences. `docs/ethers.umd.min.js` is ethers v6 (MIT).
