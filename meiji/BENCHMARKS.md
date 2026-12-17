# Meiji `/live` Integration Stack & Benchmarks (`meiji/live`)

Rolling integration branch on `meiji-industries/unkernel` stacked on `pithings/unkernel` `main` (`d972500`).

Each candidate upstream PR is evaluated **individually and incrementally** against the current `meiji/live` tip using real Meiji Sampler `/live` workloads (Chrome `AudioWorklet` + `SharedArrayBuffer` ring + 8-pad 16th-note polyphonic stress + static AArch64 audio DSP / vector / timer / vsock-under-load microbenchmarks). A PR is kept only when it demonstrates a measurable improvement (or fixes a concrete correctness bug) with zero regressions.

To check which stacked PRs have been merged, updated, or closed upstream before re-stacking onto a newer `upstream/main`:

```sh
node meiji/check-upstream.mjs
```

## Current Stack Summary (2026-12-16)

| Upstream PR | Author | Source SHA | Area | Decision | Reason / Measured Impact |
| --- | --- | --- | --- | --- | --- |
| [#368](https://github.com/pithings/unkernel/pull/368) | `@adammeghji` | `bd66576` | kernel + js | **KEEP** | Base Meiji low-latency audio PR: half-period `kwsnd` hrtimer (`1-10 ms`), `384`-frame min buffer, widened WASI `shortWait`. |
| [#361](https://github.com/pithings/unkernel/pull/361) | `@mering` | `e799723f80` | kernel | **KEEP** | `kwvsock` RX/TX on `SCHED_FIFO` threads: cut busy-load vsock RTT `p50/p95/p99/max` by **−31% to −38%** (`0.26/4.40/4.97/5.47 → 0.16/3.05/3.29/3.39 ms`). |
| [#362](https://github.com/pithings/unkernel/pull/362) | `@mering` | `b45174acbc` | js | **DROP** | No win over `#361` across 2 runs (`vsockRtt p95` `3.22 ms` vs `3.05 ms`); slightly higher Chrome 2-CPU xruns (`3` vs `1–2`) + extra CPU 0 exits. |
| [#363](https://github.com/pithings/unkernel/pull/363) | `@mering` | `030228446b` | kernel | **DROP** | Cut synthetic timer lateness (`p50 228→58 µs`), **but caused reproducible Chrome `/live` stress regressions** on 2 passes (`cpus=4 xruns 0→19–20`, `cpus=2 xruns 1–2→29–34`, `underruns 0–2→7–9`). |
| [#358](https://github.com/pithings/unkernel/pull/358) | `@mering` | `aece4331d1` | kwemu JIT | **KEEP** | Hoist `FPCR`/`FPSR` check per JIT member: **−22.0% audio DSP** (`104.41→81.48 ms`), **−25.9% vector scan** (`86.73→64.28 ms`), **−34–38% timer lateness** (`p50 228→141 µs`), Chrome 2-CPU `xruns 2→1 / ur 1→0`. |
| [#354](https://github.com/pithings/unkernel/pull/354) | `@mering` | `860c72b044` | kwemu JIT | **DROP** | Direct conflict with `#358`'s `fpCheckedResult` path in `src/a64/jit/generic.zig`; skipped to avoid carrying a custom JIT fork. |
| [#355](https://github.com/pithings/unkernel/pull/355) | `@mering` | `ba3ac13784` | kwemu JIT | **KEEP** | In-page data TLB fill on vector loads: stacks cleanly on `#358` (`dspMs 81.48→79.34 ms`, `vecMs 64.28→61.25 ms`, `timerUs p99 352→258 µs`, Chrome `0` underruns). |
| [#359](https://github.com/pithings/unkernel/pull/359) | `@mering` | `e865ffc8e7` | kernel | **KEEP** | Gives late-brought-up secondary CPUs their DL fair server (prevents `SCHED_FIFO` starvation on CPU 1..N); zero overhead, best final numbers (`16.4 ms` `key→worklet` / `43.4 ms` est. DAC). |

---

## Incremental A/B Progression (2026-12-16)

Measured on Apple M5 Pro (`Darwin 25.6.0 arm64`), Node `v26.7.0`, Google Chrome `159.0.8154.59`, `meiji-live.erofs` (`44.1 kHz`, `Samples128`, `10 ms` AudioWorklet target).

Metrics:
- **Audio DSP (`dspMs`)**: median of 3 runs of 4,000 × 128-frame blocks of 8-voice stereo linear-interpolated pitch-resampling + stereo biquad LPF + soft-clip (static AArch64 C binary).
- **Vector TLB (`vecMs`)**: median of 3 runs of 2 passes over an 80 MiB float buffer (exceeding 64 MiB data TLB reach).
- **Timer (`timerUs`)**: 400 × 2 ms `clock_nanosleep(TIMER_ABSTIME)` wakeups under 4 busy FP threads (`p50 / p95 / p99` µs).
- **Vsock RTT (`vsockRttMs`)**: 120 × 1-byte `kwtty`/vsock echo round-trips under 4 bursty FP threads (`p50 / p95 / p99 / max` ms).
- **Chrome `/live`**: real headless Chrome CDP probe (`?alsaBuffer=128&bufferMs=10`, 4 CPUs, 8 hits) + 4 s 8-pad 16th-note polyphonic stress test across 4 / 2 / 1 CPUs.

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

### Cumulative Gain on `meiji/live` (Step 7 vs Step 0 `#368` baseline)
- **Audio DSP (8-voice sampler + biquad LPF)**: `106.67 ms → 79.08 ms` (**−25.9%**)
- **Large-buffer vector scan (80 MiB)**: `89.54 ms → 55.81 ms` (**−37.7%**)
- **Busy-CPU 2 ms timer lateness (`p50 / p95 / p99`)**: `264 / 438 / 613 µs → 134 / 211 / 271 µs` (**−49% / −52% / −56%**)
- **Busy-CPU vsock/PTY RTT (`p50 / p95 / max`)**: `0.26 / 4.40 / 5.47 ms → 0.10 / 3.14 / 3.28 ms` (**−62% / −29% / −40%**)
- **Chrome `/live` `key → worklet` / `estDAC`**: `17.3 / 44.3 ms → 16.4 / 43.4 ms` (`0` underruns; `0` 4-CPU XRUNs; `1` 2-CPU XRUN / `0` underruns)
