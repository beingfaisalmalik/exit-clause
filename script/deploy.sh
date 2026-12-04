#!/usr/bin/env bash
# Deploys Exit Clause and its two demo vaults. Every step is one forge/cast command.
#
#   DEPLOYER_KEY=0x... ./script/deploy.sh
#
# What gets deployed:
#   Reactive Network (Lasna)   ExitClauseReactive
#   Destination (Base Sepolia) ExitClauseGuard, MockUSD, and two vaults:
#       "local"  vault, owned by a timelock on the same chain
#       "bridged" vault, owned by a timelock on Ethereum Sepolia that reaches it through the
#                 OptimismPortal, the way production L2 deployments are governed from Ethereum
#   Governance chain (Ethereum Sepolia) the bridged vault's DemoGovernance + TimelockController
#
# Optional environment: REACTIVE_RPC, DEST_RPC, GOV_RPC, DEST_PROXY, GOV_PORTAL, ARM_FEE,
# REACTIVE_FUNDS, GUARD_FUNDS, TIMELOCK_DELAY, OUT. Set SKIP_BRIDGED=1 to deploy only the local vault.
set -euo pipefail
cd "$(dirname "$0")/.."

: "${DEPLOYER_KEY:?set DEPLOYER_KEY to a funded testnet key}"
REACTIVE_RPC=${REACTIVE_RPC:-https://lasna-rpc.rnk.dev/}
DEST_RPC=${DEST_RPC:-https://sepolia.base.org}
GOV_RPC=${GOV_RPC:-https://ethereum-sepolia-rpc.publicnode.com}
# Reactive Network callback proxy on the destination chain (Base Sepolia).
# https://dev.reactive.network/origins-and-destinations
DEST_PROXY=${DEST_PROXY:-0x476F44b11F5C942c58f4c8E3d0300E5710743585}
# Base Sepolia's OptimismPortal on Ethereum Sepolia (its SystemConfig reports l2ChainId 84532).
GOV_PORTAL=${GOV_PORTAL:-0x49f53e41452C74589E85cA1677426Ba426459e85}
ARM_FEE=${ARM_FEE:-0.0001}               # ETH prepaid by each position for its exit callback
REACTIVE_FUNDS=${REACTIVE_FUNDS:-1ether} # lREACT for reactive transactions
GUARD_FUNDS=${GUARD_FUNDS:-0.002ether}   # destination ETH reserve for callbacks
TIMELOCK_DELAY=${TIMELOCK_DELAY:-60}     # seconds the demo timelocks wait before executing
OUT=${OUT:-deployments/testnet.json}

DEPLOYER=$(cast wallet address --private-key "$DEPLOYER_KEY")
DEST_CHAIN=$(cast chain-id --rpc-url "$DEST_RPC")
REACTIVE_CHAIN=$(cast chain-id --rpc-url "$REACTIVE_RPC")
GOV_CHAIN=$(cast chain-id --rpc-url "$GOV_RPC")
ZERO=0x0000000000000000000000000000000000000000
echo "deployer $DEPLOYER | reactive $REACTIVE_CHAIN | destination $DEST_CHAIN | governance $GOV_CHAIN"

# deploy <rpc> <contract> [--value x] [constructor args...] -> prints the deployed address
deploy() {
  local rpc=$1 contract=$2; shift 2
  local value=()
  if [ "${1:-}" = "--value" ]; then value=(--value "$2"); shift 2; fi
  local args=()
  if [ $# -gt 0 ]; then args=(--constructor-args "$@"); fi
  forge create "$contract" --rpc-url "$rpc" --private-key "$DEPLOYER_KEY" --broadcast --json \
    "${value[@]}" "${args[@]}" | python3 -c 'import sys,json; print(json.load(sys.stdin)["deployedTo"])'
}
send() { # send <rpc> <to> <sig> [args...]
  local rpc=$1; shift
  cast send --rpc-url "$rpc" --private-key "$DEPLOYER_KEY" "$@" >/dev/null
}
PROXY_ARTIFACT=node_modules/@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol:ERC1967Proxy

forge build --quiet

echo "1/5 reactive contract on Reactive Network"
REACTIVE=$(deploy "$REACTIVE_RPC" src/ExitClauseReactive.sol:ExitClauseReactive --value "$REACTIVE_FUNDS" "$DEST_CHAIN")
echo "    reactive $REACTIVE"

echo "2/5 guard on the destination chain (authorises only that reactive contract)"
GUARD=$(deploy "$DEST_RPC" src/ExitClauseGuard.sol:ExitClauseGuard --value "$GUARD_FUNDS" "$DEST_PROXY" "$REACTIVE" "$(cast to-wei "$ARM_FEE" ether)")
echo "    guard $GUARD"

echo "3/5 bind the guard: the reactive contract subscribes to its events"
send "$REACTIVE_RPC" "$REACTIVE" "setGuard(address)" "$GUARD"

echo "4/5 local demo vault: timelock and vault both on the destination chain"
USD=$(deploy "$DEST_RPC" src/demo/MockUSD.sol:MockUSD)
IMPL_A=$(deploy "$DEST_RPC" src/demo/DemoVault.sol:DemoVault)
IMPL_B=$(deploy "$DEST_RPC" src/demo/DemoVault.sol:DemoVaultB)
GOV=$(deploy "$DEST_RPC" src/demo/DemoGovernance.sol:DemoGovernance "$TIMELOCK_DELAY" "$ZERO")
TIMELOCK=$(cast call --rpc-url "$DEST_RPC" "$GOV" "timelock()(address)")
VAULT=$(deploy "$DEST_RPC" "$PROXY_ARTIFACT" "$IMPL_A" "$(cast calldata "initialize(address,address)" "$USD" "$TIMELOCK")")
send "$DEST_RPC" "$GOV" "configure(address,address,address)" "$VAULT" "$IMPL_A" "$IMPL_B"
echo "    vault $VAULT (owner: timelock $TIMELOCK)"

BRIDGED_JSON=null
if [ -z "${SKIP_BRIDGED:-}" ]; then
  echo "5/5 bridged demo vault: vault on the destination chain, timelock on the governance chain"
  L1_GOV=$(deploy "$GOV_RPC" src/demo/DemoGovernance.sol:DemoGovernance "$TIMELOCK_DELAY" "$GOV_PORTAL")
  L1_TIMELOCK=$(cast call --rpc-url "$GOV_RPC" "$L1_GOV" "timelock()(address)")
  # On the L2 the vault is owned by the timelock's alias, the address OP Stack assigns to L1 contracts.
  L2_OWNER=$(cast call --rpc-url "$GOV_RPC" "$L1_GOV" "vaultOwner()(address)")
  L2_VAULT=$(deploy "$DEST_RPC" "$PROXY_ARTIFACT" "$IMPL_A" "$(cast calldata "initialize(address,address)" "$USD" "$L2_OWNER")")
  send "$GOV_RPC" "$L1_GOV" "configure(address,address,address)" "$L2_VAULT" "$IMPL_A" "$IMPL_B"
  echo "    vault $L2_VAULT (owner: alias of timelock $L1_TIMELOCK on chain $GOV_CHAIN)"
  BRIDGED_JSON=$(cat <<JSON
{
      "DemoVault": "$L2_VAULT",
      "owner": "$L2_OWNER",
      "governanceChainId": $GOV_CHAIN,
      "governanceRpc": "$GOV_RPC",
      "optimismPortal": "$GOV_PORTAL",
      "DemoGovernance": "$L1_GOV",
      "TimelockController": "$L1_TIMELOCK"
    }
JSON
)
fi

mkdir -p "$(dirname "$OUT")"
cat > "$OUT" <<JSON
{
  "deployer": "$DEPLOYER",
  "reactive": { "chainId": $REACTIVE_CHAIN, "rpc": "$REACTIVE_RPC", "ExitClauseReactive": "$REACTIVE" },
  "destination": {
    "chainId": $DEST_CHAIN,
    "rpc": "$DEST_RPC",
    "callbackProxy": "$DEST_PROXY",
    "ExitClauseGuard": "$GUARD",
    "armFeeEth": "$ARM_FEE",
    "MockUSD": "$USD",
    "DemoVaultImplA": "$IMPL_A",
    "DemoVaultImplB": "$IMPL_B"
  },
  "vaults": {
    "local": {
      "DemoVault": "$VAULT",
      "owner": "$TIMELOCK",
      "governanceChainId": $DEST_CHAIN,
      "governanceRpc": "$DEST_RPC",
      "DemoGovernance": "$GOV",
      "TimelockController": "$TIMELOCK"
    },
    "bridged": $BRIDGED_JSON
  }
}
JSON
echo "done -> $OUT"
