#[test_only]
/// Shared world-contracts v1.1.27 / 7415c4f fixtures for `pelusium_jobs`
/// tests: powered hangars / ships with caller-gated withdraw and deposit, empty
/// CargoIn/CargoOut rules for those actions, admin docking, owner bridge-in, and
/// ship-signed cargo moves. Public helpers still take Pelusium's packed `u64`
/// type id and convert to a `VariantKey` internally. `hangar_to_ship_batch` moves
/// several entries with upstream's batch API (#294: `deposit_batch` checks the
/// stored docking and takes no ctx). After deposit/withdraw the PTB calls
/// `access::resolve` (or `verify_owner` on owner-signed paths).
module pelusium_jobs::world_fixtures;

use armature::capability_vault::CapabilityVault;
use armature::ou::OU;
use core::{
    access,
    access_cap::{Self, AccessCap},
    action,
    admin_service::{Self, AdminACL},
    entity::Entity,
    request::Request,
    requirement::Requirement,
    test_helpers::{claim, take_acl, take_registry, tenant}
};
use creation::layout;
use inventory::{inventory, item::Item};
use pelusium_jobs::item_type;
use power::{grid_fuel, grid_generator, grid_load, power_grid};
use std::internal;
use std::string::{Self, String};
use sui::{clock::{Self, Clock}, coin, object::{Self, ID}, sui::SUI, test_scenario as ts, tx_context::TxContext};
use variant::variant::{Self, Variant, VariantKey, VariantRegistry};
use pelusium_jobs::pickup_rule;
use pelusium_jobs::pickup;
use pelusium_jobs::config::{Self, Config};
use pelusium_jobs::job::{Self, Job};
use pelusium_jobs::org_gate;
use pelusium_jobs::courier_trust;
use pelusium_jobs::approval;
use pelusium_jobs::deliver;
use pelusium_jobs::drawdown;
use pelusium_jobs::receive_rule;
use pelusium_jobs::resting_bid;
use pelusium_jobs::test_clock;

/// `core::test_helpers` admin; `setup` makes it the world admin.
const ADMIN: address = @0xA;
/// Inventory component id on every fixture entity.
const MODULE_ID: u64 = 0x51;
/// Type id the hangar inventory component is installed with.
const HANGAR_TYPE_ID: u64 = 88834;
/// Firm draw stored on the inventory at install, 1 MW at `SCALE` (#311).
const DRAW: u64 = 1_000_000_000;
const GENERATOR_ID: u64 = 0x71;
const FUEL_BAY_ID: u64 = 0x72;
const COMMAND_MODULE_ID: u64 = 0x73;
/// world-contracts #296: fuel amounts are 1e-9 kg. #309: bay capacity is nano-m³;
/// test fuel is 1 m³/kg so `n * KG` kg of fuel occupies `n * KG` nano-m³.
const KG: u64 = 1_000_000_000;
/// m³ per kg at `SCALE` (density 1 kg/m³), same as upstream `grid_scenario`.
const UNIT_VOLUME: u64 = 1_000_000_000;

/// Sui 1.85 `create_for_testing` may start at a non-zero timestamp; 1.83 starts
/// at 0. Never set the clock backwards (ETimestampDecreased).
public fun set_clock_at_least(clk: &mut Clock, now_ms: u64) {
    test_clock::set_at_least(clk, now_ms);
}

public fun testing_clock_at(ctx: &mut TxContext, now_ms: u64): Clock {
    test_clock::at(ctx, now_ms)
}

/// Stand-in Command Module the Shell sits in.
public struct CommandModule has store {}

public fun admin(): address { ADMIN }
public fun module_id(): u64 { MODULE_ID }

/// World objects (`AdminACL`, `ObjectRegistry`, `VariantRegistry`). Call once, in a scenario begun by `admin()`.
public fun setup_world(scenario: &mut ts::Scenario) {
    core::test_helpers::setup(scenario);
    ts::next_tx(scenario, ADMIN);
    variant::init_for_testing(scenario.ctx());
    config::setup_test_config(scenario.ctx());
    let (tcfg, exp) = courier_trust::new_for_test(@0xBEEF, 1, 86_400_000, scenario.ctx());
    courier_trust::share_for_test(tcfg, exp);
}

/// Packed Pelusium type id → CCP `VariantKey` in the test tenant.
public fun packed_key(type_id: u64): VariantKey {
    variant::new_key(tenant(), item_type::base(type_id), item_type::variant_id(type_id))
}

fun keys_of(type_ids: vector<u64>): vector<VariantKey> {
    let mut keys = vector[];
    type_ids.do!(|id| keys.push_back(packed_key(id)));
    keys
}

fun ensure_variant(
    scenario: &mut ts::Scenario,
    type_id: u64,
    unit_volume: u64,
    kind: variant::QuantityKind,
): ID {
    ts::next_tx(scenario, ADMIN);
    if (!ts::has_most_recent_shared<VariantRegistry>()) {
        variant::init_for_testing(scenario.ctx());
        ts::next_tx(scenario, ADMIN);
    };
    let mut registry = ts::take_shared<VariantRegistry>(scenario);
    let base = item_type::base(type_id);
    let variant_id = item_type::variant_id(type_id);
    let key = variant::new_key(tenant(), base, variant_id);
    let id = if (registry.exists(key)) {
        object::id_from_address(registry.derive_id(key))
    } else {
        let volume = if (unit_volume == 0) { 1 } else { unit_volume };
        registry.register_for_testing(
            tenant(),
            base,
            variant_id,
            kind,
            volume,
            vector[],
            vector[],
            vector[],
        )
    };
    ts::return_shared(registry);
    id
}

/// Register a units variant for `type_id` (packed) at `unit_volume` if needed.
public fun units_record(scenario: &mut ts::Scenario, type_id: u64): ID {
    ensure_units_variant(scenario, type_id, 1)
}

fun ensure_units_variant(scenario: &mut ts::Scenario, type_id: u64, unit_volume: u64): ID {
    ensure_variant(scenario, type_id, unit_volume, variant::units())
}

/// Register a mass variant (decimals 9) for `type_id` (packed) at `unit_volume` if needed.
fun ensure_mass_variant(scenario: &mut ts::Scenario, type_id: u64, unit_volume: u64): ID {
    ensure_variant(scenario, type_id, unit_volume, variant::mass())
}

/// Fuel variant of `fuel_type` with these stats (at SCALE 1e9), registered on first use.
fun fuel_variant(
    scenario: &mut ts::Scenario,
    fuel_type: u64,
    impulse: u64,
    burden: u64,
    volatility: u64,
    thermal: u64,
): ID {
    ts::next_tx(scenario, ADMIN);
    if (!ts::has_most_recent_shared<VariantRegistry>()) {
        variant::init_for_testing(scenario.ctx());
        ts::next_tx(scenario, ADMIN);
    };
    let mut registry = ts::take_shared<VariantRegistry>(scenario);
    let mixed =
        (((impulse as u128) * 1_000_003 + (burden as u128)) * 1_000_003
        + (volatility as u128)) * 1_000_003 + (thermal as u128);
    let mixed = mixed * 1_000_003 + (UNIT_VOLUME as u128);
    let variant_id = 1 + ((mixed % 1_000_000_007) as u64);
    let key = variant::new_key(tenant(), fuel_type, variant_id);
    let id = if (registry.exists(key)) {
        object::id_from_address(registry.derive_id(key))
    } else {
        registry.register_for_testing(
            tenant(),
            fuel_type,
            variant_id,
            variant::mass(),
            UNIT_VOLUME,
            vector[208, 209, 210, 211],
            vector[impulse as u128, thermal as u128, burden as u128, volatility as u128],
            vector[false, false, false, false],
        )
    };
    ts::return_shared(registry);
    id
}

fun enable_with(
    e: &mut Entity,
    name: vector<u8>,
    gate: Requirement,
    item_req: Requirement,
    owner_cap: &AccessCap,
    ctx: &mut TxContext,
) {
    let act = action::new(vector[gate, item_req]);
    let mut req = e.enable_action(string::utf8(name), act, ctx);
    e.verify_owner(&mut req, owner_cap);
    e.complete_request(req);
}

