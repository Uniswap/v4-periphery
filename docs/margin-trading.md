# Uniswap v4 Margin Trading — Protocol & Integration Guide

A periphery that lets a user open a leveraged spot position in a single transaction by composing a
Uniswap v4 swap with a borrow/supply against an external lending protocol. Four venues are integrated
today (Morpho Blue, Aave v3, Aave v4, and Compound v3), all behind the same router; the caller selects
the venue per call by passing the matching adapter. This document explains how the system works and how
to integrate with it from both smart contracts and a front end.

---

## 1. Overview

A "margin" position is leveraged spot exposure:

1. Borrow the **debt** token from the lending protocol.
2. Swap the **debt** token into the **collateral** token (exact-output).
3. Supply the collateral (your equity plus the bought amount) to the lending protocol.

The sequence runs inside one `PoolManager` unlock using v4 flash accounting, which lets us swap debt tokens we don't have yet for the collateral we'll use to borrow it. The result is a position that is **long the collateral token and short the debt token**, at a leverage chosen by the caller and bounded only by the maximum LTV of the chosen market.

The swap itself routes through the **Universal Router** (the `ROUTE_SWAP` action), so liquidity can be sourced across v2, v3, and v4 rather than a single v4 pool. Because the Universal Router self-settles its own swap, the router wraps the call in a flash-take envelope: it flash-takes the input from the PoolManager, funds the Universal Router to spend exactly what the swap costs (a scoped Permit2 allowance = `maxDebtIn`/`maxCollateralIn`), and settles the unspent flash-take (the swap's cost is what Permit2 actually pulled from the router, input the route returns to the router is credited back, and a pre-existing balance on the router is left untouched, never swept into the settle), leaving the same net delta a native v4 swap would, so the surrounding borrow/supply/settle are unchanged. You supply the route: `increasePosition`/`decreasePosition` take the Universal Router `routeCommands`/`routeInputs` you build off-chain (see §6.5), and the router only requires that the route delivers the bought output to your account (enforced by `ASSERT_ACCOUNT_BALANCE`) and stays within the `maxDebtIn`/`maxCollateralIn` cap, and it does not trust the route's internals. The Universal Router is supplied per call - in `IncreaseParams`/`DecreaseParams` for the curated flows, and as the first field of the `ROUTE_SWAP` action for `execute` plans - rather than fixed at deployment; it must be non-zero on the swap path (the call reverts `UniversalRouterNotSet` otherwise) and must expose `executeNested` (Universal Router 2.3.0 or later): the route runs inside the margin router's own PoolManager unlock, which plain `execute` refuses for a `V4_SWAP` (`NestedExecutionNotPermitted`). Because the Universal Router is a per-call argument, different calls can point at different Universal Router deployments, so callers can adopt an improved or newer Universal Router over time without redeploying the margin router.

Each user's position lives in their own **`MarginAccount`** — a minimal, soulbound contract that is
itself the borrower/supplier in the lending protocol. The **`MarginRouter`** orchestrates the flows
and is the trusted manager of every account it deploys. A **lending adapter** (`MorphoLendingAdapter`
for Morpho Blue, `AaveLendingAdapter` for Aave v3, `AaveV4LendingAdapter` for Aave v4,
`CompoundV3LendingAdapter` for Compound v3) translates protocol-agnostic intents into the concrete
calls the account executes. All implement the same `ILendingAdapter` surface, so the router flows are
identical regardless of venue.

---

## 2. Architecture

```
   User / EOA / integrating contract
        │  increasePosition · decreasePosition · addCollateral · execute
        ▼
  ┌─────────────────┐  unlock + exact-out swap   ┌────────────────────┐
  │  MarginRouter   │ ─────────────────────────▶ │  v4 PoolManager    │
  │ (manager of all │  equity pull (Permit2)     ├────────────────────┤
  │  accounts;      │ ─────────────────────────▶ │  Permit2 · WETH9   │
  │  no governance) │  supply/borrow/repay/...   └────────────────────┘
  └───────┬─────────┘
          │ drives primitives (router is the manager)
          ▼
  ┌─────────────────┐   encode* (view)    ┌────────────────────┐
  │ MarginAccount   │ ──────────────────▶ │  LendingAdapter    │
  │ (per-user clone,│  self-call          │  (stateless;       │
  │  soulbound)     │ ──────────────────▶ │   decodes the key) │
  └───────┬─────────┘  onBehalf = account └──────────┬─────────┘
          │                                          │ reads + oracle price
          ▼                                          ▼
  ┌────  Morpho Blue / Aave v3 Pool / Aave v4 Spoke / Compound v3 Comet  ────┐
```


| Contract               | Role                                                                                                                                                                                                                                         |
| ---------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `MarginRouter`         | The entry point. Builds and runs each flow inside a `PoolManager` unlock. Inherits `V4Router`, `ReentrancyLock`, `Permit2Forwarder`, `Multicall_v4`, `NativeWrapper`, and the account factory. The router is the `manager` of every account. |
| `MarginAccount`        | A per-user clone (Solady clone-with-immutable-args). It is the lending counterparty (`onBehalf == account`), so it acts as itself and needs no delegated authorization. Owner and manager are baked into bytecode (soulbound).               |
| lending adapters       | Stateless singleton encoders. The caller names the venue market with a `Market` key (the `(collateral, debt)` pair plus adapter-decoded `data`), which the adapter validates against the live venue on every call; there is no routing table and no owner. `MorphoLendingAdapter` targets Morpho Blue; `AaveLendingAdapter` targets the Aave v3 Pool; `AaveV4LendingAdapter` targets a single Aave v4 Spoke; `CompoundV3LendingAdapter` targets a single Compound v3 Comet (its base token is the only borrowable debt). Each returns the `Call { value, data }` sequence the account performs against its `lendingProtocol()` and holds no funds. The caller picks a venue by passing the matching adapter. |
| `ILendingAdapter`      | The protocol-agnostic surface the router and account depend on. New lending protocols are supported by new adapters.                                                                                                                         |
| value types            | `Market` (the `(collateral, debt)` pair plus adapter-specific `data`), `Ltv` (WAD ratio).                                                                                                                      |


---

## 3. Core concepts

### 3.1 Markets and direction

A position is described by a `Market`:

```solidity
struct Market {
    Currency collateral; // supplied to the lending market
    Currency debt;       // borrowed from the lending market
    bytes data;          // adapter-specific: pins the pair to one concrete venue market
}
```

**Direction is set entirely by the pairing.** You are long the collateral and short the debt. There
is no separate long/short flag — the two are the same information:


| Goal               | Market                                 | Resulting position  |
| ------------------ | -------------------------------------- | ------------------- |
| Long WETH vs USDC  | `Market(collateral: WETH, debt: USDC)` | hold WETH, owe USDC |
| Short WETH vs USDC | `Market(collateral: USDC, debt: WETH)` | hold USDC, owe WETH |


The swap mechanic is identical in both cases (borrow debt, buy collateral, supply collateral); only
which token sits in `collateral` vs `debt` differs. The `Market(collateral, debt)` shorthand used in
this guide's prose names the pair only; a real key also carries the adapter-specific `data` described
below, which pins the pair to one concrete venue market. `Currency` is the v4 currency type
(`Currency.wrap(tokenAddress)`); native ETH is `Currency.wrap(address(0))`, but margin markets are
ERC-20 only (use WETH).

**Market selection is permissionless.** Adapters hold no routing table and no owner: any market the
venue has is routable, and the caller pins the pair to a concrete venue market through `data`, which
the adapter decodes and validates against the live venue on every encode and read (there is no
registration step, and nothing to re-point). The encoding is defined per adapter:

| Adapter                    | `Market.data`                                                    | Validated on every call                                                                                   |
| -------------------------- | ---------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------- |
| `MorphoLendingAdapter`     | `abi.encode(address oracle, address irm, uint256 lltv)`          | the `MarketParams` `(debt, collateral, oracle, irm, lltv)` is a created Morpho Blue market                 |
| `AaveLendingAdapter`       | empty (`""`); Aave v3 keys a market by the asset pair            | both assets are live Aave reserves                                                                        |
| `AaveV4LendingAdapter`     | `abi.encode(uint256 collateralReserveId, uint256 debtReserveId)` | each reserve exists on the Spoke, its `underlying` is the named currency, and both share a Hub            |
| `CompoundV3LendingAdapter` | empty (`""`); a Comet market is the collateral asset             | `debt` is the Comet base token and `collateral` is a listed Comet collateral asset                        |

A key of the wrong shape reverts `InvalidMarketData(length)`; a key the venue has no market for
reverts `MarketNotSupported(collateral, debt)` (Aave v4 and Compound add `ReserveMismatch` /
`HubMismatch` / `DebtNotBaseToken` for a key whose fields disagree with each other). Adapters require
the canonical length, so one market has exactly one key encoding. `isSupportedMarket(market)` is the
non-reverting form of the same check, for validation before a transaction is built. Because anyone can
name any market, **the caller vets the market it names**: on Morpho Blue in particular, market creation
is itself permissionless, so the oracle, IRM, and LLTV are whatever the creator chose (see §9).

Which venue serves a pairing depends on which markets each protocol lists:

- **Long ETH** is `Market(collateral: WETH, debt: USDC)`. It is available on Morpho (the canonical
WETH/USDC market key is listed in §10) and also works on Aave v3 and Aave v4.
- **Short ETH** is `Market(collateral: USDC, debt: WETH)`. It is served by Aave v3 and Aave v4 today;
no Morpho market exists for this pairing on mainnet. See §8 for the venue-selection and short-ETH
walkthrough.
- **Long UNI** is `Market(collateral: UNI, debt: USDC)`, served by Compound v3. A Comet borrows only
its single base token, so the Compound adapter's debt is always USDC (the cUSDCv3 base) and its
collateral is any Comet collateral asset (UNI here).

### 3.2 The MarginAccount

- **One account per `(owner, subId)`.** `subId` is a caller-chosen index so one address can hold many
independent positions. The address is deterministic: `router.accountOf(owner, subId)` returns it
whether or not it has been deployed yet.
- **One Aave position per account.** Aave (v3, and a given v4 Spoke) tracks health and reserve
balances across the whole account, not per `(collateral, debt)` pair, so each Aave position must live
in its own `(owner, subId)` account: open a second Aave market under a *new* `subId`, never the same
one. The router does not enforce this. Re-using a `subId` for two markets on the same Aave deployment
blends their collateral/debt and can make a later `decreasePosition` (partial or full close) revert or
withdraw collateral still backing the other debt. Morpho markets are isolated per market key, so two
Morpho markets on one account do not blend; still, the router's `PositionUpdated` snapshots are keyed
per `(account, collateral, debt, marketData)`, so keep one market per `subId` for clean accounting.
- **Soulbound.** The owner and the manager (the router) are baked into the clone's bytecode at
deployment. There is no initializer and no transfer path.
- **Self-custody with a manager.** The account's fund-moving primitives (`supplyCollateral`,
`withdrawCollateral`, `borrow`, `repay`, `sweep`) are callable only by the **manager (router)** or
the **owner**. The `to` the caller names on a withdrawal, borrow, or sweep must be the manager or
owner, so no caller can redirect funds to a third party; the venue-side recipient inside an adapter's
calldata is trusted (§9), which is the one power a hostile adapter has. `sweep` takes any currency,
`address(0)` included:
it is the only way native value leaves an account, since the withdraw and borrow primitives are
pinned to the market's ERC-20 currencies.
- **Owner escape hatch.** `execute(adapter, callData)` is owner-only and forwards a call to the
adapter's lending protocol as the account. This lets the owner manage or exit a position directly on
the lending protocol without the router (for example if the router is paused or an adapter is
removed), subject to what the venue itself still allows: a Comet collateral asset that governance has
removed cannot be withdrawn by any Comet call until it is listed again (§9).

### 3.3 Lending adapter and adapter trust

The adapter is an **encoder**: each `encode`* returns a sequence of `Call { value, data }`, and the
account performs each one, in order, against the adapter's declared `lendingProtocol()` as itself with
a regular call (never a delegatecall). A step that takes more than one venue call is simply a longer
sequence: both Aave adapters encode the supply followed by the venue's explicit collateral enable, while
Morpho and Compound encode the supply alone. The encode surface is `encodeSupplyCollateral`,
`encodeWithdrawCollateral`, `encodeBorrow`, and `encodeRepay`; a repay encoder returns an empty sequence
when there is nothing to repay, which the account skips. The adapter is **caller-chosen on
every call, with no allowlist and no router governance**: you pass the adapter (the venue) and the
`Market` key (§3.1) together, and the caller, or the app that built the transaction, is responsible for
both. This is safe for everyone else because the router only ever operates on the caller's own account
(derived from the authenticated caller and `subId`), so a hostile adapter can reach that account and
nothing more, a power the owner escape hatch already grants outright (see §9). The account's durable
guarantees are that it calls only the adapter's declared lending protocol, acts as its own `onBehalf`,
and validates the recipient it is handed; the recipient the adapter writes into the venue call is
trusted (see `ILendingAdapter`), which is exactly why a hostile adapter can move that one account's
funds. A position can always be unwound with the same adapter it was opened with; nothing router-side
can be switched off.

