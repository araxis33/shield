# Shield

**How close is an Aave stock loan on Base to liquidation, and how much USDC saves it?**

Page: **https://araxis33.github.io/shield/**

Aave V4 on Base lets people borrow USDC against tokenized stocks (the Coinbase Equities Hub: AAPLc, AMZNc, GOOGLc, METAc, MSFTc, NVDAc, TSLAc, SPCXc). The stock price feeds stop over the weekend and on US holidays, then print the move all at once. A loan that looked safe on Friday can open below health factor 1 on Monday, and a liquidator takes collateral in that same block.

## Automatic protection (live on Base)

Today this runs as a pilot: one borrower, one vault, NVDAc as collateral and USDC as debt.

The borrower leaves a USDC reserve in their own `ShieldVault` (one vault per borrower) and signs a rule: trigger health factor (≥ 1), target above it (≤ 3), cooldown (≥ 15 min), an optional extra haircut on Aave's price while the market is closed (up to 20 %), a cap per repay, a separate cap for repays called for by the pool price alone, and a total budget the automaton may spend before the borrower signs again.

- **Stress price.** While the stock market is closed (the vault reads one stock feed; a feed older than 2 hours inside Fri 20:00 – Mon 01:30 UTC means closed), each stock counts at the lower of Aave's price (minus the haircut) and the 60-minute TWAP of its Aero pool on Base, for stocks with a configured pool that has enough liquidity and a readable TWAP; otherwise Aave's price minus the haircut. When the market is open, Aave's price is used.
- **Repay.** If the stressed health factor is below the trigger, the vault repays the borrower's USDC debt through Aave's GiverPositionManager, aiming back up to the target, limited by the cap, the reserve and the budget left. Under 1 USDC it does nothing.
- **Timer.** A Reactive Network contract (`ShieldReactive`) is woken by a Reactive cron about every 17 minutes and asks the vault to check: at every tick inside the weekend window, about once an hour (68 min) otherwise. No page or server has to be running. Anyone may also call `protect()`, which can only spend the borrower's reserve on the borrower's own debt.
- **Money.** The reserve moves only vault → Giver → this borrower's debt, or back to the borrower (`withdraw`, `stopAndWithdraw`; `stop` only switches protection off). No admin and no sweep on the reserve. The deployer of `ShieldReactive` can start or stop the timer, point it at a vault and withdraw its REACT; it cannot touch the USDC.

**Pilot rule:** trigger 1.70, target 2.20, cooldown 15 min, haircut 0, cap and budget 1.50 USDC, cap for pool-only repays 0 (in the pilot the pool price sizes a repay but cannot start one on its own).

Live on Base: vault [`0xEa7f8AA81DE0E6eB798467Fd6136C192080308F5`](https://basescan.org/address/0xea7f8aa81de0e6eb798467fd6136c192080308f5#events), Reactive contract `0x5FF990CF05BEef393c27CEec1997B3022D4924ed` on Reactive mainnet. First automatic repay, delivered by the Reactive callback proxy with no manual call: 27 Nov 2026 19:42 UTC, 1.31 USDC repaid; the `Protected` event shows stressed health factor 1.56 before and Aave health factor 2.20 after ([transaction](https://basescan.org/tx/0x160387472d3d50201f759b02d0a6166781e3ec6a803f980db2442c252874d453)).

## Check and repay by hand

The page also works without a vault:

1. Paste any borrower address. The page reads the position from the Spoke at one block: health factor, USDC debt, every collateral with its own collateral factor.
2. **Stress line.** Each stock is also priced from its Aero pool on Base (30-minute TWAP), which keeps trading while the feed is frozen. The page uses the lower of the two prices.
3. **Per stock:** how far that one stock may fall before the health factor reaches 1.
4. **Survive a gap.** Pick a gap (3 / 5 / 10 / 15 %). The page shows the health factor after it and the exact USDC to repay now to stay at 1.05 or above.
5. **Repay** from the borrower's own wallet: approve exactly that amount (plus 0.5 % for interest that accrues while signing), then `Spoke.repay`. The page never holds funds.

## What is checked

- Reads: live Base mainnet (Spoke `0x17905Db0e4A3514467539956c084180616AE7B8D`). The health factor maths matches the Spoke to 4 decimals on every borrower (`research/hf_check.py`).
- Repay path, on a local fork of Base with a real borrower: approve + repay 171.74 USDC took the health factor from 1.02 to 1.10; a partial repay with only 50 USDC in the wallet; a repay larger than the debt takes exactly the debt; a second repay is blocked while the first is unconfirmed (across tabs and reloads; released by the receipt or when the wallet replaced the transaction).
- Fork demo (`script/demo.sh`): the same borrower, the same 4 % gap. Without Shield the liquidator takes the AAPLc; after a $151.60 repay through the page the liquidation is refused (`HealthFactorNotBelowThreshold`). The fork replaces the built-in stock tokens with stubs (`src/demo`), because a local fork cannot run Base's native token code.
- Research behind it: `research/FACTS.md` (feeds frozen every weekend, Base pools lead the Monday print on large moves, 35 liquidations since September).

## Limits

- Only USDC debt on this Spoke, with USDC not enabled as collateral; the page and the vault refuse other positions.
- The vault's closed-market window is fixed (Fri 20:00 – Mon 01:30 UTC). US holidays and daylight-saving shifts are not handled yet; a stale feed outside the window is treated as a data fault and nothing is repaid.
- On the page, a stock without an Aero pool, or whose pool is more than 15 % away from Aave, is stressed at Aave's price only, and the page says so next to the amount. The vault has no 15 % filter: it skips a pool only when its liquidity is too low or its TWAP cannot be read.
- The stress line is a scenario, not a forecast. Not financial advice.
- Shield never trades: it does not buy, sell or swap stocks or any other token. It only repays the borrower's own USDC debt on Aave: by hand from the borrower's wallet, automatically from the borrower's own reserve in the vault.
- An independent project. Not affiliated with or endorsed by Base, Coinbase, Aave, Aero, Reactive Network or any stock issuer. Holding a tokenized stock gives no shareholder rights through Shield.
- You are responsible for using it within the laws that apply to you, including lending rules. The contracts are unaudited; use small amounts.
- The public RPC (`mainnet.base.org`) can be busy; reads retry, a failed read shows nothing rather than a wrong number.

## Run locally

```
cd web && python -m http.server 8612
```

Fork demo: `script/demo.sh up`, then open `http://127.0.0.1:8612/?rpc=http://127.0.0.1:8547` (the `rpc` parameter only works on localhost).

MIT License.
