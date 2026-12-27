/// Job object, nested books, create / cancel / close, package accessors.
module pelusium_jobs::job;

use core::access_cap::AccessCap;
use core::entity::Entity;
use inventory::inventory::Inventory;
use sui::balance::{Self, Balance};
use sui::bcs;
use sui::clock::{Self, Clock};
use sui::coin::{Self, Coin};
use sui::dynamic_field;
use sui::object::{Self, ID, UID};
use sui::sui::SUI;
use sui::transfer;
use sui::tx_context::{Self, TxContext};
use variant::variant::Variant;
use pelusium_jobs::config::{Self, Config};
use pelusium_jobs::dropoff_guard;
use pelusium_jobs::events;
use pelusium_jobs::item_type;
use pelusium_jobs::payout;
use pelusium_jobs::pickup_rule;
use pelusium_jobs::proofs;
use pelusium_jobs::qty;
use pelusium_jobs::receive_rule;

const VARIANT_EXACT: u8 = 0;
const SLICE_DF: vector<u8> = b"slice";
const APPROVAL_DF: vector<u8> = b"pickup_approval";
const UNUSED_EXPIRED_DF: vector<u8> = b"unused_expired_pickup_approval";
const LIVE_REVOKED_DF: vector<u8> = b"pickup_live_revoked_v1";
const LIVE_SLICE_IDS_DF: vector<u8> = b"live_slice_ids_v1";
const COOLDOWN_DF: vector<u8> = b"claim_cooldown";
const MARKER_APPROVAL: u64 = 1;
const MARKER_STICKY: u64 = 1;
const MARKER_REVOKED: u64 = 1;

#[error(code = 0)]
const EWrongConfig: vector<u8> = b"job was created under a different config";
#[error(code = 1)]
const EFreightZero: vector<u8> = b"freight must be positive";
#[error(code = 2)]
const EGoodsZero: vector<u8> = b"goods jobs require positive goods escrow";
#[error(code = 3)]
const EUnexpectedGoods: vector<u8> = b"freight-only jobs must not take goods escrow";
#[error(code = 4)]
const ENotPoster: vector<u8> = b"only the poster may cancel";
#[error(code = 5)]
const EHasClaim: vector<u8> = b"live exclusive claim blocks this action";
#[error(code = 6)]
const EHasAssignment: vector<u8> = b"assigned BondedHaul cannot use this exit";
#[error(code = 7)]
const ETerminal: vector<u8> = b"job is already terminal";
#[error(code = 8)]
const ENotDrawdown: vector<u8> = b"this path is Drawdown only";
#[error(code = 9)]
const ENotBonded: vector<u8> = b"this path is BondedHaul only";
#[error(code = 10)]
const EQtyInvariant: vector<u8> = b"quantity buckets do not sum to total";
#[error(code = 11)]
const ECloseTooEarly: vector<u8> = b"close_expired waits until deadline + exit grace";
#[error(code = 12)]
const EInCustody: vector<u8> = b"cannot close while cargo is in custody";
#[error(code = 13)]
const EWrongMode: vector<u8> = b"job mode does not allow this call";
#[error(code = 14)]
const ENotReady: vector<u8> = b"pickup or dropoff is not ready at create";
#[error(code = 15)]
const ESlaWindow: vector<u8> = b"sla must be at least the min pickup approval window";
#[error(code = 16)]
const ECancelQty: vector<u8> = b"cancel remainder is not a legal leftover";
#[error(code = 17)]
const ECloseBonded: vector<u8> = b"close_expired aborts on BondedHaul";
#[error(code = 18)]
const ECircular: vector<u8> = b"source and dest must be different SSUs";
#[error(code = 19)]
const ECooldown: vector<u8> = b"freighter is in claim cooldown";
#[error(code = 20)]
const EWrongType: vector<u8> = b"variant key does not match type_id";
#[error(code = 21)]
const EDeadlineInPast: vector<u8> =
    b"Job deadline must leave at least the minimum haul time; pick a later deadline.";
#[error(code = 22)]
const ENotInventory: vector<u8> =
    b"pickup or dropoff component is not an Inventory";
#[error(code = 23)]
const ECollateralBelowGoods: vector<u8> =
    b"collateral_mist must be 0 (default to goods) or at least goods_funded";
#[error(code = 24)]
const ESealIdentityMismatch: vector<u8> = b"Seal identity does not match this job";
#[error(code = 25)]
const ENotSealApprover: vector<u8> =
    b"sender is not allowed to decrypt this job location";

fun assert_deadline_leaves_min_haul(cfg: &Config, deadline_ms: u64, clock: &Clock) {
    let now = clock::timestamp_ms(clock);
    let min_haul = config::min_slice_sla_ms(cfg);
    assert!(deadline_ms >= now && deadline_ms - now >= min_haul, EDeadlineInPast);
}

public enum Mode has copy, drop, store { Drawdown, BondedHaul }
public enum Kind has copy, drop, store { Freight, Goods }
public enum Status has copy, drop, store {
    Open, Assigned, PickedUp, DrawingDown, Claimed, Settled, Expired, Cancelled
}

public struct Proofs has store {
    source_cap_id: ID,
    source_prover: address,
    source_component_id: u64,
    dest_cap_id: ID,
    dest_prover: address,
    dest_component_id: u64,
}

public struct QtyBook has store {
    total: u64,
    available: u64,
    in_custody: u64,
    delivered: u64,
    forfeited: u64,
    cancelled: u64,
}

public struct Funds has store {
    freight_funded: u64,
    goods_funded: u64,
    freight: Balance<SUI>,
    goods: Balance<SUI>,
    freight_paid: u64,
    fee_paid: u64,
    goods_paid: u64,
    goods_fee_paid: u64,
    refunded: u64,
    cap_counted_mist: u64,
}

public struct Aggregates has store {
    in_custody_qty: u64,
    bond_held: u64,
    trust_outstanding: u64,
    active_slices: u64,
    markers: u64,
}

public struct Terms has store {
    fee_bps: u64,
    goods_fee_bps: u64,
    treasury: address,
    config_id: ID,
    max_active_slices: u64,
    min_slice_floor_mist: u64,
    slice_sla_ms: u64,
    min_slice_sla_ms: u64,
    claim_bond_bps: u64,
    claim_bond_floor_mist: u64,
    claim_ttl_default_ms: u64,
    claim_ttl_max_ms: u64,
    collateral_mist: u64,
    bond_base: u64,
    required_bond_mist: u64,
    sla_ms: u64,
    min_pickup_approval_window_ms: u64,
    exit_grace_ms: u64,
    fix_window_ms: u64,
    redeliver_grace_ms: u64,
    trust_exposure_id: ID,
    trust_policy_version: u64,
    min_slice: u64,
}

public struct Assignment has store {
    freighter: address,
    bond: Balance<SUI>,
    accepted_at_ms: u64,
    sla_deadline_ms: u64,
    source_blocked_at_ms: u64,
}

public struct ExclusiveClaim has store {
    claim_id: u64,
    freighter: address,
    qty: u64,
    bond: Balance<SUI>,
    claimed_at_ms: u64,
    pickup_deadline_ms: u64,
    approval_expires_at_ms: u64,
    trust_value_mist: u64,
    source_blocked_at_ms: u64,
}

public struct Slice has store {
    slice_id: u64,
    freighter: address,
    qty: u64,
    type_id: u64,
    ship: ID,
    picked_at_ms: u64,
    sla_deadline_ms: u64,
    bond: Balance<SUI>,
    trust_value_mist: u64,
    from_claim: bool,
    from_assigned: bool,
    status: u8,
    blocked_at_ms: u64,
    block_cleared_at_ms: u64,
}

public struct PickupApproval has store, drop {
    freighter: Option<address>,
    source_ssu: ID,
    type_id: u64,
    qty: u64,
    approver: address,
    approved_at_ms: u64,
    expires_at_ms: u64,
    min_window_ms: u64,
}

public struct UnusedExpiredPickupApproval has store, drop {
    approved_at_ms: u64,
    expires_at_ms: u64,
    min_window_ms: u64,
}

public struct TrustRelease has store, drop {
    courier: address,
    value_mist: u64,
}

