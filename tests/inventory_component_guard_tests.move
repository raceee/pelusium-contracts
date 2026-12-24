#[test_only]
/// Bond-theft gap: a job whose pickup/dropoff component is not an Inventory
/// cannot be delivered, so expiry forfeits the freighter's bond. Create must
/// reject that; dest_ready/source_ready must return false (not abort) after a
/// later swap so the freighter can report dropoff_blocked and settle.
module pelusium_jobs::inventory_component_guard_tests;

use core::admin_service;
use core::entity::Entity;
use core::test_helpers::take_acl;
use inventory::inventory;
use pelusium_jobs::deliver;
use pelusium_jobs::item_type;
use pelusium_jobs::job::{Self, Job};
use pelusium_jobs::pickup_rule;
use pelusium_jobs::proofs;
use pelusium_jobs::qty;
use pelusium_jobs::receive_rule;
use pelusium_jobs::resting_bid::{Self, RestingBid};
use pelusium_jobs::world_fixtures as wf;
use std::internal;
use sui::clock;
use sui::object::ID;
use sui::test_scenario as ts;

const OWNER: address = @0x1;
const FREIGHTER: address = @0x2;
/// `world_fixtures` CommandModule slot — a real component that is not Inventory.
const NOT_INVENTORY: u64 = 0x73;

public struct DummyStandIn has store {}

fun boot(): (ts::Scenario, ID, ID, ID) {
    let mut s = ts::begin(wf::admin());
    wf::setup_world(&mut s);
    let src = wf::build_hangar(&mut s, 1, OWNER);
    let dest = wf::build_dropoff(&mut s, 2, OWNER);
    let ship = wf::build_hangar(&mut s, 3, FREIGHTER);
    wf::bridge_in(&mut s, src, OWNER, wf::type_a(), wf::default_qty(), 1);
    wf::dock_at(&mut s, src, ship);
    (s, src, dest, ship)
}

fun retarget_dropoff(s: &mut ts::Scenario, dest: ID, component_id: u64) {
    wf::disable_owner_action(s, dest, OWNER, receive_rule::action_name());
    wf::add_owner_action(
        s,
        dest,
        OWNER,
        receive_rule::action_name(),
        vector[receive_rule::receive_requirement(component_id)],
    );
}

fun retarget_pickup(s: &mut ts::Scenario, src: ID, component_id: u64) {
    wf::disable_owner_action(s, src, OWNER, pickup_rule::action_name());
    wf::add_owner_action(
        s,
        src,
        OWNER,
        pickup_rule::action_name(),
        vector[pickup_rule::pickup_requirement(component_id)],
    );
}

fun swap_dest_inventory_for_dummy(s: &mut ts::Scenario, dest: ID) {
    ts::next_tx(s, wf::admin());
    let mut dest_e = ts::take_shared_by_id<Entity>(s, dest);
    let acl = take_acl(s);
    let clk = clock::create_for_testing(s.ctx());
    let mut req = inventory::uninstall(&mut dest_e, wf::module_id(), &clk, s.ctx());
    admin_service::verify_admin(&mut req, &acl, s.ctx());
    dest_e.complete_request(req);
    clk.destroy_for_testing();
    let mut req = dest_e.install(
        wf::module_id(),
        option::none(),
        DummyStandIn {},
        1,
        internal::permit<DummyStandIn>(),
        s.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, s.ctx());
    dest_e.complete_request(req);
    ts::return_shared(acl);
    ts::return_shared(dest_e);
}

#[test, expected_failure(abort_code = job::ENotInventory)]
fun create_job_dropoff_not_inventory_aborts() {
    let mut s = ts::begin(wf::admin());
    wf::setup_world(&mut s);
    let src = wf::build_hangar(&mut s, 1, OWNER);
    let dest = wf::build_dropoff(&mut s, 2, OWNER);
    wf::bridge_in(&mut s, src, OWNER, wf::type_a(), wf::default_qty(), 1);
    retarget_dropoff(&mut s, dest, NOT_INVENTORY);
    wf::create_drawdown_goods(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(),
    );
    ts::end(s);
}

#[test, expected_failure(abort_code = job::ENotInventory)]
fun create_job_pickup_not_inventory_aborts() {
    let mut s = ts::begin(wf::admin());
    wf::setup_world(&mut s);
    let src = wf::build_hangar(&mut s, 1, OWNER);
    let dest = wf::build_dropoff(&mut s, 2, OWNER);
    wf::bridge_in(&mut s, src, OWNER, wf::type_a(), wf::default_qty(), 1);
    retarget_pickup(&mut s, src, NOT_INVENTORY);
    wf::create_drawdown_goods(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(),
    );
    ts::end(s);
}

