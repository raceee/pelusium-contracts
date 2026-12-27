/// Shared protocol config: pause flags (incl. claim), 64-entry pause history,
/// terms defaults, stage caps, version gate. Exits are never pausable.
module pelusium_jobs::config;

use sui::clock::{Self, Clock};
use sui::dynamic_field;
use sui::object::{Self, ID, UID};
use sui::table::{Self, Table};
use sui::transfer;
use sui::tx_context::{Self, TxContext};

const VERSION: u64 = 4;
const FALSE_CHALLENGE_PENALTY_BPS: u64 = 500;
const DEFAULT_FEE_BPS: u64 = 200;
const DEFAULT_GOODS_FEE_BPS: u64 = 200;
const MAX_FEE_BPS: u64 = 250;
const DEFAULT_TREASURY: address = @0xdead4145b8fc576c30321757e4726c804b9584a3b61df9bc85895c74cbad65dd;
const DEFAULT_MAX_ACTIVE_SLICES: u64 = 16;
const MAX_ACTIVE_SLICES_CAP: u64 = 64;
const DEFAULT_MIN_SLICE_FLOOR_MIST: u64 = 10_000_000;
const DEFAULT_SLICE_SLA_MS: u64 = 86_400_000;
const DEFAULT_MIN_SLICE_SLA_MS: u64 = 3_600_000;
const DEFAULT_CLAIM_BOND_BPS: u64 = 2500;
const DEFAULT_CLAIM_BOND_FLOOR_MIST: u64 = 100_000_000;
const DEFAULT_CLAIM_TTL_MS: u64 = 3_600_000;
const DEFAULT_CLAIM_TTL_MAX_MS: u64 = 7_200_000;
const DEFAULT_MIN_PICKUP_WINDOW_MS: u64 = 3_600_000;
const DEFAULT_EXIT_GRACE_MS: u64 = 86_400_000;
const DEFAULT_FIX_WINDOW_MS: u64 = 86_400_000;
const DEFAULT_REDELIVER_GRACE_MS: u64 = 3_600_000;
const DEFAULT_PAUSE_MAX_DURATION_MS: u64 = 86_400_000;
const MIN_GRACE_MS: u64 = 3_600_000;
const MAX_GRACE_MS: u64 = 604_800_000;
const PUBLIC_MAX_JOB_MIST: u64 = 100_000_000_000;
const PUBLIC_MAX_TOTAL_MIST: u64 = 1_000_000_000_000;
const ALLOWLIST_MAX_JOB_MIST: u64 = 10_000_000_000;
const ALLOWLIST_MAX_TOTAL_MIST: u64 = 50_000_000_000;
const MAX_PAUSE_INTERVALS: u64 = 64;
const PAUSE_HISTORY_DF: vector<u8> = b"pause_history_v1";
const DOCK_REGISTRY_DF: vector<u8> = b"dock_registry_v1";

#[error(code = 0)]
const EWrongVersion: vector<u8> = b"Package version does not match the shared config version";
#[error(code = 1)]
const ECreatePaused: vector<u8> = b"create is paused";
#[error(code = 2)]
const EAcceptPaused: vector<u8> = b"accept is paused";
#[error(code = 3)]
const EPickupPaused: vector<u8> = b"pickup is paused";
#[error(code = 4)]
const EDeliverPaused: vector<u8> = b"deliver is paused";
#[error(code = 5)]
const EBidsPaused: vector<u8> = b"bids are paused";
#[error(code = 6)]
const EClaimPaused: vector<u8> = b"claim is paused";
#[error(code = 7)]
const EFeeBpsAboveCap: vector<u8> = b"fee_bps must be <= 250";
#[error(code = 8)]
const ETreasuryIsZero: vector<u8> = b"treasury must not be the zero address";
#[error(code = 9)]
const EMaxSlices: vector<u8> = b"max_active_slices above cap";
#[error(code = 10)]
const EGraceRange: vector<u8> = b"grace/window out of range";
#[error(code = 11)]
const EStageCap: vector<u8> = b"job escrow exceeds stage cap";