public struct SliceKey has copy, drop, store { id: u64 }
/// Live slice ids for `has_live_slice_for`. Created on the first slice of a
/// job that has no other live slices so an upgraded mid-haul job keeps the
/// scan-from-0 fallback instead of an incomplete index.
public struct LiveSliceIds has store { ids: vector<u64> }
public struct CooldownKey has copy, drop, store { freighter: address }
/// One-shot proof-of-life challenge for a deleted source Entity. Keyed on the
/// job (one live claim or assignment at a time). `claim_id`/`freighter` bind
/// the value so a leftover field cannot apply to a later claim.
public struct SourceMissingKey has copy, drop, store {}
/// One-shot proof-of-life challenge for a deleted dest Entity, keyed per slice.
public struct DestMissingKey has copy, drop, store { slice_id: u64 }
public struct MissingChallenge has store {
    opened_at: u64,
    refuted: bool,
    claim_id: u64,
    freighter: address,
}

public struct Job has key {
    id: UID,
    mode: Mode,
    kind: Kind,
    poster: address,
    seller: Option<address>,
    origin_bid: Option<ID>,
    source_ssu: ID,
    dest_ssu: ID,
    type_id: u64,
    variant_match: u8,
    qty_decimals: u8,
    unit_volume: u64,
    allow_partial: bool,
    designated_freighter: Option<address>,
    deadline_ms: u64,
    proofs: Proofs,
    terms: Terms,
    qty: QtyBook,
    funds: Funds,
    agg: Aggregates,
    claim: Option<ExclusiveClaim>,
    assignment: Option<Assignment>,
    next_slice_seq: u64,
    status: Status,
    trust_pending: vector<TrustRelease>,
}

public fun create_job(
    cfg: &mut Config,
    freight: Coin<SUI>,
    mut goods: Option<Coin<SUI>>,
    source: &Entity,
    source_cap: &AccessCap,
    dest: &Entity,
    dest_cap: &AccessCap,
    variant: &Variant,
    type_id: u64,
    total_qty: u64,
    allow_partial: bool,
    deadline_ms: u64,
    min_slice: u64,
    collateral_mist: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let goods_coin = take_goods(&mut goods, ctx);
    option::destroy_none(goods);
    transfer::share_object(create_inner(
        cfg, freight, goods_coin, source, source_cap, dest, dest_cap,
        variant, type_id, total_qty, allow_partial, option::none(), 0, deadline_ms, min_slice,
        Mode::Drawdown, option::none(), collateral_mist, clock, ctx,
    ));
}

public fun create_single_haul_job(
    cfg: &mut Config,
    freight: Coin<SUI>,
    mut goods: Option<Coin<SUI>>,
    source: &Entity,
    source_cap: &AccessCap,
    dest: &Entity,
    dest_cap: &AccessCap,
    variant: &Variant,
    type_id: u64,
    total_qty: u64,
    designated: Option<address>,
    sla_ms: u64,
    deadline_ms: u64,
    collateral_mist: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let goods_coin = take_goods(&mut goods, ctx);
    option::destroy_none(goods);
    transfer::share_object(create_inner(
        cfg, freight, goods_coin, source, source_cap, dest, dest_cap,
        variant, type_id, total_qty, false, designated, sla_ms, deadline_ms, total_qty,
        Mode::BondedHaul, option::none(), collateral_mist, clock, ctx,
    ));
}

fun take_goods(goods: &mut Option<Coin<SUI>>, ctx: &mut TxContext): Coin<SUI> {
    if (option::is_some(goods)) { option::extract(goods) } else { coin::zero(ctx) }
}

/// Share a newly created Job. Only this module may `share_object` a Job.
public(package) fun share_created(job: Job) {
    transfer::share_object(job);
}

public(package) fun create_inner(
    cfg: &mut Config,
    freight: Coin<SUI>,
    goods: Coin<SUI>,
    source: &Entity,
    source_cap: &AccessCap,
    dest: &Entity,
    dest_cap: &AccessCap,
    variant: &Variant,
    type_id: u64,
    total_qty: u64,
    allow_partial: bool,
    designated: Option<address>,
    sla_ms: u64,
    deadline_ms: u64,
    min_slice: u64,
    mode: Mode,
    origin_bid: Option<ID>,
    collateral_mist: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): Job {
    config::assert_create_not_paused(cfg);
    assert_deadline_leaves_min_haul(cfg, deadline_ms, clock);
    let poster = tx_context::sender(ctx);
    let freight_mist = coin::value(&freight);
    let goods_mist = coin::value(&goods);
    assert!(freight_mist > 0, EFreightZero);
    let kind = if (goods_mist > 0) { Kind::Goods } else { Kind::Freight };
    if (kind == Kind::Goods) {
        assert!(goods_mist > 0, EGoodsZero);
    } else {
        assert!(goods_mist == 0, EUnexpectedGoods);
    };
    assert!(item_type::from_key(&variant.key()) == type_id, EWrongType);
    let qty_decimals = variant.decimals();
    item_type::assert_decimals(qty_decimals);
    qty::assert_total(total_qty, qty_decimals);
    let min_slice_eff = qty::min_slice_from_freight(total_qty, freight_mist, qty_decimals, min_slice);
    qty::assert_slice_qty(total_qty, if (allow_partial) { min_slice_eff } else { total_qty }, min_slice_eff, qty_decimals);

    let source_cap_id = dropoff_guard::prove_owner(source, source_cap);
    let dest_cap_id = dropoff_guard::prove_owner(dest, dest_cap);
    let source_prover = poster;
    // Prove uses sender's cap; the cap holder is the prover.
    if (kind == Kind::Freight) {
        proofs::assert_freight_prover(source_prover, poster);
    };
    pickup_rule::assert_ready(source);
    receive_rule::assert_ready(dest);
    assert!(source.id() != dest.id(), ECircular);
    let source_component = *option::borrow(&pickup_rule::component_id_of(source));
    let dest_component = *option::borrow(&receive_rule::component_id_of(dest));
    assert!(source.has_component_with_type<Inventory>(source_component), ENotInventory);
    assert!(dest.has_component_with_type<Inventory>(dest_component), ENotInventory);
    assert!(dropoff_guard::withdraw_gated(dest), ENotReady);

    let job_mist = freight_mist + goods_mist;
    config::assert_stage_cap(cfg, poster, job_mist);
    config::add_open_escrow(cfg, job_mist);

    let sla = if (sla_ms == 0) { config::min_pickup_approval_window_ms(cfg) } else { sla_ms };
    if (mode == Mode::BondedHaul) {
        assert!(sla >= config::min_pickup_approval_window_ms(cfg), ESlaWindow);
    };
    let bond_base = resolve_bond_base(goods_mist, collateral_mist);
    let required_bond = required_bond_mist(freight_mist, bond_base);

    let seller = if (kind == Kind::Goods) { option::some(source_prover) } else { option::none() };
    let trust_id = if (option::is_some(&config::trust_exposure_id(cfg))) {
        *option::borrow(&config::trust_exposure_id(cfg))
    } else { object::id_from_address(@0x0) };

    let job = Job {
        id: object::new(ctx),
        mode,
        kind,
        poster,
        seller,
        origin_bid,
        source_ssu: source.id(),
        dest_ssu: dest.id(),
        type_id,
        variant_match: VARIANT_EXACT,
        qty_decimals,
        unit_volume: variant.unit_volume(),
        allow_partial,
        designated_freighter: designated,
        deadline_ms,
        proofs: Proofs {
            source_cap_id,
            source_prover,
            source_component_id: source_component,
            dest_cap_id,
            dest_prover: poster,
            dest_component_id: dest_component,
        },
        terms: snapshot_terms(cfg, required_bond, collateral_mist, bond_base, sla, min_slice_eff, trust_id),
        qty: QtyBook {
            total: total_qty,
            available: total_qty,
            in_custody: 0,
            delivered: 0,
            forfeited: 0,
            cancelled: 0,
        },
        funds: Funds {
            freight_funded: freight_mist,
            goods_funded: goods_mist,
            freight: coin::into_balance(freight),
            goods: coin::into_balance(goods),
            freight_paid: 0,
            fee_paid: 0,
            goods_paid: 0,
            goods_fee_paid: 0,
            refunded: 0,
            cap_counted_mist: job_mist,
        },
        agg: Aggregates {
            in_custody_qty: 0,
            bond_held: 0,
            trust_outstanding: 0,
            active_slices: 0,
            markers: 0,
        },
        claim: option::none(),
        assignment: option::none(),
        next_slice_seq: 0,
        status: Status::Open,
        trust_pending: vector[],
    };
    let job_id = object::id(&job);
    events::emit_job_created(
        job_id, mode_u8(mode), kind_u8(kind), poster, seller,
        source.id(), dest.id(), type_id, total_qty, freight_mist, goods_mist, collateral_mist, deadline_ms, origin_bid,
        designated,
    );
    job
}