#[test]
fun dest_ready_false_for_non_inventory() {
    let mut s = ts::begin(wf::admin());
    wf::setup_world(&mut s);
    let dest = wf::build_dropoff(&mut s, 2, OWNER);
    retarget_dropoff(&mut s, dest, NOT_INVENTORY);
    ts::next_tx(&mut s, OWNER);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let cap_id = *option::borrow(&dest_e.access_cap_id());
    let clk = clock::create_for_testing(s.ctx());
    assert!(!proofs::dest_ready(
        &dest_e,
        dest_e.id(),
        cap_id,
        NOT_INVENTORY,
        1,
        wf::default_qty(),
        item_type::units_decimals(),
        &clk,
    ));
    clk.destroy_for_testing();
    ts::return_shared(dest_e);
    ts::end(s);
}

#[test]
fun source_ready_false_for_non_inventory() {
    let mut s = ts::begin(wf::admin());
    wf::setup_world(&mut s);
    let src = wf::build_hangar(&mut s, 1, OWNER);
    wf::bridge_in(&mut s, src, OWNER, wf::type_a(), wf::default_qty(), 1);
    retarget_pickup(&mut s, src, NOT_INVENTORY);
    ts::next_tx(&mut s, OWNER);
    let source = ts::take_shared_by_id<Entity>(&s, src);
    let cap_id = *option::borrow(&source.access_cap_id());
    let clk = clock::create_for_testing(s.ctx());
    assert!(!proofs::source_ready(
        &source,
        source.id(),
        cap_id,
        NOT_INVENTORY,
        proofs::packed_key_on(&source, wf::type_a()),
        wf::default_qty(),
        item_type::min_quantity(item_type::units_decimals()),
        &clk,
    ));
    clk.destroy_for_testing();
    ts::return_shared(source);
    ts::end(s);
}

/// After pickup, dest Inventory at the job's component id is replaced with a
/// non-Inventory. dest_ready must not abort, so the freighter can report
/// dropoff_blocked and settle_receive_blocked instead of forfeiting the bond.
#[test]
fun swap_dest_inventory_freighter_settles_blocked() {
    let (mut s, src, dest, ship) = boot();
    let job_id = wf::create_drawdown_goods(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(),
    );
    wf::approve_now(&mut s, job_id, OWNER, src, wf::min_window());
    let bond = qty::slice_bond(wf::default_goods(), wf::default_qty(), wf::default_qty());
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), bond);
    swap_dest_inventory_for_dummy(&mut s, dest);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let clk = clock::create_for_testing(s.ctx());
    let cfg = wf::take_cfg(&s);
    deliver::report_dropoff_blocked(&mut job, &cfg, &dest_e, 0, &clk, s.ctx());
    ts::return_shared(cfg);
    clk.destroy_for_testing();
    ts::return_shared(dest_e);
    ts::return_shared(job);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let mut cfg = wf::take_cfg(&s);
    let mut exposure = wf::take_exposure(&s);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let mut clk = clock::create_for_testing(s.ctx());
    wf::set_clock_at_least(&mut clk, wf::far_deadline());
    deliver::settle_receive_blocked(
        &mut job, &mut cfg, &mut exposure, &dest_e, 0, &clk, s.ctx(),
    );
    assert!(job::delivered(&job) == wf::default_qty());
    assert!(job::goods_paid(&job) > 0);
    assert!(job::in_custody(&job) == 0);
    assert!(job::bond_held(&job) == 0);
    clk.destroy_for_testing();
    ts::return_shared(dest_e);
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
    ts::end(s);
}

#[test, expected_failure(abort_code = resting_bid::ENotInventory)]
fun lock_bid_dropoff_not_inventory_aborts() {
    let mut s = ts::begin(wf::admin());
    wf::setup_world(&mut s);
    let dest = wf::build_dropoff(&mut s, 2, OWNER);
    retarget_dropoff(&mut s, dest, NOT_INVENTORY);
    wf::lock_dest_bid(
        &mut s, OWNER, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(), false, false, option::none(),
    );
    ts::end(s);
}

#[test]
fun lock_bid_inventory_dest_succeeds() {
    let mut s = ts::begin(wf::admin());
    wf::setup_world(&mut s);
    let dest = wf::build_dropoff(&mut s, 2, OWNER);
    wf::lock_dest_bid(
        &mut s, OWNER, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(), false, false, option::none(),
    );
    ts::next_tx(&mut s, OWNER);
    let bid = ts::take_shared<RestingBid>(&s);
    assert!(!resting_bid::filled(&bid));
    assert!(resting_bid::dest_ssu(&bid) == dest);
    assert!(resting_bid::dest_component(&bid) == wf::module_id());
    ts::return_shared(bid);
    ts::end(s);
}