### 3.4 Leverage and LTV

Leverage is expressed through the swap sizing, not a separate parameter. For equity `E` (in collateral
units) and target leverage `L`:

```
totalCollateral = E * L
collateralToBuy  = totalCollateral - E = E * (L - 1)
debtBorrowed    ≈ collateralToBuy priced in the debt token
```

Because both legs are valued at the lending market's oracle price, the resulting loan-to-value is
approximately price-independent in token-ratio terms:

```
LTV ≈ collateralToBuy / totalCollateral = (L - 1) / L
```

So 2x ≈ 50% LTV, 3x ≈ 67% LTV, 4x ≈ 75% LTV. The lending market enforces its own borrow limit at
borrow time, so an open that would exceed it reverts. That limit is not always `maxLtvWad`: Aave v3 gates
a borrow on the account's weighted `ltv` and Compound v3 on the asset's `borrowCollateralFactor`, both
below the liquidation threshold or factor that `maxLtvWad` returns, so an open sized just under
`maxLtvWad` reverts on those venues. Size opens against the venue's borrow limit. Both flows
also accept a caller-supplied `maxLtvAfter` bound on the resulting LTV, asserted after the position
settles: it is optional on `increasePosition` (zero skips the check, so callers relying only on
`maxDebtIn` are unaffected) and mandatory on a partial `decreasePosition` (a zero bound there reverts
`LtvBoundRequired`). A supplied (non-zero)
bound must be able to bind — strictly below `1e18` (100%); a value at or above 100% can never be
exceeded by a real LTV, so it would silently disable the check and is rejected with `IneffectiveLtvBound`.
Because an open sizes on the pool while liquidation uses the venue oracle, `maxLtvAfter` lets a caller bound leverage by
health, not just by swap input, so adverse inclusion cannot land a fresh position near the
liquidation LTV. It is a health backstop on top of the swap cap, not a substitute for a tight one:
whatever slippage the cap admits is still paid, and only the resulting LTV is bounded. `Ltv` is a WAD
value (`1e18 == 100%`).

### 3.5 Equity: Permit2 vs native ETH

Equity (the collateral you contribute) can be provided two ways:

- **ERC-20 via Permit2.** The router pulls `equity` collateral from the caller through Permit2. The
caller must (1) approve Permit2 to spend the token (`ERC20.approve(PERMIT2, ...)`, once per token)
and (2) grant the router an allowance in Permit2 (`Permit2.approve(token, router, amount, expiration)`,
or a signed `PermitSingle` forwarded through the router). See §6.2 and §7.2.
- **Native ETH.** Send `msg.value` with the call; the router wraps it to WETH and credits the account.
The market collateral must be WETH (`NativeCollateralMismatch` otherwise). When `msg.value > 0` the
`equity` field is ignored.
- **Chains without a wrapped native.** The native path exists only where the router was deployed with
a canonical 1:1 WETH9. On a chain without one the router is deployed with `weth9 = address(0)` and
every native path (`msg.value` equity, `WRAP`, `UNWRAP`) reverts `NativeNotSupported`; provide equity
through Permit2 as ERC-20. Arc is the motivating case: native USDC (`msg.value`, 18 decimals) and the
ERC-20 USDC predeploy (6 decimals) are two views of one balance with nothing wrapping between them,
so there is no 1:1 wrapper to deploy with. The suite works purely in the 6-decimal ERC-20 view there
and never mixes the two.

### 3.6 Slippage and deadlines

A curated position swap is an **exact-output** swap you route through the Universal Router
(`routeCommands`/`routeInputs`); the route can source liquidity across v2/v3/v4:

- `maxDebtIn` (open/increase) / `maxCollateralIn` (close/decrease) is the **mandatory, binding**
slippage bound: the absolute cap on the swap input. The router flash-takes up to this amount and grants
the Universal Router a Permit2 allowance of exactly that much, so it binds regardless of what the
route's own `amountInMaximum` says. Derive it from a quote, not spot price: a cap far above the quote is
a loss budget that adverse inclusion can spend in full. The flash-take is capped at
the PoolManager's balance of the input token, so a cap above that inventory still bounds the route, but
a route that needs more than the inventory fails; size it as a realistic slippage cap, not an
arbitrary large value.
- **Every routed swap draws its input from the PoolManager, whatever pools the route trades through.**
An increase flash-takes the debt token and a decrease or close flash-takes the collateral token, even
when the route swaps only through Uniswap v2 or v3. A position opened through a v2 or v3 route in a
market whose collateral the PoolManager holds little of can therefore not be decreased or closed through
`decreasePosition` once the route needs more collateral than the PoolManager holds. Offer only markets
whose collateral and debt tokens the PoolManager holds in depth (read each token's `balanceOf` on the
PoolManager), and before an open check that the PoolManager's collateral balance covers the collateral a
close would sell. A position caught this way still exits without the swap: repay from the wallet with an
`execute` plan (`PULL_TO_ACCOUNT` of the debt token, then `ACCOUNT_REPAY` and
`ACCOUNT_WITHDRAW_COLLATERAL`, as in §8.1's repay-only plan), or act through the owner escape hatch.
- Any per-hop price bound (e.g. v4's `minHopPriceX36`) is encoded **inside your route**, not passed as a
separate param.
- **Route postcondition: unspent input returns to the margin router.** The router measures what your
route spent as what Permit2 actually pulled from it (`maxIn` minus the allowance left after the call),
and credits input that comes back to the router in the input currency against that spend. Draw only
what the swap needs, or return the change to the router: a route that pulls the whole cap into the
Universal Router first (for example `PERMIT2_TRANSFER_FROM` of `maxIn`) must send the remainder back to
`MSG_SENDER`. A WETH-through-native route (pull WETH, `UNWRAP_WETH`, swap against a native pool, wrap the
change) must end with `WRAP_ETH(MSG_SENDER, CONTRACT_BALANCE)`, not `WRAP_ETH(account, ...)`. Change that
a route sends to the active account is swept back to the router and credited (the router compares the
account's balance of the input before and after the route and moves only the in-route increase, so a
balance the account already held is never touched), but the `MSG_SENDER` shape is the documented one,
and in an `execute` plan that runs `ROUTE_SWAP` before `SET_ACCOUNT` there is no active account, so
nothing is repatriated there. **Leave nothing on the Universal Router.** The router counts only what
comes back to it or the account; a balance the route leaves on the Universal Router itself (for example
the excess of an exact-input leg that pays an exact-output leg) is lost to whoever calls the Universal
Router's public `SWEEP` next. Pay each leg by pulling from the margin router only what it spends (as
`SETTLE` with an explicit amount does), and send any other leftover token to the account.
- **A route that consumes no input funds nothing.** The curated increase borrows, and the partial
decrease withdraws, exactly what the swap owed the pool. A route that delivers its output at zero cost
(a free fill, or a swap paid by input that already sat on the Universal Router and came back with the
change) leaves nothing owed, so the venue leg is skipped rather than sent as a zero-amount call, which
Morpho, Aave v3 and Aave v4 reject. The position then carries less debt than asked, still bounded by
`maxLtvAfter`. This is also what makes pre-funding a shared Universal Router pointless: a pre-fund that
a route sweeps back pays for the swap instead of reverting it, and whatever exceeds the cost stays on
the router (or, on a decrease, goes to the caller with the rest of the payout).
- **Prefer explicit `SETTLE` amounts in Universal Router routes.** A `SETTLE` with `OPEN_DELTA` pays
whatever the Universal Router owes at that point, while an explicit amount pays exactly what you
intended. The router also refuses to start a route while the Universal Router already owes the pool in
the input currency (`UniversalRouterDeltaNotZero`), so a delta left by an earlier action or a hook
cannot be paid out of your allowance.
- `deadline` is a Unix timestamp; the call reverts (`DeadlinePassed`) if `block.timestamp` exceeds it.
- **Position swaps are all-or-nothing on amount.** An exact-output swap can partially fill on a thin
pool. After the routed swap, both the increase and the decrease/close assert the account received the
requested output (`ASSERT_ACCOUNT_BALANCE`) and revert (`IncompleteFill`) otherwise, rather than acting
on a smaller amount (an open that under-filled would open a smaller position; a close that under-bought
the debt would fail the repay opaquely). Your route MUST deliver the bought output to your MarginAccount
and draw the input from the router as payer via Permit2; the guards above make a wrong route fail
loudly rather than silently.

---

## 4. Operations

All entry points operate on the caller's own account, derived from the authenticated caller and
`subId`; an account address is never accepted from calldata.


| Operation                    | Params                | Effect                                                                                                                                                                       |
| ---------------------------- | --------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `increasePosition` (payable) | `IncreaseParams`      | Deploys the account if needed, pulls equity, opens a leveraged position. Calling again on an account that already holds a position adds leverage to it; set `equity = 0` and send no value for a pure leverage increase. Optional `maxLtvAfter` bound. |
| `addCollateral` (payable)    | `AddCollateralParams` | Supplies more collateral without changing debt (delevers / improves health). No swap.                                                                                        |
| `decreasePosition`           | `DecreaseParams`      | Partial delever: repays `debtToRepay` by selling collateral, position stays open, enforces `maxLtvAfter`. A **full close** is `debtToRepay == type(uint256).max`: repay all debt, withdraw all collateral, return the residual (realized PnL) to the caller (a zero-debt position is withdrawn directly with no swap, deploying the account first if collateral was supplied to its address before it existed; `maxLtvAfter` ignored). |
| `execute` (payable)          | `bytes, uint256`      | Runs an arbitrary caller-supplied plan of routing + margin actions in one unlock. The general-purpose counterpart to the curated entries; see §4.1. |


**Increase mechanics:** swap debt → `collateralToBuy` collateral (exact-out, input capped by
`maxDebtIn`) → assert full fill → take to the account → supply the account's full collateral balance →
borrow the debt owed → settle → assert `maxLtvAfter` (skipped when zero).

**Full-close mechanics** (`decreasePosition` with `debtToRepay == type(uint256).max`): swap collateral
→ exactly the current debt (exact-out, input capped by `maxCollateralIn`) → assert full fill → take to
the account → repay all (a venue-resolved full repay that leaves no dust) → withdraw all collateral →
settle → return the residual collateral delta to the caller.

**Partial-decrease mechanics:** swap collateral → `debtToRepay` → assert full fill → repay → withdraw
the collateral the swap consumed → settle → assert the resulting LTV is `<= maxLtvAfter`.

### 4.1 The `execute` entrypoint (advanced)

The curated entries above are fixed plans. `execute(bytes unlockData, uint256 deadline)` is the
general-purpose counterpart: it runs an **arbitrary** caller-supplied plan of v4 routing actions and
margin account actions in a single `PoolManager` unlock. Everything the curated flows do internally
is available as composable opcodes, plus flows they cannot express — adjusting margin and leverage
together, migrating collateral between sub-accounts, paying equity in a token other than the
collateral (convert it in the same plan), or repaying from the wallet.

`unlockData` is `abi.encode(bytes actions, bytes[] params)`: `actions` is the packed opcode string and
`params[i]` is the ABI-encoded parameters for `actions[i]`. The opcodes are the inherited v4 routing
set (swap / settle / take, and `SWEEP` / `WRAP` / `UNWRAP`) plus the margin opcodes:

| Opcode                       | Purpose                                                                                     |
| ---------------------------- | ------------------------------------------------------------------------------------------- |
| `SET_ACCOUNT(subId)`         | Bind the active account for subsequent account-scoped actions. Derived from the authenticated caller and `subId`, never from calldata. May appear multiple times (multi-sub-account plans). |
| `PULL_TO_ACCOUNT(currency, amount, payerIsUser)` | Move a token into the active account: pulled from the caller via Permit2 (`payerIsUser = true`) or from the router's own balance (`false`). Enables repay-from-wallet and native equity (`WRAP` first, then pull from the router's balance). The currency is not inspected; see item 5 below for native value and addresses without code. |
| `ACCOUNT_SUPPLY_COLLATERAL` / `ACCOUNT_BORROW` | Supply/borrow on the active account with the encoded (caller-chosen) adapter and market. |
| `ACCOUNT_WITHDRAW_COLLATERAL` / `ACCOUNT_REPAY` / `ACCOUNT_SWEEP` | Withdraw/repay/sweep on the active account. A withdrawal of `type(uint256).max` empties the account's balance of the collateral on Aave v3 (natively), Compound v3 and Morpho (the adapter resolves it to the balance at encode time, so a third party's top-up cannot leave dust behind). A strictly partial Morpho repay worth less than one borrow share reverts `RepayBelowOneShare`. Compound v3 and Aave v4 convert a repay to debt units whose value in wei is the borrow index (1 at launch, growing with interest), so while that index is below 2 a 1-wei repay is taken without reducing the debt; repay at least the index's worth (Aave v3 reverts on such a repay itself). An `ACCOUNT_SWEEP` of `address(0)` moves native value, the account's only native exit. |
| `ROUTE_SWAP(universalRouter, input, maxIn, commands, inputs)` | Route a swap through the caller-supplied `universalRouter` (a Universal Router 2.3.0+, called through `executeNested`; must be non-zero, else `UniversalRouterNotSet`) across v2/v3/v4: flash-take up to `maxIn` of `input` (never more than the PoolManager holds), fund UR via a scoped Permit2 allowance, run the caller-built UR `commands`/`inputs` (which must deliver the output to the active account and self-settle), then settle the unspent take. The spend is what Permit2 pulled from the router (`maxIn` minus the allowance left); input that came back to the router during the call is credited against it, capped at the spend so the delta never turns positive, and any pre-existing router balance is left untouched. **Postcondition: unspent input must return to the margin router in the input currency**; a WETH-through-native route must wrap its change to `MSG_SENDER` (`WRAP_ETH(MSG_SENDER, CONTRACT_BALANCE)`), not to the account. If a route sends its change to the active account anyway, the router sweeps the in-route rise of the account's `input` balance back and credits it; with no active account (a `ROUTE_SWAP` before `SET_ACCOUNT`) nothing is repatriated. Reverts `UniversalRouterDeltaNotZero` if the Universal Router already owes the pool in `input`, and `UnboundedRouteAllowance` for `maxIn == type(uint160).max`. Leaves the same net delta a native v4 swap would, so a following `ACCOUNT_BORROW`/`SETTLE` nets via `OPEN_DELTA`. |
| `ASSERT_HEALTH(adapter, market, maxLtv)` / `ASSERT_ACCOUNT_BALANCE(currency, minAmount)` | Opt-in guards; encode them yourself. `ASSERT_ACCOUNT_BALANCE` checks the active account's ABSOLUTE balance is at least `minAmount`: a floor any pre-existing balance counts toward, not a fill delta; see the note below on getting a delta guarantee from it. |

