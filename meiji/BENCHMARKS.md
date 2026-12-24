# Meiji `/live` Integration Stack & Benchmarks (`meiji/live`)

Rolling integration branch on `meiji-industries/unkernel` stacked on `pithings/unkernel` `main` (`5c62e13`, Linux v7.4).

Each candidate upstream PR is evaluated **individually and incrementally** against the current `meiji/live` tip using real Meiji Sampler `/live` workloads (Chrome `AudioWorklet` + `SharedArrayBuffer` ring + 8-pad 16th-note polyphonic stress + static AArch64 audio DSP / vector / timer / vsock-under-load microbenchmarks).

To check which stacked PRs have been merged, updated, or closed upstream before re-stacking onto a newer `upstream/main`:

```sh
node meiji/check-upstream.mjs
```

## Current Stack Summary (2026-12-24, re-stacked on `5c62e13`)

Only **1 open PR (2 commits — our own `#368`)** remains carried above `upstream/main` (`5c62e13`), down from 5 PRs (6 commits) on `d972500`:

| Upstream PR | Author | Source SHA | Area | Decision | Status / Impact |
| --- | --- | --- | --- | --- | --- |
| [#368](https://github.com/pithings/unkernel/pull/368) | `@adammeghji` | `bd6657646f` | kernel + js | **KEEP** | Base Meiji low-latency audio PR: half-period `kwsnd` hrtimer (`1–10 ms`), `384`-frame min buffer, widened WASI `shortWait`. Sole remaining fork delta. |
| [#361](https://github.com/pithings/unkernel/pull/361) | `@mering` | `f84ec89` | kernel | **UPSTREAMED** | Merged upstream (`f84ec89` + `0f20c07` SMP-only `SCHED_FIFO`); folded into `upstreamBase` `5c62e13`. |
| [#358](https://github.com/pithings/unkernel/pull/358) | `@mering` | `57b8f28` | kwemu JIT | **UPSTREAMED** | Integrated via `#377` on top of `#371`; folded into `upstreamBase`. |
| [#355](https://github.com/pithings/unkernel/pull/355) | `@mering` | `d3f4797` | kwemu JIT | **UPSTREAMED** | Integrated via `#377`; folded into `upstreamBase`. |
| [#359](https://github.com/pithings/unkernel/pull/359) | `@mering` | `3e0f3ce` | kernel | **UPSTREAMED** | Merged upstream as `3e0f3ce`; folded into `upstreamBase`. |
| [#354](https://github.com/pithings/unkernel/pull/354) | `@mering` | `580e63d` | kwemu JIT | **UPSTREAMED** | Integrated via `#371` + `#377`; folded into `upstreamBase`. |
| [#362](https://github.com/pithings/unkernel/pull/362) | `@mering` | `d5006d3` | js | **UPSTREAMED** | Merged upstream as `d5006d3`; folded into `upstreamBase`. |
| [#363](https://github.com/pithings/unkernel/pull/363) | `@mering` | `606934d` | kernel | **UPSTREAMED** | Merged upstream as `606934d`; folded into `upstreamBase`. |

Also picked up from `upstream/main` (`d0f920f..5c62e13`):
- `1239788`: Linux v7.4 kernel rebase (`87b69755cfd`) + `1cb7fb2` (10 kernel patch fixes, including `mul_u64_u32_div` overflow fix in `kwsnd.c`).
- `ba972e6` + `025155d` + `5c62e13`: `.4s`/by-element FP member checks, module FP-level upgrade, branchless level-1 FP zero-lane check.
- `12893dd` (`#424`) + `cdfbc80..f14505e`: dynamic growing JIT code caches + data-TLB offset folding.
- `fc12fa0` (`#418`) + `fe65886`: SMP wake-to-idle-CPU / wake-to-waker-CPU scheduling improvements.

---

## Re-stack Benchmark (2026-12-24, `5c62e13 + #368` vs `0bdd5d3` side-by-side)

Measured back-to-back on Apple M5 Pro (`Darwin 25.6.0 arm64`), Node `v26.7.0`, Google Chrome `159.0.8154.59`, `meiji-live.erofs` (`44.1 kHz`, `Samples128`, `10 ms` AudioWorklet target).

| Build | `dspMs` | `vecMs` | `timerUs` (p50/p95/p99) | `vsockRttMs` (p50/p95/p99/max) | Chrome Stress `4c` / `2c` / `1c` XRUNs |
| --- | ---: | ---: | --- | --- | --- |
| Previous `meiji/live` (`0bdd5d3` on `d0f920f`) | 56.09 | 60.52 | 53 / 62 / 82 | 0.09 / 3.12 / 4.40 / 4.43 | 0 / 1 / 0 |
| **Simplified `meiji/live` (`5c62e13` + `#368` only)** | **54.84** (best 51.77) | **55.40** (**−8.5%**) | 54 / 85 / 126 | 0.11 / **3.10 / 3.16 / 3.23** (**max −27%**) | **0 / 1 / 0** (`0` ur all) |

---

## Historical Benchmarks

### 2026-12-22 Re-stack (`0bdd5d3` on `d0f920f` vs `7a063f7` on `d972500`)
- `dspMs`: `79.08 → 55.19 ms` (**−30.2%**, **−48.3%** vs initial `#368` baseline `106.67 ms`)
- `timerUs` (`p50/p95/p99/max`): `134/211/271/5,978 → 53/56/148/381 µs` (**max −93.6%**)

### 2026-12-16 Initial Evaluation (on `d972500`)
- `#368` baseline (`bd66576`): `dspMs=106.67`, `vecMs=89.54`, `timerUs=264/438/613`, `vsockRttMs=0.26/4.40/4.97/5.47`
- After keeping `#361 + #358 + #355 + #359` (`7a063f7`): `dspMs=79.08` (−25.9%), `vecMs=55.81` (−37.7%), `vsockRttMs=0.10/3.14/3.18/3.28`, Chrome `key→worklet=16.4 ms` / `estDAC=43.4 ms` (`0` ur)
