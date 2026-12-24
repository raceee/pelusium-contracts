#[test_only]
/// Option B money / qty helpers. No world objects.
module pelusium_jobs::unified_qty_payout_tests;

use pelusium_jobs::item_type;
use pelusium_jobs::payout;
use pelusium_jobs::qty;

#[test]
fun slice_bond_zero_when_freight_only() {
    assert!(qty::slice_bond(0, 50, 100) == 0);
}

#[test]
fun slice_bond_ceils_goods_share() {
    // ceil(100 * 1 / 3) = 34
    assert!(qty::slice_bond(100, 1, 3) == 34);
    assert!(qty::slice_bond(100, 3, 3) == 100);
}

#[test]
fun claim_bond_is_max_of_freight_share_goods_and_floor() {
    // 25% of remaining freight 1000 with available=total → 250; goods 10; floor 100 → 250
    let b = qty::claim_bond(1000, 10, 100, 100, 2500, 100);
    assert!(b == 250);
    // goods dominate
    let b = qty::claim_bond(1000, 900, 100, 100, 2500, 100);
    assert!(b == 900);
    // floor dominates
    let b = qty::claim_bond(100, 10, 100, 100, 2500, 500);
    assert!(b == 500);
}

#[test]
fun trust_value_ceils_funded_share() {
    assert!(qty::trust_value(100, 50, 1, 3) == 50);
    assert!(qty::trust_value(0, 0, 10, 10) == 0);
}

#[test]
fun payout_slices_are_cumulative_no_dust() {
    let freight = 1_000;
    let fee_bps = 200;
    let total = 3;
    let mut paid_f = 0u64;
    let mut paid_fee = 0u64;
    let mut d = 0u64;
    let mut i = 0u64;
    while (i < 3) {
        let f = payout::slice_freight(freight, d, d + 1, total);
        let fee = payout::slice_fee(freight, fee_bps, d, d + 1, total);
        paid_f = paid_f + f;
        paid_fee = paid_fee + fee;
        d = d + 1;
        i = i + 1;
    };
    assert!(paid_f == freight);
    assert!(paid_fee == payout::fee_on_paid(freight, fee_bps));
}

#[test]
fun qty_invariant_and_mass_step() {
    assert!(qty::qty_invariant(40, 10, 30, 15, 5, 100));
    assert!(!qty::qty_invariant(40, 10, 30, 15, 6, 100));
    item_type::assert_quantity(10_000_000, 9);
    assert!(item_type::min_quantity(9) == 10_000_000);
    assert!(item_type::mass_step(9) == 100_000);
}

#[test, expected_failure]
fun slice_leftover_below_min_aborts() {
    qty::assert_slice_qty(10, 9, 2, 0);
}