public struct AdminCap has key, store { id: UID }

public struct PauseInterval has store, drop, copy {
    flag: u8,
    start_ms: u64,
    end_ms: u64,
}

public struct PauseHistory has store { intervals: vector<PauseInterval> }

public struct PauseFlags has store {
    create: bool,
    accept: bool,
    pickup: bool,
    deliver: bool,
    bids: bool,
    claim: bool,
    pickup_until_ms: u64,
    deliver_until_ms: u64,
    claim_until_ms: u64,
}

public struct StageCaps has store {
    public_max_job_mist: u64,
    public_max_total_mist: u64,
    allowlist_max_job_mist: u64,
    allowlist_max_total_mist: u64,
    open_total_mist: u64,
    allowlist: Table<address, bool>,
}

public struct Config has key {
    id: UID,
    version: u64,
    treasury: address,
    fee_bps: u64,
    goods_fee_bps: u64,
    max_active_slices: u64,
    min_slice_floor_mist: u64,
    slice_sla_ms: u64,
    min_slice_sla_ms: u64,
    claim_bond_bps: u64,
    claim_bond_floor_mist: u64,
    claim_ttl_default_ms: u64,
    claim_ttl_max_ms: u64,
    min_pickup_approval_window_ms: u64,
    exit_grace_ms: u64,
    fix_window_ms: u64,
    redeliver_grace_ms: u64,
    pause_max_duration_ms: u64,
    pause: PauseFlags,
    caps: StageCaps,
    trust_exposure_id: Option<ID>,
    trust_policy_version: u64,
}

fun init(ctx: &mut TxContext) {
    transfer::share_object(new_config(ctx));
    transfer::transfer(AdminCap { id: object::new(ctx) }, tx_context::sender(ctx));
}

fun new_config(ctx: &mut TxContext): Config {
    let mut cfg = Config {
        id: object::new(ctx),
        version: VERSION,
        treasury: DEFAULT_TREASURY,
        fee_bps: DEFAULT_FEE_BPS,
        goods_fee_bps: DEFAULT_GOODS_FEE_BPS,
        max_active_slices: DEFAULT_MAX_ACTIVE_SLICES,
        min_slice_floor_mist: DEFAULT_MIN_SLICE_FLOOR_MIST,
        slice_sla_ms: DEFAULT_SLICE_SLA_MS,
        min_slice_sla_ms: DEFAULT_MIN_SLICE_SLA_MS,
        claim_bond_bps: DEFAULT_CLAIM_BOND_BPS,
        claim_bond_floor_mist: DEFAULT_CLAIM_BOND_FLOOR_MIST,
        claim_ttl_default_ms: DEFAULT_CLAIM_TTL_MS,
        claim_ttl_max_ms: DEFAULT_CLAIM_TTL_MAX_MS,
        min_pickup_approval_window_ms: DEFAULT_MIN_PICKUP_WINDOW_MS,
        exit_grace_ms: DEFAULT_EXIT_GRACE_MS,
        fix_window_ms: DEFAULT_FIX_WINDOW_MS,
        redeliver_grace_ms: DEFAULT_REDELIVER_GRACE_MS,
        pause_max_duration_ms: DEFAULT_PAUSE_MAX_DURATION_MS,
        pause: PauseFlags {
            create: false, accept: false, pickup: false, deliver: false, bids: false, claim: false,
            pickup_until_ms: 0, deliver_until_ms: 0, claim_until_ms: 0,
        },
        caps: StageCaps {
            public_max_job_mist: PUBLIC_MAX_JOB_MIST,
            public_max_total_mist: PUBLIC_MAX_TOTAL_MIST,
            allowlist_max_job_mist: ALLOWLIST_MAX_JOB_MIST,
            allowlist_max_total_mist: ALLOWLIST_MAX_TOTAL_MIST,
            open_total_mist: 0,
            allowlist: table::new(ctx),
        },
        trust_exposure_id: option::none(),
        trust_policy_version: 0,
    };
    dynamic_field::add(&mut cfg.id, PAUSE_HISTORY_DF, PauseHistory { intervals: vector[] });
    cfg
}