/// Admin claims a hangar with a grid-connected inventory and one transferable
/// owner cap, then the owner exposes bridge_in (owner-gated) and withdraw /
/// deposit (caller-gated: any entity's current cap, e.g. the courier's ship
/// cap) and powers it. Cross-entity deposits still need admin-gated docking.
public fun build_hangar(
    scenario: &mut ts::Scenario,
    entity_num: u64,
    owner: address,
): ID {
    build_with_withdraw_gate(scenario, entity_num, owner, access_cap::caller_requirement(), 1000)
}

/// Hangar with a custom nano-m³ capacity (Cycle 8 per-stack ceil tests).
public fun build_hangar_with_capacity(
    scenario: &mut ts::Scenario,
    entity_num: u64,
    owner: address,
    capacity: u64,
): ID {
    build_with_withdraw_gate(scenario, entity_num, owner, access_cap::caller_requirement(), capacity)
}

/// P1-17: a dropoff its owner can deliver into safely. Same as `build_hangar`
/// except `"withdraw"` needs the owner's cap (`access_cap::Owner`), so only the
/// owner can take cargo back out. Deposit stays caller-gated.
public fun build_dropoff(
    scenario: &mut ts::Scenario,
    entity_num: u64,
    owner: address,
): ID {
    build_with_withdraw_gate(scenario, entity_num, owner, access_cap::owner_requirement(), 1000)
}

fun build_with_withdraw_gate(
    scenario: &mut ts::Scenario,
    entity_num: u64,
    owner: address,
    withdraw_gate: Requirement,
    capacity: u64,
): ID {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let mut e = claim(&mut registry, &acl, entity_num, scenario.ctx());
    install_inventory(
        scenario,
        &mut e,
        &acl,
        MODULE_ID,
        HANGAR_TYPE_ID,
        option::some(string::utf8(b"SU-01")),
        capacity,
    );
    let mut req = e.mint_access(owner, true, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    let e_id = e.id();
    e.share();
    ts::return_shared(acl);
    ts::return_shared(registry);

    ts::next_tx(scenario, owner);
    let mut e = ts::take_shared_by_id<Entity>(scenario, e_id);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&e.access_cap_id()));
    let any = option::none();
    enable_with(
        &mut e,
        b"bridge_in",
        access_cap::owner_requirement(),
        inventory::bridge_in_requirement(MODULE_ID, any, any, any, any),
        &cap,
        scenario.ctx(),
    );
    enable_with(
        &mut e,
        b"withdraw",
        withdraw_gate,
        inventory::withdraw_requirement(MODULE_ID, any, any, any, any),
        &cap,
        scenario.ctx(),
    );
    enable_with(
        &mut e,
        b"deposit",
        access_cap::caller_requirement(),
        inventory::deposit_requirement(MODULE_ID, any, any, any, any),
        &cap,
        scenario.ctx(),
    );
    let mut req = e.enable_action(
        pickup_rule::action_name_str(),
        pickup_rule::pickup_action(MODULE_ID),
        scenario.ctx(),
    );
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    let mut req = e.enable_action(
        receive_rule::action_name_str(),
        receive_rule::receive_action(MODULE_ID),
        scenario.ctx(),
    );
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    share_cargo(&mut e, &cap, b"withdraw", scenario.ctx());
    share_cargo(&mut e, &cap, b"deposit", scenario.ctx());
    share_cargo(&mut e, &cap, pickup_rule::action_name(), scenario.ctx());
    share_cargo(&mut e, &cap, receive_rule::action_name(), scenario.ctx());
    ts::return_to_sender(scenario, cap);
    ts::return_shared(e);
    power_inventory(scenario, e_id, owner);
    e_id
}

/// The owner's current cap id for `entity_id` (it may own several entities).
/// Takes and returns the entity, so it can't be taken again in this tx.
public fun owner_cap_id(scenario: &ts::Scenario, entity_id: ID): ID {
    let e = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let id = *option::borrow(&e.access_cap_id());
    ts::return_shared(e);
    id
}

/// Any-quantity withdraw / bridge-out requirements on the fixture inventory.
public fun withdraw_req(): Requirement {
    inventory::withdraw_requirement(MODULE_ID, option::none(), option::none(), option::none(), option::none())
}

public fun bridge_out_req(): Requirement {
    inventory::bridge_out_requirement(MODULE_ID, option::none(), option::none(), option::none(), option::none())
}

/// `owner` exposes one more owner-map action on `entity_id` with `reqs`.
public fun add_owner_action(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    owner: address,
    name: vector<u8>,
    reqs: vector<Requirement>,
) {
    ts::next_tx(scenario, owner);
    let mut e = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&e.access_cap_id()));
    let mut req = e.enable_action(string::utf8(name), action::new(reqs), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(e);
}

/// An admin exposes an admin-map action on `entity_id` with `reqs`.
public fun add_admin_action(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    name: vector<u8>,
    reqs: vector<Requirement>,
) {
    ts::next_tx(scenario, ADMIN);
    let acl = take_acl(scenario);
    let mut e = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let act = action::new(reqs);
    let mut req = e.enable_admin_action(string::utf8(name), act, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    ts::return_shared(e);
    ts::return_shared(acl);
}

/// An admin re-mints `entity_id`'s cap to `new_owner` (the old cap stops verifying).
public fun remint_access(scenario: &mut ts::Scenario, entity_id: ID, new_owner: address) {
    ts::next_tx(scenario, ADMIN);
    let acl = take_acl(scenario);
    let mut e = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let mut req = e.mint_access(new_owner, true, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    ts::return_shared(e);
    ts::return_shared(acl);
}

/// Present the dropoff's current cap as `who`.

/// Re-enable `pelusium_receive` with the expected shape (T21 / T24).
public fun enable_pelusium_receive(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    owner: address,
) {
    add_owner_action(
        scenario,
        entity_id,
        owner,
        receive_rule::action_name(),
        vector[
            receive_rule::receive_requirement(MODULE_ID),
        ],
    )
}

/// Re-enable `pelusium_pickup` with the expected shape (T17 restore).
public fun enable_pelusium_pickup(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    owner: address,
) {
    add_owner_action(
        scenario,
        entity_id,
        owner,
        pickup_rule::action_name(),
        vector[pickup_rule::pickup_requirement(MODULE_ID)],
    )
}

/// Empty CargoIn/CargoOut rules for `name` so `access::resolve` lets anyone
/// through that named action (upstream inventory_tests::share_cargo_action).
fun share_cargo(
    e: &mut Entity,
    cap: &AccessCap,
    name: vector<u8>,
    ctx: &mut TxContext,
) {
    let action = option::some(string::utf8(name));
    let mut req = access::set_rule<inventory::CargoIn>(e, action, vector[], ctx);
    e.verify_owner(&mut req, cap);
    e.complete_request(req);
    let mut req = access::set_rule<inventory::CargoOut>(e, action, vector[], ctx);
    e.verify_owner(&mut req, cap);
    e.complete_request(req);
}

/// Drop the action-specific CargoIn rule so a closed policy blocks deposit.
public fun block_cargo_in_for(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    owner: address,
    name: vector<u8>,
) {
    ts::next_tx(scenario, owner);
    let mut e = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&e.access_cap_id()));
    let mut req = access::clear_rule<inventory::CargoIn>(
        &mut e,
        option::some(string::utf8(name)),
        scenario.ctx(),
    );
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(e);
}

/// Drop the action-specific CargoOut rule so a closed policy blocks withdraw.
public fun block_cargo_out_for(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    owner: address,
    name: vector<u8>,
) {
    ts::next_tx(scenario, owner);
    let mut e = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&e.access_cap_id()));
    let mut req = access::clear_rule<inventory::CargoOut>(
        &mut e,
        option::some(string::utf8(name)),
        scenario.ctx(),
    );
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(e);
}

/// Restore an empty CargoIn rule for `name` (anyone).
public fun allow_cargo_in_for(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    owner: address,
    name: vector<u8>,
) {
    ts::next_tx(scenario, owner);
    let mut e = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&e.access_cap_id()));
    let mut req = access::set_rule<inventory::CargoIn>(
        &mut e,
        option::some(string::utf8(name)),
        vector[],
        scenario.ctx(),
    );
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(e);
}

/// Owner disables an owner-map action (e.g. `pelusium_receive`).
public fun disable_owner_action(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    owner: address,
    name: vector<u8>,
) {
    ts::next_tx(scenario, owner);
    let mut e = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&e.access_cap_id()));
    let mut req = e.disable_action(string::utf8(name), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(e);
}

