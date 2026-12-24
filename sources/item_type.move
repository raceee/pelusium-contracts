/// Packed Pelusium type ids for NeoTypes `VariantKey`, plus the mass-quantity
/// step rules CCP inventory uses (`item.move` 0.0001 kg step / >= 0.01 kg).
module pelusium_jobs::item_type;

use variant::variant::{Self, VariantKey};

#[error(code = 0)]
const EPackedTypeOverflow: vector<u8> =
    b"type_id and variant_id must each fit in 32 bits and type_id must be non-zero";
#[error(code = 1)]
const EZeroQuantity: vector<u8> = b"quantity must be positive";
#[error(code = 2)]
const EQuantityNotWholeStep: vector<u8> = b"mass quantity must be a whole multiple of 0.0001 kg";
#[error(code = 3)]
const EBelowMinimum: vector<u8> = b"mass quantity must be at least 0.01 kg";
#[error(code = 4)]
const EDecimals: vector<u8> = b"qty_decimals must be 0 (countable) or 9 (mass)";

const BASE_TYPE_MASK: u64 = 0xFFFFFFFF;
const GAME_DECIMALS: u8 = 4;
const MIN_SPLIT_DECIMALS: u8 = 2;
const UNITS_DECIMALS: u8 = 0;
const MASS_DECIMALS: u8 = 9;

public fun pack(base: u64, variant: u64): u64 {
    assert!(base != 0 && base <= BASE_TYPE_MASK && variant <= BASE_TYPE_MASK, EPackedTypeOverflow);
    (variant << 32) | base
}

public fun from_key(key: &VariantKey): u64 {
    pack(variant::type_id(key), variant::variant_id(key))
}

public fun base(type_id: u64): u64 { type_id & BASE_TYPE_MASK }

public fun variant_id(type_id: u64): u64 { type_id >> 32 }

public fun units_decimals(): u8 { UNITS_DECIMALS }
public fun mass_decimals(): u8 { MASS_DECIMALS }

public fun assert_decimals(decimals: u8) {
    assert!(decimals == UNITS_DECIMALS || decimals == MASS_DECIMALS, EDecimals);
}

public fun mass_step(decimals: u8): u64 {
    if (decimals > GAME_DECIMALS) {
        std::u64::pow(10, decimals - GAME_DECIMALS)
    } else {
        1
    }
}

public fun min_quantity(decimals: u8): u64 {
    if (decimals > MIN_SPLIT_DECIMALS) {
        std::u64::pow(10, decimals - MIN_SPLIT_DECIMALS)
    } else {
        1
    }
}

public fun floor_to_step(quantity: u64, decimals: u8): u64 {
    let step = mass_step(decimals);
    (quantity / step) * step
}

public fun ceil_to_step(quantity: u64, decimals: u8): u64 {
    let step = mass_step(decimals);
    if (step <= 1) return quantity;
    let r = quantity % step;
    if (r == 0) return quantity;
    let add = step - r;
    assert!(quantity <= 18_446_744_073_709_551_615 - add, EQuantityNotWholeStep);
    quantity + add
}

public fun assert_quantity(quantity: u64, decimals: u8) {
    assert_decimals(decimals);
    assert!(quantity > 0, EZeroQuantity);
    if (decimals > GAME_DECIMALS) {
        assert!(quantity % mass_step(decimals) == 0, EQuantityNotWholeStep);
        assert!(quantity >= min_quantity(decimals), EBelowMinimum);
    };
}

public fun packed_key(type_id: u64, tenant: std::string::String): VariantKey {
    variant::new_key(tenant, base(type_id), variant_id(type_id))
}