public fun package_version(): u64 { VERSION }
public fun false_challenge_penalty_bps(): u64 { FALSE_CHALLENGE_PENALTY_BPS }
public fun assert_version(cfg: &Config) { assert!(cfg.version == VERSION, EWrongVersion) }

/// Compatible upgrade gate. Live shared `Config` objects are at version 3;
/// this package speaks version 4. Admin calls `migrate` in the same
/// transaction as the package upgrade. DockRegistry already exists on live
/// Config from the v3 upgrade — do not call `create_registry` again.
public fun migrate(cfg: &mut Config, _: &AdminCap) {
    assert!(cfg.version < VERSION, EWrongVersion);
    cfg.version = VERSION;
}

public fun dock_registry_id(cfg: &Config): Option<ID> {
    if (dynamic_field::exists_(&cfg.id, DOCK_REGISTRY_DF)) {
        option::some(*dynamic_field::borrow(&cfg.id, DOCK_REGISTRY_DF))
    } else {
        option::none()
    }
}

public fun has_dock_registry(cfg: &Config): bool {
    dynamic_field::exists_(&cfg.id, DOCK_REGISTRY_DF)
}

public(package) fun record_dock_registry(cfg: &mut Config, registry_id: ID) {
    dynamic_field::add(&mut cfg.id, DOCK_REGISTRY_DF, registry_id);
}
public fun id(cfg: &Config): ID { object::id(cfg) }
public fun treasury(cfg: &Config): address { cfg.treasury }
public fun fee_bps(cfg: &Config): u64 { cfg.fee_bps }
public fun goods_fee_bps(cfg: &Config): u64 { cfg.goods_fee_bps }
public fun max_active_slices(cfg: &Config): u64 { cfg.max_active_slices }
public fun min_slice_floor_mist(cfg: &Config): u64 { cfg.min_slice_floor_mist }
public fun slice_sla_ms(cfg: &Config): u64 { cfg.slice_sla_ms }
public fun min_slice_sla_ms(cfg: &Config): u64 { cfg.min_slice_sla_ms }
public fun claim_bond_bps(cfg: &Config): u64 { cfg.claim_bond_bps }
public fun claim_bond_floor_mist(cfg: &Config): u64 { cfg.claim_bond_floor_mist }
public fun claim_ttl_default_ms(cfg: &Config): u64 { cfg.claim_ttl_default_ms }
public fun claim_ttl_max_ms(cfg: &Config): u64 { cfg.claim_ttl_max_ms }
public fun min_pickup_approval_window_ms(cfg: &Config): u64 { cfg.min_pickup_approval_window_ms }
public fun exit_grace_ms(cfg: &Config): u64 { cfg.exit_grace_ms }
public fun fix_window_ms(cfg: &Config): u64 { cfg.fix_window_ms }
public fun redeliver_grace_ms(cfg: &Config): u64 { cfg.redeliver_grace_ms }
public fun pause_max_duration_ms(cfg: &Config): u64 { cfg.pause_max_duration_ms }
public fun trust_exposure_id(cfg: &Config): Option<ID> { cfg.trust_exposure_id }
public fun trust_policy_version(cfg: &Config): u64 { cfg.trust_policy_version }
public fun open_total_mist(cfg: &Config): u64 { cfg.caps.open_total_mist }

fun flag_now(flag: bool, until_ms: u64, now: u64): bool {
    if (!flag) false else if (until_ms == 0) true else now < until_ms
}

