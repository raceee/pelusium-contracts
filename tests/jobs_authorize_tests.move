#[test_only]
/// Owner authorize must install jobs `PickupRule` / `ReceiveRule` under
/// `pelusium.pickup` / `pelusium.dropoff`. Without that, `assert_ready` (and
/// therefore `begin_pickup` / `deliver`) abort. The TS builders
/// `buildEnableJobsPickupTx` / `buildEnableJobsReceiveTx` call the same
/// `pickup_action` / `receive_action` helpers used here.
module pelusium_jobs::jobs_authorize_tests;

use core::entity::Entity;
use pelusium_jobs::job::{Self, Job};
use pelusium_jobs::pickup_rule;
use pelusium_jobs::receive_rule;
use pelusium_jobs::world_fixtures as wf;
use sui::object::ID;
use sui::test_scenario as ts;

const OWNER: address = @0x1;
const FREIGHTER: address = @0x2;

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

/// Same PTB shape as `@pelusium/sdk` `buildEnableJobsPickupTx`:
/// `pickup_rule::pickup_action(component)` then `entity::enable_action` under
/// `pickup_rule::action_name()`.
fun authorize_pickup(s: &mut ts::Scenario, entity_id: ID, owner: address) {
    ts::next_tx(s, owner);
    let mut e = ts::take_shared_by_id<Entity>(s, entity_id);
    let cap = ts::take_from_sender_by_id<core::access_cap::AccessCap>(
        s,
        *option::borrow(&e.access_cap_id()),
    );
    let mut req = e.enable_action(
        pickup_rule::action_name_str(),
        pickup_rule::pickup_action(wf::module_id()),
        s.ctx(),
    );
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    ts::return_to_sender(s, cap);
    ts::return_shared(e);
}

fun authorize_dropoff(s: &mut ts::Scenario, entity_id: ID, owner: address) {
    ts::next_tx(s, owner);
    let mut e = ts::take_shared_by_id<Entity>(s, entity_id);
    let cap = ts::take_from_sender_by_id<core::access_cap::AccessCap>(
        s,
        *option::borrow(&e.access_cap_id()),
    );
    let mut req = e.enable_action(
        receive_rule::action_name_str(),
        receive_rule::receive_action(wf::module_id()),
        s.ctx(),
    );
    e.verify_owner(&mut req, &cap);
    e.complete_request(req);
    ts::return_to_sender(s, cap);
    ts::return_shared(e);
}

#[test, expected_failure]
fun begin_pickup_aborts_without_pelusium_pickup() {
    let (mut s, src, dest, ship) = boot();
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    wf::disable_owner_action(&mut s, src, OWNER, pickup_rule::action_name());
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), 0);
    ts::end(s);
}

#[test, expected_failure]
fun deliver_aborts_without_pelusium_dropoff() {
    let (mut s, src, dest, ship) = boot();
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), 0);
    wf::disable_owner_action(&mut s, dest, OWNER, receive_rule::action_name());
    wf::dock_at(&mut s, dest, ship);
    wf::deliver_slice0(&mut s, FREIGHTER, job_id, ship, dest, wf::default_qty());
    ts::end(s);
}

#[test]
fun authorize_jobs_actions_then_pickup_and_deliver() {
    let (mut s, src, dest, ship) = boot();
    wf::disable_owner_action(&mut s, src, OWNER, pickup_rule::action_name());
    wf::disable_owner_action(&mut s, dest, OWNER, receive_rule::action_name());
    ts::next_tx(&mut s, OWNER);
    let src_off = ts::take_shared_by_id<Entity>(&s, src);
    assert!(!pickup_rule::is_ready(&src_off));
    ts::return_shared(src_off);
    let dest_off = ts::take_shared_by_id<Entity>(&s, dest);
    assert!(!receive_rule::is_ready(&dest_off));
    ts::return_shared(dest_off);

    authorize_pickup(&mut s, src, OWNER);
    authorize_dropoff(&mut s, dest, OWNER);

    ts::next_tx(&mut s, OWNER);
    let src_on = ts::take_shared_by_id<Entity>(&s, src);
    pickup_rule::assert_ready(&src_on);
    ts::return_shared(src_on);
    let dest_on = ts::take_shared_by_id<Entity>(&s, dest);
    receive_rule::assert_ready(&dest_on);
    ts::return_shared(dest_on);

    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), 0);
    wf::dock_at(&mut s, dest, ship);
    wf::deliver_slice0(&mut s, FREIGHTER, job_id, ship, dest, wf::default_qty());
    ts::next_tx(&mut s, OWNER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(job::delivered(&job) == wf::default_qty());
    ts::return_shared(job);
    ts::end(s);
}

#[test]
fun authorize_shape_is_pickup_action_not_caller_requirement() {
    let (mut s, src, dest, _ship) = boot();
    wf::disable_owner_action(&mut s, src, OWNER, pickup_rule::action_name());
    authorize_pickup(&mut s, src, OWNER);
    ts::next_tx(&mut s, OWNER);
    let e = ts::take_shared_by_id<Entity>(&s, src);
    pickup_rule::assert_ready(&e);
    assert!(pickup_rule::shape_ok(e.owner_action(pickup_rule::action_name_str())));
    ts::return_shared(e);
    let _ = dest;
    ts::end(s);
}
