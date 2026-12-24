/// Cumulative u128 pro-rata freight / goods / fee math. No slice absorbs dust.
/// No completion bonus in C8 v2.
module pelusium_jobs::payout;

use pelusium_jobs::qty;

const BPS_DENOM: u64 = 10_000;

public fun paid_freight(freight_funded: u64, delivered: u64, total: u64): u64 {
    qty::mul_div_u128(freight_funded, delivered, total)
}

public fun fee_on_paid(paid: u64, fee_bps: u64): u64 {
    qty::mul_div_u128(paid, fee_bps, BPS_DENOM)
}

public fun paid_goods(goods_funded: u64, delivered: u64, total: u64): u64 {
    qty::mul_div_u128(goods_funded, delivered, total)
}

/// Slice freight pay = paid(d_after) - paid(d_before).
public fun slice_freight(freight_funded: u64, d_before: u64, d_after: u64, total: u64): u64 {
    paid_freight(freight_funded, d_after, total) - paid_freight(freight_funded, d_before, total)
}

public fun slice_fee(freight_funded: u64, fee_bps: u64, d_before: u64, d_after: u64, total: u64): u64 {
    let before = fee_on_paid(paid_freight(freight_funded, d_before, total), fee_bps);
    let after = fee_on_paid(paid_freight(freight_funded, d_after, total), fee_bps);
    after - before
}

public fun slice_goods(goods_funded: u64, d_before: u64, d_after: u64, total: u64): u64 {
    paid_goods(goods_funded, d_after, total) - paid_goods(goods_funded, d_before, total)
}

public fun slice_goods_fee(goods_funded: u64, goods_fee_bps: u64, d_before: u64, d_after: u64, total: u64): u64 {
    let before = fee_on_paid(paid_goods(goods_funded, d_before, total), goods_fee_bps);
    let after = fee_on_paid(paid_goods(goods_funded, d_after, total), goods_fee_bps);
    after - before
}

/// Terminal refund for undelivered (forfeited + cancelled) units.
public fun refund_freight(freight_funded: u64, delivered: u64, total: u64): u64 {
    freight_funded - paid_freight(freight_funded, delivered, total)
}

public fun refund_goods(goods_funded: u64, delivered: u64, total: u64): u64 {
    goods_funded - paid_goods(goods_funded, delivered, total)
}