public fun assert_create_not_paused(cfg: &Config) {
    assert_version(cfg);
    assert!(!cfg.pause.create, ECreatePaused);
}
public fun assert_accept_not_paused(cfg: &Config) {
    assert_version(cfg);
    assert!(!cfg.pause.accept, EAcceptPaused);
}
public fun assert_pickup_not_paused(cfg: &Config, clock: &Clock) {
    assert_version(cfg);
    assert!(!flag_now(cfg.pause.pickup, cfg.pause.pickup_until_ms, clock::timestamp_ms(clock)), EPickupPaused);
}
public fun assert_deliver_not_paused(cfg: &Config, clock: &Clock) {
    assert_version(cfg);
    assert!(!flag_now(cfg.pause.deliver, cfg.pause.deliver_until_ms, clock::timestamp_ms(clock)), EDeliverPaused);
}
public fun assert_bids_not_paused(cfg: &Config) {
    assert_version(cfg);
    assert!(!cfg.pause.bids, EBidsPaused);
}
public fun assert_claim_not_paused(cfg: &Config, clock: &Clock) {
    assert_version(cfg);
    assert!(!flag_now(cfg.pause.claim, cfg.pause.claim_until_ms, clock::timestamp_ms(clock)), EClaimPaused);
}
public fun assert_exit_allowed(cfg: &Config) { assert_version(cfg) }

fun history(cfg: &Config): &PauseHistory { dynamic_field::borrow(&cfg.id, PAUSE_HISTORY_DF) }
fun history_mut(cfg: &mut Config): &mut PauseHistory { dynamic_field::borrow_mut(&mut cfg.id, PAUSE_HISTORY_DF) }

fun interval_overlaps(start_ms: u64, end_ms: u64, ws: u64, we: u64): bool {
    end_ms > start_ms && start_ms < we && end_ms > ws
}

fun until_of(cfg: &Config, flag: u8): u64 {
    if (flag == 2) { cfg.pause.pickup_until_ms }
    else if (flag == 3) { cfg.pause.deliver_until_ms }
    else if (flag == 5) { cfg.pause.claim_until_ms }
    else { 0 }
}

public fun pause_overlapped(cfg: &Config, flag: u8, window_start_ms: u64, window_end_ms: u64, clock: &Clock): bool {
    let now = clock::timestamp_ms(clock);
    let hist = history(cfg);
    let n = vector::length(&hist.intervals);
    let mut i = 0;
    while (i < n) {
        let iv = vector::borrow(&hist.intervals, i);
        if (iv.flag == flag) {
            let ended = if (iv.end_ms == 0) {
                let until = until_of(cfg, flag);
                if (until > 0 && until < now) { until } else { now }
            } else { iv.end_ms };
            if (interval_overlaps(iv.start_ms, ended, window_start_ms, window_end_ms)) return true;
        };
        i = i + 1;
    };
    false
}

public fun pickup_pause_overlapped_window(cfg: &Config, a: u64, b: u64, clock: &Clock): bool {
    pause_overlapped(cfg, 2, a, b, clock)
}
public fun deliver_pause_overlapped_window(cfg: &Config, a: u64, b: u64, clock: &Clock): bool {
    pause_overlapped(cfg, 3, a, b, clock)
}
public fun claim_pause_overlapped_window(cfg: &Config, a: u64, b: u64, clock: &Clock): bool {
    pause_overlapped(cfg, 5, a, b, clock)
}

fun close_open_interval(hist: &mut PauseHistory, flag: u8, now: u64) {
    let n = vector::length(&hist.intervals);
    let mut i = n;
    while (i > 0) {
        i = i - 1;
        let last = vector::borrow_mut(&mut hist.intervals, i);
        if (last.flag == flag && last.end_ms == 0) {
            last.end_ms = now;
            break
        };
    };
}

fun record_pause_at(cfg: &mut Config, flag: u8, paused: bool, now: u64, close_at: u64) {
    let hist = history_mut(cfg);
    if (paused) {
        close_open_interval(hist, flag, close_at);
        let n = vector::length(&hist.intervals);
        if (n >= MAX_PAUSE_INTERVALS) { vector::remove(&mut hist.intervals, 0); };
        vector::push_back(&mut hist.intervals, PauseInterval { flag, start_ms: now, end_ms: 0 });
    } else {
        close_open_interval(hist, flag, close_at);
    };
}