/// Resting-bid fill: dest proof is already on the bid; filler presents the source cap
/// in the same tx (C-1 / L-1). `poster` is the bid buyer. L-1 requires source_ready
/// (stock ≥ fill qty) and dest_ready.
public(package) fun create_from_fill(
    cfg: &mut Config,
    freight: Coin<SUI>,
    goods: Coin<SUI>,
    source: &Entity,
    source_cap: &AccessCap,
    dest: &Entity,
    dest_cap_id: ID,
    dest_prover: address,
    dest_component: u64,
    variant: &Variant,
    type_id: u64,
    qty_decimals: u8,
    unit_volume: u64,
    total_qty: u64,
    designated: Option<address>,
    sla_ms: u64,
    deadline_ms: u64,
    min_slice: u64,
    mode: Mode,
    origin_bid: ID,
    poster: address,
    collateral_mist: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): ID {
    config::assert_create_not_paused(cfg);
    assert_deadline_leaves_min_haul(cfg, deadline_ms, clock);
    let source_prover = tx_context::sender(ctx);
    assert!(item_type::from_key(&variant.key()) == type_id, EWrongType);
    let source_cap_id = dropoff_guard::prove_owner(source, source_cap);
    pickup_rule::assert_ready(source);
    receive_rule::assert_ready(dest);
    assert!(source.id() != dest.id(), ECircular);
    let source_component = *option::borrow(&pickup_rule::component_id_of(source));
    let min_q = item_type::min_quantity(qty_decimals);
    proofs::assert_source_ready(
        source, source.id(), source_cap_id, source_component,
        proofs::packed_key_on(source, type_id), total_qty, min_q, clock,
    );
    // L-1: dest_ready (rules, cap, CargoIn, online, capacity, withdraw gated).
    proofs::assert_dest_ready(
        dest, dest.id(), dest_cap_id, dest_component,
        unit_volume, total_qty, qty_decimals, clock,
    );
    let freight_mist = coin::value(&freight);
    let goods_mist = coin::value(&goods);
    assert!(freight_mist > 0, EFreightZero);
    let kind = if (goods_mist > 0) { Kind::Goods } else { Kind::Freight };
    if (kind == Kind::Freight) {
        proofs::assert_freight_prover(source_prover, poster);
        assert!(goods_mist == 0, EUnexpectedGoods);
    };
    item_type::assert_decimals(qty_decimals);
    qty::assert_total(total_qty, qty_decimals);
    let min_slice_eff = qty::min_slice_from_freight(total_qty, freight_mist, qty_decimals, min_slice);
    let sla = if (sla_ms == 0) { config::min_pickup_approval_window_ms(cfg) } else { sla_ms };
    if (mode == Mode::BondedHaul) {
        assert!(sla >= config::min_pickup_approval_window_ms(cfg), ESlaWindow);
    };
    let job_mist = freight_mist + goods_mist;
    config::assert_stage_cap(cfg, poster, job_mist);
    config::add_open_escrow(cfg, job_mist);
    let seller = if (kind == Kind::Goods) { option::some(source_prover) } else { option::none() };
    let bond_base = resolve_bond_base(goods_mist, collateral_mist);
    let required_bond = required_bond_mist(freight_mist, bond_base);
    let trust_id = if (option::is_some(&config::trust_exposure_id(cfg))) {
        *option::borrow(&config::trust_exposure_id(cfg))
    } else { object::id_from_address(@0x0) };
    let allow_partial = mode == Mode::Drawdown;
    let job = Job {
        id: object::new(ctx),
        mode,
        kind,
        poster,
        seller,
        origin_bid: option::some(origin_bid),
        source_ssu: source.id(),
        dest_ssu: dest.id(),
        type_id,
        variant_match: VARIANT_EXACT,
        qty_decimals,
        unit_volume,
        allow_partial,
        designated_freighter: designated,
        deadline_ms,
        proofs: Proofs {
            source_cap_id,
            source_prover,
            source_component_id: source_component,
            dest_cap_id,
            dest_prover,
            dest_component_id: dest_component,
        },
        terms: snapshot_terms(cfg, required_bond, collateral_mist, bond_base, sla, min_slice_eff, trust_id),
        qty: QtyBook {
            total: total_qty, available: total_qty, in_custody: 0, delivered: 0, forfeited: 0, cancelled: 0,
        },
        funds: Funds {
            freight_funded: freight_mist, goods_funded: goods_mist,
            freight: coin::into_balance(freight), goods: coin::into_balance(goods),
            freight_paid: 0, fee_paid: 0, goods_paid: 0, goods_fee_paid: 0, refunded: 0,
            cap_counted_mist: job_mist,
        },
        agg: Aggregates { in_custody_qty: 0, bond_held: 0, trust_outstanding: 0, active_slices: 0, markers: 0 },
        claim: option::none(),
        assignment: option::none(),
        next_slice_seq: 0,
        status: Status::Open,
        trust_pending: vector[],
    };
    let job_id = object::id(&job);
    events::emit_job_created(
        job_id, mode_u8(mode), kind_u8(kind), poster, seller,
        source.id(), dest.id(), type_id, total_qty, freight_mist, goods_mist, collateral_mist, deadline_ms, option::some(origin_bid),
        designated,
    );
    transfer::share_object(job);
    job_id
}

fun snapshot_terms(
    cfg: &Config,
    required_bond: u64,
    collateral_mist: u64,
    bond_base: u64,
    sla_ms: u64,
    min_slice: u64,
    trust_id: ID,
): Terms {
    Terms {
        fee_bps: config::fee_bps(cfg),
        goods_fee_bps: config::goods_fee_bps(cfg),
        treasury: config::treasury(cfg),
        config_id: config::id(cfg),
        max_active_slices: config::max_active_slices(cfg),
        min_slice_floor_mist: config::min_slice_floor_mist(cfg),
        slice_sla_ms: config::slice_sla_ms(cfg),
        min_slice_sla_ms: config::min_slice_sla_ms(cfg),
        claim_bond_bps: config::claim_bond_bps(cfg),
        claim_bond_floor_mist: config::claim_bond_floor_mist(cfg),
        claim_ttl_default_ms: config::claim_ttl_default_ms(cfg),
        claim_ttl_max_ms: config::claim_ttl_max_ms(cfg),
        collateral_mist,
        bond_base,
        required_bond_mist: required_bond,
        sla_ms,
        min_pickup_approval_window_ms: config::min_pickup_approval_window_ms(cfg),
        exit_grace_ms: config::exit_grace_ms(cfg),
        fix_window_ms: config::fix_window_ms(cfg),
        redeliver_grace_ms: config::redeliver_grace_ms(cfg),
        trust_exposure_id: trust_id,
        trust_policy_version: config::trust_policy_version(cfg),
        min_slice,
    }
}

/// Goods: `collateral_mist == 0` defaults to goods_funded; `0 < collateral < goods` aborts.
/// Freight: any `collateral_mist >= 0`. Effective `bond_base = max(collateral_mist, goods_funded)`.
public(package) fun resolve_bond_base(goods_mist: u64, collateral_mist: u64): u64 {
    if (goods_mist > 0 && collateral_mist > 0) {
        assert!(collateral_mist >= goods_mist, ECollateralBelowGoods);
    };
    if (collateral_mist > goods_mist) { collateral_mist } else { goods_mist }
}

/// BondedHaul accept bond: max(bond_base, 10% freight, 0.01 SUI). No upper cap.
fun required_bond_mist(freight: u64, bond_base: u64): u64 {
    let ten_pct = qty::mul_div_up_u128(freight, 1000, 10_000);
    let mut n = 10_000_000;
    if (ten_pct > n) n = ten_pct;
    if (bond_base > n) n = bond_base;
    n
}

public fun cancel_job(job: &mut Job, cfg: &mut Config, clock: &Clock, ctx: &mut TxContext) {
    config::assert_exit_allowed(cfg);
    assert_config(job, cfg);
    assert!(tx_context::sender(ctx) == job.poster, ENotPoster);
    assert!(job.mode == Mode::BondedHaul, ENotBonded);
    assert!(option::is_none(&job.assignment), EHasAssignment);
    assert!(!is_terminal(job), ETerminal);
    refund_available(job, ctx);
    clear_source_missing(job);
    job.status = Status::Cancelled;
    maybe_release_cap(job, cfg);
    events::emit_job_closed(object::id(job), 6, job.funds.refunded, job.qty.cancelled);
    let _ = clock;
}

