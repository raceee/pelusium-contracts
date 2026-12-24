#[test_only]
/// Test clocks that work on Sui 1.83 (`create_for_testing` starts at 0) and
/// 1.85 (the shared Clock starts at 0, but `next_tx` advances it 1ms and
/// `set_for_testing` / `create_for_testing` share that global time).
///
/// Never set the clock backwards (`ETimestampDecreased` on 1.85).
///
/// Legacy tests wrote origin-0 timestamps (`T0 = 1000`, `DEADLINE = 1e8`).
/// `set_legacy` / `at` / `set_at_least` move the clock forward to that
/// origin-0 value. `advance_from(base, t)` keeps the 1ms `next_tx` drift so
/// a later time `t` stays the same duration after `base` as the test wrote.
module pelusium_jobs::test_clock;

use sui::clock::{Self, Clock};
use sui::tx_context::TxContext;

/// Fresh clock at origin, then `set_legacy` to `t`.
public fun at(ctx: &mut TxContext, t: u64): Clock {
    let mut clk = clock::create_for_testing(ctx);
    set_legacy(&mut clk, t);
    clk
}

/// Forward-only set to origin-0 time `t`. No-op if the clock is already past `t`.
public fun set_legacy(clk: &mut Clock, t: u64) {
    set_at_least(clk, t);
}

public fun set_at_least(clk: &mut Clock, now_ms: u64) {
    if (now_ms > clock::timestamp_ms(clk)) {
        clock::set_for_testing(clk, now_ms);
    };
}

/// Advance this clock by `delta_ms` (1.85-safe: never goes backwards).
public fun bump(clk: &mut Clock, delta_ms: u64) {
    if (delta_ms > 0) {
        let now = clock::timestamp_ms(clk);
        clock::set_for_testing(clk, now + delta_ms);
    };
}

/// Clock currently represents ~`base` (plus `next_tx` drift). Move it so that
/// it represents `t` with the same drift: `now + (t - base)`.
public fun advance_from(clk: &mut Clock, base: u64, t: u64) {
    let now = clock::timestamp_ms(clk);
    if (t > base) {
        let target = now + (t - base);
        if (target > now) {
            clock::set_for_testing(clk, target);
        };
    } else {
        set_at_least(clk, t);
    };
}

/// Origin-0 `t` as an absolute timestamp. On 1.83/1.85 the shared Clock
/// starts at 0, so this is identity. Kept so call sites stay explicit.
public fun abs(_ctx: &mut TxContext, t: u64): u64 {
    t
}

/// `legacy_target` expressed relative to the clock after `set_legacy(legacy_now)`.
public fun rel(clk: &Clock, legacy_now: u64, legacy_target: u64): u64 {
    let now = clock::timestamp_ms(clk);
    if (legacy_target >= legacy_now) {
        now + (legacy_target - legacy_now)
    } else {
        let delta = legacy_now - legacy_target;
        if (now > delta) { now - delta } else { 0 }
    }
}

/// Timestamp `delta_ms` after this clock.
public fun later(clk: &Clock, delta_ms: u64): u64 {
    clock::timestamp_ms(clk) + delta_ms
}

/// Shared-clock time right now (1.85 `next_tx` / leftover `set_for_testing`).
public fun origin(ctx: &mut TxContext): u64 {
    let clk = clock::create_for_testing(ctx);
    let o = clock::timestamp_ms(&clk);
    clock::destroy_for_testing(clk);
    o
}

/// Origin-0 `t` too large to set on the shared clock (u64::MAX poisons later
/// tests). Map those to a far-but-safe offset instead.
const FAR_MS: u64 = 40_000_000;
const HUGE_MS: u64 = 1_000_000_000_000;

public fun add_origin(origin: u64, t: u64): u64 {
    let dt = if (t > HUGE_MS) { FAR_MS } else { t };
    let max = 18_446_744_073_709_551_615;
    if (origin > max - dt) { max } else { origin + dt }
}

/// Clock at origin-0 time `t` relative to `origin` (the shared clock when the
/// test's first event ran). Never rewinds.
public fun at_from(ctx: &mut TxContext, origin: u64, t: u64): Clock {
    let mut clk = clock::create_for_testing(ctx);
    set_from(&mut clk, origin, t);
    clk
}

public fun set_from(clk: &mut Clock, origin: u64, t: u64) {
    set_at_least(clk, add_origin(origin, t));
}
