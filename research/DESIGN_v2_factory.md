# Shield v2 — anyone can protect their own Aave stock loan (design, 01.12.2026)

Goal: a borrower with a USDC loan against tokenized stocks on the Aave V4 Equities Hub (Base) opens the page,
connects a wallet and switches on automatic weekend protection by themselves, in 3 signatures, with no
action from us. Deadline: live on Base by 04.12, contest submission 11.12.

## What stays (v1, live since 27.11, audited by Codex in several rounds)
`ShieldVault` logic: stress price (lower of Aave price minus haircut and 60-min Aero TWAP while the market is
closed), rule (trigger, target, cooldown, haircut, maxRepay, maxAeroRepay), reserve, budget, repay through Aave's
GiverPositionManager, `protect()` public, `protectByReactive()` for the Reactive callback, withdraw/stop/stopAndWithdraw.
Money paths unchanged: reserve -> Giver -> this borrower's debt, or reserve -> borrower.

## Changes

### 1. ShieldVault v2 (minimal diff)
- Constructor gets `(user, rule, budget)` from the factory and is `payable`. If `rule.triggerHF != 0` it validates
  the rule exactly as `activate` and sets `active = true`.
- New `initialDeposit` path: the factory transfers USDC from the user to the vault (user approved the factory),
  then calls `vault.credit()` which can only be called once, only by the factory, and credits
  `balanceOf(this) - reserve` (what actually arrived). Alternative considered: user approves the vault address
  before it exists (CREATE2 predicted address). Rejected: one more concept to explain.
- `msg.value` of the constructor goes to the Reactive callback proxy as this vault's callback reserve
  (`depositTo(address(this))`), so each vault pays for its own timer checks on Base.
- New `topUpChecks()` payable, anyone: adds to this vault's callback reserve.
- Everything else byte-for-byte v1.

### 2. ShieldFactory (Base)
- Immutable config: Spoke, Giver, USDC, Sugar, Aero CL factory, callback proxy, Reactive RVM id,
  feed reserve (NVDAc), min pool liquidity, and the list of (stock reserve id, Aero USDC pool) for all 8
  Equities Hub stocks that have a pool (zero = Aave price only).
- `create(Rule rule, uint256 budget, uint256 deposit) payable returns (address vault)`:
  one vault per user (`vaultOf[msg.sender]`, revert if exists and not retired),
  `new ShieldVault{value: msg.value}(..., msg.sender, rule, budget)`, transferFrom user -> vault `deposit`,
  `vault.credit()`, emit `VaultCreated(user, vault)`.
- Requires `msg.value >= MIN_CHECK_RESERVE` (e.g. 0.0005 ETH, ~2 weeks of checks; to be measured).
- No owner, no admin, no fees. The factory never holds funds after `create` returns.

### 3. ShieldHub (Reactive Network) replaces ShieldReactive
- Subscribes to Cron (as v1) and to `VaultCreated` of the factory on Base (chain 8453).
- `react`: on `VaultCreated` -> push the vault into `vaults[]` (RVM state). On a Cron tick -> same pace rules as v1
  (every tick in the weekend window, ~hourly otherwise) -> one `requestCallback(protectByReactive)` per vault.