/// Make `who` a world admin.
public fun make_admin(scenario: &mut ts::Scenario, who: address) {
    ts::next_tx(scenario, ADMIN);
    let mut acl = take_acl(scenario);
    admin_service::add_admins(&mut acl, vector[who], scenario.ctx());
    ts::return_shared(acl);
}

/// Owner bridges `qty` game items of `type_id` into the hangar; `ADMIN` sponsors gas.
public fun bridge_in(
    scenario: &mut ts::Scenario,
    e_id: ID,
    owner: address,
    type_id: u64,
    qty: u64,
    volume: u64,
) {
    bridge_in_kind(scenario, e_id, owner, type_id, qty, volume, false)
}

/// Owner bridges a mass stack (decimals 9) of `type_id` into the hangar.
public fun bridge_in_mass(
    scenario: &mut ts::Scenario,
    e_id: ID,
    owner: address,
    type_id: u64,
    qty: u64,
    volume: u64,
) {
    bridge_in_kind(scenario, e_id, owner, type_id, qty, volume, true)
}

fun bridge_in_kind(
    scenario: &mut ts::Scenario,
    e_id: ID,
    owner: address,
    type_id: u64,
    qty: u64,
    volume: u64,
    mass: bool,
) {
    ensure_admin_sponsors(scenario);
    let record_id = if (mass) {
        ensure_mass_variant(scenario, type_id, volume)
    } else {
        ensure_units_variant(scenario, type_id, volume)
    };
    next_tx_owner_signs_admin_pays(scenario, owner);
    let mut e = ts::take_shared_by_id<Entity>(scenario, e_id);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&e.access_cap_id()));
    let acl = take_acl(scenario);
    let mut req = e.interact(string::utf8(b"bridge_in"), scenario.ctx());
    e.verify_owner(&mut req, &cap);
    let record = ts::take_immutable_by_id<Variant>(scenario, record_id);
    inventory::game_item_to_chain_inventory(&mut e, &mut req, &record, qty);
    ts::return_immutable(record);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    let clk = clock::create_for_testing(scenario.ctx());
    grid_load::assert_online(&mut e, &mut req, &clk);
    clk.destroy_for_testing();
    access::verify_owner(&e, &mut req, &cap);
    e.complete_request(req);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(acl);
    ts::return_shared(e);
}

/// Inventory balance of `type_id` on entity `e_id`, read in a fresh `ADMIN` tx.
public fun balance(scenario: &mut ts::Scenario, e_id: ID, type_id: u64): u64 {
    ts::next_tx(scenario, ADMIN);
    let e = ts::take_shared_by_id<Entity>(scenario, e_id);
    let b = inventory::balance_of(&e, MODULE_ID, packed_key(type_id));
    ts::return_shared(e);
    b
}

/// Finish a caller-verified withdraw of `qty` of `type_id` from `e`.
public fun finish_withdraw(
    scenario: &mut ts::Scenario,
    e: &mut Entity,
    mut req: Request,
    type_id: u64,
    qty: u64,
): Item {
    let item = inventory::withdraw(e, &mut req, packed_key(type_id), qty, scenario.ctx());
    finish_request(scenario, e, req);
    item
}

/// Satisfy the online requirement a withdraw / deposit pushed, then the
/// CargoIn/CargoOut access requirement (ADR 0007), then complete.
public fun finish_request(scenario: &mut ts::Scenario, e: &mut Entity, mut req: Request) {
    let clk = clock::create_for_testing(scenario.ctx());
    grid_load::assert_online(e, &mut req, &clk);
    clk.destroy_for_testing();
    access::resolve(e, &mut req);
    e.complete_request(req);
}

/// `courier`, signing with its ship cap, moves `qty` of `type_id` from `src` into `ship`.
/// The ship must already be docked at `src`.
public fun hangar_to_ship(
    scenario: &mut ts::Scenario,
    courier: address,
    src: ID,
    ship: ID,
    type_id: u64,
    qty: u64,
) {
    ts::next_tx(scenario, courier);
    let mut src_e = ts::take_shared_by_id<Entity>(scenario, src);
    let mut ship_e = ts::take_shared_by_id<Entity>(scenario, ship);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&ship_e.access_cap_id()));
    let mut req = src_e.interact(string::utf8(b"withdraw"), scenario.ctx());
    ship_e.verify_caller(&mut req, &cap);
    let item = finish_withdraw(scenario, &mut src_e, req, type_id, qty);
    let mut req = ship_e.interact(string::utf8(b"deposit"), scenario.ctx());
    ship_e.verify_caller(&mut req, &cap);
    inventory::deposit(&mut ship_e, &mut req, item);
    finish_request(scenario, &mut ship_e, req);
    ts::return_shared(ship_e);
    ts::return_shared(src_e);
    ts::return_to_sender(scenario, cap);
}

/// `hangar_to_ship` with upstream's batch API: `courier`, signing with its ship
/// cap, moves `quantities[i]` of `type_ids[i]` from `src` into `ship` with one
/// `withdraw_batch` and one `deposit_batch(ship, req, items)` (no ctx since
/// world-contracts #294). The deposit checks each item's source against the
/// ship's stored docking, so the ship must be docked at `src`.
public fun hangar_to_ship_batch(
    scenario: &mut ts::Scenario,
    courier: address,
    src: ID,
    ship: ID,
    type_ids: vector<u64>,
    quantities: vector<u64>,
) {
    ts::next_tx(scenario, courier);
    let mut src_e = ts::take_shared_by_id<Entity>(scenario, src);
    let mut ship_e = ts::take_shared_by_id<Entity>(scenario, ship);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&ship_e.access_cap_id()));
    let mut req = src_e.interact(string::utf8(b"withdraw"), scenario.ctx());
    ship_e.verify_caller(&mut req, &cap);
    let items = inventory::withdraw_batch(&mut src_e, &mut req, keys_of(type_ids), quantities, scenario.ctx());
    finish_request(scenario, &mut src_e, req);
    let mut req = ship_e.interact(string::utf8(b"deposit"), scenario.ctx());
    ship_e.verify_caller(&mut req, &cap);
    inventory::deposit_batch(&mut ship_e, &mut req, items);
    finish_request(scenario, &mut ship_e, req);
    ts::return_shared(ship_e);
    ts::return_shared(src_e);
    ts::return_to_sender(scenario, cap);
}

/// One `deposit_batch` into `ship` whose items come from two hangars: `qty_a`
/// of `type_a` from `src_a` first, then `qty_b` of `type_b` from `src_b`
/// (P3-45: a batch with mixed sources, so every item's source is checked).
public fun two_hangars_to_ship_batch(
    scenario: &mut ts::Scenario,
    courier: address,
    src_a: ID,
    type_a: u64,
    qty_a: u64,
    src_b: ID,
    type_b: u64,
    qty_b: u64,
    ship: ID,
) {
    ts::next_tx(scenario, courier);
    let mut a_e = ts::take_shared_by_id<Entity>(scenario, src_a);
    let mut b_e = ts::take_shared_by_id<Entity>(scenario, src_b);
    let mut ship_e = ts::take_shared_by_id<Entity>(scenario, ship);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&ship_e.access_cap_id()));
    let mut req = a_e.interact(string::utf8(b"withdraw"), scenario.ctx());
    ship_e.verify_caller(&mut req, &cap);
    let mut items = inventory::withdraw_batch(&mut a_e, &mut req, vector[packed_key(type_a)], vector[qty_a], scenario.ctx());
    finish_request(scenario, &mut a_e, req);
    let mut req = b_e.interact(string::utf8(b"withdraw"), scenario.ctx());
    ship_e.verify_caller(&mut req, &cap);
    items.append(inventory::withdraw_batch(&mut b_e, &mut req, vector[packed_key(type_b)], vector[qty_b], scenario.ctx()));
    finish_request(scenario, &mut b_e, req);
    let mut req = ship_e.interact(string::utf8(b"deposit"), scenario.ctx());
    ship_e.verify_caller(&mut req, &cap);
    inventory::deposit_batch(&mut ship_e, &mut req, items);
    finish_request(scenario, &mut ship_e, req);
    ts::return_shared(ship_e);
    ts::return_shared(b_e);
    ts::return_shared(a_e);
    ts::return_to_sender(scenario, cap);
}