`execute` does no entry validation — it gives exactly the guardrails the plan encodes. Composing plans
safely:

1. **Active account.** Open each account-scoped section with `SET_ACCOUNT`. A plan can only ever touch
the caller's own accounts. The active account is cleared when the call returns.
2. **Bounds are yours.** Encode swap slippage (`amountInMaximum`), `ASSERT_ACCOUNT_BALANCE` after a
`ROUTE_SWAP`, and `ASSERT_HEALTH` after each `SET_ACCOUNT` section. A native v4 exact-output swap is
already all-or-nothing (`V4ExactOutputUnfilled`). The curated entries remain the guard-railed path for
callers who want that done for them.
3. **Net the router to zero.** A plan MUST leave no residual on the router; terminate with `SWEEP` for
every currency it may touch. Balances left behind are **claimable by the next caller** and are not
protocol-protected.
4. **Adapter trust is yours.** Every account action takes the adapter you encode; there is no
allowlist. A hostile adapter reaches only your own account, which item 7 already makes the plan
builder's responsibility.
5. **Zero amounts mean something different per opcode.** An encoded `0` (`OPEN_DELTA`) resolves as
follows. `ACCOUNT_SUPPLY_COLLATERAL` supplies the account's whole collateral balance. `ACCOUNT_BORROW`
and `ACCOUNT_WITHDRAW_COLLATERAL` use the router's current delta with the pool, which is what the swap
owes. `ACCOUNT_REPAY` repays the account's whole balance of the debt token and reverts `ZeroAmount` when
that balance is empty (`type(uint256).max` repays the full debt in the venue's terms). `ACCOUNT_SWEEP`
and `ASSERT_ACCOUNT_BALANCE` take `0` literally: a zero sweep moves nothing and a zero floor always
passes. `ASSERT_HEALTH` treats a zero bound as "skip the check", and `PULL_TO_ACCOUNT` reverts
`ZeroAmount`. `CONTRACT_BALANCE` is honored only on the router-balance path of `PULL_TO_ACCOUNT`.
That opcode does not inspect the currency: `address(0)` on the router-balance path forwards native
value to the account, which holds it until the owner sweeps it (no adapter takes native collateral),
and a currency with no code on the Permit2 path moves nothing while the pull succeeds, because
Permit2 does not check for code, so a mistyped token address fails only at the next action that
needs the balance. Wrap native value to WETH before anything a venue will use.
6. **Events.** Every router supply, withdraw, borrow, and repay, including inside an `execute` plan and
on the unlock-free paths (`addCollateral` and the zero-debt swap-free close), emits a `PositionUpdated`
snapshot with the adapter, the market key (`collateral`, `debt`, `marketData`) and the account's
resulting collateral, debt, LTV, max LTV, and health factor (take the last `PositionUpdated` per
`(account, adapter, collateral, debt, marketData)` in a transaction as the resulting state). Every
amount in it is the named adapter's report, and the adapter is the caller's choice, so accept position
events only from adapter deployments you trust. The log is best-effort and not a complete record:
an `ACCOUNT_SWEEP` or `PULL_TO_ACCOUNT` of a venue receipt token (an aToken, the Comet token) changes
the position without a snapshot, mutations made through the owner escape hatch (calling the
`MarginAccount` directly) bypass the router, and liquidations and third-party on-behalf supplies or
repays happen at the venue. `execute` plans also emit the account-level delta events
(`CollateralSupplied`, `Borrowed`, `Repaid`, `Swept`, `AccountCreated`). Only the curated entry
points additionally emit the richer `PositionIncreased`/`PositionDecreased`/`CollateralAdded` events
that fold the per-operation deltas and resulting snapshot into one log. Every one of these reads is
best-effort and runs on a fixed gas budget: before each read the router checks that
`POSITION_READ_GAS` (250k, scaled by 64/63 for the share a call cannot forward) plus
`POSITION_EVENT_GAS` (25k, for the events after the read) is still available, reverts
`GasLimitTooLow` when it is not, and then gives the read exactly the budget. A node's estimate
therefore covers the read, a transaction sent at the estimate carries its events, and more gas never
fails a call that less gas completed. A read dearer than the budget (an account holding many Aave
reserves, or one whose price source converts through a vault) is skipped and the action completes
without its events, as it does when the venue read reverts.

**The curated flows' swap-delta guarantee is not replicable inside a plan.** `ASSERT_ACCOUNT_BALANCE`
is an absolute floor and its `minAmount` is static calldata: a plan cannot snapshot the account's
balance mid-plan, and no delta-asserting account opcode exists, so the curated technique (threshold =
balance going into the unlock plus the required delivery, computed in the same transaction) is not
available to a hand-built plan. A native v4 exact-output swap needs no fill assertion: `V4Router`
reverts `V4ExactOutputUnfilled` on a short fill, and an `OPEN_DELTA` take then moves exactly the
delivered credit. `ROUTE_SWAP` delivers the output to the active account, so a fill check there must use
`ASSERT_ACCOUNT_BALANCE`: either run against an account known to hold none of the output currency (a
fresh `subId`, or an `ACCOUNT_SWEEP` of that currency beforehand) so the floor and the delta
coincide, or set `minAmount` to an offchain-observed balance plus the required delivery and accept
that a balance arriving between observation and execution relaxes the check.

> **Signing an `execute` plan is equivalent to handing over the sub-account.** Because the router is
> the account's manager, a malicious plan can borrow to the market maximum, withdraw all collateral,
> and direct everything to an arbitrary address — with **no token approval required**, strictly worse
> than a token approval. Never execute a plan built by an untrusted party; front ends must construct
> the calldata themselves.

---

## 5. Reading position state

Read through the adapter. Debt is always interest-accrued to the current timestamp; collateral is the
venue's current balance (interest-accrued on Aave: v3 aTokens rebase, v4 reports the Spoke's accrued
supplied assets; the raw supplied balance on Morpho and Compound, whose collateral earns no interest)
— in every case the amount a full withdrawal returns:

```solidity
// current position, in each token's native decimals
(uint256 collateral, uint256 debt) = adapter.positionOf(account, market);

// current loan-to-value and the market maximum (WAD; 1e18 == 100%)
Ltv current = adapter.currentLtvWad(account, market);
Ltv maxLtv  = adapter.maxLtvWad(market);

// does this market key resolve to a live venue market? (non-reverting; see §3.1 for the key encodings)
bool ok = adapter.isSupportedMarket(market);
```

`account` for `(owner, subId)` is `router.accountOf(owner, subId)`. The account exposes `owner()` and
`manager()`.

`currentLtvWad` rounds up, so a position sitting at a bound is never certified by a floored ratio, and it
returns zero without consulting any price source when the account has no debt in the market, so reading
or asserting health on a debt-free position does not depend on an oracle.

---

## 6. Smart contract integration (Solidity)

### 6.1 Imports

```solidity
import {IMarginRouter} from "v4-periphery/src/interfaces/IMarginRouter.sol";
import {ILendingAdapter} from "v4-periphery/src/interfaces/ILendingAdapter.sol";
import {IMarginAccount} from "v4-periphery/src/interfaces/IMarginAccount.sol";
import {Market} from "v4-periphery/src/types/Market.sol";
import {Ltv} from "v4-periphery/src/types/Ltv.sol";

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
```

### 6.2 Open a leveraged long with ERC-20 equity (Permit2)

```solidity
contract MarginIntegrator {
    IMarginRouter public immutable router;
    ILendingAdapter public immutable adapter;
    IAllowanceTransfer public immutable permit2;
    // Universal Router the position swaps route through; must expose executeNested (Universal
    // Router 2.3.0+). Supplied per call, so it can be repointed at a newer UR without redeploying.
    address public immutable universalRouter;

    // WETH/USDC pool the leverage swap routes through (currencies sorted: USDC < WETH)
    PoolKey internal poolKey;
    // adapter-specific market data pinning (WETH, USDC) to one venue market (see §3.1): for the Morpho
    // adapter abi.encode(oracle, irm, lltv) of the market you vetted; empty for Aave v3 and Compound
    bytes internal marketData;

    constructor(
        IMarginRouter _router,
        ILendingAdapter _adapter,
        IAllowanceTransfer _permit2,
        address _universalRouter,
        PoolKey memory _key,
        bytes memory _marketData
    ) {
        router = _router;
        adapter = _adapter;
        permit2 = _permit2;
        universalRouter = _universalRouter;
        poolKey = _key;
        marketData = _marketData;
    }

    /// @notice Open a 2x long WETH position with `equity` WETH of the caller's funds (held by this
    ///         contract). Leverage and slippage come from the quote the caller supplies.
    /// @param weth The WETH token (collateral).
    /// @param usdc The USDC token (debt).
    /// @param equity WETH equity, 18 decimals.
    /// @param collateralToBuy WETH to buy on top of equity (for 2x, equal to `equity`).
    /// @param maxDebtIn Max USDC to spend on the swap, from an off-chain or on-chain quote + slippage.
    function open2xLong(address weth, address usdc, uint256 equity, uint128 collateralToBuy, uint128 maxDebtIn)
        external
        returns (address account)
    {
        Market memory market =
            Market({collateral: Currency.wrap(weth), debt: Currency.wrap(usdc), data: marketData});

        // one-time per token: let Permit2 move this contract's WETH, then authorize the router
        IERC20(weth).approve(address(permit2), type(uint256).max);
        permit2.approve(weth, address(router), uint160(equity), uint48(block.timestamp + 1 hours));

        // the account is deterministic in (owner, subId), so we can build the route to it before opening
        account = router.accountOf(address(this), 0);

        // build the Universal Router route: buy `collateralToBuy` WETH exact-output for USDC over the
        // v4 pool, pulling the USDC from the router (payer) via Permit2 and delivering WETH to `account`.
        // This is a standard UR command plan, so you can instead route across v2/v3 or split routes.
        (bytes memory routeCommands, bytes[] memory routeInputs) =
            _v4Route(poolKey, market.debt, market.collateral, collateralToBuy, maxDebtIn, account);

        router.increasePosition(
            IMarginRouter.IncreaseParams({
                adapter: adapter,
                market: market,
                equity: equity,
                collateralToBuy: collateralToBuy,
                maxDebtIn: maxDebtIn, // binding slippage cap AND the flash-take/Permit2 allowance
                universalRouter: universalRouter, // UR to route through; must expose executeNested (2.3.0+)
                routeCommands: routeCommands,
                routeInputs: routeInputs,
                maxLtvAfter: Ltv.wrap(0), // optional resulting-LTV bound; 0 skips the check
                subId: 0,
                deadline: block.timestamp + 15 minutes
            })
        );
    }

    /// @dev Single-pool v4 exact-output UR route: buy `amountOut` of `output` for <= `maxIn` of `input`
    ///      over `poolKey`, input settled from the router (payer) via Permit2, output taken to `to`.
    function _v4Route(PoolKey memory key, Currency input, Currency output, uint128 amountOut, uint128 maxIn, address to)
        internal
        pure
        returns (bytes memory commands, bytes[] memory inputs)
    {
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_OUT_SINGLE), uint8(Actions.SETTLE), uint8(Actions.TAKE));
        bytes[] memory p = new bytes[](3);
        p[0] = abi.encode(IV4Router.ExactOutputSingleParams({
            poolKey: key,
            zeroForOne: Currency.unwrap(input) == Currency.unwrap(key.currency0),
            amountOut: amountOut,
            amountInMaximum: maxIn,
            minHopPriceX36: 0,
            hookData: ""
        }));
        p[1] = abi.encode(input, uint256(ActionConstants.OPEN_DELTA), true);   // SETTLE input from router (Permit2)
        p[2] = abi.encode(output, to, uint256(ActionConstants.OPEN_DELTA));    // TAKE output to the account
        inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, p);
        commands = abi.encodePacked(uint8(Commands.V4_SWAP));
    }
}
```

