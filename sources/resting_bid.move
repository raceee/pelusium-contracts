/// Resting dest bids. L-1: fill_bid requires source_ready (stock) and dest_ready.
module pelusium_jobs::resting_bid;

use core::access_cap::AccessCap;
use core::entity::Entity;
use inventory::inventory::Inventory;
use sui::balance::{Self, Balance};
use sui::clock::{Self, Clock};
use sui::coin::{Self, Coin};
use sui::object::{Self, ID, UID};
use sui::sui::SUI;
use sui::transfer;
use sui::tx_context::{Self, TxContext};
use variant::variant::Variant;
use pelusium_jobs::config::{Self, Config};
use pelusium_jobs::dropoff_guard;
use pelusium_jobs::events;
use pelusium_jobs::item_type;
use pelusium_jobs::job;
use pelusium_jobs::pickup_rule;
use pelusium_jobs::qty;
use pelusium_jobs::receive_rule;

#[error(code = 0)]
const ENotPoster: vector<u8> = b"only the bid poster may cancel";
#[error(code = 1)]
const EWrongQty: vector<u8> = b"fill qty must equal the bid qty";
#[error(code = 2)]
const EFreightZero: vector<u8> = b"bid freight must be positive";
#[error(code = 3)]
const EFilled: vector<u8> = b"bid is already filled";
#[error(code = 4)]
const EDestNotReady: vector<u8> = b"dest is not ready for a resting bid";
#[error(code = 5)]
const EWrongType: vector<u8> = b"variant key does not match bid type_id";
#[error(code = 6)]
const EDeadlineInPast: vector<u8> = b"Bid deadline must be in the future; pick a later deadline.";
#[error(code = 7)]
const EDeadlineTooSoon: vector<u8> =
    b"Bid deadline must leave at least the minimum haul time; pick a later deadline.";
#[error(code = 8)]
const ENotInventory: vector<u8> =
    b"pickup or dropoff component is not an Inventory";

public struct RestingBid has key {
    id: UID,
    poster: address,
    dest_ssu: ID,
    dest_cap_id: ID,
    dest_prover: address,
    dest_component: u64,
    type_id: u64,
    qty: u64,
    qty_decimals: u8,
    unit_volume: u64,
    freight: Balance<SUI>,
    goods: Balance<SUI>,
    single_haul: bool,
    strict_dual_fill: bool,
    designated: Option<address>,
    sla_ms: u64,
    deadline_ms: u64,
    min_slice: u64,
    collateral_mist: u64,
    filled: bool,
}

public fun lock_bid(
    cfg: &Config,
    dest: &Entity,
    dest_cap: &AccessCap,
    variant: &Variant,
    type_id: u64,
    qty: u64,
    freight: Coin<SUI>,
    mut goods: Option<Coin<SUI>>,
    single_haul: bool,
    strict_dual_fill: bool,
    designated: Option<address>,
    sla_ms: u64,
    deadline_ms: u64,
    min_slice: u64,
    collateral_mist: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    config::assert_bids_not_paused(cfg);
    let now = clock::timestamp_ms(clock);
    assert!(deadline_ms > now, EDeadlineInPast);
    assert!(deadline_ms - now >= config::min_slice_sla_ms(cfg), EDeadlineTooSoon);
    assert!(item_type::from_key(&variant.key()) == type_id, EWrongType);
    let poster = tx_context::sender(ctx);
    let freight_mist = coin::value(&freight);
    assert!(freight_mist > 0, EFreightZero);
    item_type::assert_decimals(variant.decimals());
    qty::assert_total(qty, variant.decimals());
    receive_rule::assert_ready(dest);
    assert!(dropoff_guard::withdraw_gated(dest), EDestNotReady);
    let dest_cap_id = dropoff_guard::prove_owner(dest, dest_cap);
    let dest_component = *option::borrow(&receive_rule::component_id_of(dest));
    assert!(dest.has_component_with_type<Inventory>(dest_component), ENotInventory);
    let goods_coin = if (option::is_some(&goods)) { option::extract(&mut goods) } else { coin::zero(ctx) };
    option::destroy_none(goods);
    let goods_mist = coin::value(&goods_coin);
    let _bond_base = job::resolve_bond_base(goods_mist, collateral_mist);
    let bid = RestingBid {
        id: object::new(ctx),
        poster,
        dest_ssu: dest.id(),
        dest_cap_id,
        dest_prover: poster,
        dest_component,
        type_id,
        qty,
        qty_decimals: variant.decimals(),
        unit_volume: variant.unit_volume(),
        freight: coin::into_balance(freight),
        goods: coin::into_balance(goods_coin),
        single_haul,
        strict_dual_fill,
        designated,
        sla_ms,
        deadline_ms,
        min_slice,
        collateral_mist,
        filled: false,
    };
    events::emit_bid_locked(
        object::id(&bid), poster, dest.id(), type_id, qty,
        freight_mist, balance::value(&bid.goods), collateral_mist, single_haul, strict_dual_fill,
    );
    transfer::share_object(bid);
}

