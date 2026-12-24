#[test_only]
/// Live Stillness DESs ship CCP's default admin action `bridge_out_<component_id>`
/// whose static requirements are only `[inventory::BridgeOut(component_id)]`
/// (no static `Owner` or `Admin`). `inventory::chain_item_to_game_inventory`,
/// the only `BridgeOut` consumer, already dynamically enforces
/// `admin_service::sponsor_requirement()` (AdminACL gas sponsor) plus
/// `access::requirement<GameCargoOut>()`, so a non-admin freighter cannot
/// execute `bridge_out_*` on their own. `dropoff_guard` must not treat
/// `BridgeOut` as an ungated withdraw.
module pelusium_jobs::dropoff_guard_tests;

use core::access_cap;
use core::admin_service;
use core::entity::Entity;
use core::test_helpers::take_acl;
use pelusium_jobs::dropoff_guard;
use pelusium_jobs::job::{Self, Job};
use pelusium_jobs::world_fixtures as wf;
use sui::object::ID;
use sui::test_scenario as ts;

const OWNER: address = @0x1;
const FREIGHTER: address = @0x2;

/// CCP default admin action name is `bridge_out_<component_id>`. Fixture
/// inventory is `MODULE_ID = 0x51` (81).
const BRIDGE_OUT_ADMIN_ACTION: vector<u8> = b"bridge_out_81";

fun boot(): (ts::Scenario, ID, ID) {
    let mut s = ts::begin(wf::admin());
    wf::setup_world(&mut s);
    let src = wf::build_hangar(&mut s, 1, OWNER);
    let dest = wf::build_dropoff(&mut s, 2, OWNER);
    wf::bridge_in(&mut s, src, OWNER, wf::type_a(), wf::default_qty(), 1);
    (s, src, dest)
}

fun add_stillness_bridge_out(s: &mut ts::Scenario, dest: ID) {
    wf::add_admin_action(s, dest, BRIDGE_OUT_ADMIN_ACTION, vector[wf::bridge_out_req()]);
}

#[test]
fun action_gated_classifies_withdrawal_vs_bridge_out() {
    let w = wf::withdraw_req();
    let b = wf::bridge_out_req();
    assert!(dropoff_guard::action_gated(&core::action::new(vector[access_cap::owner_requirement(), w])));
    assert!(dropoff_guard::action_gated(&core::action::new(vector[admin_service::admin_requirement(), wf::withdraw_req()])));
    assert!(!dropoff_guard::action_gated(&core::action::new(vector[wf::withdraw_req()])));
    assert!(!dropoff_guard::action_gated(&core::action::new(vector[access_cap::caller_requirement(), wf::withdraw_req()])));
    assert!(!dropoff_guard::action_gated(&core::action::new(vector[admin_service::sponsor_requirement(), wf::withdraw_req()])));
    // BridgeOut is dynamically sponsor-gated in world-core::inventory
    // (`chain_item_to_game_inventory`); static Owner/Admin is not required.
    assert!(dropoff_guard::action_gated(&core::action::new(vector[b])));
    assert!(dropoff_guard::action_gated(&core::action::new(vector[access_cap::caller_requirement()])));
    assert!(dropoff_guard::action_gated(&core::action::new(vector[])));
}

#[test]
fun stillness_des_bridge_out_admin_action_allows_job_create() {
    let (mut s, src, dest) = boot();
    add_stillness_bridge_out(&mut s, dest);
    ts::next_tx(&mut s, OWNER);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    assert!(dropoff_guard::withdraw_gated(&dest_e));
    ts::return_shared(dest_e);
    let job_id = wf::create_drawdown_goods(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(),
    );
    ts::next_tx(&mut s, OWNER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    ts::return_shared(job);
    ts::end(s);
}

#[test, expected_failure(abort_code = job::ENotReady)]
fun ungated_owner_withdrawal_aborts_job_create() {
    let (mut s, src, dest) = boot();
    wf::add_owner_action(&mut s, dest, OWNER, b"yeet", vector[wf::withdraw_req()]);
    ts::next_tx(&mut s, OWNER);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    assert!(!dropoff_guard::withdraw_gated(&dest_e));
    ts::return_shared(dest_e);
    wf::create_drawdown_goods(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(),
    );
    abort 0
}

#[test, expected_failure(abort_code = job::ENotReady)]
fun ungated_admin_withdrawal_aborts_job_create() {
    let (mut s, src, dest) = boot();
    wf::add_admin_action(&mut s, dest, b"yeet", vector[wf::withdraw_req()]);
    ts::next_tx(&mut s, OWNER);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    assert!(!dropoff_guard::withdraw_gated(&dest_e));
    ts::return_shared(dest_e);
    wf::create_drawdown_goods(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(),
    );
    abort 0
}

#[test, expected_failure(abort_code = dropoff_guard::EDropoffWithdrawOpen)]
fun ungated_withdrawal_assert_safe_aborts() {
    let (mut s, src, dest) = boot();
    let job_id = wf::create_drawdown_goods(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(),
    );
    wf::add_owner_action(&mut s, dest, OWNER, b"yeet", vector[wf::withdraw_req()]);
    ts::next_tx(&mut s, FREIGHTER);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    let acl = take_acl(&s);
    let proven = option::some(job::proofs_dest_cap_id(&job));
    dropoff_guard::assert_safe(&dest_e, dest, &proven, &acl, FREIGHTER);
    abort 0
}