public fun cancel_remainder(job: &mut Job, cfg: &mut Config, q: u64, clock: &Clock, ctx: &mut TxContext) {
    config::assert_exit_allowed(cfg);
    assert_config(job, cfg);
    assert!(job.mode == Mode::Drawdown, ENotDrawdown);
    assert!(tx_context::sender(ctx) == job.poster, ENotPoster);
    assert!(option::is_none(&job.claim), EHasClaim);
    assert!(!is_terminal(job), ETerminal);
    assert!(q <= job.qty.available, ECancelQty);
    if (q < job.qty.available) {
        qty::assert_slice_qty(job.qty.available, q, job.terms.min_slice, job.qty_decimals);
    };
    job.qty.available = job.qty.available - q;
    job.qty.cancelled = job.qty.cancelled + q;
    let freight_ref = payout::paid_freight(job.funds.freight_funded, q, job.qty.total);
    let goods_ref = payout::paid_goods(job.funds.goods_funded, q, job.qty.total);
    pay_from(&mut job.funds.freight, freight_ref, job.poster, ctx);
    pay_from(&mut job.funds.goods, goods_ref, job.poster, ctx);
    job.funds.refunded = job.funds.refunded + freight_ref + goods_ref;
    events::emit_remainder_cancelled(object::id(job), q, freight_ref + goods_ref);
    clear_source_missing(job);
    if (is_qty_terminal(job)) {
        job.status = Status::Cancelled;
        refund_available_balances(job, ctx);
        maybe_release_cap(job, cfg);
    } else {
        job.status = Status::DrawingDown;
    };
    assert_qty(job);
    let _ = clock;
}

public fun close_expired(job: &mut Job, cfg: &mut Config, clock: &Clock, ctx: &mut TxContext) {
    config::assert_exit_allowed(cfg);
    assert_config(job, cfg);
    assert!(job.mode == Mode::Drawdown, ECloseBonded);
    assert!(!is_terminal(job), ETerminal);
    assert!(job.qty.in_custody == 0, EInCustody);
    assert!(option::is_none(&job.claim), EHasClaim);
    let now = clock::timestamp_ms(clock);
    assert!(now > job.deadline_ms + job.terms.exit_grace_ms, ECloseTooEarly);
    let leftover = job.qty.available;
    job.qty.available = 0;
    job.qty.cancelled = job.qty.cancelled + leftover;
    refund_available_balances(job, ctx);
    clear_source_missing(job);
    job.status = if (job.qty.delivered > 0) { Status::Settled } else { Status::Expired };
    maybe_release_cap(job, cfg);
    events::emit_job_closed(object::id(job), status_u8(job.status), job.funds.refunded, leftover);
}

fun refund_available(job: &mut Job, ctx: &mut TxContext) {
    let leftover = job.qty.available;
    job.qty.available = 0;
    job.qty.cancelled = job.qty.cancelled + leftover;
    refund_available_balances(job, ctx);
}

fun refund_available_balances(job: &mut Job, ctx: &mut TxContext) {
    let freight_left = balance::value(&job.funds.freight);
    let goods_left = balance::value(&job.funds.goods);
    if (freight_left > 0) {
        let b = balance::withdraw_all(&mut job.funds.freight);
        transfer::public_transfer(coin::from_balance(b, ctx), job.poster);
    };
    if (goods_left > 0) {
        let b = balance::withdraw_all(&mut job.funds.goods);
        transfer::public_transfer(coin::from_balance(b, ctx), job.poster);
    };
    job.funds.refunded = job.funds.refunded + freight_left + goods_left;
}

fun pay_from(bal: &mut Balance<SUI>, amt: u64, to: address, ctx: &mut TxContext) {
    if (amt == 0) return;
    let part = balance::split(bal, amt);
    transfer::public_transfer(coin::from_balance(part, ctx), to);
}

fun maybe_release_cap(job: &mut Job, cfg: &mut Config) {
    let counted = job.funds.cap_counted_mist;
    job.funds.cap_counted_mist = 0;
    config::release_open_escrow(cfg, counted);
}

public(package) fun assert_config(job: &Job, cfg: &Config) {
    config::assert_version(cfg);
    assert!(job.terms.config_id == config::id(cfg), EWrongConfig);
}

public(package) fun assert_qty(job: &Job) {
    assert!(
        qty::qty_invariant(
            job.qty.available,
            job.qty.in_custody,
            job.qty.delivered,
            job.qty.forfeited,
            job.qty.cancelled,
            job.qty.total,
        ),
        EQtyInvariant,
    );
}

public fun is_terminal(job: &Job): bool {
    is_qty_terminal(job) && option::is_none(&job.claim)
}

fun is_qty_terminal(job: &Job): bool {
    job.qty.available == 0 && job.qty.in_custody == 0
}

public fun is_drawdown(job: &Job): bool { job.mode == Mode::Drawdown }
public fun is_bonded(job: &Job): bool { job.mode == Mode::BondedHaul }
public fun mode_drawdown(): Mode { Mode::Drawdown }
public fun mode_bonded(): Mode { Mode::BondedHaul }
public fun status_open(): Status { Status::Open }
public fun status_assigned(): Status { Status::Assigned }
public fun status_picked_up(): Status { Status::PickedUp }
public fun status_drawing_down(): Status { Status::DrawingDown }
public fun status_claimed(): Status { Status::Claimed }
public fun status_settled(): Status { Status::Settled }
public fun status_expired(): Status { Status::Expired }
public fun status_cancelled(): Status { Status::Cancelled }

public fun mode_u8(m: Mode): u8 { if (m == Mode::Drawdown) { 0 } else { 1 } }
public fun kind_u8(k: Kind): u8 { if (k == Kind::Freight) { 0 } else { 1 } }
public fun status_u8(s: Status): u8 {
    if (s == Status::Open) 0
    else if (s == Status::Assigned) 1
    else if (s == Status::PickedUp) 2
    else if (s == Status::DrawingDown) 3
    else if (s == Status::Claimed) 4
    else if (s == Status::Settled) 5
    else if (s == Status::Expired) 6
    else 7
}

public fun id(job: &Job): ID { object::id(job) }
public fun mode(job: &Job): Mode { job.mode }
public fun kind(job: &Job): Kind { job.kind }
public fun poster(job: &Job): address { job.poster }
public fun seller(job: &Job): Option<address> { job.seller }

/// Goods jobs pay a false-challenge penalty to the seller; freight jobs to the poster.
public(package) fun false_challenge_payee(job: &Job): address {
    if (job.funds.goods_funded > 0) {
        *option::borrow(&job.seller)
    } else {
        job.poster
    }
}
public fun origin_bid(job: &Job): Option<ID> { job.origin_bid }
public fun source_ssu(job: &Job): ID { job.source_ssu }
public fun dest_ssu(job: &Job): ID { job.dest_ssu }
public fun type_id(job: &Job): u64 { job.type_id }
public fun qty_decimals(job: &Job): u8 { job.qty_decimals }
public fun unit_volume(job: &Job): u64 { job.unit_volume }
public fun allow_partial(job: &Job): bool { job.allow_partial }
public fun designated_freighter(job: &Job): Option<address> { job.designated_freighter }
public fun deadline_ms(job: &Job): u64 { job.deadline_ms }
public fun status(job: &Job): Status { job.status }
public fun available(job: &Job): u64 { job.qty.available }
public fun in_custody(job: &Job): u64 { job.qty.in_custody }
public fun delivered(job: &Job): u64 { job.qty.delivered }
public fun forfeited(job: &Job): u64 { job.qty.forfeited }
public fun cancelled(job: &Job): u64 { job.qty.cancelled }
public fun total(job: &Job): u64 { job.qty.total }
public fun freight_funded(job: &Job): u64 { job.funds.freight_funded }
public fun goods_funded(job: &Job): u64 { job.funds.goods_funded }
public fun freight_balance(job: &Job): u64 { balance::value(&job.funds.freight) }
public fun goods_balance(job: &Job): u64 { balance::value(&job.funds.goods) }
public fun freight_paid(job: &Job): u64 { job.funds.freight_paid }
public fun fee_paid(job: &Job): u64 { job.funds.fee_paid }
public fun goods_paid(job: &Job): u64 { job.funds.goods_paid }
public fun goods_fee_paid(job: &Job): u64 { job.funds.goods_fee_paid }