- Optional: subscribe to vault `Stopped` to skip stopped vaults (saves the vault's own callback ETH).
- **NO OWNER (owner's decision 01.12: "users pay for everything; the tool must not stop if we stop paying").**
  No `deployer`, no `setVault`, no `stop`, no `withdraw`. Subscriptions (Cron + `VaultCreated`) are made in the
  constructor, pace constants are immutable. Nobody, including us, can switch it off or take its REACT.
- Anyone can keep it alive: `receive()` accepts REACT and immediately tries `_coverDebt()`; public
  `coverDebt()` callable by anyone (in v1 `_coverDebt` is internal only).
- REACT for the hub is paid by users (see "Timer funding"); each vault's Base-side callback gas is paid from its
  own callback reserve.

### 4. Timer funding by users (checked live 01.12 before writing code)
- Reactive Bridge on Base `0xe68eAD313A33A78E0B00e25aE22800D4455cd5C8` (source verified on Sourcify):
  `bridge(uint256 uniqueish, address recipient, uint256 amount) payable` — `recipient` is any address on Reactive,
  sender is `msg.sender`. Requires `msg.value >= block.basefee * gas_fee()` (gas_fee = 2,000,000; at basefee
  5e6 wei = 0.00001 ETH, excess refunded), REACT approve to the bridge. If delivery on Reactive fails, the bridge
  sends a DeliveryRejection and returns the tokens to the sender on Base.
- REACT on Base: `0xeDAcC73AE9f73235934f72a43388404E4a2C4A24` (read from bridge storage, symbol REACT).
- KyberSwap quote 01.12: 0.0001 ETH -> 99.4 REACT ($0.171 in, $0.170 out), 0.001 ETH -> 995 REACT; swap gas ~$0.006.
- Hub consumption v1 (one vault): ~1.7 REACT/day, so $0.17 from one user ~ 2 months of the shared timer.
  Per-vault extra cost on Reactive to be measured in the fork/live test (one callback request per vault per tick).
- Page flow "Fund the timer" (on create, optional, and later from the dashboard when the hub runs low):
  Kyber swap ETH -> REACT, approve REACT to bridge, `bridge(random, HUB, amount)` with fee value.
  Batched in one confirmation with `wallet_sendCalls` where the wallet supports it, else 3 signatures.
  Dashboard shows hub REACT balance and days left at the measured rate (read on Reactive RPC).
- Initial hub REACT at deploy: sent by us once through the same path (the constructor needs REACT to subscribe).

## Page (web/index.html)
Connect wallet -> read position (exists) -> "Protect my loan": suggested rule from the position
(trigger = max(1.3, current stress HF - 0.3)? target = trigger + 0.5, cooldown 15 min, haircut 0,
maxRepay = budget = reserve), reserve suggestion = USDC to survive a 10 % gap (exists on page) ->
step 1 Aave: `setUserPositionManager(Giver, true)` (exists), step 2 USDC approve factory, step 3 `create`
with ETH for checks. Then a dashboard: status, last check (Skipped/Protected events), repays with Basescan links,
reserve, budget, check-reserve days left, buttons Top up / Stop / Stop and withdraw.

## Questions for review
1. Reactive: is RVM-state vault list from origin-chain events + one callback per vault per tick sound?
   Limits on callbacks per react() / gas? Who pays what (REACT vs callback proxy debt) and what happens to a
   vault whose callback reserve runs out (debt blocks callbacks to that recipient only?).
2. Factory deploying vault with `new` (vault initcode 13.4 KB): any problem? CREATE vs CREATE2.
3. credit() pattern vs alternatives — any way to steal or double-credit?
4. One vault per user + AbstractCallback `rvm_id`: the vault must accept callbacks only from our hub. Correct way.
6. Ownerless hub: what breaks if it can never be stopped or changed (bug in pace logic, Cron topic change,
   vault list growth / gas per tick with many vaults, spam vaults created only to burn the shared REACT)?
   Is "one vault per user + MIN_CHECK_RESERVE" enough against spam, or must the hub skip vaults with no
   callback reserve / stopped vaults?
7. Funding path: any risk in swap -> approve -> bridge(recipient = hub) from the user's wallet (refund on
   rejection goes to the user, fee refund, Kyber route to a thin REACT pool)?
5. What is missing for a stranger to trust it (verification, no admin, events) and for it to work end to end on
   mainnet (24 KB, gas, addresses)? What should wait until after the contest?

## Codex round 1 (01.12) — decisions (each checked against v1 code and dev.reactive.network/economy, callback-contracts)
Confirmed in docs: reactive tx gas cap 900,000; min callback gas 100,000; callback first arg = address of the
reactive contract that requested it (v1 vault `_CALLBACK_SENDER` = ShieldReactive, live since 27.11);
`depositTo()` credits reserves and clears debt first; direct transfer only raises balance; `_coverDebt()` pays all or reverts.

D1. **Per-vault paid checks (no shared free-riding).** Hub keeps `checksLeft[vault]`; a tick schedules only vaults
    with checksLeft > 0 and decrements. Credits come ONLY from authenticated factory events on Base:
    `VaultCreated(user, vault, reactBridged)` and `ChecksFunded(vault, payer, reactBridged)`;
    checks = reactBridged / REACT_PER_CHECK (immutable, set from the measured marginal cost + margin).
D2. **REACT payment inside the factory, keeps 3 signatures.** `create(rule, budget, deposit, swapData, minReact) payable`
    and `fundChecks(vault, swapData, minReact) payable` (anyone): msg.value = callback reserve + swap ETH + bridge fee.
    Factory calls ONLY the fixed KyberSwap router with page-built calldata (recipient = factory), measures REACT
    balance delta >= minReact, approves exactly that to the fixed Bridge, `bridge(uniq, HUB, amount)`, emits event.
    Factory approves nothing else, holds nothing after the call (rejection refund risk: documented).
D3. **Hub receive():** accept unconditionally, then `try SYSTEM.depositTo{value: msg.value}(address(this))` in a
    catchable way; public `coverDebt()` too. Bridge delivery to the hub tested live with a small amount before launch.
D4. **Bounded scheduler:** `vaults[]` + persistent cursor, at most MAX_PER_TICK callbacks per react() (measured to
    stay well under 900k), round-robin; per-vault due time; one failing vault cannot revert the batch.
D5. **Stopped vaults:** hub subscribes to `Stopped`/`Activated` of registered vaults only (authenticated by registry);
    stopped vaults are skipped and keep their checksLeft.
D6. **Deployment order (address cycle):** predict hub address from our Reactive deployer nonce -> deploy factory on
    Base with HUB = predicted -> deploy hub with FACTORY address and REACT value -> verify predictions before opening.
D7. **Factory:** plain CREATE; `credit()` credits the factory transfer's balance delta; vaultOf set before external
    calls; nonReentrant; whole create reverts on any failure. Measure runtime sizes vs 24,576 and full create() gas.
D8. **Page defaults valid:** target <= 3e18, explicit conservative maxAeroRepay, budget; reject unsupported positions
    before any approval; show overdue checks, checksLeft, callback reserve, exhausted budget/reserve, revoked Giver;
    buttons Check now (protect), Fund checks, Top up, Activate again, Stop, Stop and withdraw.
Deferred after launch: clones, analytics, migration, custom routers.

## Owner's decision 01.12 (page wording)
Unauthorized-callback billing (Reactive platform property) is NOT described on the page — it would be misread.
The page says plainly: automatic checks run while the vault's check reserve (ETH) and paid checks are funded;
the owner keeps them topped up. The dashboard shows both balances prominently, warns when low (days left),
and has one-click Top up / Fund checks. Manual Protect always works.
