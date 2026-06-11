# tokenize.it — Security Review

[![Solidity](https://img.shields.io/badge/Solidity-0.8.34-363636?logo=solidity)](https://soliditylang.org/)
[![Foundry](https://img.shields.io/badge/tested%20with-Foundry-black)](https://getfoundry.sh/)
[![Critical](https://img.shields.io/badge/Critical-0-success)](#results)
[![PoCs](https://img.shields.io/badge/PoCs-6%20passing-success)](#proof-of-concept-suite)
[![License](https://img.shields.io/badge/License-MIT-blue)](./LICENSE)

Independent, invariant-driven security review of the **tokenize.it** core protocol — a modular
system for issuing compliance-gated tokenized company equity on the EVM (token, primary issuance,
secondary market, lockups, dividends, and exits).

> **TL;DR** — Five high-value theft/freeze hypotheses were turned into executable Foundry invariants
> and **disproven under fuzzing**, including across contract boundaries. No Critical or High issue was
> found; the residual surface is documented owner powers. Full writeup:
> **[tokenize.it-Security-Review.md](./tokenize.it-Security-Review.md)**.

---

## Scope

| | |
|---|---|
| **Target** | [corpus-io/tokenize.it-smart-contracts](https://github.com/corpus-io/tokenize.it-smart-contracts) |
| **Commit** | `52b0322fb566c7143d09c23b7bd30f2e092e0691` |
| **Contracts** | 15 (token · issuance · lockup · payout layers) |
| **Toolchain** | Solidity `0.8.34` · Foundry `1.6.0-nightly` · forge-std `v1.9.6` · OZ `4.9.6` |

## Results

| Severity | Count |
|----------|-------|
| Critical | 0 |
| High | 0 |
| Medium | 0 |
| Low (centralization) | 2 |
| Informational | 4 |

The work focused on the protocol's accounting core — pull-payment ledgers, dividend distribution,
vesting splits, and cross-currency exit math — i.e. the places most likely to hide a fund-loss bug.
Each was reduced to a conserved quantity or ordering property and fuzzed.

## Proof-of-concept suite

Every PoC is an executable property, not a narrative. They double as regression tests.

| PoC | Property proven | Runs |
|-----|-----------------|------|
| [`AuditSolvency.t.sol`](./poc/AuditSolvency.t.sol) | `CoinvestedPosition`: `Σ pull-credits == balance` (with live fee) | 256 |
| [`AuditConservation.t.sol`](./poc/AuditConservation.t.sol) | `Distribution`: eligibility conserved under `reassign`; no double-claim | 256 |
| [`AuditVestingInvariant.t.sol`](./poc/AuditVestingInvariant.t.sol) | `Vesting`: `minted ≤ granted` + `released ≤ allocation` (stateful) | stateful |
| [`AuditExitCrossCurrency.t.sol`](./poc/AuditExitCrossCurrency.t.sol) | Cross-currency `claimExit` split == first-principles model | 256 |
| [`AuditIntegration.t.sol`](./poc/AuditIntegration.t.sol) | Dividend↔ledger isolation + `TimeLock↔Distribution↔Exit` chain | 256 |

## Reproduce

The PoCs are drop-in Foundry tests for the target protocol. A helper script automates the full
setup (clone at the reviewed commit, pin `forge-std`/`ds-test`, install OZ, copy PoCs, run):

```bash
./scripts/reproduce.sh
```

…or do it by hand:

```bash
git clone https://github.com/corpus-io/tokenize.it-smart-contracts
cd tokenize.it-smart-contracts
git checkout 52b0322fb566c7143d09c23b7bd30f2e092e0691
# deps: forge-std v1.9.6 (+ pinned ds-test), OZ 4.9.6 via `npm i --legacy-peer-deps`
cp ../tokenize.it-AUDIT/poc/Audit*.t.sol test/
export FOUNDRY_PROFILE=fastDev
forge test --match-path 'test/Audit*.t.sol' -vv
forge test --match-test testTokenStorageGap
```

Expected: every suite reports `ok. 0 failed`.

## Repository layout

```
.
├── tokenize.it-Security-Review.md   # the full report
├── poc/                             # Foundry invariant / fuzz harnesses
│   ├── AuditSolvency.t.sol
│   ├── AuditConservation.t.sol
│   ├── AuditVestingInvariant.t.sol
│   ├── AuditExitCrossCurrency.t.sol
│   └── AuditIntegration.t.sol
├── scripts/
│   └── reproduce.sh                 # one-shot setup + test runner
├── README.md
└── LICENSE
```

## About

Independent smart-contract security research by **WhyUSayMyName**. I favour invariant-driven review:
rather than chase patterns, I model what *must* stay true (solvency, conservation, non-inflation) and
try to break it with property-based fuzzing.

- GitHub: [@WhyUSayMyName](https://github.com/WhyUSayMyName)
- Open to security engagements, contests, and CTFs.

---

*This review is best-effort and time-boxed; it is not a guarantee of the absence of vulnerabilities.
The PoC files import the target protocol, which is licensed AGPL-3.0-only by its authors; see
[LICENSE](./LICENSE) for how that interacts with this repository.*