/// An unload in progress: the ship-signed withdraw is done and the dropoff
/// `"deposit"` request is open and caller-verified. Hand `dropoff`, `req` and
/// `item` to the Pelusium deliver call (which deposits), then `end_unload`.
public struct Unload {
    ship: Entity,
    dropoff: Entity,
    cap: AccessCap,
    req: Request,
}

/// Start the deliver PTB as `courier`: withdraw `qty` of `type_id` from `ship`
/// and open a caller-verified deposit request on `dropoff`.
public fun begin_unload(
    scenario: &mut ts::Scenario,
    courier: address,
    ship: ID,
    dropoff: ID,
    type_id: u64,
    qty: u64,
): (Unload, Item) {
    ts::next_tx(scenario, courier);
    let mut ship_e = ts::take_shared_by_id<Entity>(scenario, ship);
    let mut dropoff_e = ts::take_shared_by_id<Entity>(scenario, dropoff);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&ship_e.access_cap_id()));
    let mut out = ship_e.interact(string::utf8(b"withdraw"), scenario.ctx());
    ship_e.verify_caller(&mut out, &cap);
    let item = finish_withdraw(scenario, &mut ship_e, out, type_id, qty);
    let mut req = dropoff_e.interact(string::utf8(b"deposit"), scenario.ctx());
    ship_e.verify_caller(&mut req, &cap);
    (Unload { ship: ship_e, dropoff: dropoff_e, cap, req }, item)
}

/// Borrow the dropoff and the open request together (the deliver call needs both).
public fun parts_mut(u: &mut Unload): (&mut Entity, &mut Request) { (&mut u.dropoff, &mut u.req) }

/// Finish the deliver PTB: satisfy the deposit's online requirement and complete it.
public fun end_unload(scenario: &mut ts::Scenario, u: Unload) {
    let Unload { ship, mut dropoff, cap, req } = u;
    finish_request(scenario, &mut dropoff, req);
    ts::return_shared(dropoff);
    ts::return_shared(ship);
    ts::return_to_sender(scenario, cap);
}

/// A load in progress (P2-33): the ship-signed withdraw from the pickup is done
/// and the ship's `"deposit"` request is open and caller-verified. Hand `ship`,
/// `req` and `item` to the Pelusium pickup call (which deposits), then `end_load`.
public struct Load {
    src: Entity,
    ship: Entity,
    cap: AccessCap,
    req: Request,
}

/// Pelusium pickup: interact `pelusium_pickup`, `begin_pickup`, exact withdraw,
/// then open a caller-verified deposit on `ship`. Returns the pickup ticket and
/// the taken `DeliveryConfig` (same tx cannot re-take it; pass it to
/// `confirm_pickup_now` and `return_shared` after).

/// Start the pickup PTB as `courier`: withdraw `qty` of `type_id` from `src`
/// and open a caller-verified deposit request on `ship`.
public fun begin_load(
    scenario: &mut ts::Scenario,
    courier: address,
    src: ID,
    ship: ID,
    type_id: u64,
    qty: u64,
): (Load, Item) {
    ts::next_tx(scenario, courier);
    let mut src_e = ts::take_shared_by_id<Entity>(scenario, src);
    let mut ship_e = ts::take_shared_by_id<Entity>(scenario, ship);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&ship_e.access_cap_id()));
    let mut out = src_e.interact(string::utf8(b"withdraw"), scenario.ctx());
    ship_e.verify_caller(&mut out, &cap);
    let item = finish_withdraw(scenario, &mut src_e, out, type_id, qty);
    let mut req = ship_e.interact(string::utf8(b"deposit"), scenario.ctx());
    ship_e.verify_caller(&mut req, &cap);
    (Load { src: src_e, ship: ship_e, cap, req }, item)
}

/// Borrow the ship and the open deposit request together (the pickup call needs both).
public fun load_parts_mut(l: &mut Load): (&mut Entity, &mut Request) { (&mut l.ship, &mut l.req) }

/// Finish the pickup PTB: satisfy the ship deposit's online requirement and complete it.
public fun end_load(scenario: &mut ts::Scenario, l: Load) {
    let Load { src, mut ship, cap, req } = l;
    finish_request(scenario, &mut ship, req);
    ts::return_shared(ship);
    ts::return_shared(src);
    ts::return_to_sender(scenario, cap);
}

// === Helpers copied verbatim from upstream inventory_tests.move @ acb0a16 ===
// One local change (P1-17): the owner's cap is taken by id, because a test
// owner can now hold several caps (the poster may own source and dest).

/// Install the power grid on `e` if it is not there yet, with a Shell aboard so
/// it can be switched on. Admin-only.
fun install_grid(scenario: &mut ts::Scenario, e: &mut Entity, acl: &AdminACL) {
    if (e.has_component(power_grid::component_id())) return;
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = power_grid::install(e, false, &clock, scenario.ctx());
    admin_service::verify_admin(&mut req, acl, scenario.ctx());
    e.complete_request(req);
    clock.destroy_for_testing();
    let mut req = e.install(
        COMMAND_MODULE_ID,
        option::none(),
        CommandModule {},
        1,
        internal::permit<CommandModule>(),
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, acl, scenario.ctx());
    e.complete_request(req);
    layout::install_for_testing(e, acl, COMMAND_MODULE_ID, scenario.ctx());
}

/// Install the grid if needed, then the Inventory under `component_id`, connected
/// to the grid. Admin-only.
fun install_inventory(
    scenario: &mut ts::Scenario,
    e: &mut Entity,
    acl: &AdminACL,
    component_id: u64,
    type_id: u64,
    name: Option<String>,
    capacity: u64,
) {
    install_grid(scenario, e, acl);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = inventory::install(
        e,
        component_id,
        type_id,
        name,
        capacity,
        DRAW,
        power_grid::firm(),
        0,
        0,
        false,
        &clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, acl, scenario.ctx());
    e.complete_request(req);
    clock.destroy_for_testing();
}


/// Put `ADMIN` on the sponsor list.
fun ensure_admin_sponsors(scenario: &mut ts::Scenario) {
    ts::next_tx(scenario, ADMIN);
    let mut acl = take_acl(scenario);
    if (!admin_service::is_sponsor(&acl, ADMIN)) {
        admin_service::add_sponsors(&mut acl, vector[ADMIN], scenario.ctx());
    };
    ts::return_shared(acl);
}

/// Cap stays with `owner`.
fun next_tx_owner_signs_admin_pays(scenario: &mut ts::Scenario, owner: address) {
    let epoch = scenario.ctx().epoch();
    let timestamp = scenario.ctx().epoch_timestamp_ms();
    let rgp = scenario.ctx().reference_gas_price();
    let builder = ts::ctx_builder_from_sender(owner)
        .set_epoch(epoch)
        .set_epoch_timestamp(timestamp)
        .set_reference_gas_price(rgp)
        .set_sponsor(ADMIN);
    ts::next_with_context(scenario, builder);
}


/// Admin docks the shared `chaser_id` at the shared `target_id` (both sides), in its own tx.
public fun dock_at(scenario: &mut ts::Scenario, target_id: ID, chaser_id: ID) {
    ts::next_tx(scenario, ADMIN);
    let mut target = ts::take_shared_by_id<Entity>(scenario, target_id);
    let mut chaser = ts::take_shared_by_id<Entity>(scenario, chaser_id);
    let acl = take_acl(scenario);
    let (mut target_req, mut chaser_req) = target.dock(&mut chaser);
    admin_service::verify_admin(&mut target_req, &acl, scenario.ctx());
    admin_service::verify_admin(&mut chaser_req, &acl, scenario.ctx());
    target.complete_request(target_req);
    chaser.complete_request(chaser_req);
    ts::return_shared(acl);
    ts::return_shared(chaser);
    ts::return_shared(target);
}

/// Owner sets the hangar inventory's desired online state (`grid_load::set_desired_state`).
public fun set_inventory_desired(
    scenario: &mut ts::Scenario,
    entity_id: ID,
    owner: address,
    online: bool,
) {
    run_operate_grid!(scenario, entity_id, owner, |entity, req, clock| {
        grid_load::set_desired_state(entity, req, MODULE_ID, online, clock);
    });
}

