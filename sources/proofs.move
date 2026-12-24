/// Source / dest cap proofs, ready predicates, blocked-dropoff (C-1, C-2, H-4, M-4).
module pelusium_jobs::proofs;

use core::access;
use core::access_cap::AccessCap;
use core::admin_service::{Self, AdminACL};
use core::entity::Entity;
use core::policy;
use inventory::inventory::{Self, CargoIn, CargoOut, Inventory};
use inventory::item;
use power::power_grid::{Self, PowerGrid};
use std::string::String;
use sui::clock::Clock;
use variant::variant::VariantKey;
use pelusium_jobs::dropoff_guard;
use pelusium_jobs::item_type;
use pelusium_jobs::pickup_rule;
use pelusium_jobs::receive_rule;

#[error(code = 0)]
const EPickupOwnerChanged: vector<u8> = b"source AccessCap changed since proof";
#[error(code = 1)]
const EDropoffOwnerChanged: vector<u8> = b"dest AccessCap changed since proof";
#[error(code = 2)]
const EFreightProverNotPoster: vector<u8> = b"freight source prover must be the poster";
#[error(code = 3)]
const ESelfDeal: vector<u8> = b"freighter cannot be poster, seller, prover, or a world admin";
#[error(code = 4)]
const ESourceNotReady: vector<u8> = b"source is not ready for Pelusium pickup";
#[error(code = 5)]
const EDestNotReady: vector<u8> = b"dest is not ready for Pelusium dropoff";
#[error(code = 6)]
const EWrongEntity: vector<u8> = b"entity is not the job's source or dest";

public fun prove_source_owner(source: &Entity, cap: &AccessCap): (ID, address) {
    let cap_id = dropoff_guard::prove_owner(source, cap);
    (cap_id, /* prover filled by caller */ @0x0)
}

public fun prove_dest_owner(dest: &Entity, cap: &AccessCap): ID {
    dropoff_guard::prove_owner(dest, cap)
}

public fun assert_source_unchanged(source: &Entity, source_ssu: ID, source_cap_id: ID) {
    assert!(source.id() == source_ssu, EWrongEntity);
    assert!(source.access_cap_id() == option::some(source_cap_id), EPickupOwnerChanged);
}

public fun assert_dest_unchanged(dest: &Entity, dest_ssu: ID, dest_cap_id: ID) {
    assert!(dest.id() == dest_ssu, EWrongEntity);
    assert!(dest.access_cap_id() == option::some(dest_cap_id), EDropoffOwnerChanged);
}

public fun assert_freight_prover(prover: address, poster: address) {
    assert!(prover == poster, EFreightProverNotPoster);
}

public fun assert_not_self_dealing(
    freighter: address,
    poster: address,
    seller: Option<address>,
    source_prover: address,
    dest_prover: address,
    acl: &AdminACL,
) {
    assert!(freighter != poster, ESelfDeal);
    assert!(freighter != source_prover, ESelfDeal);
    assert!(freighter != dest_prover, ESelfDeal);
    if (option::is_some(&seller)) {
        assert!(freighter != *option::borrow(&seller), ESelfDeal);
    };
    assert!(!admin_service::is_admin(acl, freighter), ESelfDeal);
}

/// True when a Pelusium PTB that calls `access::resolve` would meet `P`
/// without extra requirements. Closed / missing rules count as not ready.
public fun cargo_open_for<P>(entity: &Entity, action: String): bool {
    let pol = entity.policy();
    if (pol.is_abandoned()) return true;
    let permission = access::permission_name<P>();
    let rules = pol.rules();
    let for_action = policy::rule_key(permission, option::some(action));
    let for_permission = policy::rule_key(permission, option::none());
    if (rules.contains(&for_action)) {
        rules.get(&for_action).is_empty()
    } else if (rules.contains(&for_permission)) {
        rules.get(&for_permission).is_empty()
    } else {
        pol.open()
    }
}

