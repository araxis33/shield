#!/usr/bin/env bash
# Live deploy of Shield v2: one ShieldVault per borrower, made by ShieldFactory on Base (8453), each with its own
# clock (a ShieldTimer clone) deployed by ShieldTimerHub on Reactive mainnet (1597) when the factory announces it.
# The deploy machinery (journal, receipts, finality, fee caps, rehearsal mode) is lp-guard's script/live-v2.sh,
# proven on its live v2 deploy; only the contracts and their checks differ.
# Needs ../lp-guard/.env.live with LIVE_PRIVATE_KEY / LIVE_ADDRESS (the deploy-only wallet: ETH on Base, REACT on Reactive).
# Usage: script/live-v2.sh deploy | status
# Order (the factory and the hub name each other):
#   0. Money: both balances are checked and the hub seed is capped before anything is sent.
#   1. The hub's address on Reactive is predicted from the signer's Reactive nonce, and the timer
#      implementation's from the hub (nonce 1: it is the first contract the hub creates).
#   2. Base: ShieldFactory with that hub and the clone code hash of that timer implementation
#      (vaults are created by the factory itself: nothing else is deployed on Base).
#   3. Reactive: ShieldTimerHub for that factory, sent with exactly the predicted nonce, once the factory is final.
#   4. Checks: our code at every address, every constructor value read back, the same code hash and the same
#      timer address for a sample vault on both sides, the markets, and a hub that holds REACT and owes nothing.
set -euo pipefail
cd "$(dirname "$0")/.."
ENV_FILE="${ENV_FILE:-../lp-guard/.env.live}"
set -a; . "$ENV_FILE"; set +a
export PATH="/c/Users/User/tools/foundry:$PATH"
BASE_RPC="${BASE_RPC:-https://mainnet.base.org}"
REACT_RPC="${REACT_RPC:-https://mainnet-rpc.rnk.dev/}"
STATE="${STATE:-.live-state-v2}"

SPOKE=0x17905Db0e4A3514467539956c084180616AE7B8D    # Aave V4 Equities Spoke
GIVER=0x9E81c2fDE4E34CAB3AB1667ca3c932dBAED95F08    # GiverPositionManager
USDC=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913
SUGAR=0x0AD09A66af0154a84e86F761313d02d0abB6edd5    # Aero SugarHelper
CL_FACTORY=0x9CB220581b91b0C83223012FE69688b92aD07a76  # Aero Slipstream factory
PROXY=0xCc780DdE33f56f55dE778D42c930959374a4a068    # Reactive callback proxy on Base mainnet
WREACT=0xeDAcC73AE9f73235934f72a43388404E4a2C4A24    # REACT on Base
BASE_BRIDGE=0xe68eAD313A33A78E0B00e25aE22800D4455cd5C8
REACT_BRIDGE=0xCAe30c6Ca71E830bE6370d110758e76fB9e44D9B
KYBER=0x6131B5fae19EA4f9D964eAc0408E4408b66337b5     # KyberSwap MetaAggregationRouterV2 (Base)
SYSTEM=0x8888888888888888888888888888888888888888    # Reactive system contract: bills, tracks debt
FEED_RESERVE=5                                       # NVDAc on the Spoke: the feed
RESERVES="[5]"                                       # markets: NVDAc reserve ...
POOLS="[0xF668e21993f0ACd7ab00BB1cFbAeD0df28A3C8EC]"  # ... and its NVDAc/USDC Aero pool (weekend signal)
MIN_LIQ=1000000000000                                # pool liquidity floor (as in the fork tests and v1)
REG_FEE=0.1ether          # REACT each clock pays the hub back for deploying it
MIN_START=2ether          # REACT a clock needs on hand to switch on
MIN_REACT=5ether          # least REACT the factory buys for a new vault (covers start + fee + the bridge's cut)
MIN_CHECK_RESERVE=0.0005ether  # least ETH a new vault gets for its Base callbacks
HUB_VALUE="${HUB_VALUE:-2ether}"  # REACT the hub starts with (pays for deploying clocks until they pay it back)
HUB_VALUE_MAX=3           # REACT: a larger seed is refused
HUB_LEAST=1               # REACT the hub must hold, with no debt, at the end
BASE_NEED=0.0002          # ETH on Base before the factory deploy: rehearsal 5.46M gas = ~0.0001 ETH at 0.017 gwei, the signed ceiling is ~0.00015
REACT_GAS=1               # REACT for the hub's deploy gas on top of the seed