> The remaining Solidity/TypeScript examples in §6–§8 abbreviate the swap: `cmds`/`ins` (Solidity) and
> `routeCommands`/`routeInputs` (TypeScript) stand for a Universal Router route built with the `_v4Route`
> helper above — or any UR route that buys the exact output to your account and pays from the router via
> Permit2. `increasePosition`/`decreasePosition` take `routeCommands`/`routeInputs`; they do not take a
> `poolKey` or a top-level `minHopPriceX36` (a per-hop price bound lives inside your route). Likewise
> `universalRouter` in those examples is the Universal Router the swap routes through - the immutable set
> in §6.2 (or `ADDR.universalRouter` in TypeScript), a Universal Router 2.3.0+ exposing `executeNested` - supplied
> per call so a later call can point at a newer UR.

> **Route postcondition.** The `_v4Route` above pays the swap straight from the router via Permit2, so
> the Universal Router never holds input and there is no change. A route that instead pulls the whole
> `maxIn` into the Universal Router first (for example `PERMIT2_TRANSFER_FROM` of `maxIn`, then a swap
> settled from the Universal Router's own balance) must send the unspent input back to the margin router
> in the input currency, with a trailing `SWEEP(input, MSG_SENDER, 0)`. A WETH-through-native route
> (pull WETH, `UNWRAP_WETH`, swap against a native pool, wrap the change) must end with
> `WRAP_ETH(MSG_SENDER, CONTRACT_BALANCE)`, not `WRAP_ETH(account, ...)`. See §3.6.

The router pulls `equity` from `msg.sender` (this contract) into the account, so this contract must
hold the WETH and have done the two Permit2 approvals above.

### 6.3 Open with native ETH equity

```solidity
function openLongWithEth(address weth, address usdc, uint128 collateralToBuy, uint128 maxDebtIn)
    external
    payable
    returns (address account)
{
    // collateral MUST be WETH for the native path
    Market memory market = Market({collateral: Currency.wrap(weth), debt: Currency.wrap(usdc), data: marketData});

    account = router.increasePosition{value: msg.value}(
        IMarginRouter.IncreaseParams({
            adapter: adapter,
            market: market,
            equity: 0, // ignored when msg.value > 0
            collateralToBuy: collateralToBuy,
            maxDebtIn: maxDebtIn,
            universalRouter: universalRouter, // UR 2.3.0+ exposing executeNested (see §6.2)
            routeCommands: cmds, // built via _v4Route(...) as in §6.2
            routeInputs: ins,
            maxLtvAfter: Ltv.wrap(0),
            subId: 0,
            deadline: block.timestamp + 15 minutes
        })
    );
}
```

### 6.4 Increase, add collateral, decrease, close

```solidity
// add 1 WETH of leverage with no new equity (a second open into the same account)
function increase(Market memory market, uint128 buy, uint128 maxDebtIn) external {
    router.increasePosition(
        IMarginRouter.IncreaseParams({
            adapter: adapter, market: market,
            equity: 0, collateralToBuy: buy, maxDebtIn: maxDebtIn,
            universalRouter: universalRouter, routeCommands: cmds, routeInputs: ins, maxLtvAfter: Ltv.wrap(0), subId: 0, deadline: block.timestamp + 15 minutes
        })
    );
}

// top up collateral to improve health (no swap, no leverage change); needs Permit2 approval as in 6.2
function addCollateral(Market memory market, uint256 amount) external {
    router.addCollateral(
        IMarginRouter.AddCollateralParams({
            adapter: adapter, market: market, amount: amount, subId: 0, deadline: block.timestamp + 15 minutes
        })
    );
}

// repay 1000 USDC of debt by selling WETH; keep the resulting LTV under 70%
function delever(Market memory market, uint256 debtToRepay, uint128 maxCollateralIn) external {
    router.decreasePosition(
        IMarginRouter.DecreaseParams({
            adapter: adapter, market: market,
            debtToRepay: debtToRepay, maxCollateralIn: maxCollateralIn,
            universalRouter: universalRouter, routeCommands: cmds, routeInputs: ins, maxLtvAfter: Ltv.wrap(0.7e18),
            subId: 0, deadline: block.timestamp + 15 minutes
        })
    );
}

// fully close; residual collateral (realized PnL) is sent to msg.sender. A full close is a
// decreasePosition with debtToRepay == type(uint256).max; maxLtvAfter is ignored on a full close.
function close(Market memory market, uint128 maxCollateralIn) external {
    router.decreasePosition(
        IMarginRouter.DecreaseParams({
            adapter: adapter, market: market,
            debtToRepay: type(uint256).max, maxCollateralIn: maxCollateralIn,
            universalRouter: universalRouter, routeCommands: cmds, routeInputs: ins, maxLtvAfter: Ltv.wrap(0),
            subId: 0, deadline: block.timestamp + 15 minutes
        })
    );
}
```

### 6.5 Sizing the swap on-chain

```solidity
// for a target leverage L (WAD) and equity E, derive the exact-out and cap
function size(uint256 equity, uint256 leverageWad, uint256 priceDebtPerCollateralWad, uint256 slippageBps)
    internal
    pure
    returns (uint128 collateralToBuy, uint128 maxDebtIn)
{
    uint256 total = equity * leverageWad / 1e18;
    uint256 buy = total - equity;                                  // collateral to buy
    uint256 debt = buy * priceDebtPerCollateralWad / 1e18;         // expected debt input (a quote)
    collateralToBuy = uint128(buy);
    maxDebtIn = uint128(debt * (10_000 + slippageBps) / 10_000);   // add slippage headroom
}
```

> `priceDebtPerCollateralWad` should come from a quote (a v4 quoter or an oracle) and account for the
> two tokens' decimals. The lending market's oracle (`adapter.currentLtvWad`) is for health, not for
> sizing the swap.

### 6.6 Reading and the owner escape hatch

```solidity
function health(address owner, uint256 subId, Market memory market)
    external
    view
    returns (uint256 collateral, uint256 debt, uint256 ltvWad, uint256 maxLtvWad)
{
    address account = router.accountOf(owner, subId);
    (collateral, debt) = adapter.positionOf(account, market);
    ltvWad = Ltv.unwrap(adapter.currentLtvWad(account, market));
    maxLtvWad = Ltv.unwrap(adapter.maxLtvWad(market));
}

// the owner can always act directly on the lending protocol, bypassing the router.
// `execute` forwards a RAW venue call as the account and grants no token allowance, so use it for
// calls that pull nothing from the account: a withdraw, a borrow, a collateral flag change.
function ownerWithdrawDirect(uint256 subId, bytes calldata venueWithdrawCall) external {
    address account = router.accountOf(address(this), subId);
    IMarginAccount(account).execute(adapter, venueWithdrawCall);
}

// a repay pulls the debt token with transferFrom, so it needs an allowance. `repay` approves the venue
// for `amount` around the adapter's calls and clears the allowance afterward. The account must hold the
// debt token, so send it there first.
function ownerRepayDirect(uint256 subId, Market memory market, uint256 amount) external {
    address account = router.accountOf(address(this), subId);
    IMarginAccount(account).repay(adapter, market, amount); // type(uint256).max repays everything
}
```

`execute` is not a way to pull tokens out of the account: a raw `repay` or `supply` forwarded through it
reverts at the venue, which finds no allowance. The adapter argument of `repay` and `supplyCollateral` is
caller-chosen, which makes it the hook for any venue call shape that needs an allowance: pass a minimal
adapter of your own whose `lendingProtocol()` is the venue and whose `encodeRepay` returns the raw venue
call, and the account approves, executes, and clears the allowance around it. That also covers a market
the official adapter rejects.

### 6.7 Notes for contract integrators

- The router derives the account from the authenticated caller (`msg.sender` of the entry point).
When your contract calls `increasePosition`, the position belongs to your contract, and its residual on
close is sent to your contract.
- Batch multiple actions in one transaction with `multicall(bytes[])` (inherited). Do not batch two
native-ETH position calls in one `multicall` — `msg.value` is shared and the second wrap would
revert.
- `multicall` delegatecalls every leg with the batch's `msg.value`, so a `multicall` that carries value may
contain only payable legs. Every position entry point is payable (`increasePosition`, `addCollateral`,
`execute`, `decreasePosition`) and so is `createAccount`, so a decrease or an account deploy can share a
batch with a native-funded call. `decreasePosition` and `createAccount` never read `msg.value`; native
value sent to them alone stays on the router, where the next caller can sweep it.
- Markets are standard ERC-20 only (no fee-on-transfer or rebasing tokens). Permissioned tokens are not
supported as market collateral or debt.
- Curated flows present the margin router to the Universal Router as the swapper: inside the route,
`msgSender()` is the router, not your account or your contract. A pool that gates on swapper identity,
such as a permissioned pool, therefore rejects a curated route. Use native v4 actions in an `execute`
plan instead; they run under the router's own lock, where `msgSender()` is the authenticated caller.
- A hook that pays the swapper pays the margin router on a routed swap. Whatever sits on the router is
claimable by the next caller (`SWEEP` is permissionless), so collect such a payout with a trailing
`execute` `SWEEP` to yourself in the same `multicall`. ERC-6909 claims minted to the router are
unsupported (the router has no burn action).
- On a deployment without WETH9 (see §3.5) every native-ETH call reverts `NativeNotSupported`; use
the Permit2 path.
- Market selection is permissionless, so vet the market your `Market.data` names (on Morpho: the
oracle, IRM, and LLTV; confirm the id and TVL with `cast`). Probe a key with
`adapter.isSupportedMarket(market)` before building a transaction; it never reverts.
- Let the node estimate gas. The position reads that fill the rich events carry a fixed budget
(`POSITION_READ_GAS`, plus `POSITION_EVENT_GAS` for the events) checked before each read, so the
limit a call needs sits about 280k above the gas it has used when it reaches its last read. A limit
taken from an earlier receipt's gas used reverts `GasLimitTooLow` and rolls the action back (§4.1,
item 6).

---

## 7. Front-end integration (TypeScript / viem)

