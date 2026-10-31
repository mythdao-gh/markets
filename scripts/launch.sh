#!/usr/bin/env bash
# Markets launch wizard: deploy the stack, configure + build the dApp, publish
# to IPFS. Rehearse with `--anvil` (spins a local chain, deploys, publishes to a
# local Kubo if one is running). Real launch: answer the prompts.
#
#   scripts/launch.sh            # interactive (real chain)
#   scripts/launch.sh --anvil    # local rehearsal
set -euo pipefail
cd "$(dirname "$0")/.."

FORGE=/opt/homebrew/bin/forge
PUBLISH=../utils/contract-api/scripts/ipfs-publish.mjs

say()  { printf '\033[1m%s\033[0m\n' "$*"; }
ask()  { local var="$1" prompt="$2" default="${3:-}"; local v; read -rp "$prompt${default:+ [$default]}: " v; printf -v "$var" '%s' "${v:-$default}"; }

ANVIL_PID=""
cleanup() { [ -n "$ANVIL_PID" ] && kill "$ANVIL_PID" 2>/dev/null || true; }
trap cleanup EXIT

if [ "${1:-}" = "--anvil" ]; then
  say "== rehearsal mode: local anvil =="
  /opt/homebrew/bin/anvil --port 8599 --silent & ANVIL_PID=$!
  sleep 1
  RPC_URL="http://127.0.0.1:8599"
  DEPLOYER_KEY="0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
  say "deploying a mock underlying for the rehearsal…"
  UNDERLYING=$(/opt/homebrew/bin/cast send --rpc-url "$RPC_URL" --private-key "$DEPLOYER_KEY" --create "$(cat out/MockERC20.sol/MockERC20.json | python3 -c 'import json,sys; print(json.load(sys.stdin)["bytecode"]["object"])')" --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["contractAddress"])')
  WELCOME_GRANT=500
else
  say "== markets launch =="
  ask RPC_URL "RPC URL"
  ask CHAIN_ID "chain id (verified against the RPC)" ""
  if [ -n "$CHAIN_ID" ]; then
    ACTUAL=$(/opt/homebrew/bin/cast chain-id --rpc-url "$RPC_URL")
    [ "$ACTUAL" = "$CHAIN_ID" ] || { say "chain id mismatch: RPC reports $ACTUAL"; exit 1; }
  fi
  say "The deployer key stays in your shell; it becomes the owner of every beacon/proxy (hand off to the multisig afterwards)."
  read -rsp "deployer private key (0x…): " DEPLOYER_KEY; echo
  ask UNDERLYING "underlying ERC-20 address"
  ask WELCOME_GRANT "welcome credit grant" "500"
fi

[ -z "${UNDERLYING:-}" ] && { say "no underlying — aborting"; exit 1; }
[ -z "${DEPLOYER_KEY:-}" ] && { say "no deployer key — aborting"; exit 1; }

say "== 1/4 deploy the stack =="
UNDERLYING="$UNDERLYING" WELCOME_GRANT="${WELCOME_GRANT:-500}" \
  $FORGE script script/Deploy.s.sol --rpc-url "$RPC_URL" --broadcast --private-key "$DEPLOYER_KEY"

say "== 2/4 configure + build the dApp =="
python3 - <<'PYEOF'
import json
deployed = json.load(open("site/public/config.deployed.json"))
cfg = json.load(open("site/public/config.json"))
cfg.update(deployed)
json.dump(cfg, open("site/public/config.json", "w"), indent=2)
print("config:", cfg["factory"])
PYEOF
( cd site && ./node_modules/.bin/vite build )

say "== 3/3 publish the dApp to IPFS =="
if node "$PUBLISH" site/dist --name markets-site; then
  :
else
  say "IPFS publish failed (no local Kubo at \$IPFS_API and no \$PINATA_JWT). The built dApp is in site/dist/ — publish it later with:"
  say "  node $PUBLISH site/dist --name markets-site"
fi

say "== launch checklist =="
echo "  [ ] dApp CID printed above (or publish later)"
  echo "  [ ] hand beacon/proxy ownership to the multisig (beacons + factory + resolver + credits owner)"
  echo "  [ ] register resolver params for production (window/quorum/slash/appeal defaults are in script/Deploy.s.sol)"
  echo "  [ ] verify a pasted event address resolves through the pinned implementations"