/// Admin undocks the shared `chaser_id` from the shared `target_id` (both sides), in its own tx.
public fun undock_from(scenario: &mut ts::Scenario, target_id: ID, chaser_id: ID) {
    ts::next_tx(scenario, ADMIN);
    let mut target = ts::take_shared_by_id<Entity>(scenario, target_id);
    let mut chaser = ts::take_shared_by_id<Entity>(scenario, chaser_id);
    let acl = take_acl(scenario);
    let (mut target_req, mut chaser_req) = target.undock(&mut chaser);
    admin_service::verify_admin(&mut target_req, &acl, scenario.ctx());
    admin_service::verify_admin(&mut chaser_req, &acl, scenario.ctx());
    target.complete_request(target_req);
    chaser.complete_request(chaser_req);
    ts::return_shared(acl);
    ts::return_shared(chaser);
    ts::return_shared(target);
}

/// Install a generator and fuel bay, fuel the bay, and grant `MODULE_ID`.
fun power_inventory(scenario: &mut ts::Scenario, entity_id: ID, owner: address) {
    ts::next_tx(scenario, ADMIN);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let acl = take_acl(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = grid_generator::install(
        &mut entity,
        GENERATOR_ID,
        option::none(),
        7,
        vector[],
        10 * power_grid::scale(),
        100_000_000_000,
        5_000_000_000,
        false,
        &clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    let mut req = grid_fuel::install(
        &mut entity,
        FUEL_BAY_ID,
        option::none(),
        1_000 * KG,
        0,
        false,
        &clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    clock.destroy_for_testing();
    ts::return_shared(acl);
    ts::return_shared(entity);

    ts::next_tx(scenario, owner);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&entity.access_cap_id()));
    let any = option::none();
    enable_owner_in_handler(
        &mut entity,
        b"operate_grid",
        power_grid::operate_grid_requirement(),
        &cap,
        scenario.ctx(),
    );
    enable_owner_in_handler(
        &mut entity,
        b"deposit_fuel",
        power_grid::deposit_fuel_requirement(vector[], any, any, any, any),
        &cap,
        scenario.ctx(),
    );
    ts::return_to_sender(scenario, cap);
    ts::return_shared(entity);

    let fuel_id = fuel_variant(
        scenario,
        7,
        90_000_000_000,
        14_000_000_000,
        5_000_000_000,
        0,
    );
    ensure_admin_sponsors(scenario);
    next_tx_owner_signs_admin_pays(scenario, owner);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&entity.access_cap_id()));
    let acl = take_acl(scenario);
    let fuel = ts::take_immutable_by_id<Variant>(scenario, fuel_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = entity.interact(string::utf8(b"deposit_fuel"), scenario.ctx());
    grid_fuel::deposit_fuel(
        &mut entity,
        &mut req,
        FUEL_BAY_ID,
        &fuel,
        1_000 * KG,
        &clock,
    );
    ts::return_immutable(fuel);
    access::verify_owner(&entity, &mut req, &cap);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    entity.complete_request(req);
    clock.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(acl);
    ts::return_shared(entity);

    run_operate_grid!(scenario, entity_id, owner, |entity, req, clock| {
        grid_fuel::set_fuel_bay(entity, req, FUEL_BAY_ID, true, clock);
    });
    run_operate_grid!(scenario, entity_id, owner, |entity, req, clock| {
        power_grid::set_power_grid(entity, req, true, clock);
    });
    run_operate_grid!(scenario, entity_id, owner, |entity, req, clock| {
        grid_generator::set_generator(entity, req, GENERATOR_ID, true, clock);
    });
    run_operate_grid!(scenario, entity_id, owner, |entity, req, clock| {
        grid_load::set_desired_state(entity, req, MODULE_ID, true, clock);
    });
}

/// Owner action whose only requirement is `requirement`. The handler pushes the owner check.
fun enable_owner_in_handler(
    entity: &mut Entity,
    name: vector<u8>,
    requirement: Requirement,
    owner_cap: &AccessCap,
    ctx: &mut TxContext,
) {
    let act = action::new(vector[requirement]);
    let mut req = entity.enable_action(string::utf8(name), act, ctx);
    entity.verify_owner(&mut req, owner_cap);
    entity.complete_request(req);
}

macro fun run_operate_grid(
    $scenario: &mut ts::Scenario,
    $entity_id: ID,
    $owner: address,
    $handler: |&mut Entity, &mut Request, &Clock|,
) {
    let scenario = $scenario;
    ts::next_tx(scenario, $owner);
    let mut entity = ts::take_shared_by_id<Entity>(scenario, $entity_id);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&entity.access_cap_id()));
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = entity.interact(string::utf8(b"operate_grid"), scenario.ctx());
    $handler(&mut entity, &mut req, &clock);
    access::verify_owner(&entity, &mut req, &cap);
    entity.complete_request(req);
    clock.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(entity);
}

/// Packed type used by most unified PoCs (countable units).
public fun type_a(): u64 { 1001 }
public fun default_qty(): u64 { 100 }
public fun default_freight(): u64 { 1_000_000_000 }
public fun default_goods(): u64 { 500_000_000 }
public fun far_deadline(): u64 { 10_000_000_000 }
public fun min_window(): u64 { 3_600_000 }

public fun mint_sui(amount: u64, ctx: &mut TxContext): coin::Coin<SUI> {
    coin::mint_for_testing<SUI>(amount, ctx)
}

public fun take_cfg(scenario: &ts::Scenario): Config { ts::take_shared<Config>(scenario) }
public fun take_exposure(scenario: &ts::Scenario): courier_trust::CourierExposure {
    ts::take_shared<courier_trust::CourierExposure>(scenario)
}

/// Owner of both source and dest posts a Drawdown goods job (seller == poster).
public fun create_drawdown_goods(
    scenario: &mut ts::Scenario,
    owner: address,
    src: ID,
    dest: ID,
    type_id: u64,
    qty: u64,
    freight_mist: u64,
    goods_mist: u64,
): ID {
    let record_id = ensure_units_variant(scenario, type_id, 1);
    ts::next_tx(scenario, owner);
    let mut cfg = take_cfg(scenario);
    let source = ts::take_shared_by_id<Entity>(scenario, src);
    let dest_e = ts::take_shared_by_id<Entity>(scenario, dest);
    let src_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&source.access_cap_id()));
    let dest_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&dest_e.access_cap_id()));
    let variant = ts::take_immutable_by_id<Variant>(scenario, record_id);
    let clk = clock::create_for_testing(scenario.ctx());
    let freight = mint_sui(freight_mist, scenario.ctx());
    let goods = mint_sui(goods_mist, scenario.ctx());
    job::create_job(
        &mut cfg, freight, option::some(goods), &source, &src_cap, &dest_e, &dest_cap,
        &variant, type_id, qty, true, far_deadline(), 0, 0, &clk, scenario.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_immutable(variant);
    ts::return_to_sender(scenario, src_cap);
    ts::return_to_sender(scenario, dest_cap);
    ts::return_shared(source);
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::next_tx(scenario, owner);
    let job = ts::take_shared<Job>(scenario);
    let id = object::id(&job);
    ts::return_shared(job);
    id
}

/// Freight-only Drawdown (prover == poster).
public fun create_drawdown_freight(
    scenario: &mut ts::Scenario,
    owner: address,
    src: ID,
    dest: ID,
    type_id: u64,
    qty: u64,
    freight_mist: u64,
): ID {
    let record_id = ensure_units_variant(scenario, type_id, 1);
    ts::next_tx(scenario, owner);
    let mut cfg = take_cfg(scenario);
    let source = ts::take_shared_by_id<Entity>(scenario, src);
    let dest_e = ts::take_shared_by_id<Entity>(scenario, dest);
    let src_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&source.access_cap_id()));
    let dest_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&dest_e.access_cap_id()));
    let variant = ts::take_immutable_by_id<Variant>(scenario, record_id);
    let clk = clock::create_for_testing(scenario.ctx());
    let freight = mint_sui(freight_mist, scenario.ctx());
    job::create_job(
        &mut cfg, freight, option::none(), &source, &src_cap, &dest_e, &dest_cap,
        &variant, type_id, qty, true, far_deadline(), 0, 0, &clk, scenario.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_immutable(variant);
    ts::return_to_sender(scenario, src_cap);
    ts::return_to_sender(scenario, dest_cap);
    ts::return_shared(source);
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::next_tx(scenario, owner);
    let job = ts::take_shared<Job>(scenario);
    let id = object::id(&job);
    ts::return_shared(job);
    id
}

