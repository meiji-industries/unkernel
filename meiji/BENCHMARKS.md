# Meiji `/live` Integration Stack & Benchmarks (`meiji/live`)

Rolling integration branch on `meiji-industries/unkernel` stacked on `pithings/unkernel` `main` (`d0f920f`).

Each candidate upstream PR is evaluated **individually and incrementally** against the current `meiji/live` tip using real Meiji Sampler `/live` workloads (Chrome `AudioWorklet` + `SharedArrayBuffer` ring + 8-pad 16th-note polyphonic stress + static AArch64 audio DSP / vector / timer / vsock-under-load microbenchmarks). A PR is kept only when it demonstrates a measurable improvement (or fixes a concrete correctness bug) with zero regressions.

To check which stacked PRs have been merged, updated, or closed upstream before re-stacking onto a newer `upstream/main`:

```sh
node meiji/check-upstream.mjs
```

## Current Stack Summary (2026-12-22, re-stacked on `d0f920f`)

Only **2 open PRs (3 commits)** remain carried above `upstream/main` (`d0f920f`), down from 5 PRs (6 commits) on `d972500`:

| Upstream PR | Author | Source SHA | Area | Decision | Status / Impact |
| --- | --- | --- | --- | --- | --- |
| [#368](https://github.com/pithings/unkernel/pull/368) | `@adammeghji` | `bd6657646f` | kernel + js | **KEEP** | Base Meiji low-latency audio PR: half-period `kwsnd` hrtimer (`1–10 ms`), `384`-frame min buffer, widened WASI `shortWait`. |
| [#361](https://github.com/pithings/unkernel/pull/361) | `@mering` | `b7aa8f192f` | kernel | **KEEP** | `kwvsock` RX/TX on `SCHED_FIFO` threads (rebased upstream onto `#408`/`#417`); cuts busy-load vsock RTT `p50` to `0.07 ms`. |
| [#358](https://github.com/pithings/unkernel/pull/358) | `@mering` | `57b8f28` | kwemu JIT | **UPSTREAMED** | Integrated via `#377` on top of `#371`; folded into `upstreamBase` `d0f920f`. |
| [#355](https://github.com/pithings/unkernel/pull/355) | `@mering` | `d3f4797` | kwemu JIT | **UPSTREAMED** | Integrated via `#377`; folded into `upstreamBase` `d0f920f`. |
| [#359](https://github.com/pithings/unkernel/pull/359) | `@mering` | `3e0f3ce` | kernel | **UPSTREAMED** | Merged upstream as `3e0f3ce`; folded into `upstreamBase` `d0f920f`. |
| [#354](https://github.com/pithings/unkernel/pull/354) | `@mering` | `580e63d` | kwemu JIT | **UPSTREAMED** | Conflict with `#358` resolved upstream in `#371` + `#377`; folded into `d0f920f`. |
| [#362](https://github.com/pithings/unkernel/pull/362) | `@mering` | `d5006d3` | js | **UPSTREAMED** | Merged upstream as `d5006d3`; now part of `d0f920f`. |
| [#363](https://github.com/pithings/unkernel/pull/363) | `@mering` | `606934d` | kernel | **UPSTREAMED** | Merged upstream as `606934d`; kept in `d0f920f` after same-session Chrome control check vs `7a063f7` confirmed no regression while cutting busy 2 ms timer max spike `5,978 → 381 µs`. |

Also picked up from `upstream/main` (`d972500..d0f920f`):
- `#411` (`a7fd3fa`): Binaryen `134.a` preserving all ~2,800 SMP `atomic.fence` barriers (wasm-opt 133 had stripped them).
- `#360` (`9e3e5fd`): `kwemu` JIT page windows for strided self-loops + i32 TLB addressing (`50f9c2a`, `1eca6ee`).
- `#212` (`fed9306`): inline `FCMP`/`FCCMP` NaNs.
- `#408` (`c9b746c`) & `#417` (`e294bb4`): UP workqueue park safety & vsock OOM resilience.

---

## Re-stack Benchmark (2026-12-22, `d0f920f + #368 + #361` vs previous `7a063f7`)

Measured on Apple M5 Pro (`Darwin 25.6.0 arm64`), Node `v26.7.0`, Google Chrome `159.0.8154.59`, `meiji-live.erofs` (`44.1 kHz`, `Samples128`, `10 ms` AudioWorklet target).

| Build | `dspMs` | `vecMs` | `timerUs` (p50/p95/p99/max) | `vsockRttMs` (p50/p95/max) | Same-session Chrome `key→worklet` / `estDAC` |
| --- | ---: | ---: | --- | --- | --- |
| Previous `meiji/live` (`7a063f7` on `d972500`) | 79.08 | 55.81 | 134 / 211 / 271 / 5,978 | 0.10 / 3.14 / 3.28 | 19.1 / 46.1 ms (14 ur) |
| **Simplified `meiji/live` (`d0f920f` + `#368` + `#361`)** | **55.19** (**−30.2%**) | 57.96 (best 53.71) | **53 / 56 / 148 / 381** (**max −93.6%**) | **0.07** / **3.04** / 4.49 | **18.2–18.4 / 45.2–45.4 ms** (2–13 ur) |

---

## Historical Incremental A/B Log (2026-12-16, on `d972500`)

| Step | Stack | `dspMs` | `vecMs` | `timerUs` (p50/p95/p99) | `vsockRttMs` (p50/p95/p99/max) | Chrome `key→worklet` / `estDAC` / `ur` | Chrome Stress `4c` / `2c` / `1c` XRUNs | Verdict |
| --- | --- | ---: | ---: | --- | --- | --- | --- | --- |
| 0 | `#368` baseline (`bd66576`) | 106.67 | 89.54 | 264 / 438 / 613 | 0.26 / 4.40 / 4.97 / 5.47 | 17.3 / 44.3 ms / 0 | 0 / 1 / 0 | BASE |
| 1 | `+ #361` (`e799723f`) | 104.41 | 86.73 | 228 / 396 / 443 | **0.16 / 3.05 / 3.29 / 3.39** | 18.3 / 45.3 ms / 2 | 0 / 2 / 0 | **KEEP** |
| 2a | `+ #362` run 1 (`b45174ac`) | 103.69 | 86.52 | 240 / 399 / 486 | 0.16 / 3.22 / 3.44 / 6.11 | 20.2 / 47.2 ms / 0 | 2 / 3 / 0 | DROP |
| 2b | `+ #362` run 2 (`b45174ac`) | 103.88 | 87.27 | 224 / 403 / 556 | 0.18 / 3.22 / 3.33 / 3.72 | 17.6 / 44.6 ms / 0 | 0 / 3 / 0 | **DROP** |
| 3a | `+ #363` run 1 (`03022844`) | 104.83 | 93.27 | **58 / 116 / 188** | 0.23 / 3.52 / 4.51 / 4.61 | 18.0 / 45.0 ms / **9** | **20 / 29** / 0 | DROP |
| 3b | `+ #363` run 2 (Chrome) | — | — | — | — | 17.7 / 44.7 ms / **7** | **19 / 34** / 0 | **DROP** |
| 4 | `+ #358` (`aece4331`) | **81.48** | **64.28** | **141 / 262 / 352** | 0.23 / 3.29 / 3.41 / 5.27 | 18.8 / 45.8 ms / 1 | 0 / **1** / 0 | **KEEP** |
| 5 | `+ #354` (`860c72b0`) | — | — | — | — | — | — | **DROP** (conflict w/ `#358`) |
| 6 | `+ #355` (`ba3ac137`) | **79.34** | **61.25** | 143 / **213 / 258** | **0.09 / 2.72 / 3.13 / 3.71** | 17.5 / 44.5 ms / **0** | 1 / 3 / 0 | **KEEP** |
| 7 | `+ #359` (`e865ffc8`) | **79.08** | **55.81** | **134 / 211 / 271** | **0.10 / 3.14 / 3.18 / 3.28** | **16.4 / 43.4 ms / 0** | **0 / 1 / 0** | **KEEP** |