public(package) fun add_goods_fee_paid(job: &mut Job, fee: u64) {
    job.funds.goods_fee_paid = job.funds.goods_fee_paid + fee;
}
public fun refunded(job: &Job): u64 { job.funds.refunded }
public fun bond_held(job: &Job): u64 { job.agg.bond_held }
public fun trust_outstanding(job: &Job): u64 { job.agg.trust_outstanding }
public fun active_slices(job: &Job): u64 { job.agg.active_slices }
public fun markers(job: &Job): u64 { job.agg.markers }
public fun next_slice_seq(job: &Job): u64 { job.next_slice_seq }
public fun has_claim(job: &Job): bool { option::is_some(&job.claim) }
public fun has_assignment(job: &Job): bool { option::is_some(&job.assignment) }

/// Current exclusive-claim, assignment, or latest live slice freighter.
public fun live_freighter(job: &Job): Option<address> {
    if (option::is_some(&job.claim)) {
        option::some(option::borrow(&job.claim).freighter)
    } else if (option::is_some(&job.assignment)) {
        option::some(option::borrow(&job.assignment).freighter)
    } else if (job.next_slice_seq > 0 && has_slice(job, job.next_slice_seq - 1)) {
        option::some(slice_freighter(slice_ref(job, job.next_slice_seq - 1)))
    } else {
        option::none()
    }
}

/// Seal identity is this Job's object id (32 bytes). Existing jobs work
/// without a nonce field; ciphertext cannot decrypt against a different job.
public fun seal_identity(job: &Job): vector<u8> {
    bcs::to_bytes(&object::id(job))
}

/// Seal access policy. First arg is the identity Seal encrypted to.
/// Poster always; current live assigned/claim/slice freighter after Accept.
/// Cancelled, expired, and reclaimed jobs drop the old freighter. Designated
/// but unaccepted wallets fail. `entry` is required by Seal; `public` lets
/// package tests call it. Not version-gated so decrypt still works during migrate.
#[allow(lint(public_entry))]
public entry fun seal_approve(id: vector<u8>, job: &Job, ctx: &TxContext) {
    assert!(id == seal_identity(job), ESealIdentityMismatch);
    let sender = tx_context::sender(ctx);
    if (sender == job.poster) return;
    if (freighter_is_live(job, sender)) return;
    abort ENotSealApprover
}

/// True while `who` has a live claim, assignment, or undelivered slice.
public fun freighter_is_live(job: &Job, who: address): bool {
    if (option::is_some(&job.claim) && option::borrow(&job.claim).freighter == who) return true;
    if (option::is_some(&job.assignment) && option::borrow(&job.assignment).freighter == who) return true;
    has_live_slice_for(job, who)
}

/// True while `who` has an undelivered slice. Uses the live-id index when
/// present; otherwise scans from 0 and stops after the live slice count.
public fun has_live_slice_for(job: &Job, who: address): bool {
    if (job.agg.active_slices == 0) return false;
    if (dynamic_field::exists_(&job.id, LIVE_SLICE_IDS_DF)) {
        let idx = dynamic_field::borrow<vector<u8>, LiveSliceIds>(&job.id, LIVE_SLICE_IDS_DF);
        let n = idx.ids.length();
        if (n > 0) {
            let mut i = 0;
            while (i < n) {
                let sid = idx.ids[i];
                if (has_slice(job, sid) && slice_freighter(slice_ref(job, sid)) == who) return true;
                i = i + 1;
            };
            return false
        };
    };
    let mut seen = 0;
    let mut i = 0;
    let active = job.agg.active_slices;
    while (i < job.next_slice_seq && seen < active) {
        if (has_slice(job, i)) {
            seen = seen + 1;
            if (slice_freighter(slice_ref(job, i)) == who) return true;
        };
        i = i + 1;
    };
    false
}
public fun proofs_source_cap_id(job: &Job): ID { job.proofs.source_cap_id }
public fun proofs_dest_cap_id(job: &Job): ID { job.proofs.dest_cap_id }
public fun proofs_source_prover(job: &Job): address { job.proofs.source_prover }
public fun proofs_dest_prover(job: &Job): address { job.proofs.dest_prover }
public fun proofs_source_component(job: &Job): u64 { job.proofs.source_component_id }
public fun proofs_dest_component(job: &Job): u64 { job.proofs.dest_component_id }
public fun terms(job: &Job): &Terms { &job.terms }
public fun terms_fee_bps(t: &Terms): u64 { t.fee_bps }
public fun terms_goods_fee_bps(t: &Terms): u64 { t.goods_fee_bps }
public fun terms_treasury(t: &Terms): address { t.treasury }
public fun terms_config_id(t: &Terms): ID { t.config_id }
public fun terms_max_active_slices(t: &Terms): u64 { t.max_active_slices }
public fun terms_min_slice(t: &Terms): u64 { t.min_slice }
public fun terms_slice_sla_ms(t: &Terms): u64 { t.slice_sla_ms }
public fun terms_min_slice_sla_ms(t: &Terms): u64 { t.min_slice_sla_ms }
public fun terms_claim_bond_bps(t: &Terms): u64 { t.claim_bond_bps }
public fun terms_claim_bond_floor(t: &Terms): u64 { t.claim_bond_floor_mist }
public fun terms_claim_ttl_default(t: &Terms): u64 { t.claim_ttl_default_ms }
public fun terms_claim_ttl_max(t: &Terms): u64 { t.claim_ttl_max_ms }
public fun terms_collateral_mist(t: &Terms): u64 { t.collateral_mist }
public fun terms_bond_base(t: &Terms): u64 { t.bond_base }
public fun terms_required_bond(t: &Terms): u64 { t.required_bond_mist }
public fun collateral_mist(job: &Job): u64 { job.terms.collateral_mist }
public fun bond_base(job: &Job): u64 { job.terms.bond_base }
public fun terms_sla_ms(t: &Terms): u64 { t.sla_ms }
public fun terms_min_pickup_window(t: &Terms): u64 { t.min_pickup_approval_window_ms }
public fun terms_exit_grace(t: &Terms): u64 { t.exit_grace_ms }
public fun terms_fix_window(t: &Terms): u64 { t.fix_window_ms }
public fun terms_redeliver_grace(t: &Terms): u64 { t.redeliver_grace_ms }
public fun terms_trust_exposure_id(t: &Terms): ID { t.trust_exposure_id }
public fun terms_trust_policy_version(t: &Terms): u64 { t.trust_policy_version }
public fun needs_drawdown_approval(job: &Job): bool {
    job.kind == Kind::Goods || option::is_some(&job.origin_bid)
}
public fun trust_pending_count(job: &Job): u64 { vector::length(&job.trust_pending) }

public(package) fun uid_mut(job: &mut Job): &mut UID { &mut job.id }
public(package) fun uid_ref(job: &Job): &UID { &job.id }

public(package) fun destroy_claim(c: ExclusiveClaim) {
    let ExclusiveClaim {
        claim_id: _, freighter: _, qty: _, bond, claimed_at_ms: _, pickup_deadline_ms: _,
        approval_expires_at_ms: _, trust_value_mist: _, source_blocked_at_ms: _,
    } = c;
    balance::destroy_zero(bond);
}

public(package) fun destroy_assignment(a: Assignment) {
    let Assignment { freighter: _, bond, accepted_at_ms: _, sla_deadline_ms: _, source_blocked_at_ms: _ } = a;
    balance::destroy_zero(bond);
}

public(package) fun destroy_slice(s: Slice) {
    let Slice {
        slice_id: _, freighter: _, qty: _, type_id: _, ship: _, picked_at_ms: _, sla_deadline_ms: _,
        bond, trust_value_mist: _, from_claim: _, from_assigned: _, status: _, blocked_at_ms: _, block_cleared_at_ms: _,
    } = s;
    balance::destroy_zero(bond);
}
public(package) fun set_status(job: &mut Job, s: Status) { job.status = s }
public(package) fun set_origin_bid(job: &mut Job, bid: ID) { job.origin_bid = option::some(bid) }