/// Drawdown with an explicit poster-set `collateral_mist`.
public fun create_drawdown(
    scenario: &mut ts::Scenario,
    owner: address,
    src: ID,
    dest: ID,
    type_id: u64,
    qty: u64,
    freight_mist: u64,
    goods_mist: u64,
    collateral_mist: u64,
): ID {
    let record_id = ensure_units_variant(scenario, type_id, 1);
    ts::next_tx(scenario, owner);
    let mut cfg = take_cfg(scenario);
    let source = ts::take_shared_by_id<Entity>(scenario, src);
    let dest_e = ts::take_shared_by_id<Entity>(scenario, dest);
    let src_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&source.access_cap_id()));
    let dest_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&dest_e.access_cap_id()));
    let variant = ts::take_immutable_by_id<Variant>(scenario, record_id);
    let clk = clock::create_for_testing(scenario.ctx());
    let freight = mint_sui(freight_mist, scenario.ctx());
    let goods_opt = if (goods_mist > 0) { option::some(mint_sui(goods_mist, scenario.ctx())) } else { option::none() };
    job::create_job(
        &mut cfg, freight, goods_opt, &source, &src_cap, &dest_e, &dest_cap,
        &variant, type_id, qty, true, far_deadline(), 0, collateral_mist, &clk, scenario.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_immutable(variant);
    ts::return_to_sender(scenario, src_cap);
    ts::return_to_sender(scenario, dest_cap);
    ts::return_shared(source);
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::next_tx(scenario, owner);
    let job = ts::take_shared<Job>(scenario);
    let id = object::id(&job);
    ts::return_shared(job);
    id
}

public fun create_bonded(
    scenario: &mut ts::Scenario,
    owner: address,
    src: ID,
    dest: ID,
    type_id: u64,
    qty: u64,
    freight_mist: u64,
    goods_mist: u64,
    collateral_mist: u64,
    designated: Option<address>,
    sla_ms: u64,
): ID {
    let record_id = ensure_units_variant(scenario, type_id, 1);
    ts::next_tx(scenario, owner);
    let mut cfg = take_cfg(scenario);
    let source = ts::take_shared_by_id<Entity>(scenario, src);
    let dest_e = ts::take_shared_by_id<Entity>(scenario, dest);
    let src_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&source.access_cap_id()));
    let dest_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&dest_e.access_cap_id()));
    let variant = ts::take_immutable_by_id<Variant>(scenario, record_id);
    let clk = clock::create_for_testing(scenario.ctx());
    let freight = mint_sui(freight_mist, scenario.ctx());
    let goods_opt = if (goods_mist > 0) { option::some(mint_sui(goods_mist, scenario.ctx())) } else { option::none() };
    job::create_single_haul_job(
        &mut cfg, freight, goods_opt, &source, &src_cap, &dest_e, &dest_cap,
        &variant, type_id, qty, designated, sla_ms, far_deadline(), collateral_mist, &clk, scenario.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_immutable(variant);
    ts::return_to_sender(scenario, src_cap);
    ts::return_to_sender(scenario, dest_cap);
    ts::return_shared(source);
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::next_tx(scenario, owner);
    let job = ts::take_shared<Job>(scenario);
    let id = object::id(&job);
    ts::return_shared(job);
    id
}

public fun create_bonded_goods(
    scenario: &mut ts::Scenario,
    owner: address,
    src: ID,
    dest: ID,
    type_id: u64,
    qty: u64,
    freight_mist: u64,
    goods_mist: u64,
    designated: Option<address>,
    sla_ms: u64,
): ID {
    let record_id = ensure_units_variant(scenario, type_id, 1);
    ts::next_tx(scenario, owner);
    let mut cfg = take_cfg(scenario);
    let source = ts::take_shared_by_id<Entity>(scenario, src);
    let dest_e = ts::take_shared_by_id<Entity>(scenario, dest);
    let src_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&source.access_cap_id()));
    let dest_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&dest_e.access_cap_id()));
    let variant = ts::take_immutable_by_id<Variant>(scenario, record_id);
    let clk = clock::create_for_testing(scenario.ctx());
    let freight = mint_sui(freight_mist, scenario.ctx());
    let goods = mint_sui(goods_mist, scenario.ctx());
    job::create_single_haul_job(
        &mut cfg, freight, option::some(goods), &source, &src_cap, &dest_e, &dest_cap,
        &variant, type_id, qty, designated, sla_ms, far_deadline(), 0, &clk, scenario.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_immutable(variant);
    ts::return_to_sender(scenario, src_cap);
    ts::return_to_sender(scenario, dest_cap);
    ts::return_shared(source);
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::next_tx(scenario, owner);
    let job = ts::take_shared<Job>(scenario);
    let id = object::id(&job);
    ts::return_shared(job);
    id
}

fun take_created_job(scenario: &mut ts::Scenario, owner: address): ID {
    ts::next_tx(scenario, owner);
    let job = ts::take_shared<Job>(scenario);
    let id = object::id(&job);
    ts::return_shared(job);
    id
}

/// BondedHaul create with org gate in the same transaction as share.
public fun create_bonded_for_org(
    scenario: &mut ts::Scenario,
    owner: address,
    src: ID,
    dest: ID,
    org_id: ID,
    designated: Option<address>,
): ID {
    let record_id = ensure_units_variant(scenario, type_a(), 1);
    ts::next_tx(scenario, owner);
    let mut cfg = take_cfg(scenario);
    let source = ts::take_shared_by_id<Entity>(scenario, src);
    let dest_e = ts::take_shared_by_id<Entity>(scenario, dest);
    let src_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&source.access_cap_id()));
    let dest_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&dest_e.access_cap_id()));
    let variant = ts::take_immutable_by_id<Variant>(scenario, record_id);
    let org = ts::take_shared_by_id<OU>(scenario, org_id);
    let clk = clock::create_for_testing(scenario.ctx());
    let freight = mint_sui(default_freight(), scenario.ctx());
    org_gate::create_single_haul_job_for_org(
        &mut cfg, freight, option::none(), &source, &src_cap, &dest_e, &dest_cap,
        &variant, type_a(), default_qty(), designated, min_window(), far_deadline(), 0, &org, &clk, scenario.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_shared(org);
    ts::return_immutable(variant);
    ts::return_to_sender(scenario, src_cap);
    ts::return_to_sender(scenario, dest_cap);
    ts::return_shared(source);
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    take_created_job(scenario, owner)
}

/// BondedHaul create with team gate in the same transaction as share.
public fun create_bonded_for_team(
    scenario: &mut ts::Scenario,
    owner: address,
    src: ID,
    dest: ID,
    org_id: ID,
    team_id: ID,
    vault_id: ID,
    designated: Option<address>,
): ID {
    let record_id = ensure_units_variant(scenario, type_a(), 1);
    ts::next_tx(scenario, owner);
    let mut cfg = take_cfg(scenario);
    let source = ts::take_shared_by_id<Entity>(scenario, src);
    let dest_e = ts::take_shared_by_id<Entity>(scenario, dest);
    let src_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&source.access_cap_id()));
    let dest_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&dest_e.access_cap_id()));
    let variant = ts::take_immutable_by_id<Variant>(scenario, record_id);
    let org = ts::take_shared_by_id<OU>(scenario, org_id);
    let team = ts::take_shared_by_id<OU>(scenario, team_id);
    let vault = ts::take_shared_by_id<CapabilityVault>(scenario, vault_id);
    let clk = clock::create_for_testing(scenario.ctx());
    let freight = mint_sui(default_freight(), scenario.ctx());
    let ancestry = org_gate::ancestry_extend(
        org_gate::ancestry_start(&team),
        &org,
        &vault,
        &team,
    );
    org_gate::create_single_haul_job_for_team(
        &mut cfg, freight, option::none(), &source, &src_cap, &dest_e, &dest_cap,
        &variant, type_a(), default_qty(), designated, min_window(), far_deadline(), 0,
        &org, &team, ancestry, &clk, scenario.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_shared(vault);
    ts::return_shared(team);
    ts::return_shared(org);
    ts::return_immutable(variant);
    ts::return_to_sender(scenario, src_cap);
    ts::return_to_sender(scenario, dest_cap);
    ts::return_shared(source);
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    take_created_job(scenario, owner)
}