/// L-1: filler presents source cap; source_ready (stock) and dest_ready.
public fun fill_bid(
    bid: &mut RestingBid,
    cfg: &mut Config,
    source: &Entity,
    source_cap: &AccessCap,
    dest: &Entity,
    variant: &Variant,
    fill_qty: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): ID {
    config::assert_bids_not_paused(cfg);
    config::assert_create_not_paused(cfg);
    assert!(item_type::from_key(&variant.key()) == bid.type_id, EWrongType);
    assert!(!bid.filled, EFilled);
    assert!(fill_qty == bid.qty, EWrongQty);
    assert!(dest.id() == bid.dest_ssu, EDestNotReady);
    pickup_rule::assert_ready(source);
    let freight = coin::from_balance(balance::withdraw_all(&mut bid.freight), ctx);
    let goods = coin::from_balance(balance::withdraw_all(&mut bid.goods), ctx);
    let mode = if (bid.single_haul || bid.strict_dual_fill || option::is_some(&bid.designated)) {
        job::mode_bonded()
    } else { job::mode_drawdown() };
    let job_id = job::create_from_fill(
        cfg,
        freight,
        goods,
        source,
        source_cap,
        dest,
        bid.dest_cap_id,
        bid.dest_prover,
        bid.dest_component,
        variant,
        bid.type_id,
        bid.qty_decimals,
        bid.unit_volume,
        fill_qty,
        bid.designated,
        bid.sla_ms,
        bid.deadline_ms,
        bid.min_slice,
        mode,
        object::id(bid),
        bid.poster,
        bid.collateral_mist,
        clock,
        ctx,
    );
    bid.filled = true;
    events::emit_bid_filled(object::id(bid), job_id, tx_context::sender(ctx), source.id());
    job_id
}

public fun cancel_bid(bid: &mut RestingBid, cfg: &Config, ctx: &mut TxContext) {
    config::assert_version(cfg);
    assert!(tx_context::sender(ctx) == bid.poster, ENotPoster);
    assert!(!bid.filled, EFilled);
    let freight = balance::withdraw_all(&mut bid.freight);
    let goods = balance::withdraw_all(&mut bid.goods);
    if (balance::value(&freight) > 0) {
        transfer::public_transfer(coin::from_balance(freight, ctx), bid.poster);
    } else { balance::destroy_zero(freight); };
    if (balance::value(&goods) > 0) {
        transfer::public_transfer(coin::from_balance(goods, ctx), bid.poster);
    } else { balance::destroy_zero(goods); };
    bid.filled = true;
    events::emit_bid_cancelled(object::id(bid), bid.poster);
}

public fun id(bid: &RestingBid): ID { object::id(bid) }
public fun poster(bid: &RestingBid): address { bid.poster }
public fun dest_ssu(bid: &RestingBid): ID { bid.dest_ssu }
public fun dest_cap_id(bid: &RestingBid): ID { bid.dest_cap_id }
public fun dest_prover(bid: &RestingBid): address { bid.dest_prover }
public fun dest_component(bid: &RestingBid): u64 { bid.dest_component }
public fun type_id(bid: &RestingBid): u64 { bid.type_id }
public fun qty(bid: &RestingBid): u64 { bid.qty }
public fun filled(bid: &RestingBid): bool { bid.filled }
public fun single_haul(bid: &RestingBid): bool { bid.single_haul }
public fun strict_dual_fill(bid: &RestingBid): bool { bid.strict_dual_fill }
public fun collateral_mist(bid: &RestingBid): u64 { bid.collateral_mist }