public(package) fun approval_key(): vector<u8> { APPROVAL_DF }
public(package) fun unused_expired_key(): vector<u8> { UNUSED_EXPIRED_DF }
public(package) fun live_revoked_key(): vector<u8> { LIVE_REVOKED_DF }
public(package) fun slice_key(id: u64): SliceKey { SliceKey { id } }
public(package) fun cooldown_key(freighter: address): CooldownKey { CooldownKey { freighter } }
public(package) fun source_missing_key(): SourceMissingKey { SourceMissingKey {} }
public(package) fun dest_missing_key(slice_id: u64): DestMissingKey { DestMissingKey { slice_id } }

public(package) fun has_slice(job: &Job, id: u64): bool {
    dynamic_field::exists_(&job.id, SliceKey { id })
}
public(package) fun add_slice(job: &mut Job, s: Slice) {
    let id = s.slice_id;
    dynamic_field::add(&mut job.id, SliceKey { id }, s);
    note_live_slice_id(job, id);
}
public(package) fun slice_ref(job: &Job, id: u64): &Slice {
    dynamic_field::borrow(&job.id, SliceKey { id })
}
public(package) fun slice_mut(job: &mut Job, id: u64): &mut Slice {
    dynamic_field::borrow_mut(&mut job.id, SliceKey { id })
}
public(package) fun take_slice(job: &mut Job, id: u64): Slice {
    forget_live_slice_id(job, id);
    dynamic_field::remove(&mut job.id, SliceKey { id })
}

fun note_live_slice_id(job: &mut Job, id: u64) {
    if (dynamic_field::exists_(&job.id, LIVE_SLICE_IDS_DF)) {
        let idx = dynamic_field::borrow_mut<vector<u8>, LiveSliceIds>(&mut job.id, LIVE_SLICE_IDS_DF);
        idx.ids.push_back(id);
        return
    };
    // Only start the index when this is the sole live slice so an upgraded
    // job that already has slices keeps the scan-from-0 fallback.
    if (job.agg.active_slices == 1) {
        dynamic_field::add(&mut job.id, LIVE_SLICE_IDS_DF, LiveSliceIds { ids: vector[id] });
    };
}

fun forget_live_slice_id(job: &mut Job, id: u64) {
    if (!dynamic_field::exists_(&job.id, LIVE_SLICE_IDS_DF)) return;
    let empty = {
        let idx = dynamic_field::borrow_mut<vector<u8>, LiveSliceIds>(&mut job.id, LIVE_SLICE_IDS_DF);
        let mut i = 0;
        let n = idx.ids.length();
        while (i < n) {
            if (idx.ids[i] == id) {
                idx.ids.swap_remove(i);
                break
            };
            i = i + 1;
        };
        idx.ids.is_empty()
    };
    if (empty) {
        let LiveSliceIds { ids: _ } = dynamic_field::remove(&mut job.id, LIVE_SLICE_IDS_DF);
    };
}

#[test_only]
public fun live_slice_index_len(job: &Job): u64 {
    if (!dynamic_field::exists_(&job.id, LIVE_SLICE_IDS_DF)) return 0;
    dynamic_field::borrow<vector<u8>, LiveSliceIds>(&job.id, LIVE_SLICE_IDS_DF).ids.length()
}

public(package) fun refund_remaining(job: &mut Job, ctx: &mut TxContext) {
    refund_available_balances(job, ctx);
}

public(package) fun mark_available_cancelled(job: &mut Job) {
    let leftover = job.qty.available;
    job.qty.available = 0;
    job.qty.cancelled = job.qty.cancelled + leftover;
}

public(package) fun release_stage_cap(job: &mut Job, cfg: &mut Config) {
    maybe_release_cap(job, cfg);
}

public(package) fun set_cooldown(job: &mut Job, freighter: address, until_ms: u64) {
    let key = CooldownKey { freighter };
    if (dynamic_field::exists_(&job.id, key)) {
        let _: u64 = dynamic_field::remove(&mut job.id, key);
    };
    dynamic_field::add(&mut job.id, key, until_ms);
}

public(package) fun cooldown_until(job: &Job, freighter: address): u64 {
    let key = CooldownKey { freighter };
    if (dynamic_field::exists_(&job.id, key)) {
        *dynamic_field::borrow(&job.id, key)
    } else { 0 }
}

public(package) fun assert_no_cooldown(job: &Job, freighter: address, now: u64) {
    let until = cooldown_until(job, freighter);
    assert!(until == 0 || now >= until, ECooldown);
}

fun destroy_missing(ch: MissingChallenge) {
    let MissingChallenge { opened_at: _, refuted: _, claim_id: _, freighter: _ } = ch;
}

public(package) fun has_source_missing(job: &Job): bool {
    dynamic_field::exists_(&job.id, source_missing_key())
}
public(package) fun has_dest_missing(job: &Job, slice_id: u64): bool {
    dynamic_field::exists_(&job.id, dest_missing_key(slice_id))
}
public(package) fun has_unrefuted_source_missing(job: &Job): bool {
    if (!has_source_missing(job)) return false;
    let ch: &MissingChallenge = dynamic_field::borrow(&job.id, source_missing_key());
    !ch.refuted
}
public(package) fun has_unrefuted_dest_missing(job: &Job, slice_id: u64): bool {
    if (!has_dest_missing(job, slice_id)) return false;
    let ch: &MissingChallenge = dynamic_field::borrow(&job.id, dest_missing_key(slice_id));
    !ch.refuted
}
public(package) fun source_missing_opened_at(job: &Job): u64 {
    let ch: &MissingChallenge = dynamic_field::borrow(&job.id, source_missing_key());
    ch.opened_at
}
public(package) fun dest_missing_opened_at(job: &Job, slice_id: u64): u64 {
    let ch: &MissingChallenge = dynamic_field::borrow(&job.id, dest_missing_key(slice_id));
    ch.opened_at
}
public(package) fun source_missing_refuted(job: &Job): bool {
    let ch: &MissingChallenge = dynamic_field::borrow(&job.id, source_missing_key());
    ch.refuted
}
public(package) fun dest_missing_refuted(job: &Job, slice_id: u64): bool {
    let ch: &MissingChallenge = dynamic_field::borrow(&job.id, dest_missing_key(slice_id));
    ch.refuted
}
public(package) fun source_missing_claim_id(job: &Job): u64 {
    let ch: &MissingChallenge = dynamic_field::borrow(&job.id, source_missing_key());
    ch.claim_id
}
public(package) fun source_missing_freighter(job: &Job): address {
    let ch: &MissingChallenge = dynamic_field::borrow(&job.id, source_missing_key());
    ch.freighter
}
public(package) fun dest_missing_claim_id(job: &Job, slice_id: u64): u64 {
    let ch: &MissingChallenge = dynamic_field::borrow(&job.id, dest_missing_key(slice_id));
    ch.claim_id
}
public(package) fun dest_missing_freighter(job: &Job, slice_id: u64): address {
    let ch: &MissingChallenge = dynamic_field::borrow(&job.id, dest_missing_key(slice_id));
    ch.freighter
}
public(package) fun source_missing_mature(job: &Job, now: u64, fix_window_ms: u64): bool {
    if (!has_unrefuted_source_missing(job)) return false;
    now >= source_missing_opened_at(job) + fix_window_ms
}
public(package) fun dest_missing_mature(job: &Job, slice_id: u64, now: u64, fix_window_ms: u64): bool {
    if (!has_unrefuted_dest_missing(job, slice_id)) return false;
    now >= dest_missing_opened_at(job, slice_id) + fix_window_ms
}
public(package) fun open_source_missing(job: &mut Job, claim_id: u64, freighter: address, now: u64) {
    dynamic_field::add(&mut job.id, source_missing_key(), MissingChallenge {
        opened_at: stamp_ms(now),
        refuted: false,
        claim_id,
        freighter,
    });
}
public(package) fun open_dest_missing(job: &mut Job, slice_id: u64, freighter: address, now: u64) {
    dynamic_field::add(&mut job.id, dest_missing_key(slice_id), MissingChallenge {
        opened_at: stamp_ms(now),
        refuted: false,
        claim_id: slice_id,
        freighter,
    });
}
public(package) fun mark_source_missing_refuted(job: &mut Job) {
    let ch: &mut MissingChallenge = dynamic_field::borrow_mut(&mut job.id, source_missing_key());
    ch.refuted = true;
}
public(package) fun mark_dest_missing_refuted(job: &mut Job, slice_id: u64) {
    let ch: &mut MissingChallenge = dynamic_field::borrow_mut(&mut job.id, dest_missing_key(slice_id));
    ch.refuted = true;
}
public(package) fun refute_source_missing_if_open(job: &mut Job) {
    if (has_unrefuted_source_missing(job)) {
        mark_source_missing_refuted(job);
    };
}
public(package) fun refute_dest_missing_if_open(job: &mut Job, slice_id: u64) {
    if (has_unrefuted_dest_missing(job, slice_id)) {
        mark_dest_missing_refuted(job, slice_id);
    };
}
public(package) fun clear_source_missing(job: &mut Job) {
    if (has_source_missing(job)) {
        destroy_missing(dynamic_field::remove(&mut job.id, source_missing_key()));
    };
}
public(package) fun clear_dest_missing(job: &mut Job, slice_id: u64) {
    if (has_dest_missing(job, slice_id)) {
        destroy_missing(dynamic_field::remove(&mut job.id, dest_missing_key(slice_id)));
    };
}
public(package) fun replace_dest_missing(job: &mut Job, slice_id: u64, freighter: address, now: u64) {
    clear_dest_missing(job, slice_id);
    open_dest_missing(job, slice_id, freighter, now);
}

