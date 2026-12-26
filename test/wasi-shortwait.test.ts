// SPDX-License-Identifier: MIT
// Copyright 2026 the unkernel contributors
// WASI poll_oneoff() whole-ms rounding, UP shortWait bounds, and SMP watchIrqWord (js/core/wasi.ts, js/core/kernel.ts):
//
//   node --test test/wasi-shortwait.test.ts
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";
import { Kernel } from "../js/core/kernel.ts";
import { WasiHost } from "../js/core/wasi.ts";

const CLOCK_MONOTONIC = 1;
const EVENTTYPE_CLOCK = 0;

interface FakeKernel {
	memory: { buffer: ArrayBuffer };
	result: unknown;
	poller: null;
	stats: { idles: number };
	idleWake: (() => void) | null;
	secondaries: unknown[];
	irqAddr: number | undefined;
	watchCalls: number[];
	watchIrqWord(done: () => void, timeoutMs: number): void;
}

function makeHost(opts: { smp?: boolean } = {}): { wasi: WasiHost; k: FakeKernel; dv: DataView } {
	const buffer = new ArrayBuffer(256);
	const k: FakeKernel = {
		memory: { buffer },
		result: null,
		poller: null,
		stats: { idles: 0 },
		idleWake: null,
		secondaries: opts.smp ? [{}] : [],
		irqAddr: opts.smp ? 0x100 : undefined,
		watchCalls: [],
		watchIrqWord(_done: () => void, timeoutMs: number) {
			this.watchCalls.push(timeoutMs);
		},
	};
	const wasi = new WasiHost(k as unknown as Kernel, { args: ["vmlinux"] });
	return { wasi, k, dv: new DataView(buffer) };
}

function writeRelClockSub(dv: DataView, inp: number, timeoutNs: bigint): void {
	for (let i = 0; i < 48; i++) dv.setUint8(inp + i, 0);
	dv.setBigUint64(inp, 1n, true); // userdata
	dv.setUint8(inp + 8, EVENTTYPE_CLOCK);
	dv.setUint32(inp + 16, CLOCK_MONOTONIC, true);
	dv.setBigUint64(inp + 24, timeoutNs, true);
	dv.setUint16(inp + 40, 0, true); // relative
}

const origWaitAsync = Atomics.waitAsync;
afterEach(() => {
	Atomics.waitAsync = origWaitAsync;
});

async function pollWithTimeout(
	opts: { smp?: boolean },
	timeoutMs: number,
): Promise<{ waitAsyncTimeouts: number[]; watchCalls: number[] }> {
	const waitAsyncTimeouts: number[] = [];
	Atomics.waitAsync = ((_arr: Int32Array, _idx: number, _val: number, timeout?: number) => {
		waitAsyncTimeouts.push(timeout ?? Infinity);
		return { async: true, value: new Promise<"timed-out">(() => {}) };
	}) as typeof Atomics.waitAsync;

	const { wasi, k, dv } = makeHost(opts);
	const inp = 0;
	const out = 64;
	const nevents = 128;
	writeRelClockSub(dv, inp, BigInt(Math.round(timeoutMs * 1e6)));
	const p = wasi.pollOneoff(inp, out, 1, nevents);
	assert.ok(p instanceof Promise, `expected async wait for ${timeoutMs} ms`);
	// Wake immediately so the test does not sleep for timeoutMs.
	k.idleWake?.();
	await p;
	return { waitAsyncTimeouts, watchCalls: k.watchCalls };
}

test("UP poll_oneoff ceils sub-4 ms waits to integer ms [1, 3] for shortWait and skips >= 4 ms", async () => {
	// Sub-1 ms ceils to 1 ms so browsers avoid the 4 ms nested setTimeout clamp
	// while Node's whole-ms rounding never wakes at 0 ms and busy re-polls.
	const sub1 = await pollWithTimeout({ smp: false }, 0.4);
	assert.deepEqual(sub1.waitAsyncTimeouts, [1]);

	// 1.3 ms -> 2 ms, 2.5 ms -> 3 ms (whole ms >= deadline, never rounding down to 1 or 2 ms).
	assert.deepEqual((await pollWithTimeout({ smp: false }, 1.3)).waitAsyncTimeouts, [2]);
	assert.deepEqual((await pollWithTimeout({ smp: false }, 2.5)).waitAsyncTimeouts, [3]);

	// Ceiled waits >= 4 ms leave timing to setTimeout (no browser 4 ms clamp).
	assert.deepEqual((await pollWithTimeout({ smp: false }, 3.5)).waitAsyncTimeouts, []);
	assert.deepEqual((await pollWithTimeout({ smp: false }, 5.2)).waitAsyncTimeouts, []);
});

test("SMP poll_oneoff skips duplicate shortWait and passes ceiled integer ms to watchIrqWord", async () => {
	const sub1 = await pollWithTimeout({ smp: true }, 0.4);
	assert.deepEqual(sub1.waitAsyncTimeouts, [], "SMP must not arm a second Atomics.waitAsync via shortWait");
	assert.deepEqual(sub1.watchCalls, [1]);

	const frac = await pollWithTimeout({ smp: true }, 1.3);
	assert.deepEqual(frac.waitAsyncTimeouts, []);
	assert.deepEqual(frac.watchCalls, [2]);

	const longer = await pollWithTimeout({ smp: true }, 5.2);
	assert.deepEqual(longer.waitAsyncTimeouts, []);
	assert.deepEqual(longer.watchCalls, [6]);
});

test("Kernel.watchIrqWord schedules done on synchronous timed-out (timeoutMs <= 0)", async () => {
	const sab = new SharedArrayBuffer(16);
	const fakeKernel = {
		secondaries: [{}],
		irqAddr: 0,
		memory: { buffer: sab },
	};
	let called = 0;
	Kernel.prototype.watchIrqWord.call(fakeKernel as unknown as Kernel, () => { called++; }, 0);
	assert.equal(called, 0, "callback must run asynchronously via microtask");
	await Promise.resolve();
	assert.equal(called, 1, "sync timed-out must still invoke done");
});

test("poll_oneoff returns synchronously if a clock deadline expires before arming timers", () => {
	const { wasi, k, dv } = makeHost({ smp: false });
	// Advance clockNs across calls: subscriptions() -> 1_000_000n, ready() -> 1_000_500n (not ready yet),
	// wait calculation -> 2_000_000n (now expired!), late ready() -> 2_000_000n (ready!).
	const ticks = [1_000_000n, 1_000_500n, 2_000_000n, 2_000_000n];
	let i = 0;
	wasi.clockNs = () => ticks[Math.min(i++, ticks.length - 1)]!;
	writeRelClockSub(dv, 0, 1_000n); // deadline = 1_001_000n
	const res = wasi.pollOneoff(0, 64, 1, 128);
	assert.equal(res, 0, "should return ERRNO.SUCCESS synchronously");
	assert.equal(dv.getUint32(128, true), 1, "should emit the expired clock event");
	assert.equal(k.stats.idles, 0, "must not record an idle wait when already expired");
});