# Fee caps, checked before anything is signed: wei per gas, wei per transaction (gas limit x price), wei for the run
BASE_MAX_PRICE=0.05gwei; BASE_MAX_FEE=0.0004ether; BASE_MAX_TOTAL=0.0006ether
REACT_MAX_PRICE=300gwei; REACT_MAX_FEE=1ether;    REACT_MAX_TOTAL=1ether

# Rehearsal is an explicit mode. Mainnet runs only on the two public endpoints above, with a mainnet state file;
# any other endpoint (a fork) needs REHEARSE=1 and a *rehearse* state file. Forks quote ~1 gwei on Base.
if [ "${REHEARSE:-}" = 1 ]; then
  case "$STATE" in *rehearse*) ;; *) echo "REHEARSE=1 needs a state file named *rehearse*"; exit 1 ;; esac
  # a rehearsal never signs with the live key: its signed bytes would be valid on mainnet (same chain ids)
  case "$ENV_FILE" in *env.live*) echo "REHEARSE=1 with the live key file: use a throwaway key (ENV_FILE=<test env>)"; exit 1 ;; esac
  [ "$(echo "$LIVE_ADDRESS" | tr 'A-F' 'a-f')" != 0x85d9062458e97ebc11b3d66930cf0c6522121cd5 ] || { echo "REHEARSE=1 with the live deploy wallet: refusing"; exit 1; }
  for u in "$BASE_RPC" "$REACT_RPC"; do
    [[ "$u" =~ ^http://(127\.0\.0\.1|localhost):[0-9]+/?$ ]] || { echo "REHEARSE=1 with a non-local RPC ($u): refusing"; exit 1; }
    cast rpc anvil_nodeInfo --rpc-url "$u" >/dev/null 2>&1 || { echo "REHEARSE=1: $u is not an anvil fork: refusing"; exit 1; }
  done
  BASE_MAX_PRICE=5gwei; BASE_MAX_FEE=0.05ether; BASE_MAX_TOTAL=0.2ether
else
  [ "$BASE_RPC" = https://mainnet.base.org ] && [ "$REACT_RPC" = https://mainnet-rpc.rnk.dev/ ] \
    || { echo "not the public mainnet endpoints: a rehearsal needs REHEARSE=1"; exit 1; }
  case "$STATE" in *rehearse*) echo "mainnet run with a rehearsal state file: refusing"; exit 1 ;; esac
fi
touch "$STATE"; . "./$STATE"
# every journal write is checked; a failed write stops the run before anything is sent (exit works even where a
# caller sits on the left of ||, which switches errexit off)
save() { printf '%s=%s\n' "$1" "$2" >> "$STATE" || { echo "cannot write $STATE: stopping before anything else is sent"; exit 1; }; }
# several fields as ONE append: a record is either whole or (cut mid-write) fails its own checks on the next run
save_all() { printf '%s\n' "$@" >> "$STATE" || { echo "cannot write $STATE: stopping before anything else is sent"; exit 1; }; }
# a failed read stops the script; only the subcommand is named (never the arguments: no key can reach a log)
read_() { local v; v=$(cast "$@" 2>/dev/null) || { echo "read failed: cast $1" >&2; exit 1; }
  [ -n "$v" ] || { echo "read failed: cast $1 returned nothing" >&2; exit 1; }; echo "$v"; }
lc() { echo "$1" | tr 'A-F' 'a-f'; }
wei() { cast to-wei "${1%ether}"; }   # every amount is compared as an integer number of wei, never as a float
ge() { python -I -c "import sys; sys.exit(0 if int(sys.argv[1]) >= int(sys.argv[2]) else 1)" "$1" "$2"; }
has_code() { # explicit: an RPC failure stops the script instead of reading as "deployed"
  local c
  c=$(cast code "$1" --rpc-url "$2" 2>/dev/null) || { echo "read failed: code at $1" >&2; exit 1; }
  [ -n "$c" ] || { echo "read failed: empty code reply for $1" >&2; exit 1; }
  [ "$c" != "0x" ]
}

BASE_ID=$(read_ chain-id --rpc-url "$BASE_RPC"); REACT_ID=$(read_ chain-id --rpc-url "$REACT_RPC")
[ "$BASE_ID" = 8453 ] && [ "$REACT_ID" = 1597 ] || { echo "expected Base 8453 and Reactive 1597, got $BASE_ID / $REACT_ID"; exit 1; }

# the key that signs is the wallet every address is predicted from
SIGNER=$(python -I script/tx.py addr 2>/dev/null | tr -d '\r') && [ -n "$SIGNER" ] || { echo "cannot derive the signer from LIVE_PRIVATE_KEY"; exit 1; }
[ "$(lc "$SIGNER")" = "$(lc "$LIVE_ADDRESS")" ] || { echo "LIVE_PRIVATE_KEY signs for $SIGNER, not LIVE_ADDRESS $LIVE_ADDRESS"; exit 1; }

# the state file belongs to one signer, these chains, this committed source tree and these constants
[ -z "$(git status --porcelain src lib foundry.toml remappings.txt)" ] || { echo "src/, lib/ or the build settings have uncommitted changes: commit them first"; exit 1; }
CFG=$(read_ keccak "cfg|$(lc "$SIGNER")|$BASE_ID|$REACT_ID|$BASE_RPC|$REACT_RPC|$(git rev-parse HEAD:src)|$(git rev-parse HEAD:lib)|$(git hash-object foundry.toml remappings.txt | tr '\n' ,)|$(forge --version 2>/dev/null | head -1)|$SPOKE|$GIVER|$USDC|$SUGAR|$CL_FACTORY|$PROXY|$WREACT|$BASE_BRIDGE|$REACT_BRIDGE|$KYBER|$FEED_RESERVE|$RESERVES|$POOLS|$MIN_LIQ|$REG_FEE|$MIN_START|$MIN_REACT|$MIN_CHECK_RESERVE|$HUB_VALUE")
if [ -z "${CFG_SAVED:-}" ]; then save CFG_SAVED "$CFG"; CFG_SAVED=$CFG
elif [ "$CFG_SAVED" != "$CFG" ]; then echo "$STATE was made with another signer/chains/source/constants: refusing to reuse it"; exit 1; fi

# the signer's next nonce on a chain, refusing while any of its transactions is still pending there
quiet() { # quiet <rpc>
  local a b
  a=$(read_ nonce "$SIGNER" --rpc-url "$1"); b=$(read_ nonce "$SIGNER" --block pending --rpc-url "$1")
  [ "$a" = "$b" ] || { echo "signer has pending transactions on $1 ($a mined, $b pending): wait for them" >&2; exit 1; }
  echo "$a"
}

# our code at <addr>? verify <artifact> <addr> <rpc> [library]
verify() {
  local c
  c=$(cast code "$2" --rpc-url "$3" 2>/dev/null) || { echo "read failed: code at $2" >&2; exit 1; }
  printf %s "$c" | python -I script/verify_code.py "out/$1" - ${4:-} || { echo "code at $2 is not our $1: refusing to use it"; exit 1; }
}
# imm <addr> <rpc> <getter> <expected>: a constructor value, read back (the code check masks immutables)
imm() { [ "$(lc "$(read_ call "$1" "$3" --rpc-url "$2" | awk '{print $1}')")" = "$(lc "$4")" ] || { echo "$1 $3 is not $4"; exit 1; }; }

# ---- deploys: every one is a transaction we sign first; its hash is saved BEFORE it is sent ----
# A deploy counts only when the receipt of THAT transaction (our exact code, arguments, value and nonce, signed by
# us) says success and names the predicted address. Code merely sitting at an address is never adopted.
# Creation code passes through stdin to script/tx.py (Windows refuses command lines near 32 KB; ours are bigger),
# and the key only through the environment.
# est <rpc> <value-wei> <data>: gas for it, +30% (raw eth_estimateGas: also a dry run; some nodes reject cast estimate)
est() {
  local g
  g=$(printf %s "$3" | python -I script/tx.py est "$1" "$SIGNER" "$2" 2>/dev/null | tr -d '\r') || return 1
  [ -n "$g" ] || return 1
  echo "$g"
}
# receipt <rpc> <hash>: "status contractAddress from" of a mined transaction, or "none"
receipt() {
  local r
  r=$(read_ rpc eth_getTransactionReceipt "$2" --rpc-url "$1")
  python -I -c "import json,sys; d=json.loads(sys.argv[1]); print('none' if d is None else d['status']+' '+(d.get('contractAddress') or '-')+' '+d['from'])" "$r" | tr -d '\r'
}
# settle <label> <var> <rpc>: wait for the recorded deploy of <var>; resend the same signed bytes while its nonce is free.
# Returns 0 (deployed, var set), 2 (it reverted: its nonce is spent), 3 (another transaction took its nonce)
settle() {
  local label=$1 var=$2 rpc=$3 tx raw pend nonce r st ca fr i
  tx="TX_$var"; raw="RAW_$var"; pend="PEND_$var"; nonce="NONCE_$var"
  [ -n "${!raw:-}" ] && [ "$(printf %s "${!raw}" | python -I script/tx.py hash | tr -d '\r')" = "${!tx}" ] \
    || { echo "$label: the recorded transaction does not match its hash (journal cut mid-write?): check $STATE"; exit 1; }
  for i in $(seq 1 60); do
    r=$(receipt "$rpc" "${!tx}")
    if [ "$r" != none ]; then
      read -r st ca fr <<<"$r"
      [ "$(lc "$fr")" = "$(lc "$SIGNER")" ] || { echo "$label: receipt sender is not the signer"; exit 1; }
      [ "$st" = "0x1" ] || { echo "$label: transaction ${!tx} reverted"; return 2; }
      [ "$(lc "$ca")" = "$(lc "${!pend}")" ] || { echo "$label: receipt names $ca, expected ${!pend}"; exit 1; }
      save "$var" "$ca"; eval "$var=$ca"; echo "$label: $ca (tx ${!tx})"; return 0
    fi
    # not mined: if the signer moved past its nonce, some other transaction used it
    if [ "$(read_ nonce "$SIGNER" --rpc-url "$rpc")" -gt "${!nonce}" ]; then
      sleep 5; [ "$(receipt "$rpc" "${!tx}")" = none ] || continue   # our receipt can trail the nonce: look again
      echo "$label: nonce ${!nonce} was used by another transaction"; return 3
    fi
    # same bytes again ("already known" is fine); a refusal stops here, the transaction stays recorded for the rerun
    printf %s "${!raw}" | python -I script/tx.py publish "$rpc" || { echo "$label: rerun to send it again"; exit 1; }
    sleep 5
  done
  echo "$label: not mined after 5 minutes (tx ${!tx}); rerun to keep waiting"; exit 1
}
# create <label> <var> <rpc> <nonce it must use, or -> <artifact> <library or -> <value-wei> [constructor args...]
create() {
  local label=$1 var=$2 rpc=$3 want=$4 art=$5 lib=$6 val=$7; shift 7
  local n code sig data pred gas rawtx h
  n=$(quiet "$rpc")
  [ "$want" = "-" ] || [ "$n" = "$want" ] || { echo "$label must use nonce $want, the signer is at $n"; exit 1; }
  { read -r code; read -r sig; } < <(python -I script/initcode.py "out/$art" "$lib" | tr -d '\r')
  [ -n "$code" ] && [ -n "$sig" ] || { echo "$label: no creation code"; exit 1; }
  data=$code
  [ "$sig" = "c()" ] || data="$code$(read_ abi-encode "$sig" "$@" | sed 's/^0x//')"
  pred=$(read_ compute-address "$SIGNER" --nonce "$n" | awk '{print $NF}')
  gas=$(est "$rpc" "$val" "$data") || { echo "$label: its constructor would fail now (gas estimate refused): not sending"; exit 1; }
  # caps for this chain: price, one transaction, and what is left of the run's total (fees signed so far count in full)
  local c maxp maxf tot spent left
  if [ "$rpc" = "$BASE_RPC" ]; then c=BASE; maxp=$BASE_MAX_PRICE; maxf=$BASE_MAX_FEE; tot=$BASE_MAX_TOTAL
  else c=REACT; maxp=$REACT_MAX_PRICE; maxf=$REACT_MAX_FEE; tot=$REACT_MAX_TOTAL; fi
  spent="SPENT_$c"; spent=${!spent:-0}
  left=$(python -I -c "import sys; print(max(0, min(int(sys.argv[1]), int(sys.argv[2]) - int(sys.argv[3]))))" "$(wei "$maxf")" "$(wei "$tot")" "$spent" | tr -d '\r')
  local fee
  { read -r rawtx; read -r h; read -r fee; } < <(printf %s "$data" | python -I script/tx.py sign "$rpc" "$n" "$gas" "$val" "$(cast to-unit "$maxp" wei)" "$left" | tr -d '\r')
  [ -n "$rawtx" ] && [ -n "$h" ] && [ -n "$fee" ] || { echo "$label: not signed (see above)"; exit 1; }
  spent=$((spent + fee))
  # one append, the hash last: a record cut mid-write has no TX_ (nothing was sent) or a RAW_ that fails its hash
  save_all "SPENT_$c=$spent" "NONCE_$var=$n" "PEND_$var=$pred" "RAW_$var=$rawtx" "TX_$var=$h"
  eval "SPENT_$c=$spent; NONCE_$var=$n; PEND_$var=$pred; RAW_$var=$rawtx; TX_$var=$h"
  settle "$label" "$var" "$rpc"
}
# deploy_ <label> <var> <rpc> <nonce|-> ...: resume a recorded deploy, or make it
deploy_() {
  local var=$2 tx="TX_$2" rc=0
  [ -z "${!var:-}" ] || return 0
  if [ -n "${!tx:-}" ]; then settle "$1" "$2" "$3" || rc=$?
  else create "$@" || rc=$?; fi
  [ $rc = 0 ] && return 0
  [ "$var" = HUB ] && return $rc   # the hub has a way back (below)
  echo "$1 did not deploy (code $rc): check it, remove its TX_/RAW_/PEND_/NONCE_ lines from $STATE, then rerun"; exit 1
}
# final <label> <rpc> <hash>: wait until the block holding that transaction is finalized and still canonical
# (Base: ~17 min behind the head; Reactive: final at once). A rehearsal fork mines blocks to move its tags.
final() {
  local r bn bh fin i
  for i in $(seq 1 240); do
    r=$(read_ rpc eth_getTransactionReceipt "$3" --rpc-url "$2")
    read -r bn bh < <(python -I -c "import json,sys; d=json.loads(sys.argv[1]); print(int(d['blockNumber'],16), d['blockHash']) if d else print('- -')" "$r" | tr -d '\r')
    [ "$bn" != - ] || { echo "$1: its transaction left the chain (reorganised): rerun"; exit 1; }
    # finalized height first, canonical hash after: once finality covers the block, a hash still matching is final
    fin=$(read_ block finalized -f number --rpc-url "$2")
    [ "$(read_ block "$bn" -f hash --rpc-url "$2")" = "$bh" ] || { echo "$1: its block is no longer canonical: rerun"; exit 1; }
    [ "$fin" -ge "$bn" ] && { echo "$1: final (block $bn)"; return 0; }
    [ $i = 1 ] && echo "$1: waiting for block $bn to be final (finalized is at $fin)..."
    if [ "${REHEARSE:-}" = 1 ]; then cast rpc anvil_mine 0x80 --rpc-url "$2" >/dev/null; else sleep 10; fi
  done
  echo "$1: not final after 40 minutes: rerun to keep waiting"; exit 1
}
# every recorded deploy is proven again on each run, through its own receipt on this RPC
recheck() { # recheck <label> <var> <rpc>
  local var=$2 tx="TX_$2" pend="PEND_$2" r st ca fr
  [ -n "${!var:-}" ] || return 0
  [ -n "${!tx:-}" ] || { echo "$1: $var recorded without a transaction: refusing"; exit 1; }
  r=$(receipt "$3" "${!tx}"); [ "$r" != none ] || { echo "$1: its transaction is not on this chain: wrong state file or RPC"; exit 1; }
  read -r st ca fr <<<"$r"
  [ "$st" = 0x1 ] && [ "$(lc "$ca")" = "$(lc "${!var}")" ] && [ "$(lc "$ca")" = "$(lc "${!pend}")" ] && [ "$(lc "$fr")" = "$(lc "$SIGNER")" ] \
    || { echo "$1: receipt does not prove ${!var}"; exit 1; }
}


case "${1:-status}" in
deploy)
  forge build >/dev/null || { echo "build failed"; exit 1; }
  recheck "ShieldFactory" FA "$BASE_RPC"; recheck "ShieldTimerHub" HUB "$REACT_RPC"

  # ---- 0. money, in wei, only for what is still to be sent ----
  HUB_WEI=$(wei "$HUB_VALUE")
  ge "$(wei "$HUB_VALUE_MAX")" "$HUB_WEI" || { echo "HUB_VALUE $HUB_VALUE is above the cap of $HUB_VALUE_MAX"; exit 1; }
  ge "$HUB_WEI" "$(wei "$HUB_LEAST")" || { echo "HUB_VALUE $HUB_VALUE is below the $HUB_LEAST the hub must hold"; exit 1; }
  if [ -z "${FA:-}" ] && [ -z "${TX_FA:-}" ]; then
    B=$(read_ balance "$SIGNER" --rpc-url "$BASE_RPC")
    ge "$B" "$(wei "$BASE_NEED")" || { echo "Base: $(cast from-wei "$B") ETH on the deploy wallet, need $BASE_NEED"; exit 1; }
  fi
  if [ -z "${HUB:-}" ] && [ -z "${TX_HUB:-}" ]; then
    RB=$(read_ balance "$SIGNER" --rpc-url "$REACT_RPC")
    NEED=$(python -I -c "import sys; print(int(sys.argv[1]) + int(sys.argv[2]))" "$HUB_WEI" "$(wei "$REACT_GAS")" | tr -d '\r')
    ge "$RB" "$NEED" || { echo "Reactive: $(cast from-wei "$RB") REACT on the deploy wallet, need $(cast from-wei "$NEED") (seed + gas)"; exit 1; }
  fi

  # ---- 1-3. factory on Base, then its hub on Reactive at the predicted nonce ----
  # If the hub's nonce is lost (its transaction reverted, or another one took the nonce) the factory points at a hub
  # that can never exist: that factory is abandoned (FA_DEAD, nothing uses it) and the pair is made again.
  for attempt in 1 2; do
    if [ -z "${HUB_NONCE:-}" ]; then HUB_NONCE=$(quiet "$REACT_RPC"); save HUB_NONCE "$HUB_NONCE"; fi
    HUB_PRED=$(read_ compute-address "$SIGNER" --nonce "$HUB_NONCE" | awk '{print $NF}')
    TIMER_IMPL=$(read_ compute-address "$HUB_PRED" --nonce 1 | awk '{print $NF}')
    CODEHASH=$(read_ keccak "0x3d602d80600a3d3981f3363d3d373d3d3d363d73$(lc "$TIMER_IMPL" | sed 's/^0x//')5af43d82803e903d91602b57fd5bf3")
    echo "hub will be $HUB_PRED (Reactive nonce $HUB_NONCE), timer implementation $TIMER_IMPL, clone code hash $CODEHASH"
    if [ -z "${FA:-}" ] && [ -z "${TX_FA:-}" ]; then
      if [ "$(quiet "$REACT_RPC")" != "$HUB_NONCE" ]; then
        echo "Reactive nonce moved before the factory was made: predicting again"; save HUB_NONCE ""; HUB_NONCE=""; continue
      fi
      FA_PRED=$(read_ compute-address "$SIGNER" --nonce "$(quiet "$BASE_RPC")" | awk '{print $NF}')
      # dry run of the hub's constructor with that factory: one that would revert stops us before the factory exists
      { read -r HC; read -r HS; } < <(python -I script/initcode.py out/ShieldTimerHub.sol/ShieldTimerHub.json - | tr -d '\r')
      est "$REACT_RPC" "$HUB_WEI" "$HC$(read_ abi-encode "$HS" 8453 "$FA_PRED" "$(wei "$REG_FEE")" "$(wei "$MIN_START")" $REACT_BRIDGE | sed 's/^0x//')" >/dev/null \
        || { echo "the hub's constructor would fail on Reactive now: not deploying the factory"; exit 1; }
      echo "hub constructor dry run on Reactive: ok (factory $FA_PRED)"
    fi
    deploy_ "ShieldFactory (Base)" FA "$BASE_RPC" - ShieldFactory.sol/ShieldFactory.json - 0 \
      "($SPOKE,$GIVER,$USDC,$SUGAR,$CL_FACTORY,$PROXY,$HUB_PRED,$CODEHASH,$FEED_RESERVE,$MIN_LIQ,$WREACT,$BASE_BRIDGE,$KYBER,$(wei "$MIN_CHECK_RESERVE"),$(wei "$MIN_REACT"))" \
      "$RESERVES" "$POOLS"
    verify ShieldFactory.sol/ShieldFactory.json "$FA" "$BASE_RPC"
    [ "$(lc "$(read_ call "$FA" 'HUB()(address)' --rpc-url "$BASE_RPC")")" = "$(lc "$HUB_PRED")" ] || { echo "factory.HUB mismatch"; exit 1; }
    # the hub on Reactive is bound to this factory for good: send it only once the factory is final on Base
    [ -n "${HUB:-}" ] || [ -n "${TX_HUB:-}" ] || final "ShieldFactory" "$BASE_RPC" "$TX_FA"
    rc=0
    if [ -z "${HUB:-}" ] && [ -z "${TX_HUB:-}" ] && [ "$(quiet "$REACT_RPC")" != "$HUB_NONCE" ]; then rc=3; fi
    if [ $rc = 0 ]; then
      deploy_ "ShieldTimerHub (Reactive)" HUB "$REACT_RPC" "$HUB_NONCE" ShieldTimerHub.sol/ShieldTimerHub.json - "$HUB_WEI" \
        8453 "$FA" "$(wei "$REG_FEE")" "$(wei "$MIN_START")" $REACT_BRIDGE || rc=$?
    fi
    [ $rc = 0 ] && break
    [ $attempt = 1 ] || { echo "the hub failed twice: stopping"; exit 1; }
    echo "the hub's nonce $HUB_NONCE is lost (code $rc): abandoning factory $FA, making the pair again"
    save_all "FA_DEAD=$FA" FA= TX_FA= RAW_FA= PEND_FA= NONCE_FA= HUB= TX_HUB= RAW_HUB= PEND_HUB= NONCE_HUB= HUB_NONCE=
    for k in FA TX_FA RAW_FA PEND_FA NONCE_FA HUB TX_HUB RAW_HUB PEND_HUB NONCE_HUB HUB_NONCE; do eval "$k="; done
  done
  # nothing is called live until both creations are final on their chains
  final "ShieldTimerHub" "$REACT_RPC" "$TX_HUB"; final "ShieldFactory" "$BASE_RPC" "$TX_FA"

  # ---- 4. both sides agree ----
  verify ShieldTimerHub.sol/ShieldTimerHub.json "$HUB" "$REACT_RPC"
  verify ShieldTimer.sol/ShieldTimer.json "$TIMER_IMPL" "$REACT_RPC"
  imm "$HUB" "$REACT_RPC" 'originChainId()(uint256)' 8453; imm "$HUB" "$REACT_RPC" 'factory()(address)' "$FA"
  imm "$HUB" "$REACT_RPC" 'implementation()(address)' "$TIMER_IMPL"
  imm "$TIMER_IMPL" "$REACT_RPC" 'originChainId()(uint256)' 8453; imm "$TIMER_IMPL" "$REACT_RPC" 'hub()(address)' "$HUB"
  imm "$TIMER_IMPL" "$REACT_RPC" 'regFee()(uint256)' "$(wei "$REG_FEE")"
  imm "$TIMER_IMPL" "$REACT_RPC" 'minStart()(uint256)' "$(wei "$MIN_START")"
  imm "$TIMER_IMPL" "$REACT_RPC" 'bridge()(address)' $REACT_BRIDGE
  # the implementation is locked: it can never be initialized as a clock
  imm "$TIMER_IMPL" "$REACT_RPC" 'vault()(address)' "$TIMER_IMPL"; imm "$TIMER_IMPL" "$REACT_RPC" 'state()(uint8)' 2
  [ "$(lc "$HUB")" = "$(lc "$HUB_PRED")" ] || { echo "hub landed at $HUB, factory expects $HUB_PRED"; exit 1; }
  for kv in "SPOKE()(address) $SPOKE" "GIVER()(address) $GIVER" "USDC()(address) $USDC" "SUGAR()(address) $SUGAR" \
            "CL_FACTORY()(address) $CL_FACTORY" "CALLBACK_PROXY()(address) $PROXY" "HUB()(address) $HUB" \
            "REACT()(address) $WREACT" "BRIDGE()(address) $BASE_BRIDGE" "ROUTER()(address) $KYBER" \
            "FEED_RESERVE()(uint256) $FEED_RESERVE" "MIN_POOL_LIQUIDITY()(uint128) $MIN_LIQ" \
            "MIN_CHECK_RESERVE()(uint256) $(wei "$MIN_CHECK_RESERVE")" "MIN_REACT()(uint256) $(wei "$MIN_REACT")"; do
    set -- $kv; imm "$FA" "$BASE_RPC" "$1" "$2"
  done
  M=$(read_ call "$FA" 'markets()(uint256[],address[])' --rpc-url "$BASE_RPC" | tr -d ' \r' | tr '\n' '|')
  [ "$(lc "$M")" = "$(lc "$RESERVES|$POOLS|")" ] || { echo "factory markets are $M, expected $RESERVES $POOLS"; exit 1; }
  H1=$(read_ call "$HUB" 'timerCodeHash()(bytes32)' --rpc-url "$REACT_RPC")
  H2=$(read_ call "$FA" 'TIMER_CODEHASH()(bytes32)' --rpc-url "$BASE_RPC")
  [ "$H1" = "$H2" ] && [ "$H1" = "$CODEHASH" ] || { echo "code hash mismatch"; exit 1; }
  SAMPLE=0x000000000000000000000000000000000000dEaD
  T1=$(read_ call "$HUB" 'timerAddress(address)(address)' $SAMPLE --rpc-url "$REACT_RPC")
  T2=$(read_ call "$FA" 'timerAddress(address)(address)' $SAMPLE --rpc-url "$BASE_RPC")
  [ "$(lc "$T1")" = "$(lc "$T2")" ] || { echo "timer address mismatch"; exit 1; }

  # ---- 5. the hub can pay for the first clock ----
  [ "$(read_ call $SYSTEM 'debt(address)(uint256)' "$HUB" --rpc-url "$REACT_RPC" | awk '{print $1}')" = "0" ] || { echo "hub owes Reactive: not ready"; exit 1; }
  HB=$(read_ balance "$HUB" --rpc-url "$REACT_RPC")
  ge "$HB" "$(wei "$HUB_LEAST")" || { echo "hub holds $(cast from-wei "$HB") REACT, needs at least $HUB_LEAST"; exit 1; }
  echo "Shield v2 live: factory $FA (Base), hub $HUB (Reactive, $(cast from-wei "$HB") REACT, no debt). Both sides agree on every clock address."
  echo "spent on fees (ceilings signed): Base ${SPENT_BASE:-0} wei, Reactive ${SPENT_REACT:-0} wei"
  ;;
status)
  echo "deploy wallet $SIGNER"
  echo "  Base ETH:       $(read_ balance "$SIGNER" --ether --rpc-url "$BASE_RPC")"
  echo "  Reactive REACT: $(read_ balance "$SIGNER" --ether --rpc-url "$REACT_RPC")"
  echo "  FA (Base):      ${FA:-not yet}"
  echo "  HUB (Reactive): ${HUB:-not yet}"
  if [ -n "${HUB:-}" ]; then
    echo "  hub REACT: $(read_ balance "$HUB" --ether --rpc-url "$REACT_RPC"), debt: $(read_ call $SYSTEM 'debt(address)(uint256)' "$HUB" --rpc-url "$REACT_RPC"), clocks made: $(read_ call "$HUB" 'timerCount()(uint256)' --rpc-url "$REACT_RPC")"
  fi
  ;;
*) echo "usage: $0 deploy | status"; exit 1 ;;
esac