public fun inventory_online(entity: &Entity, component_id: u64, clock: &Clock): bool {
    if (!entity.has_component_with_type<Inventory>(component_id)) return false;
    if (!entity.has_component_with_type<PowerGrid>(power_grid::component_id())) return false;
    if (!power_grid::is_module_connected(power_grid::power_grid(entity), component_id)) return false;
    power_grid::module_status(entity, component_id, clock) == power_grid::online_status()
}

public fun source_ready(
    source: &Entity,
    source_ssu: ID,
    source_cap_id: ID,
    component_id: u64,
    key: VariantKey,
    qty: u64,
    min_q: u64,
    clock: &Clock,
): bool {
    assert!(source.id() == source_ssu, EWrongEntity);
    if (source.access_cap_id() != option::some(source_cap_id)) return false;
    if (!pickup_rule::is_ready(source)) return false;
    let cid = pickup_rule::component_id_of(source);
    if (option::is_none(&cid) || *option::borrow(&cid) != component_id) return false;
    if (!source.has_component_with_type<Inventory>(component_id)) return false;
    if (!cargo_open_for<CargoOut>(source, pickup_rule::action_name_str())) return false;
    if (!inventory_online(source, component_id, clock)) return false;
    let bal = inventory::balance_of(source, component_id, key);
    if (bal < qty) return false;
    let leftover = bal - qty;
    leftover == 0 || leftover >= min_q
}

public fun dest_ready(
    dest: &Entity,
    dest_ssu: ID,
    dest_cap_id: ID,
    component_id: u64,
    unit_volume: u64,
    qty: u64,
    decimals: u8,
    clock: &Clock,
): bool {
    assert!(dest.id() == dest_ssu, EWrongEntity);
    if (dest.access_cap_id() != option::some(dest_cap_id)) return false;
    if (!receive_rule::is_ready(dest)) return false;
    let cid = receive_rule::component_id_of(dest);
    if (option::is_none(&cid) || *option::borrow(&cid) != component_id) return false;
    if (!dest.has_component_with_type<Inventory>(component_id)) return false;
    if (!cargo_open_for<CargoIn>(dest, receive_rule::action_name_str())) return false;
    if (!inventory_online(dest, component_id, clock)) return false;
    if (!dropoff_guard::withdraw_gated(dest)) return false;
    let inv = inventory::inventory(dest, component_id);
    let need = item::stack_volume(unit_volume, qty, decimals);
    inventory::capacity(inv) - inventory::used(inv) >= need
}

/// C-2 / M-4 blocked-dropoff predicate. Includes ungated dest withdraw.
public fun dropoff_blocked(
    dest: &Entity,
    dest_ssu: ID,
    dest_cap_id: ID,
    component_id: u64,
    unit_volume: u64,
    qty: u64,
    decimals: u8,
    clock: &Clock,
): bool {
    !dest_ready(dest, dest_ssu, dest_cap_id, component_id, unit_volume, qty, decimals, clock)
        || dropoff_guard::blocked_by_owner(dest, dest_ssu, &option::some(dest_cap_id))
}

public fun assert_source_ready(
    source: &Entity,
    source_ssu: ID,
    source_cap_id: ID,
    component_id: u64,
    key: VariantKey,
    qty: u64,
    min_q: u64,
    clock: &Clock,
) {
    assert!(
        source_ready(source, source_ssu, source_cap_id, component_id, key, qty, min_q, clock),
        ESourceNotReady,
    );
}

public fun assert_dest_ready(
    dest: &Entity,
    dest_ssu: ID,
    dest_cap_id: ID,
    component_id: u64,
    unit_volume: u64,
    qty: u64,
    decimals: u8,
    clock: &Clock,
) {
    assert!(
        dest_ready(dest, dest_ssu, dest_cap_id, component_id, unit_volume, qty, decimals, clock),
        EDestNotReady,
    );
}

public fun packed_key_on(entity: &Entity, type_id: u64): VariantKey {
    item_type::packed_key(type_id, entity.key().tenant())
}
