/// Quantity step / min / remainder rules from `item.move`, plus the one
/// u128 money helpers. Callers must not reimplement these.
module pelusium_jobs::qty;

use pelusium_jobs::item_type;

#[error(code = 0)]
const EZeroDivisor: vector<u8> = b"divisor must be positive";
#[error(code = 1)]
const EOverflow: vector<u8> = b"u128 quotient does not fit in u64";
#[error(code = 2)]
const EQuantityNotStep: vector<u8> = b"quantity is not a whole mass step";
#[error(code = 3)]
const EQuantityBelowMin: vector<u8> = b"quantity is below the minimum stack";
#[error(code = 4)]
const ERemainderBelowMin: vector<u8> = b"leftover quantity would be below the minimum stack";

/// floor(a * b / d) with the product in u128.
public fun mul_div_u128(a: u64, b: u64, d: u64): u64 {
    assert!(d > 0, EZeroDivisor);
    let q = ((a as u128) * (b as u128)) / (d as u128);
    assert!(q <= (std::u64::max_value!() as u128), EOverflow);
    q as u64
}

/// ceil(a * b / d) with the product in u128.
public fun mul_div_up_u128(a: u64, b: u64, d: u64): u64 {
    assert!(d > 0, EZeroDivisor);
    let prod = (a as u128) * (b as u128);
    let q = (prod + (d as u128) - 1) / (d as u128);
    assert!(q <= (std::u64::max_value!() as u128), EOverflow);
    q as u64
}

/// Walk-up / claim slice bond: 0 if bond_base == 0 or q == 0, else ceil(bond_base * q / total).
public fun slice_bond(bond_base: u64, q: u64, total: u64): u64 {
    if (bond_base == 0 || q == 0) {
        0
    } else {
        mul_div_up_u128(bond_base, q, total)
    }
}

/// Exclusive-claim bond: max(25% remaining freight, remaining bond_base slice, floor).
public fun claim_bond(
    freight_funded: u64,
    bond_base: u64,
    available: u64,
    total: u64,
    claim_bond_bps: u64,
    claim_bond_floor_mist: u64,
): u64 {
    let freight_part = mul_div_up_u128(
        mul_div_u128(freight_funded, available, total),
        claim_bond_bps,
        10_000,
    );
    let bond_part = slice_bond(bond_base, available, total);
    let mut need = freight_part;
    if (bond_part > need) need = bond_part;
    if (claim_bond_floor_mist > need) need = claim_bond_floor_mist;
    need
}

/// Trust value computed on chain: ceil((freight + goods) * q / total). Never 0 when funded > 0.
public fun trust_value(freight_funded: u64, goods_funded: u64, q: u64, total: u64): u64 {
    let funded = freight_funded + goods_funded;
    if (funded == 0 || q == 0) {
        0
    } else {
        mul_div_up_u128(funded, q, total)
    }
}

/// 0.01 SUI floor in units, rounded up to step, capped at total.
public fun min_slice_from_freight(total: u64, freight_funded: u64, decimals: u8, poster_min: u64): u64 {
    assert!(freight_funded > 0, EZeroDivisor);
    let raw = mul_div_up_u128(10_000_000, total, freight_funded);
    let stepped = item_type::ceil_to_step(raw, decimals);
    let mut floor = if (stepped > total) { total } else { stepped };
    let min_q = item_type::min_quantity(decimals);
    if (poster_min > floor) floor = poster_min;
    if (min_q > floor) floor = min_q;
    if (floor > total) total else floor
}

public fun assert_total(total: u64, decimals: u8) {
    item_type::assert_quantity(total, decimals);
}

/// Slice q is on-step, >= max(min_slice, min_q), leftover 0 or >= that max.
public fun assert_slice_qty(available: u64, q: u64, min_slice: u64, decimals: u8) {
    item_type::assert_quantity(q, decimals);
    let min_q = item_type::min_quantity(decimals);
    let floor = if (min_slice > min_q) { min_slice } else { min_q };
    assert!(q >= floor, EQuantityBelowMin);
    assert!(q <= available, ERemainderBelowMin);
    let leftover = available - q;
    if (leftover > 0) {
        assert!(leftover % item_type::mass_step(decimals) == 0, EQuantityNotStep);
        assert!(leftover >= floor, ERemainderBelowMin);
    };
}

public fun qty_invariant(available: u64, in_custody: u64, delivered: u64, forfeited: u64, cancelled: u64, total: u64): bool {
    available + in_custody + delivered + forfeited + cancelled == total
}
