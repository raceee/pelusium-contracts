/// The only two functions that move a forfeited bond.
/// Unpicked (BondedHaul no-show, failed exclusive claim) -> 100% treasury.
/// Post-pickup freight-only: collateral share to poster (walk-up, claim, and
/// assigned); leftover claim/BondedHaul floor above collateral to treasury.
/// Post-pickup goods: seller up to pro-rata goods_funded, skim goods fee,
/// excess (surcharge and claim floor) to treasury so neither side profits
/// from engineering a forfeit.
module pelusium_jobs::forfeit;

use sui::balance::{Self, Balance};
use sui::coin;
use sui::sui::SUI;
use sui::transfer;
use sui::tx_context::TxContext;
use pelusium_jobs::qty;

public struct ForfeitSplit has drop {
    to_seller: u64,
    to_poster: u64,
    to_treasury: u64,
    goods_fee: u64,
}

public fun empty_split(): ForfeitSplit {
    ForfeitSplit { to_seller: 0, to_poster: 0, to_treasury: 0, goods_fee: 0 }
}

public fun to_seller(s: &ForfeitSplit): u64 { s.to_seller }
public fun to_poster(s: &ForfeitSplit): u64 { s.to_poster }
public fun to_treasury(s: &ForfeitSplit): u64 { s.to_treasury }
public fun goods_fee(s: &ForfeitSplit): u64 { s.goods_fee }

fun skim_goods_fee(to_seller: u64, goods_fee_bps: u64): (u64, u64) {
    if (to_seller == 0 || goods_fee_bps == 0) {
        return (to_seller, 0)
    };
    let fee = qty::mul_div_u128(to_seller, goods_fee_bps, 10_000);
    if (fee >= to_seller) {
        (0, to_seller)
    } else {
        (to_seller - fee, fee)
    }
}

public(package) fun forfeit_unpicked_to_treasury(
    bond: Balance<SUI>,
    treasury: address,
    ctx: &mut TxContext,
): u64 {
    let amt = balance::value(&bond);
    if (amt > 0) {
        transfer::public_transfer(coin::from_balance(bond, ctx), treasury);
    } else {
        balance::destroy_zero(bond);
    };
    amt
}

/// Post-pickup forfeit routing. `bond_base` is the poster's collateral
/// (`max(collateral_mist, goods_funded)` after create validation). Slice
/// origin flags are kept for callers; freight and goods routing no longer
/// distinguish walk-up vs claim vs assigned.
public(package) fun forfeit_post_pickup(
    mut bond: Balance<SUI>,
    goods_funded: u64,
    bond_base: u64,
    qty: u64,
    total: u64,
    from_claim: bool,
    from_assigned: bool,
    seller: Option<address>,
    poster: address,
    treasury: address,
    goods_fee_bps: u64,
    ctx: &mut TxContext,
): ForfeitSplit {
    let _ = from_claim;
    let _ = from_assigned;
    let total_bond = balance::value(&bond);
    if (total_bond == 0) {
        balance::destroy_zero(bond);
        return empty_split()
    };
    if (goods_funded == 0) {
        let collateral_share = qty::slice_bond(bond_base, qty, total);
        let to_poster = if (collateral_share < total_bond) { collateral_share } else { total_bond };
        let to_treasury = total_bond - to_poster;
        if (to_poster > 0) {
            let part = balance::split(&mut bond, to_poster);
            transfer::public_transfer(coin::from_balance(part, ctx), poster);
        };
        if (to_treasury > 0) {
            transfer::public_transfer(coin::from_balance(bond, ctx), treasury);
        } else {
            balance::destroy_zero(bond);
        };
        return ForfeitSplit { to_seller: 0, to_poster, to_treasury, goods_fee: 0 }
    };
    let seller_addr = *option::borrow(&seller);
    let goods_share = qty::slice_bond(goods_funded, qty, total);
    let to_seller_gross = if (goods_share < total_bond) { goods_share } else { total_bond };
    let excess = total_bond - to_seller_gross;
    let (seller_net, fee) = skim_goods_fee(to_seller_gross, goods_fee_bps);
    let to_treasury = excess;
    if (seller_net > 0) {
        let part = balance::split(&mut bond, seller_net);
        transfer::public_transfer(coin::from_balance(part, ctx), seller_addr);
    };
    if (to_treasury + fee > 0) {
        transfer::public_transfer(coin::from_balance(bond, ctx), treasury);
    } else {
        balance::destroy_zero(bond);
    };
    ForfeitSplit { to_seller: seller_net, to_poster: 0, to_treasury, goods_fee: fee }
}

/// Skim `bps / 10_000` of `bond` to `to`. Returns the amount taken
/// (0 when the product floors to zero). Leaves the remainder in `bond`.
public(package) fun skim_penalty_bps(
    bond: &mut Balance<SUI>,
    bps: u64,
    to: address,
    ctx: &mut TxContext,
): u64 {
    let penalty = qty::mul_div_u128(balance::value(bond), bps, 10_000);
    if (penalty > 0) {
        let part = balance::split(bond, penalty);
        transfer::public_transfer(coin::from_balance(part, ctx), to);
    };
    penalty
}

public(package) fun return_bond(
    bond: Balance<SUI>,
    to: address,
    ctx: &mut TxContext,
): u64 {
    let amt = balance::value(&bond);
    if (amt > 0) {
        transfer::public_transfer(coin::from_balance(bond, ctx), to);
    } else {
        balance::destroy_zero(bond);
    };
    amt
}