/// BondedHaul create gated to a nested team (two live vault hops) before share.
public fun create_bonded_for_nested_team(
    scenario: &mut ts::Scenario,
    owner: address,
    src: ID,
    dest: ID,
    org_id: ID,
    team_id: ID,
    nested_id: ID,
    org_vault_id: ID,
    team_vault_id: ID,
    designated: Option<address>,
): ID {
    let record_id = ensure_units_variant(scenario, type_a(), 1);
    ts::next_tx(scenario, owner);
    let mut cfg = take_cfg(scenario);
    let source = ts::take_shared_by_id<Entity>(scenario, src);
    let dest_e = ts::take_shared_by_id<Entity>(scenario, dest);
    let src_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&source.access_cap_id()));
    let dest_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&dest_e.access_cap_id()));
    let variant = ts::take_immutable_by_id<Variant>(scenario, record_id);
    let org = ts::take_shared_by_id<OU>(scenario, org_id);
    let team = ts::take_shared_by_id<OU>(scenario, team_id);
    let nested = ts::take_shared_by_id<OU>(scenario, nested_id);
    let org_vault = ts::take_shared_by_id<CapabilityVault>(scenario, org_vault_id);
    let team_vault = ts::take_shared_by_id<CapabilityVault>(scenario, team_vault_id);
    let clk = clock::create_for_testing(scenario.ctx());
    let freight = mint_sui(default_freight(), scenario.ctx());
    let ancestry = org_gate::ancestry_extend(
        org_gate::ancestry_extend(
            org_gate::ancestry_start(&nested),
            &team,
            &team_vault,
            &nested,
        ),
        &org,
        &org_vault,
        &team,
    );
    org_gate::create_single_haul_job_for_team(
        &mut cfg, freight, option::none(), &source, &src_cap, &dest_e, &dest_cap,
        &variant, type_a(), default_qty(), designated, min_window(), far_deadline(), 0,
        &org, &nested, ancestry, &clk, scenario.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_shared(team_vault);
    ts::return_shared(org_vault);
    ts::return_shared(nested);
    ts::return_shared(team);
    ts::return_shared(org);
    ts::return_immutable(variant);
    ts::return_to_sender(scenario, src_cap);
    ts::return_to_sender(scenario, dest_cap);
    ts::return_shared(source);
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    take_created_job(scenario, owner)
}

/// Drawdown create with org gate in the same transaction as share.
public fun create_drawdown_for_org(
    scenario: &mut ts::Scenario,
    owner: address,
    src: ID,
    dest: ID,
    org_id: ID,
): ID {
    let record_id = ensure_units_variant(scenario, type_a(), 1);
    ts::next_tx(scenario, owner);
    let mut cfg = take_cfg(scenario);
    let source = ts::take_shared_by_id<Entity>(scenario, src);
    let dest_e = ts::take_shared_by_id<Entity>(scenario, dest);
    let src_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&source.access_cap_id()));
    let dest_cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&dest_e.access_cap_id()));
    let variant = ts::take_immutable_by_id<Variant>(scenario, record_id);
    let org = ts::take_shared_by_id<OU>(scenario, org_id);
    let clk = clock::create_for_testing(scenario.ctx());
    let freight = mint_sui(default_freight(), scenario.ctx());
    org_gate::create_job_for_org(
        &mut cfg, freight, option::none(), &source, &src_cap, &dest_e, &dest_cap,
        &variant, type_a(), default_qty(), true, far_deadline(), 0, 0, &org, &clk, scenario.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_shared(org);
    ts::return_immutable(variant);
    ts::return_to_sender(scenario, src_cap);
    ts::return_to_sender(scenario, dest_cap);
    ts::return_shared(source);
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    take_created_job(scenario, owner)
}

public fun approve_now(scenario: &mut ts::Scenario, job_id: ID, owner: address, src: ID, window_ms: u64) {
    ts::next_tx(scenario, owner);
    let mut job = ts::take_shared_by_id<Job>(scenario, job_id);
    let cfg = take_cfg(scenario);
    let source = ts::take_shared_by_id<Entity>(scenario, src);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&source.access_cap_id()));
    let clk = clock::create_for_testing(scenario.ctx());
    approval::approve_pickup(&mut job, &cfg, &source, &cap, window_ms, &clk, scenario.ctx());
    clk.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(source);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

/// Walk-up pickup of `qty` into `ship`. Posts Option B slice bond.
public fun walkup_pickup(
    scenario: &mut ts::Scenario,
    courier: address,
    job_id: ID,
    src: ID,
    ship: ID,
    qty: u64,
    bond_mist: u64,
) {
    ts::next_tx(scenario, courier);
    let mut job = ts::take_shared_by_id<Job>(scenario, job_id);
    let cfg = take_cfg(scenario);
    let mut exposure = take_exposure(scenario);
    let acl = take_acl(scenario);
    let mut src_e = ts::take_shared_by_id<Entity>(scenario, src);
    let mut ship_e = ts::take_shared_by_id<Entity>(scenario, ship);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&ship_e.access_cap_id()));
    let clk = clock::create_for_testing(scenario.ctx());
    let mut req = src_e.interact(pickup_rule::action_name_str(), scenario.ctx());
    let bond = mint_sui(bond_mist, scenario.ctx());
    let ticket = pickup::begin_pickup(
        &mut job, &cfg, &mut exposure, option::none(), &acl, &mut src_e, &mut req,
        qty, bond, pickup::intent_walkup(), &clk, scenario.ctx(),
    );
    let item = finish_withdraw(scenario, &mut src_e, req, job::type_id(&job), qty);
    let mut dep = ship_e.interact(string::utf8(b"deposit"), scenario.ctx());
    ship_e.verify_caller(&mut dep, &cap);
    pickup::confirm_pickup(&mut job, &cfg, &mut ship_e, &mut dep, item, ticket, &clk, scenario.ctx());
    finish_request(scenario, &mut ship_e, dep);
    clk.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(src_e);
    ts::return_shared(ship_e);
    ts::return_shared(acl);
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

/// Deliver `slice_id` from ship into dest via `pelusium.dropoff`.
public fun deliver_slice(
    scenario: &mut ts::Scenario,
    courier: address,
    job_id: ID,
    ship: ID,
    dest: ID,
    qty: u64,
    slice_id: u64,
) {
    ts::next_tx(scenario, courier);
    let mut job = ts::take_shared_by_id<Job>(scenario, job_id);
    let mut cfg = take_cfg(scenario);
    let mut exposure = take_exposure(scenario);
    let mut ship_e = ts::take_shared_by_id<Entity>(scenario, ship);
    let mut dest_e = ts::take_shared_by_id<Entity>(scenario, dest);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&ship_e.access_cap_id()));
    let clk = clock::create_for_testing(scenario.ctx());
    let mut out = ship_e.interact(string::utf8(b"withdraw"), scenario.ctx());
    ship_e.verify_caller(&mut out, &cap);
    let item = finish_withdraw(scenario, &mut ship_e, out, job::type_id(&job), qty);
    let mut req = dest_e.interact(receive_rule::action_name_str(), scenario.ctx());
    deliver::deliver(&mut job, &mut cfg, &mut exposure, &mut dest_e, &mut req, item, slice_id, &clk, scenario.ctx());
    finish_request(scenario, &mut dest_e, req);
    clk.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(ship_e);
    ts::return_shared(dest_e);
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

public fun deliver_slice0(
    scenario: &mut ts::Scenario,
    courier: address,
    job_id: ID,
    ship: ID,
    dest: ID,
    qty: u64,
) {
    deliver_slice(scenario, courier, job_id, ship, dest, qty, 0)
}

public fun treasury(): address { @0xdead4145b8fc576c30321757e4726c804b9584a3b61df9bc85895c74cbad65dd }

public fun take_admin_cap(scenario: &ts::Scenario): config::AdminCap {
    ts::take_from_address<config::AdminCap>(scenario, ADMIN)
}

