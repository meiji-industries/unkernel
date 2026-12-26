# Meiji `/live` Integration Stack & Benchmarks (`meiji/live`)

Rolling integration branch on `meiji-industries/unkernel` stacked on `pithings/unkernel` `main` (`0e61fec`, Linux v7.4).

Each candidate upstream PR is evaluated **individually and incrementally** against the current `meiji/live` tip using real Meiji Sampler `/live` workloads (Chrome `AudioWorklet` + `SharedArrayBuffer` ring + 8-pad 16th-note polyphonic stress + static AArch64 audio DSP / vector / timer / vsock-under-load microbenchmarks + Node UP/SMP idle-poll measurements).

To check which stacked PRs have been merged, updated, or closed upstream before re-stacking onto a newer `upstream/main`:

```sh
node meiji/check-upstream.mjs
```

## Current Stack Summary (2026-12-25, re-stacked on `0e61fec`)

Only **1 open PR (2 commits — our own `#368`, revised to address review feedback)** remains carried above `upstream/main` (`0e61fec`):

| Upstream PR | Author | Source SHA | Area | Decision | Status / Impact |
| --- | --- | --- | --- | --- | --- |
| [#368](https://github.com/pithings/unkernel/pull/368) | `@adammeghji` | `1defb83710` | kernel + js | **KEEP** | Revised low-latency audio PR (`34c7b3a` + `1defb83`): `1 ms` min period, half-period `kwsnd` hrtimer (`1–10 ms`), kept `10 ms` buffer floor + `15–30 ms` burst catch-up, `Math.ceil(wait)` WASI idle waits + SMP `shortWait` skip (`83×` fewer SMP audio idle polls, `−25%` host CPU). Sole remaining fork delta. |
| [#361](https://github.com/pithings/unkernel/pull/361) | `@mering` | `f84ec89` | kernel | **UPSTREAMED** | Merged upstream (`f84ec89` + `0f20c07` SMP-only `SCHED_FIFO`); folded into `upstreamBase`. |
| [#358](https://github.com/pithings/unkernel/pull/358) | `@mering` | `57b8f28` | kwemu JIT | **UPSTREAMED** | Integrated via `#377` on top of `#371`; folded into `upstreamBase`. |
| [#355](https://github.com/pithings/unkernel/pull/355) | `@mering` | `d3f4797` | kwemu JIT | **UPSTREAMED** | Integrated via `#377`; folded into `upstreamBase`. |
| [#359](https://github.com/pithings/unkernel/pull/359) | `@mering` | `3e0f3ce` | kernel | **UPSTREAMED** | Merged upstream as `3e0f3ce`; folded into `upstreamBase`. |
| [#354](https://github.com/pithings/unkernel/pull/354) | `@mering` | `580e63d` | kwemu JIT | **UPSTREAMED** | Integrated via `#371` + `#377`; folded into `upstreamBase`. |
| [#362](https://github.com/pithings/unkernel/pull/362) | `@mering` | `d5006d3` | js | **UPSTREAMED** | Merged upstream as `d5006d3`; folded into `upstreamBase`. |
| [#363](https://github.com/pithings/unkernel/pull/363) | `@mering` | `606934d` | kernel | **UPSTREAMED** | Merged upstream as `606934d`; folded into `upstreamBase`. |

Also picked up from `upstream/main` (`5c62e13..0e61fec`):
- `ab6559d`, `77755f4..7cb512a`: single-lane `LD2-LD4`/`ST2-ST4`/`LD2R-LD4R`, lane bitmask FP result checks, fewer redundant FP environment tests.
- `56e03f9` (`#439`): stop rounding secondary CPUs' monotonic clock to `244 ns`.
- `c509229` (`#387`): pre-start SMP secondary CPUs in `boot()`.
- `9ed4458` (`#342`): iPadOS/WebKit Wasm tail-call workaround.
- `d95564a` (`#433`): upstream-acked `dl_server` fix.
- `e4ac8d8` (`#327`), `3d1c824` (`#289`), `daab3ee` (`#444`), `0e61fec` (`#452`): zero-copy base disk reads, read-ahead test fix, SIMD pixel conversions, WASI call benchmark & lower copies.

---

## Re-stack Benchmark (2026-12-25, `0e61fec` + revised `#368`)

Measured on Apple M5 Pro (`Darwin 25.6.0 arm64`), Node `v26.7.0`, Google Chrome, `meiji-live.erofs` (`44.1 kHz`, `Samples128`, `10 ms` AudioWorklet target).

### Idle Poll & CPU Efficiency (Node 24, `0e61fec` kernel)

| Workload | `main` (`0e61fec`) | Old `#368` / `cocoa-xu@98e7b3f7` | **Revised `meiji/live` (`1defb83`)** |
| --- | ---: | ---: | ---: |
| UP `usleep 1300` × 400 | 834 (`729/s`) | 42,891 (`60,693/s`) | **444 (`341/s`)** |
| UP `/dev/dsp` 4 s silence | 631 (`153/s`) | 6,543 (`1,586/s`) | **454 (`110/s`)** |
| UP `idle 1s` | 19 (`18/s`) | 383 (`372/s`) | **9 (`9/s`)** |
| SMP (2c) `usleep 1300` × 400 | 15,445 (`16,376/s`) | 15,398 (`16,748/s`) | **922 (`566/s`)** |
| SMP (2c) `/dev/dsp` 4 s silence | 4,340 (`1,047/s`) | 4,481 (`1,082/s`) | **510 (`123/s`)** |
| SMP (2c) Meiji Sampler `Samples64` | `55,381/s` (1,719 ms CPU) | `50,316/s` (1,811 ms CPU) | **`668/s` (1,435 ms CPU, 0 stops)** |
| SMP (2c) Meiji Sampler `Samples128` | `48,759/s` (1,866 ms CPU) | `50,948/s` (1,859 ms CPU) | **`629/s` (1,391 ms CPU, 0 stops)** |

### Meiji `/live` End-to-End & Microbenchmarks

| Build | `dspMs` | `vecMs` | `timerUs` (p50/p95/p99) | `vsockRttMs` (p50/p95/p99/max) | Chrome `key→kring` / `key→worklet` / `estDAC` | Chrome Stress `4c` / `2c` / `1c` XRUNs |
| --- | ---: | ---: | --- | --- | --- | --- |
| Previous `meiji/live` (`c15d3a1` on `5c62e13`) | 54.84 | 55.40 | 54 / 85 / 126 | 0.11 / 3.10 / 3.16 / 3.23 | — | 0 / 1 / 0 |
| **Updated `meiji/live` (`0e61fec` + revised `#368`)** | 62.41 (min 56.04) | 58.44 (min 57.01) | 54 / 88 / 198 | 0.13 / **0.87** / 4.35 / 4.37 | **11.6 / 19.2 / 46.2 ms** (`0` ur) | **0** (`q=8ms`) / 3 / **0** (`q=26ms`) |

---

## Historical Benchmarks

### 2026-12-24 Re-stack (`c15d3a1` on `5c62e13` — Linux v7.4, `#361` upstreamed)
- `dspMs`: `54.84 ms` (best `51.77 ms`), `vecMs`: `55.40 ms` (−8.5%), `vsockRttMs`: `0.11/3.10/3.16/3.23 ms`, Chrome stress `0 / 1 / 0` XRUNs.

### 2026-12-22 Re-stack (`0bdd5d3` on `d0f920f` vs `7a063f7` on `d972500`)
- `dspMs`: `79.08 → 55.19 ms` (**−30.2%**, **−48.3%** vs initial `#368` baseline `106.67 ms`)
- `timerUs` (`p50/p95/p99/max`): `134/211/271/5,978 → 53/56/148/381 µs` (**max −93.6%**)

### 2026-12-16 Initial Evaluation (on `d972500`)
- `#368` baseline (`bd66576`): `dspMs=106.67`, `vecMs=89.54`, `timerUs=264/438/613`, `vsockRttMs=0.26/4.40/4.97/5.47`
- After keeping `#361 + #358 + #355 + #359` (`7a063f7`): `dspMs=79.08` (−25.9%), `vecMs=55.81` (−37.7%), `vsockRttMs=0.10/3.14/3.18/3.28`, Chrome `key→worklet=16.4 ms` / `estDAC=43.4 ms` (`0` ur)
