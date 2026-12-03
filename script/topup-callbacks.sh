#!/usr/bin/env bash
# One transfer from the deploy wallet (key read from ../lp-guard/.env.live, never printed or put on a command line):
#   0.0007 ETH into the Shield vault's callback reserve on the Reactive callback proxy (depositTo), so the
#   checks keep running to the end of 12.12 (weekend ticks every 15 min included).
# Refuses to run if the deploy wallet would fall below 0.0001 ETH (kept for the guard / gas).
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; . ../lp-guard/.env.live; set +a
export PATH="/c/Users/User/tools/foundry:$PATH"
R=https://mainnet.base.org
PROXY=0xCc780DdE33f56f55dE778D42c930959374a4a068   # Reactive callback proxy on Base mainnet
SV=0xEa7f8AA81DE0E6eB798467Fd6136C192080308F5      # ShieldVault (from .live-state)
AMT=700000000000000      # 0.0007 ETH in wei
KEEP=100000000000000     # 0.0001 ETH stays on the deploy wallet

grep -q "^SV=$SV$" .live-state || { echo "ShieldVault in .live-state differs from $SV"; exit 1; }
bal=$(cast balance "$LIVE_ADDRESS" --rpc-url $R)
python -I -c "import sys; b,a,k=map(int,sys.argv[1:]); sys.exit(0 if b-a-30000000000000>=k else 1)" "$bal" $AMT $KEEP \
  || { echo "deploy wallet has $(cast from-wei "$bal") ETH: not enough to send 0.0007 and keep 0.0001"; exit 1; }

echo "before: Shield callback reserve $(cast from-wei "$(cast call $PROXY 'reserves(address)(uint256)' $SV --rpc-url $R | cut -d' ' -f1)") ETH"
echo "top up the Shield callback reserve with 0.0007 ETH..."
python -I ../lp-guard/script/send.py $R $PROXY $AMT "$(cast calldata "depositTo(address)" $SV)"

echo "Shield callback reserve: $(cast from-wei "$(cast call $PROXY 'reserves(address)(uint256)' $SV --rpc-url $R | cut -d' ' -f1)") ETH  debt $(cast call $PROXY 'debts(address)(uint256)' $SV --rpc-url $R)"
echo "deploy wallet: $(cast balance "$LIVE_ADDRESS" --ether --rpc-url $R) ETH"