The examples use [viem](https://viem.sh). For wagmi v2, wrap the same calls in `useReadContract` /
`useWriteContract`. Import the generated ABIs for `MarginRouter` and your chosen lending adapter (and a
minimal Permit2 / ERC-20 ABI). The `ILendingAdapter` read surface used below
(`positionOf` / `currentLtvWad` / `maxLtvWad` / `isSupportedMarket`) is identical across the Morpho,
Aave v3, and Aave v4 adapters, so the same read code works for any venue — only the adapter address
changes.

### 7.1 Setup

```ts
import { createPublicClient, createWalletClient, custom, encodeAbiParameters, http, parseUnits, formatUnits } from "viem";
import { mainnet } from "viem/chains";
import { marginRouterAbi, lendingAdapterAbi } from "./abis";

const ADDR = {
  router:  "0x<MARGIN_ROUTER>",        // fill in per deployment
  adapter: "0x<LENDING_ADAPTER>",      // fill in per deployment (Morpho, Aave v3, Aave v4, or Compound v3)
  universalRouter: "0x<UNIVERSAL_ROUTER>", // fill in per deployment (a UR 2.3.0+ exposing executeNested)
  permit2: "0x000000000022D473030F116dDEE9F6B43aC78BA3",
  weth:    "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2",
  usdc:    "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48",
  // the canonical Morpho WETH/USDC market (see §10); verify the id and TVL with cast before use
  morphoOracle: "0x0F948CBa8231Db7898ef36A4212581Ad7b1B4580",
  morphoIrm:    "0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC",
} as const;
const MORPHO_LLTV = 860_000_000_000_000_000n; // 0.86e18

const publicClient = createPublicClient({ chain: mainnet, transport: http() });
const walletClient = createWalletClient({ chain: mainnet, transport: custom((window as any).ethereum) });

// WETH/USDC v4 pool the swap routes through. currency0 < currency1 (USDC < WETH here).
const poolKey = {
  currency0: ADDR.usdc,
  currency1: ADDR.weth,
  fee: 3000,
  tickSpacing: 60,
  hooks: "0x0000000000000000000000000000000000000000",
} as const;

// market: long WETH (collateral) vs USDC (debt), pinned to one venue market by `data` (see §3.1).
// Morpho: abi.encode(oracle, irm, lltv). Aave v3 and Compound: "0x". Aave v4:
// abi.encode(collateralReserveId, debtReserveId).
const marketData = encodeAbiParameters(
  [{ type: "address" }, { type: "address" }, { type: "uint256" }],
  [ADDR.morphoOracle, ADDR.morphoIrm, MORPHO_LLTV],
);
const market = { collateral: ADDR.weth, debt: ADDR.usdc, data: marketData } as const;
```

### 7.2 Permit2 approval (one-time per token)

```ts
const MAX_UINT160 = (1n << 160n) - 1n;
const MAX_UINT48 = (1n << 48n) - 1n;

const erc20Abi = [
  { type: "function", name: "approve", stateMutability: "nonpayable",
    inputs: [{ name: "spender", type: "address" }, { name: "amount", type: "uint256" }], outputs: [{ type: "bool" }] },
  { type: "function", name: "allowance", stateMutability: "view",
    inputs: [{ name: "owner", type: "address" }, { name: "spender", type: "address" }], outputs: [{ type: "uint256" }] },
] as const;

const permit2Abi = [
  { type: "function", name: "approve", stateMutability: "nonpayable",
    inputs: [
      { name: "token", type: "address" }, { name: "spender", type: "address" },
      { name: "amount", type: "uint160" }, { name: "expiration", type: "uint48" },
    ], outputs: [] },
] as const;

async function ensurePermit2(account: `0x${string}`, token: `0x${string}`, amount: bigint) {
  // 1) let Permit2 move the token (idempotent; approve max once)
  await walletClient.writeContract({
    account, address: token, abi: erc20Abi, functionName: "approve",
    args: [ADDR.permit2, (1n << 256n) - 1n],
  });
  // 2) authorize the router as a Permit2 spender for at least `amount`
  await walletClient.writeContract({
    account, address: ADDR.permit2, abi: permit2Abi, functionName: "approve",
    args: [token, ADDR.router, amount > MAX_UINT160 ? MAX_UINT160 : amount, Number(MAX_UINT48)],
  });
}
```

> Gasless alternative: build a Permit2 `PermitSingle`, sign it (EIP-712), and forward it through the
> router's inherited `permit(owner, permitSingle, signature)` in the same `multicall` as
> `increasePosition`. The on-chain `approve` above is the simplest path.

### 7.3 Size the position and open

```ts
// price: USDC per WETH (e.g. from a quoter or oracle), as a float for the example
function sizeOpen(equityWeth: bigint, leverage: number, usdcPerWeth: number, slippageBps: number) {
  const total = (equityWeth * BigInt(Math.floor(leverage * 1e6))) / 1_000_000n; // total collateral
  const collateralToBuy = total - equityWeth;                                   // WETH to buy (18d)
  // expected USDC in = WETH_to_buy * price, converting 18d WETH -> 6d USDC
  const expectedUsdc = (collateralToBuy * BigInt(Math.floor(usdcPerWeth * 1e6))) / 10n ** 18n;
  const maxDebtIn = (expectedUsdc * BigInt(10_000 + slippageBps)) / 10_000n;     // 6d USDC
  return { collateralToBuy, maxDebtIn };
}

async function open2xLong(user: `0x${string}`) {
  const equity = parseUnits("1", 18);                       // 1 WETH equity
  const { collateralToBuy, maxDebtIn } = sizeOpen(equity, 2, 3000, 50); // 2x, $3000, 0.5%

  await ensurePermit2(user, ADDR.weth, equity);

  const deadline = BigInt(Math.floor(Date.now() / 1000) + 900);

  const params = {
    adapter: ADDR.adapter,
    market,
    equity,
    collateralToBuy,
    maxDebtIn,
    universalRouter: ADDR.universalRouter, // UR 2.3.0+ exposing executeNested; supplied per call
    routeCommands, // Universal Router route bytes (built as in §6.2)
    routeInputs,
    maxLtvAfter: 0n, // optional resulting-LTV bound (WAD); 0 skips the check, a non-zero bound must be < 1e18
    subId: 0n,
    deadline,
  };

  const { request } = await publicClient.simulateContract({
    account: user, address: ADDR.router, abi: marginRouterAbi, functionName: "increasePosition", args: [params],
  });
  return walletClient.writeContract(request);
}
```

Native-ETH open is the same call with `equity: 0n` and a `value` field:

```ts
await walletClient.writeContract({
  account: user, address: ADDR.router, abi: marginRouterAbi, functionName: "increasePosition",
  args: [{ ...params, equity: 0n }], value: parseUnits("1", 18),
});
```

### 7.4 Read a position and its health

```ts
async function readPosition(owner: `0x${string}`, subId: bigint) {
  const account = await publicClient.readContract({
    address: ADDR.router, abi: marginRouterAbi, functionName: "accountOf", args: [owner, subId],
  });

  const [collateral, debt] = await publicClient.readContract({
    address: ADDR.adapter, abi: lendingAdapterAbi, functionName: "positionOf", args: [account, market],
  });
  const ltv = await publicClient.readContract({
    address: ADDR.adapter, abi: lendingAdapterAbi, functionName: "currentLtvWad", args: [account, market],
  });
  const maxLtv = await publicClient.readContract({
    address: ADDR.adapter, abi: lendingAdapterAbi, functionName: "maxLtvWad", args: [market],
  });

  return {
    account,
    collateralWeth: formatUnits(collateral, 18),
    debtUsdc: formatUnits(debt, 6),
    ltvPct: Number(formatUnits(ltv as bigint, 18)) * 100,
    maxLtvPct: Number(formatUnits(maxLtv as bigint, 18)) * 100,
  };
}

// has the account been deployed yet?
async function isDeployed(account: `0x${string}`) {
  const code = await publicClient.getCode({ address: account });
  return !!code && code !== "0x";
}
```

### 7.5 Close and decrease

```ts
const MAX_UINT256 = (1n << 256n) - 1n;

async function closePosition(user: `0x${string}`, subId: bigint) {
  // full close = decreasePosition with debtToRepay == type(uint256).max
  // cap the WETH sold at an exact-output quote for the current debt (omitted) plus a small buffer;
  // a cap far above the quote is a loss budget adverse inclusion can spend in full
  const maxCollateralIn = (quotedCollateralIn * 101n) / 100n;
  const deadline = BigInt(Math.floor(Date.now() / 1000) + 900);

  const { request } = await publicClient.simulateContract({
    account: user, address: ADDR.router, abi: marginRouterAbi, functionName: "decreasePosition",
    args: [{
      adapter: ADDR.adapter, market,
      debtToRepay: MAX_UINT256, maxCollateralIn,
      universalRouter: ADDR.universalRouter, routeCommands, routeInputs, maxLtvAfter: 0n, // ignored on a full close
      subId, deadline,
    }],
  });
  return walletClient.writeContract(request);
}

async function decreasePosition(user: `0x${string}`, subId: bigint) {
  const debtToRepay = parseUnits("1000", 6);   // repay 1000 USDC
  const maxCollateralIn = (quotedCollateralIn * 101n) / 100n; // an exact-output quote for 1000 USDC (omitted) plus 1%
  const maxLtvAfter = parseUnits("0.7", 18);    // keep LTV <= 70%: a health backstop, not a slippage bound
  const deadline = BigInt(Math.floor(Date.now() / 1000) + 900);

  const { request } = await publicClient.simulateContract({
    account: user, address: ADDR.router, abi: marginRouterAbi, functionName: "decreasePosition",
    args: [{ adapter: ADDR.adapter, market, debtToRepay, maxCollateralIn, universalRouter: ADDR.universalRouter, routeCommands, routeInputs, maxLtvAfter, subId, deadline }],
  });
  return walletClient.writeContract(request);
}
```

### 7.6 Front-end checklist

- Always `simulateContract` before `writeContract` to surface reverts (`SlippageBoundRequired`,
`LtvBoundRequired`, `PositionUnhealthy`, `DeadlinePassed`, `NativeCollateralMismatch`) with a clear message.
- Derive `maxDebtIn` / `maxCollateralIn` from a real quote plus a slippage buffer; do not use spot.
- Account decimals carefully: WETH is 18, USDC is 6.
- Surface the account address (`accountOf`) and its health (`currentLtvWad` vs `maxLtvWad`).
- Validate the market key with `isSupportedMarket` before building a transaction (it never reverts), and
only offer markets you have vetted: market selection is permissionless (§3.1, §9).

---

## 8. Choosing a venue and going short

### 8.1 Selecting a venue

The venue is chosen per call: pass the `MorphoLendingAdapter` to route through Morpho Blue, the
`AaveLendingAdapter` to route through the Aave v3 Pool, the `AaveV4LendingAdapter` to route through
an Aave v4 Spoke, or the `CompoundV3LendingAdapter` to route through a Compound v3 Comet. Nothing else
in the flow changes: all implement the same `ILendingAdapter` surface
and the router orchestrates them identically. The router keeps no allowlist: any contract implementing
`ILendingAdapter` can be passed, so the caller (or the app building the transaction) vets the adapter
it names, exactly as it vets the market (§9). Market selection within a venue is likewise permissionless:
the caller names the market through `Market.data` (§3.1), and whether a key resolves on a venue is read
with `adapter.isSupportedMarket(market)`. The adapters are stateless and unowned; there is no
`setMarket`.

`AaveLendingAdapter` is constructed from an Aave v3 `IPoolAddressesProvider`
(`constructor(IPoolAddressesProvider provider)`); it resolves and stores the Pool
immutably (a proxy with a stable address across Aave upgrades), while the protocol data provider, a
plain address Aave can repoint, is re-resolved from the addresses provider on each use rather than
stored. Aave keys a market by the asset pair, so `Market.data` must be empty and any pair whose two
assets are live Aave reserves is routable (`MarketNotSupported` otherwise). Reads mirror the Morpho adapter:
`positionOf` returns the account's aToken and variableDebtToken balances, `maxLtvWad` returns the
collateral reserve's liquidation threshold, and `currentLtvWad` is the account-level LTV from Aave's
`getUserAccountData` (denominated in Aave's USD base currency, so it is decimal-agnostic), placed on the
collateral reserve's liquidation-threshold scale: Aave liquidates on the threshold-weighted collateral
sum, and anyone can supply any reserve on an account's behalf (Aave enables it as collateral), so a
reserve with a lower threshold than the market collateral's counts only for what Aave's own health
factor gives it, the read is never below the plain debt/collateral ratio, and a position reads at
`maxLtvWad` exactly when Aave would liquidate it. Because
these reads are account-level (true for both the v3 and v4 adapters), keep one Aave position per
`(owner, subId)` and use a distinct `subId` for each — co-locating two Aave markets under one account
blends the reads and can break a later close/decrease (see §3.2).

Anyone can supply an Aave v3 reserve on an account's behalf, and the first supply enables it as
collateral, so a third party can plant dust of another reserve on the account (its address is
predictable, so even before deployment). If Aave governance later sets that reserve's LTV to zero (how
Aave retires a collateral, and what a freeze also does), Aave lets an account with debt withdraw only its
zero-LTV collateral, so every partial `decreasePosition` reverts while the planted reserve stays enabled;
a full close is unaffected. The adapter does not scan the account's reserves. The owner lifts the block
by disabling the planted reserve as collateral (`setUserUseReserveAsCollateral(asset, false)` through
the owner escape hatch) or by withdrawing it, which Aave does not allow while that reserve is paused.
`getUserConfiguration(account)` shows which reserves are enabled.

`AaveV4LendingAdapter` targets Aave v4's **hub-and-spoke** architecture and is constructed against a
single **Spoke** (`constructor(ISpoke spoke)`); the Spoke is `lendingProtocol()` and
the call target for every market it routes. To serve a second Spoke, deploy a second adapter instance
and pass it. A v4 market is keyed by a per-Spoke `reserveId` rather than an asset address, so the
caller names it with `Market.data = abi.encode(collateralReserveId, debtReserveId)`; on every call the
adapter validates against the live Spoke that each reserve exists (`MarketNotSupported` otherwise),
that its `underlying` matches the currency (`ReserveMismatch`), and that both reserves are on the same
Hub (`HubMismatch`), so a Spoke reserve-layout change is caught immediately. Four v4 specifics are
handled entirely inside the adapter, so the router and account flows are unchanged:

- **Supply enables collateral atomically.** v4 `supply` does not auto-enable collateral, so the
adapter's `encodeSupplyCollateral` returns the supply followed by `setUsingAsCollateral`, which the
account runs in the same sequence (idempotent, so top-ups are safe). The v3 adapter likewise follows
its supply with `setUserUseReserveAsCollateral`, making both Aave adapters immune to the first-supply
auto-enable gap; Morpho and Compound treat supplied collateral as collateral automatically and encode
the supply alone.
- **Full withdrawals clear the collateral flag first.** The Spoke's `withdraw` prices every reserve still
flagged as collateral, so a full close would depend on the oracle even after the repay cleared the
borrow. When the account has no debt in the debt reserve and the withdrawal empties the collateral
reserve, `encodeWithdrawCollateral` encodes `setUsingAsCollateral(false)` before the `withdraw`, which
makes the full close oracle-independent. Partial withdrawals are unchanged, so a partial
`decreasePosition` still needs the oracle on v4: the Spoke prices the flagged reserve on any withdrawal
that leaves collateral supplied. A liquidation that seizes the whole collateral leaves the flag set
(the Spoke does not clear it at a zero balance), and every later withdrawal on that account then prices
the old reserve too, so an outage of its price source blocks closes and decreases of any new position
in the same account. Do not reuse a `subId` after a liquidation on Aave v4; open the next position under
a fresh one, or first clear the old flag with `setUsingAsCollateral(reserveId, false, account)` through
the owner escape hatch.
- **Premium-inclusive debt.** v4 debt is drawn debt plus accrued premium; `positionOf` and the
full-repay path read `getUserTotalDebt`, and the router's close swap is sized off that figure.
- **`maxLtvWad`** reads the collateral reserve's `collateralFactor` from the reserve's newest dynamic
config key. v4's true liquidation point also depends on the position's risk premium and dynamic
config; integrators wanting a strict liquidation-distance check should also consult `healthFactor`
from the Spoke's `getUserAccountData`.
- **`currentLtvWad`** is the account-level LTV derived from the Spoke's `getUserAccountData` (Value
units are USD scaled by the oracle decimals; the debt total carries an extra RAY factor that the
adapter normalizes), so it is decimal-agnostic like the v3 adapter. It is zero, without calling the
Spoke, when the account has no debt in the market's debt reserve.

