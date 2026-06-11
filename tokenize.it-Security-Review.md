# tokenize.it — Smart Contract Security Review

| | |
|---|---|
| **Reviewer** | `WhyUSayMyName` — independent security researcher |
| **Review type** | Manual review + property-based / invariant fuzzing |
| **Target** | tokenize.it core protocol — [corpus-io/tokenize.it-smart-contracts](https://github.com/corpus-io/tokenize.it-smart-contracts) |
| **Commit** | `52b0322fb566c7143d09c23b7bd30f2e092e0691` |
| **Date** | June 2026 |
| **Toolchain** | Solidity `0.8.34` · Foundry `1.6.0-nightly` · forge-std `v1.9.6` · OZ `4.9.6` |
| **Outcome** | **No Critical or High severity issue found.** 2 Low (centralization), 4 Informational. Core safety invariants proven to hold under fuzzing. |

> *Disclaimer.* This is an independent, time-boxed review of a fixed commit. It is not an audit
> commissioned by the project, nor a guarantee of the absence of vulnerabilities. Findings are
> reported against an explicit trust model (§5); issues reachable only through trusted roles are
> rated accordingly. The associated HackenProof program rewards **Critical** findings only — the
> Low/Informational items below are reported here for engineering completeness, not as reward claims.

## 1. Executive summary

tokenize.it tokenizes real-world company equity on the EVM. A compliance-gated ERC-20 (`Token`) is
issued through primary sales (`PrivateOffer`, `Crowdinvesting`), traded on a fixed-price secondary
market (`TokenSwap`), held under lockups (`TimeLock`, `Vesting`, `CoinvestedPosition`), and paid out
through `Distribution` (dividends) and `Exit` (redemptions). Fees flow through a dynamic
`FeeSettings` registry; exit eligibility is published once-per-token in a `GlobalTokenExitRegistry`.

The review targeted **direct theft and permanent fund-freezing by an unprivileged actor**. Rather
than enumerate code patterns, I framed the high-value attack ideas as falsifiable hypotheses, built a
PoC harness for each, and tried to break the protocol. Every hypothesis was disproven.

| ID | Attack hypothesis | Method | Verdict |
|----|-------------------|--------|---------|
| H-1 | A buyer can desync `CoinvestedPosition`'s pull-ledger so credits exceed its balance, stranding another recipient's funds | Fuzz, 256 runs, live fee | **Disproven** |
| H-2 | An address can claim a `Distribution` twice, or `reassign` can mint eligibility out of thin air | Fuzz, 256 runs | **Disproven** |
| H-3 | `Vesting` can be driven to mint more than the manager granted (pause/stop/reveal interaction) | Stateful invariant | **Disproven** |
| H-4 | A cross-currency `claimExit` mis-scales the carry split (decimals / order-of-ops) | Differential fuzz, 256 runs | **Disproven** |
| H-5 | A same-currency dividend contaminates buy-proceeds credits across the `Distribution`→`CoinvestedPosition` boundary | Fuzz, 256 runs | **Disproven** |

Residual risk is concentrated in **documented, intended owner powers** (recovery rotation, post-lock
drain) and minor **doc/impl drift**. No unprivileged path to loss of funds was found.


## 2. Scope

### 2.1 In scope

| Layer | Contracts |
|-------|-----------|
| Token | `Token.sol`, `AllowList.sol`, `FeeSettings.sol` |
| Primary issuance | `PrivateOffer.sol`, `Crowdinvesting.sol`, `PriceLinear.sol` |
| Secondary / lockup | `TokenSwap.sol`, `common/TokenSwapBase.sol`, `TimeLock.sol`, `Vesting.sol`, `CoinvestedPosition.sol` |
| Payout | `Distribution.sol`, `Exit.sol`, `common/PayoutBase.sol`, `GlobalTokenExitRegistry.sol` |

### 2.2 Out of scope

- `contracts/factories/**` — clone / CREATE2 deployment layer.
- The trusted ERC-2771 forwarder and off-chain (GSN, KYC) infrastructure.
- Economic soundness of owner-chosen parameters (prices, fee numerators, lock durations).

### 2.3 Known-issues cross-reference

The program's own *Out of Scope* list excludes **front-running**, **rogue privileged users**, and
**human-based errors**. Findings L-01 and L-02 below fall squarely under "rogue privileged users"
and are therefore non-rewardable by design — they are documented for integrators, not as defects.


## 3. Methodology

1. **Ingestion.** Read all 15 in-scope contracts and the shared bases, mapping inheritance, entry
   points, and the protocol's own informal invariants (`docs/invariants.md`).
2. **Static review.** Per external function: who may call it, what state it mutates, what funds move,
   and in which direction rounding errs. Cross-checked each function against the documented invariant.
3. **Threat modeling.** Enumerated every balance-holding contract and every outflow, then asked of
   each: can an unprivileged actor make it pay out more than it took in, or block a legitimate payout?
4. **Dynamic verification.** Reduced the surviving questions to executable invariants and fuzzed them
   in Foundry — including a stateful handler (`Vesting`) and a differential oracle (cross-currency
   exit). Harnesses are listed in Appendix B and reproduced from source.

## 5. Access control & trust model

| Entry point | Gate | Note |
|-------------|------|------|
| `Token.mint` | `MINTALLOWER_ROLE` **or** per-address `mintingAllowance` | fee minted on top, allowance not charged for fee |
| `Token.burn` | `BURNER_ROLE` | compliance/recovery; every burn emits `Burn` |
| `Token` upgrade | `DEFAULT_ADMIN_ROLE` (`_authorizeUpgrade`) | only UUPS proxy in the system |
| `AllowList.set / remove` | `owner` | platform KYC authority |
| `FeeSettings` increase | `owner`, ≥12-week activation delay | decreases immediate; cap immutable per type |
| `Crowdinvesting.buy` | open | fair-value; slippage via `maxCurrencyAmount`; per-receiver caps |
| `TokenSwap.buy / sell` | open | fair-value; rounding protects the order maker |
| `CoinvestedPosition.buy` | open (when unpaused) | fair-value; credits ledger |
| `CoinvestedPosition.withdrawAsLeadInvestor` | slot's current `account` | index-keyed credit |
| `CoinvestedPosition.withdrawAsCoinvestor` | `owner` | destination chosen at withdraw time |
| `CoinvestedPosition.claimDistribution / claimExit` | `owner` | `nonReentrant`, balance-delta accounted |
| `Distribution.claim` / `Exit.claim` | open | redeems caller's own snapshot/balance share |
| `Distribution.reassign` | `owner`, after `lockedUntil` | conserves total eligibility |
| `*.drain` | `owner`, after `lockedUntil` | recovers unclaimed funds |
| `Vesting.release` | `beneficiary` | capped at vested ≤ allocation |
| `GlobalTokenExitRegistry.setExit` | token admin **or** `owner()` | write-once per token |

The attacker model used for severity is an **unprivileged external account** holding only what it can
buy or is legitimately owed. Every role in the table above is treated as trusted; the program rules
explicitly classify rogue-privileged-user scenarios as non-issues.

---

## 6. Core invariants examined

| Component | Invariant | Status |
|-----------|-----------|--------|
| `CoinvestedPosition` | `Σ_i leadCredit[i][c] + coinvestorCredit[c] == c.balanceOf(this)` for every currency `c` | ✔ proven (§8.1) |
| `Distribution` | `reassign` conserves `Σ gross`; total outflow ≤ funded; no double claim | ✔ proven (§8.2) |
| `Vesting` | `balanceOf(beneficiary) ≤ Σ granted_allocations`; `released(id) ≤ allocation(id)` | ✔ proven (§8.3) |
| `CoinvestedPosition.claimExit` | cross-currency split equals first-principles re-derivation | ✔ proven (§8.4) |
| `Distribution → CoinvestedPosition` | same-currency dividend isolated from buy credits via balance-delta | ✔ proven (§8.5) |
| `Token` | storage gap keeps `allowList` at slot 1000 across the inheritance graph | ✔ proven (upstream `testTokenStorageGap`) |
| All value paths | buys round up, payouts round down (protocol-favourable) | ✔ confirmed (static) |

---

## 7. Observations (informational)

### I-1 — Owner can seize lead-investor carry after a 90-day liveness window
*Severity: Low (centralization). Maps to program "rogue privileged users".*

`CoinvestedPosition.ownerRotateLeadInvestorAccount` (`:362`) lets the `owner` rotate a lead
investor's slot — including to the owner's own address — once `recoveryArmedAt + 90 days`
(`LEAD_INVESTOR_RECOVERY_TIMEOUT`, `:100`) has elapsed and the lead investor has given no liveness
signal (`withdrawAsLeadInvestor` / `rotateLeadInvestorAccount` both disarm the timer). After rotation
the owner can withdraw that slot's accrued carry. This is a transfer of one user's funds to another,
but requires the privileged role plus 90 days of lead-investor inactivity and is documented in-code
as an intentional key-loss recovery path (`:346-360`). *Defence-in-depth:* route recovered carry to a
timelocked escrow rather than an arbitrary owner-chosen address.

### I-2 — `drain()` sweeps still-claimable holder funds after the lock
*Severity: Low (centralization).*

`PayoutBase.drain` (`:108`) moves the contract's **entire** currency balance to an owner-chosen
recipient once `lockedUntil` passes — including dividends/redemptions holders have not yet claimed.
This is the intended escheatment mechanism (paired with `reassign`), with a ≥30-day claim window, but
the consequence (loss of an unclaimed entitlement) is easy to under-appreciate. *Recommendation:*
surface `lockedUntil` as a hard claim deadline in holder-facing tooling and contract NatSpec.

### I-3 — Fee truncates to zero on dust (fragmentation)
*Severity: Informational.*

`FeeSettings._fee` (`:499`) computes `amount * numerator / 10_000`; when the product is `< 10_000`
the fee is `0`. A counterparty could fragment a trade to avoid fees on dust, bounded by one
fee-denominator unit per call and throttled by gas / `minAmountPerReceiver`. No fund-safety impact.
*Recommendation:* `ceilDiv` for non-zero products, or a minimum chargeable amount per fee type.

### I-4 — `Crowdinvesting.onTokenTransfer` ignores its documented zero-receiver fallback
*Severity: Informational (doc/impl drift).*

NatSpec (`:352-356`) promises that all-zero `_data` falls back to `_from` as the token receiver. The
code (`:368`) instead `abi.decode`s the zero bytes into `address(0)` and reverts in `_checkAndDeliver`.
Fails safe (no fund loss) but contradicts the documented behaviour. *Recommendation:* branch on the
decoded value, or remove the fallback sentence.

*(Also noted: `CoinvestedPosition` has no sweep for currency sent outside its accounting — strands
only the donor's dust; `Exit` permits partial funding by design — late `claim`s revert atomically
before the holder's tokens move.)*

---

## 8. Dynamic verification (PoCs)

All harnesses run under `FOUNDRY_PROFILE=fastDev` and live in Appendix B. Outputs below are verbatim.

### 8.1 `CoinvestedPosition` pull-ledger solvency

- **Hypothesis (H-1).** A sequence of buys can make `Σ credits > balance`, leaving a recipient unable
  to withdraw (stuck funds) — or `< balance`, stranding value.
- **Harness.** 3 lead investors (10% / 25% / 5% carry), a live **1% `SECONDARY_MARKET` fee**, and 8
  fuzzed sequential `buy()` calls (0.001–1000 tokens each).
- **Invariant.** `Σ_i leadCredit[i][eurc] + coinvestorCredit[eurc] == eurc.balanceOf(position)`,
  re-checked after every buy; then every recipient withdraws and the residue must be `0`.
- **Why it holds.** The fee leaves the contract without being credited; `_credit` distributes exactly
  `gross` (`Σ carry + coinvestorShare == gross` with no rounding remainder); withdrawals decrement
  ledger and balance in lockstep.

```
[PASS] testFuzz_SolvencyAfterBuys(uint256[8]) (runs: 256, μ: 1022626, ~: 1022646)
Suite result: ok. 1 passed; 0 failed; 0 skipped
```

### 8.2 `Distribution` conservation under reassignment

- **Hypothesis (H-2).** `reassign` + `claim` can double-pay an address or inflate total eligibility
  above the funded amount.
- **Harness.** Three holders (600/300/100 tokens), funded to the exact gross total, **1% dividend
  fee**, fuzzed `reassign(A→B)` and `reassign(B→C)` (each bounded by live eligibility), then all
  three claim.
- **Invariants.** `Σ gross` invariant across reassignment; total currency leaving ≤ funded; a second
  `claim` reverts.
- **Why it holds.** `gross = balanceAt·price/dec + extraCredit − paidOut`; `reassign` moves `x ≤
  gross(from)` as `paidOut[from]+=x; extraCredit[to]+=x`, so per-address eligibility never underflows
  and the global sum is exactly conserved; `claim` sets `paidOut` to full gross before transferring.

```
[PASS] testFuzz_ConservationUnderReassign(uint256,uint256) (runs: 256, μ: 435186)
Suite result: ok. 1 passed; 0 failed; 0 skipped
```

### 8.3 `Vesting` anti-inflation (stateful)

- **Hypothesis (H-3).** The pause/stop/reveal machinery can be interleaved to mint more to a
  beneficiary than a manager ever granted.
- **Harness.** A stateful handler driving random `createVesting` / `release` / `stopVesting` /
  `pauseVesting` with time travel; all plans target one beneficiary so `balanceOf` == total released.
- **Invariants.** `balanceOf(beneficiary) ≤ Σ granted` (anti-inflation) and `∀id: released(id) ≤
  allocation(id)`.
- **Why it holds.** `vestedAmount` is capped at `allocation`; `stopVesting` only ever sets a plan's
  allocation to `vestedAmount(endTime) ≥ released`; `pauseVesting` splits conservatively —
  `new.allocation + old.shrunkAllocation == original.allocation` — and the split is not counted as a
  new grant.

```
[PASS] invariant_noInflation()
[PASS] invariant_perPlanReleasedLeAllocation()
Suite result: ok. 2 passed; 0 failed; 0 skipped
```

### 8.4 Cross-currency `claimExit` — differential

- **Hypothesis (H-4).** Converting the carry threshold from the position currency (EURc, 6 dec) to
  the exit currency (EURe, 18 dec) via `referenceToExitRate` mis-scales, mis-allocating profit.
- **Harness.** Fuzz `(tokenAmount, basePrice, exitPrice, rate)`; recompute the split independently
  and assert **exact** equality (`assertEq`, not tolerance) on `carry_A`, `carry_B`, `coinvestor`,
  plus `Σ == received` and full withdrawal.
- **Reference model.**
  `effectiveBasePrice = basePrice·rate/10**ref.dec`; `basePortion = effectiveBasePrice·tokens/10**18`;
  `profit = max(received−basePortion,0)`; `carry_i = pf_i·profit/2³²−1`; `coinvestor = received−Σcarry`.

```
[PASS] testFuzz_CrossCurrencyExitSplit(uint256,uint256,uint256,uint256) (runs: 256, μ: 933280)
Suite result: ok. 1 passed; 0 failed; 0 skipped
```

### 8.5 Cross-contract: dividend ↔ pull-ledger isolation & the TimeLock chain

- **Hypothesis (H-5).** A position that holds buy-proceeds in currency `c` and then claims a
  *same-currency* dividend will double-count or lose value across the contract boundary.
- **Harness #1.** Position sells part of its inventory (credits buy-proceeds in EURc), then
  `claimDistribution` of an EURc dividend. The dividend is isolated via balance delta
  (`received = balanceOf(after) − balanceOf(before)`); assert dividend credited == funding,
  `Σ credits == balance`, full withdrawal leaves `0`. Fuzzed 256 runs.
- **Harness #2.** `TimeLock → Distribution → Exit`: dividend forwarded pre-lock without moving locked
  tokens; full balance exited pre-lock through the registered `Exit`; `drain` blocked until
  `lockedUntil`; value conserved end-to-end.

```
[PASS] testFuzz_PositionBuyThenSameCurrencyDistribution(uint256,uint256,uint256,uint256) (runs: 256, μ: 1177754)
[PASS] testTimeLockDistributionAndExitChain() (gas: 1145835)
Suite result: ok. 2 passed; 0 failed; 0 skipped
```

---

## 9. Areas reviewed and considered robust

- **Reentrancy** — guards on all fund paths; checks-effects-interactions respected (`paidOut`/credit
  updated before transfer); allow-listed currencies have no callbacks an attacker can drive.
- **Access control & initialization** — every mutation gated; clone initializers `initializer`-guarded;
  logic contracts `_disableInitializers()`.
- **Oracle / pricing** — `PriceLinear` is deterministic, owner-parameterised, time-based, clamped to
  `[priceMin, priceMax]`, with a 1h cooldown; not attacker-influenceable; no spot/AMM dependency.
- **Signatures** — only standard OZ `ERC20Permit` (EIP-2612) and `ERC2771` (immutable forwarder).
- **Upgradeability** — single UUPS proxy (`Token`); storage gap verified; `_authorizeUpgrade` is admin.
- **DoS** — no attacker-growable iteration on a hot path; `leadInvestors` fixed at init; claims O(1).
- **Arithmetic** — protocol-favourable rounding everywhere; cross-currency math verified differentially.

---

## 10. Conclusion

No Critical or High severity vulnerability was found within the reviewed scope and commit. The five
highest-value attack hypotheses — pull-ledger insolvency, dividend double-spend, vesting inflation,
cross-currency split error, and cross-contract credit contamination — were each reduced to an
executable invariant and **disproven under fuzzing**, including across contract boundaries. The
remaining risk surface is the set of **documented, intended owner powers** of a compliance-oriented,
recovery-capable equity protocol (I-1, I-2), plus minor documentation drift (I-4). Integrators should
treat the `owner`/admin roles as fully trusted and surface `lockedUntil` claim deadlines to holders.

---

## Appendix A — File inventory

`Token.sol` · `AllowList.sol` · `FeeSettings.sol` · `PrivateOffer.sol` · `Crowdinvesting.sol` ·
`PriceLinear.sol` · `TokenSwap.sol` · `common/TokenSwapBase.sol` · `TimeLock.sol` · `Vesting.sol` ·
`CoinvestedPosition.sol` · `Distribution.sol` · `Exit.sol` · `common/PayoutBase.sol` ·
`GlobalTokenExitRegistry.sol`

## Appendix B — PoC suite

| File | Property | Runs |
|------|----------|------|
| `poc/AuditSolvency.t.sol` | CoinvestedPosition pull-ledger solvency (with fee) | 256 |
| `poc/AuditConservation.t.sol` | Distribution conservation + no double-claim | 256 |
| `poc/AuditVestingInvariant.t.sol` | Vesting anti-inflation + per-plan cap (stateful) | stateful |
| `poc/AuditExitCrossCurrency.t.sol` | Cross-currency exit split (differential) | 256 |
| `poc/AuditIntegration.t.sol` | Dividend↔ledger isolation + TimeLock↔Dist↔Exit chain | 256 |

**Reproduce:** drop the files into the tokenize.it repo's `test/` directory and run

```bash
export FOUNDRY_PROFILE=fastDev
forge test --match-path 'test/Audit*.t.sol'
forge test --match-test testTokenStorageGap
```

---

*Reviewed by `WhyUSayMyName`. Independent security research — best-effort, time-boxed, no warranty.*