public fun assert_stage_cap(cfg: &Config, poster: address, job_mist: u64) {
    let allowlisted = table::contains(&cfg.caps.allowlist, poster);
    let max_job = if (allowlisted) { cfg.caps.allowlist_max_job_mist } else { cfg.caps.public_max_job_mist };
    let max_total = if (allowlisted) { cfg.caps.allowlist_max_total_mist } else { cfg.caps.public_max_total_mist };
    if (max_job > 0) { assert!(job_mist <= max_job, EStageCap); };
    if (max_total > 0) { assert!(cfg.caps.open_total_mist + job_mist <= max_total, EStageCap); };
}

public(package) fun add_open_escrow(cfg: &mut Config, mist: u64) {
    cfg.caps.open_total_mist = cfg.caps.open_total_mist + mist;
}
public(package) fun release_open_escrow(cfg: &mut Config, mist: u64) {
    if (mist >= cfg.caps.open_total_mist) { cfg.caps.open_total_mist = 0 } else {
        cfg.caps.open_total_mist = cfg.caps.open_total_mist - mist;
    };
}

public fun set_trust_ids(cfg: &mut Config, _cap: &AdminCap, exposure_id: ID, policy_version: u64) {
    assert_version(cfg);
    cfg.trust_exposure_id = option::some(exposure_id);
    cfg.trust_policy_version = policy_version;
}
public fun set_fee_bps(cfg: &mut Config, _cap: &AdminCap, fee_bps: u64) {
    assert_version(cfg);
    assert!(fee_bps <= MAX_FEE_BPS, EFeeBpsAboveCap);
    cfg.fee_bps = fee_bps;
}
public fun set_goods_fee_bps(cfg: &mut Config, _cap: &AdminCap, goods_fee_bps: u64) {
    assert_version(cfg);
    assert!(goods_fee_bps <= MAX_FEE_BPS, EFeeBpsAboveCap);
    cfg.goods_fee_bps = goods_fee_bps;
}
public fun set_treasury(cfg: &mut Config, _cap: &AdminCap, treasury: address) {
    assert_version(cfg);
    assert!(treasury != @0x0, ETreasuryIsZero);
    cfg.treasury = treasury;
}
public fun set_max_active_slices(cfg: &mut Config, _cap: &AdminCap, n: u64) {
    assert_version(cfg);
    assert!(n > 0 && n <= MAX_ACTIVE_SLICES_CAP, EMaxSlices);
    cfg.max_active_slices = n;
}
public fun set_stage_caps(cfg: &mut Config, _cap: &AdminCap, a: u64, b: u64, c: u64, d: u64) {
    assert_version(cfg);
    cfg.caps.public_max_job_mist = a;
    cfg.caps.public_max_total_mist = b;
    cfg.caps.allowlist_max_job_mist = c;
    cfg.caps.allowlist_max_total_mist = d;
}
public fun set_allowlisted(cfg: &mut Config, _cap: &AdminCap, who: address, on: bool) {
    assert_version(cfg);
    if (on) {
        if (!table::contains(&cfg.caps.allowlist, who)) { table::add(&mut cfg.caps.allowlist, who, true); };
    } else if (table::contains(&cfg.caps.allowlist, who)) { table::remove(&mut cfg.caps.allowlist, who); };
}
public fun set_pause_create(cfg: &mut Config, _cap: &AdminCap, paused: bool) { assert_version(cfg); cfg.pause.create = paused; }
public fun set_pause_accept(cfg: &mut Config, _cap: &AdminCap, paused: bool) { assert_version(cfg); cfg.pause.accept = paused; }
public fun set_pause_bids(cfg: &mut Config, _cap: &AdminCap, paused: bool) { assert_version(cfg); cfg.pause.bids = paused; }
public fun set_pause_pickup(cfg: &mut Config, _cap: &AdminCap, paused: bool, clock: &Clock) {
    assert_version(cfg);
    let now = clock::timestamp_ms(clock);
    let prev_until = cfg.pause.pickup_until_ms;
    let close_at = if (prev_until > 0 && prev_until < now) { prev_until } else { now };
    cfg.pause.pickup = paused;
    cfg.pause.pickup_until_ms = if (paused) { now + cfg.pause_max_duration_ms } else { 0 };
    record_pause_at(cfg, 2, paused, now, close_at);
}
public fun set_pause_deliver(cfg: &mut Config, _cap: &AdminCap, paused: bool, clock: &Clock) {
    assert_version(cfg);
    let now = clock::timestamp_ms(clock);
    let prev_until = cfg.pause.deliver_until_ms;
    let close_at = if (prev_until > 0 && prev_until < now) { prev_until } else { now };
    cfg.pause.deliver = paused;
    cfg.pause.deliver_until_ms = if (paused) { now + cfg.pause_max_duration_ms } else { 0 };
    record_pause_at(cfg, 3, paused, now, close_at);
}
public fun set_pause_claim(cfg: &mut Config, _cap: &AdminCap, paused: bool, clock: &Clock) {
    assert_version(cfg);
    let now = clock::timestamp_ms(clock);
    let prev_until = cfg.pause.claim_until_ms;
    let close_at = if (prev_until > 0 && prev_until < now) { prev_until } else { now };
    cfg.pause.claim = paused;
    cfg.pause.claim_until_ms = if (paused) { now + cfg.pause_max_duration_ms } else { 0 };
    record_pause_at(cfg, 5, paused, now, close_at);
}
public fun set_claim_bond_floor(cfg: &mut Config, _cap: &AdminCap, floor_mist: u64) { assert_version(cfg); cfg.claim_bond_floor_mist = floor_mist; }
public fun set_slice_sla_ms(cfg: &mut Config, _cap: &AdminCap, sla_ms: u64) {
    assert_version(cfg);
    assert!(sla_ms >= MIN_GRACE_MS && sla_ms <= MAX_GRACE_MS, EGraceRange);
    cfg.slice_sla_ms = sla_ms;
}
public fun set_fix_window_ms(cfg: &mut Config, _cap: &AdminCap, ms: u64) {
    assert_version(cfg);
    assert!(ms >= MIN_GRACE_MS && ms <= MAX_GRACE_MS, EGraceRange);
    cfg.fix_window_ms = ms;
}
public fun set_exit_grace_ms(cfg: &mut Config, _cap: &AdminCap, ms: u64) {
    assert_version(cfg);
    assert!(ms >= MIN_GRACE_MS && ms <= MAX_GRACE_MS, EGraceRange);
    cfg.exit_grace_ms = ms;
}
public fun pause_history_len(cfg: &Config): u64 { vector::length(&history(cfg).intervals) }

#[test_only]
public fun setup_test_config(ctx: &mut TxContext): ID {
    let mut cfg = new_config(ctx);
    cfg.caps.public_max_job_mist = 0;
    cfg.caps.public_max_total_mist = 0;
    cfg.caps.allowlist_max_job_mist = 0;
    cfg.caps.allowlist_max_total_mist = 0;
    let id = object::id(&cfg);
    transfer::share_object(cfg);
    transfer::transfer(AdminCap { id: object::new(ctx) }, tx_context::sender(ctx));
    id
}
#[test_only]
public fun init_for_test(ctx: &mut TxContext) { init(ctx) }
#[test_only]
public fun set_version_for_test(cfg: &mut Config, v: u64) { cfg.version = v }
#[test_only]
public fun disable_stage_caps_for_test(cfg: &mut Config) {
    cfg.caps.public_max_job_mist = 0;
    cfg.caps.public_max_total_mist = 0;
    cfg.caps.allowlist_max_job_mist = 0;
    cfg.caps.allowlist_max_total_mist = 0;
}