**The Spoke re-keys a position on `withdraw`, not on `repay`.** A v4 position carries the dynamic
config key it was opened under. Liquidation values it by that key, `withdraw` moves it to the
reserve's newest key and validates health under it, and `repay` leaves the key alone. After a
governance cut to the collateral factor, a position opened under the old key therefore stays healthy
and unliquidatable while every curated partial `decreasePosition` (which withdraws the collateral
that pays the swap) reverts at the Spoke with `HealthFactorBelowThreshold`; a new position takes the
newest key, so a new open is sized by the cut factor and fails at the borrow when the factor is zero.
The full close still works (the repay clears the debt before the withdrawal and the adapter clears
the collateral flag first), and `maxLtvWad` follows the newest key while the position's
`healthFactor` is its own, so a front end sees the mismatch from the two reads it already makes. A
position that must delever before the venue restores the factor repays without withdrawing through
an `execute` plan (§4.1). Both shapes below are verified on the Main Spoke after such a cut;
`cmds`/`ins` is the §6.2 route, which pays the router straight through Permit2 and leaves no change
to sweep.

```solidity
// (a) the curated decrease without its withdrawal: route the swap, repay, settle the flash-take from
//     the caller's wallet through Permit2 instead of from withdrawn collateral, assert health. The
//     caller needs a Permit2 allowance for `maxCollateralIn` of the collateral.
bytes memory actions = abi.encodePacked(
    uint8(MarginActions.SET_ACCOUNT),
    uint8(MarginActions.ROUTE_SWAP),
    uint8(MarginActions.ACCOUNT_REPAY),
    uint8(Actions.SETTLE),
    uint8(MarginActions.ASSERT_HEALTH)
);
bytes[] memory params = new bytes[](5);
params[0] = abi.encode(subId);
params[1] = abi.encode(universalRouter, market.collateral, uint256(maxCollateralIn), cmds, ins);
params[2] = abi.encode(adapter, market, debtToRepay);
params[3] = abi.encode(market.collateral, uint256(ActionConstants.OPEN_DELTA), true); // payerIsUser
params[4] = abi.encode(adapter, market, maxLtvAfter);
router.execute(abi.encode(actions, params), deadline);

// (b) no swap: pull the debt token from the caller's wallet and repay the pulled balance. The caller
//     needs a Permit2 allowance for `amount` of the debt token.
actions = abi.encodePacked(
    uint8(MarginActions.SET_ACCOUNT),
    uint8(MarginActions.PULL_TO_ACCOUNT),
    uint8(MarginActions.ACCOUNT_REPAY),
    uint8(MarginActions.ASSERT_HEALTH)
);
params = new bytes[](4);
params[0] = abi.encode(subId);
params[1] = abi.encode(market.debt, amount, true);                            // payerIsUser
params[2] = abi.encode(adapter, market, uint256(ActionConstants.OPEN_DELTA)); // repay the pulled balance
params[3] = abi.encode(adapter, market, maxLtvAfter);
router.execute(abi.encode(actions, params), deadline);
```

v4's position-manager / intent apparatus (for third-party relayers) is irrelevant here: the account is
its own `onBehalfOf` and the direct caller, so it needs no registration, activation, or signatures.
v4 `withdraw` and `borrow` deliver the underlying to the account (not a receiver argument); the account
forwards it to the validated recipient, the same measure-and-forward `MarginAccount` already uses for
`borrow`.

`CompoundV3LendingAdapter` targets a single Compound v3 **Comet** and is constructed against it
(`constructor(IComet comet)`); the Comet is `lendingProtocol()` and the call target for
every market. A Comet is **single-base**: it has exactly one borrowable base token and a set of
collateral assets. So every routable pair must have `debt == comet.baseToken()` and a `collateral` that
is a listed Comet collateral asset; `Market.data` must be empty, and the adapter validates both on every
call (`DebtNotBaseToken` and `MarketNotSupported` respectively), which is what keeps a key naming a
collateral asset as the debt from turning a borrow into a collateral withdrawal. To serve a different
base, deploy a second adapter against that Comet. Two Compound specifics are handled inside the adapter,
so the router and account flows are unchanged:

- **No separate borrow/repay.** Borrowing the base is `withdraw`ing it (drawing the base balance
negative) and repaying is `supply`ing it. The four `ILendingAdapter` primitives map onto Comet's
`supply` / `withdraw` / `withdrawTo` accordingly.
- **Full repay is the exact accrued balance.** Comet has no share-based "repay all" and no `max`
sentinel, so a full close (`decreasePosition` with `debtToRepay == type(uint256).max`) supplies exactly
`borrowBalanceOf(account)`. That balance accrues to `block.timestamp` in the view, so the borrow clears
to zero with no dust and all collateral can then be withdrawn.
- **Partial decreases have a venue-imposed minimum.** Comet re-checks the tighter **borrow** collateral
factor on the withdraw leg of a decrease (the router repays, then withdraws the swap cost), so a
position that has drifted above the borrow factor rejects small partial decreases: the repay must be
large enough to bring the position back under the borrow factor, or be a full close (which always
works). `maxLtvWad` surfaces only the liquidate factor, so size partial decreases against
`getAssetInfoByAddress(collateral).borrowCollateralFactor`, not `maxLtvWad`.
- **Base-asset supplies are out of scope.** A positive base balance (a Comet base supply) reads as
`borrowBalanceOf == 0`, and the base token cannot be named as a market's collateral (every call
rejects it with `MarketNotSupported`, since `getAssetInfoByAddress(base)` reverts), so the router cannot open, read, or unwind a
base-supply position - it manages collateral-backed base borrows only. A base supply can arise
without the owner acting: anyone can `supplyTo` base into the account (its address is predictable), and
an `absorb` (Comet's liquidation) keeps the owner's remaining equity as a base supply of the account.
`positionOf` does not report it, so read `comet.balanceOf(account)` to find it, and withdraw it through
an `execute` plan or the owner escape hatch. Until then a borrow nets against it: Comet pays the
requested amount from the base supply first and borrows only the rest.
- **Borrows have a venue minimum.** Comet rejects a borrow that leaves a net borrow below the Comet's
`baseBorrowMin` (`BorrowTooSmall`). Because a borrow nets against any base supply, a first increase can
revert even when its requested borrow clears the minimum, if a base supply on the account brings the net
borrow under it. Read `baseBorrowMin()` when sizing small positions.

Reads mirror the other adapters: `positionOf` returns `(collateralBalanceOf, borrowBalanceOf)`,
`maxLtvWad` returns the collateral's **liquidate** collateral factor (Comet enforces the tighter
**borrow** collateral factor at borrow time, so a borrow can open below `maxLtvWad` yet be rejected by
Comet), and `currentLtvWad` is USD-valued through Comet's own price feeds (decimal-agnostic). The reads
are account-level in the base, so keep one Compound position per `(owner, subId)` and use a distinct
`subId` for each, as with the Aave adapters. The priced reads (`maxLtvWad`, `currentLtvWad`,
`describePosition`) also depend on the live Comet configuration: if Compound governance ever removes a
collateral asset from the Comet, every call for that market reverts `MarketNotSupported` from then on,
and the Comet itself then refuses any withdrawal or transfer of that asset (`BadAsset`), the owner
escape hatch included, until the asset is listed again; the debt can still be repaid at the Comet in
the meantime. The protection is Compound's removal process, which zeroes balances first (deprecated
assets stay listed with a zero cap), not the escape hatch.

### 8.2 Open a short ETH position via Aave

