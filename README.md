# Shield

**How close is an Aave stock loan on Base to liquidation, and how much USDC saves it?**

Page: **https://araxis33.github.io/shield/**

Aave V4 on Base lets people borrow USDC against tokenized stocks (the Coinbase Equities Hub: AAPLc, AMZNc, GOOGLc, METAc, MSFTc, NVDAc, TSLAc, SPCXc). The stock price feeds stop over the weekend and on US holidays, then print the move all at once. A loan that looked safe on Friday can open below health factor 1 on Monday, and a liquidator takes collateral in that same block.

## v2: a vault and a personal timer for every borrower (live on Base and Reactive mainnet)

**Live since 7 Dec 2026. Not audited. Use small amounts.** Open the [page](https://araxis33.github.io/shield/) or the [same page on deftools.xyz](https://deftools.xyz/shield.html), connect the borrower's wallet, allow USDC and press **Protect my loan**. It works for a loan on this Spoke with USDC debt only and USDC not enabled as collateral. It repays within the borrower's reserve, budget and caps, never under 1 USDC, so it lowers the risk of liquidation but cannot guarantee against it.

After the USDC approval, one transaction to `ShieldFactory.create` deploys the borrower's own `ShieldVault` with the rule and the USDC reserve, keeps a small ETH reserve in the vault for Reactive callbacks, swaps ETH for REACT on Base through the router fixed in the factory (the page gets the route from KyberSwap) and bridges the REACT to the vault's own timer address on Reactive. `ShieldTimerHub` on Reactive hears `VaultCreated` and deploys that `ShieldTimer` as a minimal clone (`CREATE2`, address known before deployment); this happens asynchronously, and the timer starts once its subscriptions and fees are paid from that REACT. The timer is driven by Reactive's cron and asks only its own vault to check, no more often than every 10 minutes inside the weekend window (Fri 20:00 – Mon 01:30 UTC) and once an hour otherwise. Each check costs the vault's ETH reserve and the timer's REACT, even when nothing is repaid. The vault logic (stress price, repay, limits) is the one described below for the pilot.

The page then works as a control panel for that vault: reserve, ETH for checks, REACT on the timer, **Change the rule**, add USDC, top up checks or the timer, pause / resume, and **Stop all**, which turns protection off and returns the USDC reserve, and the ETH left after settling with the callback proxy, to the borrower in the same transaction (add USDC only with the **Add to reserve** button: USDC sent straight to the vault address is not counted in the reserve and can never be taken out). When Reactive delivers the vault's `Retired` event, the timer settles its fees and bridges its REACT home by itself, keeping 0.1 REACT for its last fees; if the bridge refuses, the cron retries up to 12 times. After that the borrower (or a withdrawer address set from Base, for smart wallets) can take the REACT out on Reactive.

| Contract | Chain | Address | Sourcify verification |
|---|---|---|---|
| `ShieldFactory` | Base 8453 | `0xDD3FE2AC438EC2ba4146cFB95D855C36298af11D` | [Match](https://repo.sourcify.dev/8453/0xDD3FE2AC438EC2ba4146cFB95D855C36298af11D) |
| `ShieldVault` (first v2 vault) | Base 8453 | `0x7Cba8Ba143afF5e758676Ac179DfD12f35cfa503` | [Match](https://repo.sourcify.dev/8453/0x7Cba8Ba143afF5e758676Ac179DfD12f35cfa503) |
| `ShieldTimerHub` | Reactive 1597 | `0x70481F35b7B889188772439deA06724f596ccd89` | [Exact match](https://repo.sourcify.dev/1597/0x70481F35b7B889188772439deA06724f596ccd89) |
| `ShieldTimer` implementation | Reactive 1597 | `0x3D31d2f483210C2F18C5bF5C63847A97Cffe6b57` | [Exact match](https://repo.sourcify.dev/1597/0x3D31d2f483210C2F18C5bF5C63847A97Cffe6b57) |

Deployments: [ShieldFactory on Base](https://basescan.org/tx/0xb16986f1d16203298f7c7f74b120ff49b83604f680adad83e67996c3ef4291a6), [ShieldTimerHub on Reactive](https://reactscan.net/tx/0x00c867c856700c417c364d8c7b13ba358e4282bf5426e2ee83952e647803d386) (the hub deploys the `ShieldTimer` implementation in the same transaction). Every timer is a 45-byte clone of that implementation.

**Full loop on mainnet, 7 Dec 2026 (UTC).** The first v2 vault protected the same NVDAc loan as the pilot. Base transactions are on that vault; Reactive transactions are the timer's own.

| Time (UTC) | What happened | Base transaction | Reactive transaction |
|---|---|---|---|
| 17:24:10 | The borrower signed `create`: a vault with a 2 USDC reserve and the pilot rule (trigger 1.70, target 2.20); REACT bought and bridged to timer `0x7d2354ef80e0c2D4c285b93b52c9826aF25fA191` on Reactive. | [create](https://basescan.org/tx/0xe68431d444512797ca9669027560473b36de2840216551c66189823edd082427) | [REACT delivered by the bridge, timer subscribes and starts](https://reactscan.net/tx/0xc7d7ff038d30c30bb7ca03e922a9d376d53072b61f3c824cb7dbb31e1d569676) |
| 17:25:32 | First check from the timer, 82 s later, through the Reactive callback proxy: the loan was healthy, the vault logged `Skipped(Healthy)` and spent no USDC (only the check's ETH and REACT fees). | [check](https://basescan.org/tx/0xebd2b93901d55f808f86d22254f64ee4476c160019dec188200e8641bf5f1fae) | [Cron1000 → `CheckRequested` → callback](https://reactscan.net/tx/0x222a0a6e74bfda62c6e35396cb82373f628055753e6a781e3316bf8fb2878c33) |
| 18:22:54 | To see a real repay, the borrower raised the rule to trigger 1.95, target 2.90. | [activate](https://basescan.org/tx/0xc8f5b9048dcd030818d549355f20b685a26b6b5fe27310cefca74e761c42e65f) | — |
| 18:31:53 | **Automatic repay.** The timer woke the vault; the vault repaid 1.092181 USDC of the borrower's debt from the reserve. `Protected`: stressed health factor 1.9055 before, Aave's health factor 2.8999 after. No manual call. | [repay](https://basescan.org/tx/0x46a15d2104bef7b2d7fcfc5bf857717bc9869cc721580351376cd06016253bad) | [Cron1000 → `CheckRequested` → callback](https://reactscan.net/tx/0xc24320eab63d213d803a130ed91b8247436454decce7aa0ae231b2961591e5bf) |
| 18:35 – 18:39 | Rule back to 1.70 / 2.20, 2 USDC added to the reserve, budget set to the whole reserve (2.907819 USDC). | [activate](https://basescan.org/tx/0xd8575bfc334e0442c8dfab56ab4ebee9c479792c40dd4df7bfe025510ba2e2a6), [deposit](https://basescan.org/tx/0xcfd30292e6787e71651e76742e3b08178fa022a37493aa0dde74020283996fe5), [activate](https://basescan.org/tx/0x8d7447a32fc60275dfb8aa4dab2ad7a88015064b7d384007f051b278bf59ee82) | — |
| 18:41:26 | **Stop all.** One `stopAndWithdraw`: protection off, 2.907819 USDC and 0.000494 ETH back to the borrower, vault `Retired`. On Reactive, that `Retired` event woke the timer: it unsubscribed and bridged 94.22 REACT back to the borrower (0.075 REACT left on it for fees). | [stop](https://basescan.org/tx/0xf0633a56e0d19b55aabeb4d037b72f4729695eb57e351f6906f08a9aedf4bd5c) | [`Retired` from Base → `Returned` 94.22 REACT](https://reactscan.net/tx/0x414fcc7b61b5794a000a11cbd1959fabbae183da81812837c45251bdae315e44) |

Tests: unit suites for the timer, hub, vault and the exits, plus fork tests of the factory on live Base contracts (vault and timer addresses predicted before deployment, REACT bridged to the timer's address). The deploy script was rehearsed on forks of Base and Reactive before mainnet.

## Pilot (v1, first version)

The first version runs as a pilot: one borrower, one vault, NVDAc as collateral and USDC as debt, with one Reactive contract deployed by hand.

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
- USDC, or any token other than REACT, sent straight to a vault address stays there for good: the vault has no function that moves it out.
- When Aave's own price already calls for a repay on a weekend, a lower pool price can make that repay larger. The cap per repay, the reserve and the budget still limit it; the separate cap for pool-only repays does not. A vault made on the page allows one repay to use the whole first reserve.
- The vault's closed-market window is fixed (Fri 20:00 – Mon 01:30 UTC). US holidays and daylight-saving shifts are not handled yet; a stale feed outside the window is treated as a data fault and nothing is repaid.
- On the page, a stock without an Aero pool, or whose pool is more than 15 % away from Aave, is stressed at Aave's price only, and the page says so next to the amount. The vault has no 15 % filter: it skips a pool only when its liquidity is too low or its TWAP cannot be read.
- The stress line is a scenario, not a forecast. Not financial advice.
- Shield never trades stocks or USDC: it only repays the borrower's own USDC debt on Aave: by hand from the borrower's wallet, automatically from the borrower's own reserve in the vault. Its one swap (v2) is the small ETH → REACT purchase, set when the borrower creates or tops up the vault, that pays the timer's checks on Reactive Network.
- An independent project. Not affiliated with or endorsed by Base, Coinbase, Aave, Aero, Reactive Network or any stock issuer. Holding a tokenized stock gives no shareholder rights through Shield.
- You are responsible for using it within the laws that apply to you, including lending rules. The contracts are unaudited; use small amounts.
- The public RPC (`mainnet.base.org`) can be busy; reads retry, a failed read shows nothing rather than a wrong number.

## Run locally

```
cd web && python -m http.server 8612
```

Fork demo: `script/demo.sh up`, then open `http://127.0.0.1:8612/?rpc=http://127.0.0.1:8547` (the `rpc` parameter only works on localhost).

MIT License.