public(package) fun has_approval_df(job: &Job): bool {
    dynamic_field::exists_(&job.id, APPROVAL_DF)
}
public(package) fun has_live_revoked(job: &Job): bool {
    dynamic_field::exists_(&job.id, LIVE_REVOKED_DF)
}
public(package) fun has_unused_expired(job: &Job): bool {
    dynamic_field::exists_(&job.id, UNUSED_EXPIRED_DF)
}

public(package) fun bump_markers(job: &mut Job, d: u64, add: bool) {
    if (add) { job.agg.markers = job.agg.markers + d } else {
        if (job.agg.markers >= d) { job.agg.markers = job.agg.markers - d } else { job.agg.markers = 0 }
    };
}

public(package) fun queue_release(job: &mut Job, courier: address, value: u64) {
    if (value == 0) return;
    vector::push_back(&mut job.trust_pending, TrustRelease { courier, value_mist: value });
}

public(package) fun pop_release(job: &mut Job): Option<TrustRelease> {
    if (vector::is_empty(&job.trust_pending)) option::none()
    else option::some(vector::pop_back(&mut job.trust_pending))
}

public(package) fun release_courier(r: &TrustRelease): address { r.courier }
public(package) fun release_value(r: &TrustRelease): u64 { r.value_mist }

public(package) fun add_trust_outstanding(job: &mut Job, v: u64) { job.agg.trust_outstanding = job.agg.trust_outstanding + v }
public(package) fun sub_trust_outstanding(job: &mut Job, v: u64) {
    if (job.agg.trust_outstanding >= v) { job.agg.trust_outstanding = job.agg.trust_outstanding - v } else { job.agg.trust_outstanding = 0 }
}
public(package) fun add_bond_held(job: &mut Job, v: u64) { job.agg.bond_held = job.agg.bond_held + v }
public(package) fun sub_bond_held(job: &mut Job, v: u64) {
    if (job.agg.bond_held >= v) { job.agg.bond_held = job.agg.bond_held - v } else { job.agg.bond_held = 0 }
}

public(package) fun take_available(job: &mut Job, q: u64) {
    job.qty.available = job.qty.available - q;
    job.qty.in_custody = job.qty.in_custody + q;
    job.agg.in_custody_qty = job.qty.in_custody;
}
public(package) fun custody_to_delivered(job: &mut Job, q: u64) {
    job.qty.in_custody = job.qty.in_custody - q;
    job.qty.delivered = job.qty.delivered + q;
    job.agg.in_custody_qty = job.qty.in_custody;
}
public(package) fun custody_to_forfeited(job: &mut Job, q: u64) {
    job.qty.in_custody = job.qty.in_custody - q;
    job.qty.forfeited = job.qty.forfeited + q;
    job.agg.in_custody_qty = job.qty.in_custody;
}

public(package) fun inc_slices(job: &mut Job): u64 {
    // I1: two begin_pickup calls in one tx both run before add_slice.
    // Create an empty index on the first increment so later confirms can
    // note ids. Jobs that already had slices before the upgrade keep the
    // scan-from-0 fallback (active_slices > 0 and no DF).
    if (job.agg.active_slices == 0 && !dynamic_field::exists_(&job.id, LIVE_SLICE_IDS_DF)) {
        dynamic_field::add(&mut job.id, LIVE_SLICE_IDS_DF, LiveSliceIds { ids: vector[] });
    };
    let id = job.next_slice_seq;
    job.next_slice_seq = id + 1;
    job.agg.active_slices = job.agg.active_slices + 1;
    id
}
public(package) fun dec_slices(job: &mut Job) {
    if (job.agg.active_slices > 0) { job.agg.active_slices = job.agg.active_slices - 1 };
}

public(package) fun claim_mut(job: &mut Job): &mut Option<ExclusiveClaim> { &mut job.claim }
public(package) fun claim_ref(job: &Job): &Option<ExclusiveClaim> { &job.claim }
public(package) fun assignment_mut(job: &mut Job): &mut Option<Assignment> { &mut job.assignment }
public(package) fun assignment_ref(job: &Job): &Option<Assignment> { &job.assignment }

public(package) fun new_claim(
    claim_id: u64,
    freighter: address,
    qty: u64,
    bond: Balance<SUI>,
    claimed_at_ms: u64,
    pickup_deadline_ms: u64,
    approval_expires_at_ms: u64,
    trust_value_mist: u64,
): ExclusiveClaim {
    ExclusiveClaim {
        claim_id, freighter, qty, bond, claimed_at_ms, pickup_deadline_ms,
        approval_expires_at_ms, trust_value_mist, source_blocked_at_ms: 0,
    }
}

public(package) fun claim_id(c: &ExclusiveClaim): u64 { c.claim_id }
public(package) fun claim_freighter(c: &ExclusiveClaim): address { c.freighter }
public(package) fun claim_qty(c: &ExclusiveClaim): u64 { c.qty }
public(package) fun claim_deadline(c: &ExclusiveClaim): u64 { c.pickup_deadline_ms }
public(package) fun claim_approval_expires(c: &ExclusiveClaim): u64 { c.approval_expires_at_ms }
public(package) fun claim_trust(c: &ExclusiveClaim): u64 { c.trust_value_mist }
public(package) fun claim_blocked_at(c: &ExclusiveClaim): u64 { c.source_blocked_at_ms }
public(package) fun claim_claimed_at(c: &ExclusiveClaim): u64 { c.claimed_at_ms }
public(package) fun claim_bond_value(c: &ExclusiveClaim): u64 { balance::value(&c.bond) }
public(package) fun claim_bond_mut(c: &mut ExclusiveClaim): &mut Balance<SUI> { &mut c.bond }
fun stamp_ms(now: u64): u64 { if (now == 0) { 1 } else { now } }

public(package) fun stamp_claim_blocked(c: &mut ExclusiveClaim, now: u64) {
    if (c.source_blocked_at_ms == 0) { c.source_blocked_at_ms = stamp_ms(now) };
}
public(package) fun extract_claim_bond(c: &mut ExclusiveClaim): Balance<SUI> {
    balance::withdraw_all(&mut c.bond)
}

public(package) fun new_assignment(
    freighter: address,
    bond: Balance<SUI>,
    accepted_at_ms: u64,
    sla_deadline_ms: u64,
): Assignment {
    Assignment { freighter, bond, accepted_at_ms, sla_deadline_ms, source_blocked_at_ms: 0 }
}
public(package) fun assignment_freighter(a: &Assignment): address { a.freighter }
public(package) fun assignment_bond_value(a: &Assignment): u64 { balance::value(&a.bond) }
public(package) fun assignment_bond_mut(a: &mut Assignment): &mut Balance<SUI> { &mut a.bond }
public(package) fun assignment_sla(a: &Assignment): u64 { a.sla_deadline_ms }
public(package) fun assignment_accepted_at(a: &Assignment): u64 { a.accepted_at_ms }
public(package) fun assignment_blocked_at(a: &Assignment): u64 { a.source_blocked_at_ms }
public(package) fun stamp_assignment_blocked(a: &mut Assignment, now: u64) {
    if (a.source_blocked_at_ms == 0) { a.source_blocked_at_ms = stamp_ms(now) };
}
public(package) fun extract_assignment_bond(a: &mut Assignment): Balance<SUI> {
    balance::withdraw_all(&mut a.bond)
}