public fun claim_remainder(
    scenario: &mut ts::Scenario,
    courier: address,
    job_id: ID,
    src: ID,
    ttl_ms: u64,
) {
    ts::next_tx(scenario, courier);
    let mut job = ts::take_shared_by_id<Job>(scenario, job_id);
    let cfg = take_cfg(scenario);
    let mut exposure = take_exposure(scenario);
    let acl = take_acl(scenario);
    let source = ts::take_shared_by_id<Entity>(scenario, src);
    let clk = clock::create_for_testing(scenario.ctx());
    let need = pelusium_jobs::qty::claim_bond(
        job::freight_funded(&job), job::bond_base(&job),
        job::available(&job), job::total(&job),
        job::terms_claim_bond_bps(job::terms(&job)),
        job::terms_claim_bond_floor(job::terms(&job)),
    );
    drawdown::claim_remainder(
        &mut job, &cfg, &mut exposure, option::none(), &acl, &source,
        mint_sui(need, scenario.ctx()), ttl_ms, &clk, scenario.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_shared(acl);
    ts::return_shared(source);
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

/// Fulfil a live exclusive claim (0-value coin; moves the claim bond).
public fun fulfil_claim(
    scenario: &mut ts::Scenario,
    courier: address,
    job_id: ID,
    src: ID,
    ship: ID,
    qty: u64,
) {
    ts::next_tx(scenario, courier);
    let mut job = ts::take_shared_by_id<Job>(scenario, job_id);
    let cfg = take_cfg(scenario);
    let mut exposure = take_exposure(scenario);
    let acl = take_acl(scenario);
    let mut src_e = ts::take_shared_by_id<Entity>(scenario, src);
    let mut ship_e = ts::take_shared_by_id<Entity>(scenario, ship);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&ship_e.access_cap_id()));
    let clk = clock::create_for_testing(scenario.ctx());
    let mut req = src_e.interact(pickup_rule::action_name_str(), scenario.ctx());
    let ticket = pickup::begin_pickup(
        &mut job, &cfg, &mut exposure, option::none(), &acl, &mut src_e, &mut req,
        qty, mint_sui(0, scenario.ctx()), pickup::intent_claim(), &clk, scenario.ctx(),
    );
    let item = finish_withdraw(scenario, &mut src_e, req, job::type_id(&job), qty);
    let mut dep = ship_e.interact(string::utf8(b"deposit"), scenario.ctx());
    ship_e.verify_caller(&mut dep, &cap);
    pickup::confirm_pickup(&mut job, &cfg, &mut ship_e, &mut dep, item, ticket, &clk, scenario.ctx());
    finish_request(scenario, &mut ship_e, dep);
    clk.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(src_e);
    ts::return_shared(ship_e);
    ts::return_shared(acl);
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

public fun expire_slice_id(
    scenario: &mut ts::Scenario,
    caller: address,
    job_id: ID,
    slice_id: u64,
) {
    ts::next_tx(scenario, caller);
    let mut job = ts::take_shared_by_id<Job>(scenario, job_id);
    let sla = job::slice_sla(job::slice_ref(&job, slice_id));
    let mut cfg = take_cfg(scenario);
    let mut clk = clock::create_for_testing(scenario.ctx());
    // Advance only past this slice SLA so later txs can still pick up remainder.
    set_clock_at_least(&mut clk, sla + 1);
    deliver::expire_slice(&mut job, &mut cfg, slice_id, &clk, scenario.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);
}

public fun expire_latest_slice(
    scenario: &mut ts::Scenario,
    caller: address,
    job_id: ID,
) {
    ts::next_tx(scenario, caller);
    let job = ts::take_shared_by_id<Job>(scenario, job_id);
    let mut id = job::next_slice_seq(&job);
    assert!(id > 0);
    id = id - 1;
    while (id > 0 && !job::has_slice(&job, id)) { id = id - 1 };
    ts::return_shared(job);
    expire_slice_id(scenario, caller, job_id, id);
}

public fun expire_slice0(
    scenario: &mut ts::Scenario,
    caller: address,
    job_id: ID,
    _now_ms: u64,
) {
    expire_latest_slice(scenario, caller, job_id)
}

public fun pause_pickup(scenario: &mut ts::Scenario, paused: bool, now_ms: u64) {
    ts::next_tx(scenario, ADMIN);
    let cap = take_admin_cap(scenario);
    let mut cfg = take_cfg(scenario);
    let mut clk = clock::create_for_testing(scenario.ctx());
    set_clock_at_least(&mut clk, now_ms);
    config::set_pause_pickup(&mut cfg, &cap, paused, &clk);
    clk.destroy_for_testing();
    ts::return_to_address(ADMIN, cap);
    ts::return_shared(cfg);
}

public fun pause_claim(scenario: &mut ts::Scenario, paused: bool, now_ms: u64) {
    ts::next_tx(scenario, ADMIN);
    let cap = take_admin_cap(scenario);
    let mut cfg = take_cfg(scenario);
    let mut clk = clock::create_for_testing(scenario.ctx());
    set_clock_at_least(&mut clk, now_ms);
    config::set_pause_claim(&mut cfg, &cap, paused, &clk);
    clk.destroy_for_testing();
    ts::return_to_address(ADMIN, cap);
    ts::return_shared(cfg);
}

public fun pause_deliver(scenario: &mut ts::Scenario, paused: bool, now_ms: u64) {
    ts::next_tx(scenario, ADMIN);
    let cap = take_admin_cap(scenario);
    let mut cfg = take_cfg(scenario);
    let mut clk = clock::create_for_testing(scenario.ctx());
    set_clock_at_least(&mut clk, now_ms);
    config::set_pause_deliver(&mut cfg, &cap, paused, &clk);
    clk.destroy_for_testing();
    ts::return_to_address(ADMIN, cap);
    ts::return_shared(cfg);
}

public fun set_cfg_fee_bps(scenario: &mut ts::Scenario, fee_bps: u64) {
    ts::next_tx(scenario, ADMIN);
    let cap = take_admin_cap(scenario);
    let mut cfg = take_cfg(scenario);
    config::set_fee_bps(&mut cfg, &cap, fee_bps);
    ts::return_to_address(ADMIN, cap);
    ts::return_shared(cfg);
}

public fun lock_dest_bid(
    scenario: &mut ts::Scenario,
    buyer: address,
    dest: ID,
    type_id: u64,
    qty: u64,
    freight_mist: u64,
    goods_mist: u64,
    single_haul: bool,
    strict_dual_fill: bool,
    designated: Option<address>,
) {
    lock_dest_bid_collateral(
        scenario, buyer, dest, type_id, qty, freight_mist, goods_mist, 0,
        single_haul, strict_dual_fill, designated,
    )
}

public fun lock_dest_bid_collateral(
    scenario: &mut ts::Scenario,
    buyer: address,
    dest: ID,
    type_id: u64,
    qty: u64,
    freight_mist: u64,
    goods_mist: u64,
    collateral_mist: u64,
    single_haul: bool,
    strict_dual_fill: bool,
    designated: Option<address>,
) {
    let record_id = ensure_units_variant(scenario, type_id, 1);
    ts::next_tx(scenario, buyer);
    let dest_e = ts::take_shared_by_id<Entity>(scenario, dest);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&dest_e.access_cap_id()));
    let cfg = take_cfg(scenario);
    let variant = ts::take_immutable_by_id<Variant>(scenario, record_id);
    let goods = if (goods_mist > 0) { option::some(mint_sui(goods_mist, scenario.ctx())) } else { option::none() };
    let clk = clock::create_for_testing(scenario.ctx());
    resting_bid::lock_bid(
        &cfg, &dest_e, &cap, &variant, type_id, qty,
        mint_sui(freight_mist, scenario.ctx()), goods,
        single_haul, strict_dual_fill, designated, 0, far_deadline(), 0, collateral_mist, &clk, scenario.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_immutable(variant);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
}

public fun fill_dest_bid(
    scenario: &mut ts::Scenario,
    seller: address,
    src: ID,
    dest: ID,
    type_id: u64,
    qty: u64,
): ID {
    let record_id = ensure_units_variant(scenario, type_id, 1);
    ts::next_tx(scenario, seller);
    let mut bid = ts::take_shared<resting_bid::RestingBid>(scenario);
    let mut cfg = take_cfg(scenario);
    let source = ts::take_shared_by_id<Entity>(scenario, src);
    let dest_e = ts::take_shared_by_id<Entity>(scenario, dest);
    let cap = ts::take_from_sender_by_id<AccessCap>(scenario, *option::borrow(&source.access_cap_id()));
    let variant = ts::take_immutable_by_id<Variant>(scenario, record_id);
    let clk = clock::create_for_testing(scenario.ctx());
    let job_id = resting_bid::fill_bid(
        &mut bid, &mut cfg, &source, &cap, &dest_e, &variant, qty, &clk, scenario.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_immutable(variant);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(source);
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::return_shared(bid);
    job_id
}