A short ETH position is `Market(collateral: USDC, debt: WETH)`: supply USDC, borrow WETH, sell the
borrowed WETH for more USDC collateral. The only differences from a long are the adapter, the market
pairing (with the adapter's `data` encoding, empty on Aave v3), and the token decimals: `equity` and `collateralToBuy` are USDC (6 decimals) and `maxDebtIn`
is WETH (18 decimals), the reverse of the long examples in §6.

```solidity
// Open a short ETH position on Aave: supply USDC, borrow WETH.
// `aaveAdapter` is the AaveLendingAdapter; `usdcWethKey` is the v4 pool the swap routes
// through (currencies sorted: USDC < WETH).
function openShortEth(
    address usdc,
    address weth,
    uint256 equityUsdc,        // USDC equity, 6 decimals
    uint128 collateralToBuyUsdc, // extra USDC collateral to buy, 6 decimals
    uint128 maxDebtInWeth      // max WETH to borrow and sell, 18 decimals (from a quote + slippage)
) external returns (address account) {
    // Aave v3 keys a market by the asset pair alone, so `data` is empty
    Market memory market = Market({collateral: Currency.wrap(usdc), debt: Currency.wrap(weth), data: ""});

    // one-time per token: let Permit2 move this contract's USDC, then authorize the router
    IERC20(usdc).approve(address(permit2), type(uint256).max);
    permit2.approve(usdc, address(router), uint160(equityUsdc), uint48(block.timestamp + 1 hours));

    account = router.increasePosition(
        IMarginRouter.IncreaseParams({
            adapter: aaveAdapter,            // route through Aave v3
            market: market,                  // collateral USDC, debt WETH
            equity: equityUsdc,              // 6d USDC
            collateralToBuy: collateralToBuyUsdc, // 6d USDC
            maxDebtIn: maxDebtInWeth,        // 18d WETH binding cap
            universalRouter: universalRouter, // UR 2.3.0+ exposing executeNested (see §6.2)
            routeCommands: cmds,             // built via _v4Route (see §6.2)
            routeInputs: ins,
            maxLtvAfter: Ltv.wrap(0),
            subId: 0,
            deadline: block.timestamp + 15 minutes
        })
    );
}
```

`IncreaseParams` carries no direction field: passing `Market(collateral: USDC, debt: WETH)` is what makes
this a short. Everything else (increase, add collateral, decrease, close, reading state) works exactly
as in §5 and §6, with the adapter set to the Aave adapter and the decimals swapped. The example routes
through Aave v3; to route the identical short through Aave v4, pass the `AaveV4LendingAdapter`
and set `data` to `abi.encode(usdcReserveId, wethReserveId)` (the Main Spoke ids are in §10). The
router, account, params, and decimals are otherwise unchanged.

> Front-end caveat: the §7.3 `sizeOpen` helper is hardcoded for an 18-decimal collateral / 6-decimal
> debt long. For a short the decimals are reversed: size `equity` and `collateralToBuy` in 6-decimal
> USDC and `maxDebtIn` in 18-decimal WETH. Always use each token's actual `decimals()` in sizing math
> rather than assuming a fixed layout.

### 8.3 Hedging with sub-accounts

Because the account address is derived from `(owner, subId)`, one owner can hold a long and a short of
ETH side by side in two isolated accounts. Open the long under `subId = 0` (Morpho or Aave) and the
short under `subId = 1` on Aave; `router.accountOf(owner, subId)` yields two distinct `MarginAccount`
clones. The positions are fully isolated: each has its own collateral, debt, and health, and closing
or delevering one does not touch the other.

Sizing both legs to the same ETH notional makes the combined exposure delta-neutral: a long of `N`
WETH collateral against a short of `N` WETH debt nets to roughly zero ETH price exposure, leaving the
funding-rate spread between the two venues. The two calls differ only by adapter, market, and `subId`:

```solidity
// Leg 1: long ETH on subId 0 (collateral WETH, debt USDC)
router.increasePosition(
    IMarginRouter.IncreaseParams({
        adapter: morphoAdapter,
        market: Market({
            collateral: Currency.wrap(weth),
            debt: Currency.wrap(usdc),
            data: abi.encode(morphoOracle, morphoIrm, morphoLltv) // the vetted Morpho WETH/USDC market
        }),
        equity: equityWeth,              // 18d WETH
        collateralToBuy: longBuyWeth,    // 18d WETH
        maxDebtIn: longMaxDebtInUsdc,    // 6d USDC
        universalRouter: universalRouter, // UR 2.3.0+ exposing executeNested (see §6.2)
        routeCommands: longCmds,         // route buying WETH for USDC (see §6.2)
        routeInputs: longIns,
        maxLtvAfter: Ltv.wrap(0),
        subId: 0,
        deadline: block.timestamp + 15 minutes
    })
);

// Leg 2: short ETH on subId 1 (collateral USDC, debt WETH)
router.increasePosition(
    IMarginRouter.IncreaseParams({
        adapter: aaveAdapter,
        market: Market({collateral: Currency.wrap(usdc), debt: Currency.wrap(weth), data: ""}),
        equity: equityUsdc,              // 6d USDC
        collateralToBuy: shortBuyUsdc,   // 6d USDC
        maxDebtIn: shortMaxDebtInWeth,   // 18d WETH
        universalRouter: universalRouter, // UR 2.3.0+ exposing executeNested (see §6.2)
        routeCommands: shortCmds,        // route buying USDC for WETH (see §6.2)
        routeInputs: shortIns,
        maxLtvAfter: Ltv.wrap(0),
        subId: 1,
        deadline: block.timestamp + 15 minutes
    })
);
```

This is exercised by a mainnet-fork test: a long of about +2 WETH collateral against a short of about
2 WETH debt leaves a net ETH delta near zero (within roughly 0.3% of the gross size, the residual
coming from swap slippage on each leg), and closing one leg leaves the other untouched.

---

## 9. Security model and trust assumptions

- **Soulbound accounts.** Owner and manager are immutable; there is no re-initialization or transfer.
Only the manager (router) or owner can move an account's funds, and only to the manager or owner.
- **Adapter trust is the caller's.** There is no adapter allowlist and no router governance: the
adapter named in a call is fully trusted by the account executing its encoded calls. That trust is
scoped to the caller: the router derives the account from the authenticated caller, so a malicious
adapter can drain only the account of whoever passed it, and the owner escape hatch already lets an
owner do anything to their own account. Front ends should therefore hardcode the adapters they have
reviewed, never take an adapter address from untrusted input, and treat a transaction naming an
unknown adapter like an `execute` plan from an untrusted builder (§4.1). The account's structural
guarantees remain: it routes calls only to the adapter's declared `lendingProtocol()` with a regular
call (never a delegatecall), acts as its own `onBehalf`, and validates the recipient it is handed. It
does not decode the calldata the adapter returns, so the venue-side recipient is the adapter's word,
and that is the one power a hostile adapter has, over the one account that named it.
- **Market trust is the caller's.** Market selection is permissionless: an adapter routes any market
its venue has, and the adapter validates only that the key names a real venue market, not that the
market is sound. On Aave and Compound the venue's own governance lists markets, so the
universe is venue-vetted. On Morpho Blue anyone can create a market with any oracle, IRM, and LLTV, so
a caller (or the front end building its calldata) must vet the market it names: confirm the id, oracle,
and TVL with `cast`, and only offer markets you have reviewed. The router's curated flows fail closed
on a non-standard token (a fee-on-transfer or rebasing asset trips the fill and settle assertions), but
a bad oracle is a position-level risk the caller accepts by naming that market.
- **No governance.** Neither the router nor the adapters have an owner or any post-deployment
configuration. There is no privileged role to compromise, and nothing router-side can pause, redirect,
or switch off a position.
- **Market lifecycle.** There is no market registry to retire or re-point. A key stays routable exactly
as long as its venue market exists: every call re-validates against the live venue, so a Compound
collateral delisting or an Aave v4 reserve-layout change is reflected immediately (`MarketNotSupported`
or `ReserveMismatch` on the next call). Withdraw and repay never gate on the venue-side reads beyond
key validation, and the owner escape hatch acts on the lending protocol directly (`execute` for a raw
call, `repay` with a caller-chosen adapter for a repay), so a position on a market the venue itself has
withdrawn remains exitable to the extent the venue still serves it: a removed Comet collateral asset
cannot be withdrawn or transferred by any Comet call until it is listed again, while its debt can
still be repaid (§9).
- **Exit is always available.** Closing and delevering use the same caller-chosen adapter as opening,
and the owner can act on the lending protocol directly without the router: `execute` forwards a raw
venue call (it carries no token allowance, so it suits withdrawals and borrows), and `repay` or
`supplyCollateral` with a caller-chosen adapter run any call shape that needs an allowance. Funds are
never trapped by router-side configuration (there is none). A venue oracle outage still blocks any exit
whose venue call needs a price, such as a partial decrease that leaves debt outstanding. A partial
decrease that repays the whole debt does not need a price on Morpho, Compound v3, or Aave v3 (the
adapters' `currentLtvWad` returns zero at zero debt without reading one), and an Aave v4 full close does
not either (the adapter clears the collateral flag before the final withdrawal). A venue
risk-parameter change can block the same partial exits on Aave v4: after a governance cut to the
collateral factor the Spoke rejects any withdrawal from a position opened under the old key, so
curated partial decreases fail while the full close and the repay-only `execute` plans in §9 still
work.
- **Venue is swappable behind `ILendingAdapter`.** The lending venue is an implementation detail of
the adapter; a new venue is supported by deploying a new adapter and passing it, with no router or
account changes.
- **Lending and oracle risk is inherited.** Health, liquidation, and pricing are the lending
protocol's responsibility (Morpho Blue, Aave v3, Aave v4, or Compound v3, depending on the adapter);
the margin layer adds no independent oracle.
- **ERC-20 only.** Markets must use standard ERC-20 tokens (no fee-on-transfer or rebasing).
- **Native value is optional and never converted.** The router converts native value only by
wrapping it 1:1 through the WETH9 it was deployed with; an `execute` plan can also forward it
unconverted to the caller's own account (`PULL_TO_ACCOUNT` of `address(0)` from the router's
balance), where it sits until swept. Where a chain has no such wrapper the router is deployed
without one and refuses native value outright (`NativeNotSupported`), so a native token whose ERC-20
view uses different decimals (Arc's USDC) can never be credited at the wrong scale.

---

## 10. Deployment addresses

> **Deployment revision.** The suite below was deployed on 2026-12-01 from source identical to this
> branch's `src/` and carries the ABI this guide describes, including the Sherlock and OpenZeppelin
> diff audit fixes and the `executeNested` route call. Everything in §11 matches the deployed
> contracts.

Every margin contract deploys through CreateX (`0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed`) with a
CREATE3 salt, so each one sits at the same address on every chain it is deployed to. All of them were
verified onchain with `cast code`, and each adapter's `lendingProtocol()` was read back on every chain.

| Contract                      | Address                                      | Ethereum | Base | Arbitrum One | Robinhood Chain |
| ----------------------------- | -------------------------------------------- | :------: | :--: | :----------: | :-------------: |
| MarginRouter                  | `0x000000000291f27af8FCFC5ba9998398EAbDB6A8` | yes      | yes  | yes          | yes             |
| MarginAccount implementation  | `0x00000000E592104c3fD8802184e36b3E21b3167a` | yes      | yes  | yes          | yes             |
| MorphoLendingAdapter          | `0x000000006cEcF4ed693de06e4B3538Fc6ce8b4ea` | yes      | yes  | yes          | yes             |
| AaveLendingAdapter (Aave v3)  | `0x0000000099e0dA20B62Bce6A0486522902d0db6D` | yes      | yes  | yes          | no              |
| AaveV4LendingAdapter          | `0x0000000069fAdFCb9dd203fb8EA34Aea3e0c7e2B` | yes      | no   | no           | no              |
| CompoundV3LendingAdapter      | `0x00000000e119c054270f2c2e1b3CBd24D4EbC692` | yes      | yes  | yes          | no              |
| AaveLendingAdapter (SparkLend) | `0x000000007C0a502526D37C7B9848451d1cBE6443` | yes     | no   | no           | no              |

The two Aave v3 adapter rows are the same contract bound to different venues: SparkLend is an Aave v3
fork, so its adapter is an `AaveLendingAdapter` built against Spark's PoolAddressesProvider. Each
adapter implements `IAmountResolver`. Robinhood Chain has Uniswap v4 and Morpho Blue but neither Aave
nor Compound, so it carries the Morpho adapter alone. Base has an Aave v4 deployment, but its Spoke
serves tokenized equities and no adapter is deployed for it.

The router's swap path needs a Universal Router 2.3.0 or later (one that exposes `executeNested`) on
the target chain; it is passed per call (§1), so it is not part of this table.

External dependencies, per chain (each adapter's `lendingProtocol()` returns the venue listed):

| Dependency                         | Ethereum                                     | Base                                         | Arbitrum One                                 | Robinhood Chain                              |
| ---------------------------------- | -------------------------------------------- | -------------------------------------------- | -------------------------------------------- | -------------------------------------------- |
| v4 PoolManager                     | `0x000000000004444c5dc75cB358380D2e3dE08A90` | `0x498581fF718922c3f8e6A244956aF099B2652b2b` | `0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32` | `0x8366a39CC670B4001A1121B8F6A443A643e40951` |
| Permit2                            | `0x000000000022D473030F116dDEE9F6B43aC78BA3` | same                                         | same                                         | same                                         |
| WETH9                              | `0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2` | `0x4200000000000000000000000000000000000006` | `0x82aF49447D8a07e3bd95BD0d56f35241523fBab1` | `0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73` |
| Morpho Blue                        | `0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb` | `0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb` | `0x6c247b1F6182318877311737BaC0844bAa518F5e` | `0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010` |
| Aave v3 PoolAddressesProvider      | `0x2f39d218133AFaB8F2B819B1066c7E434Ad94E9e` | `0xe20fCBdBfFC4Dd138cE8b2E6FBb6CB49777ad64D` | `0xa97684ead0e402dC232d5A977953DF7ECBaB3CDb` | none                                         |
| Aave v3 Pool                       | `0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2` | `0xA238Dd80C259a72e81d7e4664a9801593F98d1c5` | `0x794a61358D6845594F94dc1DB02A252b5b4814aD` | none                                         |
| Aave v4 Main Spoke                 | `0x94e7A5dCbE816e498b89aB752661904E2F56c485` | none                                         | none                                         | none                                         |
| Compound v3 USDC Comet (cUSDCv3)   | `0xc3d688B66703497DAA19211EEdff47f25384cdc3` | `0xb125E6687d4313864e53df431d5425969c15Eb2F` | `0x9c4ec768c28520B50860ea7a15bd7213a9fF58bf` | none                                         |
| SparkLend PoolAddressesProvider    | `0x02C3eA4e34C0cBd694D2adFa2c690EECbC1793eE` | none                                         | none                                         | none                                         |
| SparkLend Pool                     | `0xC13e21B648A5Ee794902342038FF3aDAB66BE987` | none                                         | none                                         | none                                         |

The Aave v3 Pool and protocol data provider are resolved from the addresses provider on each use
(mainnet data provider today: `0x0a16f2FCC0D44FaE41cc54e079281D84A363bECD`). On mainnet the Aave v4
Main Spoke is backed by the Core Hub `0xCca852Bc40e560adC3b1Cc58CA5b55638ce826c9`, and its oracle
`0x99B2B6CEa9C3D2fd8F4d90f86741C44B212a6127` is reserveId-keyed (`getReservesPrices`) with an 8-decimal
USD base. Mainnet tokens used in this guide: USDC `0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48` and
UNI `0x1f9840a85d5aF5bf1D1762F925BDADdC4201F984` (the Compound long-UNI collateral).

Superseded margin deployments remain live onchain but should not be integrated against. Their routers
are `0x000000000e69bAAd36D7569eA3Bd9cd07e3AA084` (2026-11-19, the first CreateX suite on all four
chains, before the Sherlock and OpenZeppelin diff audit fixes and `executeNested`),
`0x0000000000890d0ee01040c8855A0423e37c757B` (2026-10-22, mainnet, commit `1e818e62`),
`0x0000000000F57fCd0d5a78a19907240F1169EDEC` (2026-08-26, commit `0df9a61`, the pre-market-key ABI:
`Market` without `data`, owned adapters with `setMarket`, router governance and an adapter allowlist),
`0x000000000075e82F7B7DdC5DD1B4984b560eF5D4` (2026-08-12, pre-audit-fixes),
`0x00000000000Dc78b00e36d3a7997Bd9c4cd9F1f0`, and `0x0000000007e3176429aDd4F6f0280D5DbD11aEC8`
(earlier APIs), each with its own adapter set. Accounts derive from the router address, so a position
opened through one of them lives in a different account than the current router would compute; it
stays exitable through its own router or the owner escape hatch.

Morpho WETH/USDC market (collateral WETH, loan USDC), the canonical liquid market; its adapter key is
`Market.data = abi.encode(oracle, irm, lltv)` with oracle `0x0F948CBa8231Db7898ef36A4212581Ad7b1B4580`,
IRM `0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC`, LLTV `0.86e18`,
id `0x94b823e6bd8ea533b4e33fbc307faea0b307301bc48763acc4d4aa4def7636cd` (verified on-chain: ~$4M
supplied / ~$3.7M borrowed). A second, near-empty WETH/USDC market exists at oracle
`0xdC6fd5831277c693b1054e19E94047cB37c77615` (id `0x7dde86a1…`, ~$16K TVL); do not integrate against
it. Always confirm the market id and TVL with `cast` before pointing production at an oracle.

Aave v3 USDC reserve (the collateral for a short ETH market): liquidation threshold `7800` bps
(`0.78`), which `AaveLendingAdapter.maxLtvWad` returns as `0.78e18`. The addresses and this threshold
were verified on a mainnet fork at block 25319047.

Aave v4 Main Spoke reserve ids: WETH is reserveId `0` (the debt leg of a short, borrowable) and USDC
is reserveId `7` (the collateral leg, collateral factor `7800` bps, which
`AaveV4LendingAdapter.maxLtvWad` returns as `0.78e18`). Both reserves are on the Core Hub, so the
short-ETH key is `Market.data = abi.encode(uint256(7), uint256(0))` and the long-ETH key
`abi.encode(uint256(0), uint256(7))`. The
addresses, reserve ids, and collateral factor were verified on a mainnet fork at block 25330047. The
collateral factor is a governance parameter on the reserve's dynamic config, so read `maxLtvWad` live
before sizing a position; §9 describes what a cut does to positions opened under the earlier value.

Compound v3 long-UNI market (collateral UNI, debt USDC) on the cUSDCv3 Comet: UNI's borrow collateral
factor is `0.68e18` (Comet enforces this at borrow time, capping leverage near ~3.1x) and its liquidate
collateral factor is `0.74e18`, which `CompoundV3LendingAdapter.maxLtvWad` returns. These were verified
on a mainnet fork at block 25598384.

> Never hardcode an address without verifying it on-chain (`cast code` / `cast call`) for the target
> network.

---

## 11. Reference

### Param structs

```solidity
struct IncreaseParams {        // increasePosition
    ILendingAdapter adapter;
    Market market;
    uint256 equity;        // collateral equity (ignored if msg.value > 0)
    uint128 collateralToBuy;
    uint128 maxDebtIn;     // mandatory binding slippage cap (flash-take / Permit2 allowance)
    address universalRouter;   // Universal Router for this swap (must expose executeNested, 2.3.0+)
    bytes routeCommands;   // Universal Router route (buys collateralToBuy to your account)
    bytes[] routeInputs;   // per-command inputs for routeCommands
    Ltv maxLtvAfter;       // optional resulting-LTV bound (0 = skip; a non-zero bound must be < 1e18)
    uint256 subId;
    uint256 deadline;
}

// closePosition is a decreasePosition with debtToRepay == type(uint256).max (there is no
// separate close entry point or CloseParams struct).
struct DecreaseParams {    // decreasePosition (partial decrease, or full close via max debtToRepay)
    ILendingAdapter adapter;
    Market market;
    uint256 debtToRepay;   // type(uint256).max = full close
    uint128 maxCollateralIn; // mandatory on the swap path (ignored for a zero-debt close)
    address universalRouter;   // Universal Router for this swap (must expose executeNested, 2.3.0+)
    bytes routeCommands;   // Universal Router route (buys debtToRepay to your account)
    bytes[] routeInputs;   // per-command inputs for routeCommands
    Ltv maxLtvAfter;       // mandatory on a partial decrease (zero reverts LtvBoundRequired; must be < 1e18); ignored on a full close
    uint256 subId;
    uint256 deadline;
}

struct AddCollateralParams { // addCollateral
    ILendingAdapter adapter;
    Market market;
    uint256 amount;        // collateral to add (ignored if msg.value > 0)
    uint256 subId;
    uint256 deadline;
}
```

### MarginRouter functions


| Function                                             | Access               | Notes                                 |
| ---------------------------------------------------- | -------------------- | ------------------------------------- |
| `increasePosition(IncreaseParams) payable`           | anyone               | own account; a second increase adds leverage |
| `decreasePosition(DecreaseParams) payable`           | anyone               | own account; partial delever or full close (`debtToRepay == max`) |
| `addCollateral(AddCollateralParams) payable`         | anyone               | own account                           |
| `execute(bytes unlockData, uint256 deadline) payable`| anyone               | own accounts; arbitrary plan (§4.1)   |
| `accountOf(address owner, uint256 subId) view`       | anyone               | predicted account address             |
| `createAccount(address owner, uint256 subId) payable`| anyone               | deploys the deterministic account (idempotent) |

The router has no governance functions: no allowlist, no owner, and no admin surface.


### MarginAccount functions

`owner()`, `manager()` (views); `supplyCollateral`, `withdrawCollateral`, `borrow`, `repay`, `sweep`
(manager or owner; recipients constrained to manager/owner; `sweep` with `address(0)` moves native
value and is the account's only native exit); `execute(adapter, adapterCall)` (owner only escape
hatch; payable, so it is the way native value gets in, with `sweep` as the way out).

### Lending adapter read functions

All four adapters — `MorphoLendingAdapter`, `AaveLendingAdapter` (Aave v3), `AaveV4LendingAdapter`, and
`CompoundV3LendingAdapter` — expose the same `ILendingAdapter` reads: `lendingProtocol()`,
`isSupportedMarket(Market)`, `positionOf(account, Market)`, `maxLtvWad(Market)`,
`currentLtvWad(account, Market)`, and `describePosition(account, Market)`. The encode surface (see
§3.3) is the four encoders `encodeSupplyCollateral` / `encodeWithdrawCollateral` / `encodeBorrow` /
`encodeRepay`, each returning the `Call` sequence the account performs; on the Aave adapters the
supply sequence ends with the venue's explicit collateral-enable call, on Morpho and Compound it is the
supply alone. The adapters are stateless and unowned: there is no `setMarket`, no `MarketSet`
event, and no ownership surface. Only the `Market.data` encoding differs by venue (§3.1):

- `MorphoLendingAdapter`: `abi.encode(address oracle, address irm, uint256 lltv)`; the market must
exist on Morpho Blue.
- `AaveLendingAdapter`: empty; both assets must be live Aave v3 reserves.
- `AaveV4LendingAdapter`: `abi.encode(uint256 collateralReserveId, uint256 debtReserveId)`; each
reserve's `underlying` must match the currency and both must share a Hub. Its `lendingProtocol()` is
the bound Spoke.
- `CompoundV3LendingAdapter`: empty; `debt` must be the bound Comet's base token and `collateral` a
listed Comet collateral asset. Its `lendingProtocol()` is the bound Comet.

### Errors


| Source   | Error                                                            | Meaning                                                                                                                   |
| -------- | ---------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------- |
| router   | `DeadlinePassed(uint256)`                                        | `block.timestamp` past `deadline`                                                                                         |
| router   | `SlippageBoundRequired()`                                        | a mandatory swap slippage bound is zero: `maxDebtIn` on an increase, `maxCollateralIn` on a decrease or close that swaps  |
| router   | `LtvBoundRequired()`                                             | a partial decrease's mandatory `maxLtvAfter` is zero (optional only on an increase, where zero skips the check)           |
| router   | `IneffectiveLtvBound(Ltv)`                                       | a non-zero `maxLtvAfter` is at or above 100% (`1e18`), so it could never bind (supply a bound below 100%, or 0 to skip)   |
| router   | `ZeroAmount()`                                                   | a required amount is zero: `collateralToBuy`, an `addCollateral` or `PULL_TO_ACCOUNT` amount, a partial `debtToRepay`, or an `ACCOUNT_REPAY` whose zero amount resolves to an empty debt-token balance  |
| router   | `PositionUnhealthy()`                                            | resulting LTV exceeds the bound                                                                                           |
| router   | `NoDebtToRepay()`                                                | a partial decrease targeted a debt-free position (nothing to repay; exit with a full close instead)                       |
| router   | `NativeCollateralMismatch()`                                     | native ETH sent but collateral is not WETH                                                                                |
| router   | `NativeNotSupported()`                                           | native value, `WRAP`, or `UNWRAP` on a router deployed without WETH9 (a chain with no 1:1 wrapped native, such as Arc)     |
| router   | `IncompleteFill(uint256 requested, uint256 received)`            | the exact-output position swap (increase or decrease/close) under-filled (thin pool); the swap is all-or-nothing           |
| router   | `NoActiveAccount()`                                              | an `execute` plan ran an account-scoped action with no preceding `SET_ACCOUNT`                                            |
| router   | `UniversalRouterNotSet()`                                        | a `ROUTE_SWAP` (a curated swap or an `execute` route action) named the zero address as its Universal Router              |
| router   | `UniversalRouterDeltaNotZero(Currency, int256)`                  | a `ROUTE_SWAP` started while the Universal Router already owed the pool in the route's input currency (left by an earlier action or a hook) |
| router   | `UnboundedRouteAllowance()`                                      | a `ROUTE_SWAP` set `maxIn` to `type(uint160).max`, the one Permit2 allowance that is never decremented, so the spend could not be measured |
| router   | `CollateralBelowSnapshot(uint256 balanceBefore, uint256 balanceAfter)` | a decrease left the router with less collateral than before its unlock: the route spent more than the position released and the router would have paid the rest from a balance that is not the caller's |
| router   | `GasLimitTooLow()`                                               | a position read was reached with less than `POSITION_READ_GAS * 64 / 63 + POSITION_EVENT_GAS` gas left: the gas limit cannot fund the best-effort read and its events, which a node's estimate covers (§4.1, item 6) |
| V4Router | `V4TooMuchRequested(uint256 maxAmountInRequested, uint256 amountRequested)` | an exact-output swap would consume more input than its maximum (a `maxDebtIn` / `maxCollateralIn` below the true swap cost on the curated flows) |
| V4Router | `V4ExactOutputUnfilled(uint256 amountOutRequested, uint256 amountOutReceived)` | a native v4 exact-output swap (or hop) delivered less than requested, e.g. the pool ran dry before the price limit; exact output is all-or-nothing |
| V4Router | `V4TooMuchRequestedPerHopSingle(uint256 minPrice, uint256 priceX36)` | a swap's realized per-hop price fell below the caller's `minHopPriceX36` bound                                        |
| account  | `NotAuthorized()`                                                | caller is neither manager nor owner                                                                                       |
| account  | `ReceiverNotAllowed(address)`                                    | recipient is neither manager nor owner                                                                                    |
| adapter (all) | `MarketNotSupported(Currency, Currency)`                    | an encode/read for a key the venue has no market for: Morpho market not created, Aave v3 asset not a reserve, Aave v4 reserve id unconfigured, Compound collateral not listed |
| adapter (all) | `InvalidMarketData(uint256 length)`                         | `Market.data` is not the adapter's canonical shape (Morpho 96 bytes, Aave v4 64 bytes, Aave v3 and Compound empty)     |
| adapter (Compound) | `DebtNotBaseToken(Currency, address)`                  | an encode/read whose `debt` is not the bound Comet's base token                                                           |
| adapter (all) | `ZeroAddress()`                                             | a required address is zero at construction (Morpho: the Morpho singleton; Aave v3: the resolved Pool or data provider; Aave v4: the Spoke; Compound: the Comet's base token) |
| adapter (Aave v3/v4, Compound) | `AccountMismatch(address, address)`             | a withdraw was encoded for an account other than the caller (the account always passes its own address)                 |
| adapter (Morpho) | `RepayBelowOneShare(uint256)`                         | a strictly partial repay is worth less than one borrow share, so Morpho would take it without reducing the debt  |
| adapter (Aave v4) | `ReserveMismatch(uint256, address, address)`         | an encode/read whose reserve id exists but its onchain `underlying` is not the currency named on that side of the key    |
| adapter (Aave v4) | `HubMismatch(address, address)`                      | an encode/read whose collateral and debt reserves are on different Hubs (a single v4 position cannot span Hubs)          |


### Events

`PositionUpdated` (a best-effort resulting-state snapshot emitted after every router
supply/withdraw/borrow/repay: curated flows, `execute` plans, and the unlock-free `addCollateral` /
zero-debt close; not after sweeps or pulls of venue receipt tokens, escape-hatch calls, or venue-side
actions by third parties), `PositionIncreased`, `PositionDecreased` (a full close is a
`PositionDecreased` with the position emptied), and `CollateralAdded` (router). All four name the
`adapter` (indexed) whose reads fill them; the adapter is caller-chosen and unlisted, so accept them only
for adapter deployments you trust. `PositionIncreased`, `PositionDecreased`, and `PositionUpdated` carry
the market key (`collateral`, `debt`, `marketData`) so two same-pair markets on one venue stay
distinguishable. The adapters emit no events. Account events:
`CollateralSupplied`, `CollateralWithdrawn`, `Borrowed`,
`Repaid`, `Swept` (account); `AccountCreated` (account factory). Indexers can key on `PositionUpdated`
for resulting state uniformly across curated and `execute` paths; the `Position*` increase/decrease
events add the per-operation deltas on the curated path — see §4.1.

`AccountCreated` accompanies a `PositionIncreased` only when that transaction deploys the account: the
public `createAccount`, `addCollateral`, and an `execute` plan's `SET_ACCOUNT` can all deploy it earlier.
Classify an open versus an add from the position's prior debt (the event's resulting `debtTotal` minus
`debtDrawn`), not from the factory event.

Event-field caveats:

- The delta events report **requested** amounts where their NatSpec says so: a partial decrease's
`debtRepaid` is the caller's `debtToRepay` (a request above the live debt clamps at the venue and the
field then over-reports), and an increase's `equity` is the caller's contribution only (the
`OPEN_DELTA` supply also absorbs any idle balance the account already held). `PositionUpdated` always
carries measured resulting state — prefer it for accounting.
- Every `describePosition`-derived emission is **best-effort**: if the venue read reverts (oracle
downtime, a market the venue no longer has), the snapshot and the rich delta event are skipped rather than
reverting the completed mutation, so a mutation during venue downtime can emit only account-level and
venue events.
- The account's `CollateralWithdrawn` logs the **account's own balance delta**, which is zero on
Morpho, Aave v3, and Compound (their withdrawals deliver straight to the receiver); only Aave v4
routes through the account and logs the delivered amount.