public(package) fun new_slice(
    slice_id: u64,
    freighter: address,
    qty: u64,
    type_id: u64,
    ship: ID,
    picked_at_ms: u64,
    sla_deadline_ms: u64,
    bond: Balance<SUI>,
    trust_value_mist: u64,
    from_claim: bool,
    from_assigned: bool,
): Slice {
    Slice {
        slice_id, freighter, qty, type_id, ship, picked_at_ms, sla_deadline_ms,
        bond, trust_value_mist, from_claim, from_assigned, status: 0, blocked_at_ms: 0, block_cleared_at_ms: 0,
    }
}
public(package) fun slice_id(s: &Slice): u64 { s.slice_id }
public(package) fun slice_freighter(s: &Slice): address { s.freighter }
public(package) fun slice_qty(s: &Slice): u64 { s.qty }
public(package) fun slice_type_id(s: &Slice): u64 { s.type_id }
public(package) fun slice_ship(s: &Slice): ID { s.ship }
public(package) fun slice_picked_at(s: &Slice): u64 { s.picked_at_ms }
public(package) fun slice_sla(s: &Slice): u64 { s.sla_deadline_ms }
public(package) fun slice_bond_value(s: &Slice): u64 { balance::value(&s.bond) }
public(package) fun slice_bond_mut(s: &mut Slice): &mut Balance<SUI> { &mut s.bond }
public(package) fun slice_trust(s: &Slice): u64 { s.trust_value_mist }
public(package) fun slice_from_claim(s: &Slice): bool { s.from_claim }
public(package) fun slice_from_assigned(s: &Slice): bool { s.from_assigned }
public(package) fun slice_blocked_at(s: &Slice): u64 { s.blocked_at_ms }
public(package) fun slice_block_cleared_at(s: &Slice): u64 { s.block_cleared_at_ms }
public(package) fun stamp_slice_blocked(s: &mut Slice, now: u64) {
    if (s.blocked_at_ms == 0) { s.blocked_at_ms = stamp_ms(now) };
}
public(package) fun clear_slice_block(s: &mut Slice, now: u64) {
    s.block_cleared_at_ms = stamp_ms(now);
    s.blocked_at_ms = 0;
}
public(package) fun extract_slice_bond(s: &mut Slice): Balance<SUI> {
    balance::withdraw_all(&mut s.bond)
}

public(package) fun new_approval(
    freighter: Option<address>,
    source_ssu: ID,
    type_id: u64,
    qty: u64,
    approver: address,
    approved_at_ms: u64,
    expires_at_ms: u64,
    min_window_ms: u64,
): PickupApproval {
    PickupApproval { freighter, source_ssu, type_id, qty, approver, approved_at_ms, expires_at_ms, min_window_ms }
}
public(package) fun approval_freighter(a: &PickupApproval): Option<address> { a.freighter }
public(package) fun approval_expires(a: &PickupApproval): u64 { a.expires_at_ms }
public(package) fun approval_approved_at(a: &PickupApproval): u64 { a.approved_at_ms }
public(package) fun approval_min_window(a: &PickupApproval): u64 { a.min_window_ms }
public(package) fun approval_approver(a: &PickupApproval): address { a.approver }

public(package) fun new_unused_expired(a: &PickupApproval): UnusedExpiredPickupApproval {
    UnusedExpiredPickupApproval { approved_at_ms: a.approved_at_ms, expires_at_ms: a.expires_at_ms, min_window_ms: a.min_window_ms }
}
public(package) fun sticky_approved_at(s: &UnusedExpiredPickupApproval): u64 { s.approved_at_ms }
public(package) fun sticky_expires(s: &UnusedExpiredPickupApproval): u64 { s.expires_at_ms }

public(package) fun pay_delivery_slice(job: &mut Job, q: u64, freighter: address, ctx: &mut TxContext): (u64, u64, u64, u64) {
    let d_before = job.qty.delivered;
    let d_after = d_before + q;
    let freight_pay = payout::slice_freight(job.funds.freight_funded, d_before, d_after, job.qty.total);
    let fee = payout::slice_fee(job.funds.freight_funded, job.terms.fee_bps, d_before, d_after, job.qty.total);
    let goods_pay = payout::slice_goods(job.funds.goods_funded, d_before, d_after, job.qty.total);
    let goods_fee = payout::slice_goods_fee(job.funds.goods_funded, job.terms.goods_fee_bps, d_before, d_after, job.qty.total);
    let freight_net = freight_pay - fee;
    pay_from(&mut job.funds.freight, fee, job.terms.treasury, ctx);
    pay_from(&mut job.funds.freight, freight_net, freighter, ctx);
    if (goods_pay > 0) {
        let seller = *option::borrow(&job.seller);
        pay_from(&mut job.funds.goods, goods_fee, job.terms.treasury, ctx);
        pay_from(&mut job.funds.goods, goods_pay - goods_fee, seller, ctx);
    };
    job.funds.freight_paid = job.funds.freight_paid + freight_net;
    job.funds.fee_paid = job.funds.fee_paid + fee;
    job.funds.goods_paid = job.funds.goods_paid + (goods_pay - goods_fee);
    job.funds.goods_fee_paid = job.funds.goods_fee_paid + goods_fee;
    (freight_net, fee, goods_pay - goods_fee, goods_fee)
}

public(package) fun maybe_mark_terminal_after_slice(job: &mut Job, cfg: &mut Config, ctx: &mut TxContext) {
    if (is_qty_terminal(job) && option::is_none(&job.claim)) {
        job.status = Status::Settled;
        refund_available_balances(job, ctx);
        maybe_release_cap(job, cfg);
    } else if (job.mode == Mode::Drawdown) {
        job.status = Status::DrawingDown;
    };
}

#[test_only]
public fun marker_weights(): (u64, u64, u64) { (MARKER_APPROVAL, MARKER_STICKY, MARKER_REVOKED) }

/// Compatible-upgrade freeze: ExclusiveClaim field list (name + order).
/// Adding, removing, or renaming a field fails compilation.
#[test_only]
public fun freeze_exclusive_claim_layout() {
    let c = ExclusiveClaim {
        claim_id: 0,
        freighter: @0x0,
        qty: 0,
        bond: balance::zero(),
        claimed_at_ms: 0,
        pickup_deadline_ms: 0,
        approval_expires_at_ms: 0,
        trust_value_mist: 0,
        source_blocked_at_ms: 0,
    };
    let ExclusiveClaim {
        claim_id: _,
        freighter: _,
        qty: _,
        bond,
        claimed_at_ms: _,
        pickup_deadline_ms: _,
        approval_expires_at_ms: _,
        trust_value_mist: _,
        source_blocked_at_ms: _,
    } = c;
    balance::destroy_zero(bond);
}

/// Compatible-upgrade freeze: Assignment field list (name + order).
#[test_only]
public fun freeze_assignment_layout() {
    let a = Assignment {
        freighter: @0x0,
        bond: balance::zero(),
        accepted_at_ms: 0,
        sla_deadline_ms: 0,
        source_blocked_at_ms: 0,
    };
    let Assignment {
        freighter: _,
        bond,
        accepted_at_ms: _,
        sla_deadline_ms: _,
        source_blocked_at_ms: _,
    } = a;
    balance::destroy_zero(bond);
}

/// Compatible-upgrade freeze: Slice field list (name + order).
#[test_only]
public fun freeze_slice_layout() {
    let s = Slice {
        slice_id: 0,
        freighter: @0x0,
        qty: 0,
        type_id: 0,
        ship: object::id_from_address(@0x0),
        picked_at_ms: 0,
        sla_deadline_ms: 0,
        bond: balance::zero(),
        trust_value_mist: 0,
        from_claim: false,
        from_assigned: false,
        status: 0,
        blocked_at_ms: 0,
        block_cleared_at_ms: 0,
    };
    let Slice {
        slice_id: _,
        freighter: _,
        qty: _,
        type_id: _,
        ship: _,
        picked_at_ms: _,
        sla_deadline_ms: _,
        bond,
        trust_value_mist: _,
        from_claim: _,
        from_assigned: _,
        status: _,
        blocked_at_ms: _,
        block_cleared_at_ms: _,
    } = s;
    balance::destroy_zero(bond);
}
