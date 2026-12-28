#[test_only]
/// `job::seal_approve` policy: poster always; live assigned/claim/slice
/// freighter after Accept; identity is this Job's object id so ciphertext
/// cannot be reused on another job. Designated-but-unaccepted, cancelled,
/// reclaimed, and stranger wallets abort.
module pelusium_jobs::seal_approve_tests;

use core::admin_service::AdminACL;
use core::entity::Entity;
use pelusium_jobs::bonded;
use pelusium_jobs::job::{Self, Job};
use pelusium_jobs::qty;
use pelusium_jobs::world_fixtures as wf;
use sui::object::ID;
use sui::test_scenario as ts;

const OWNER: address = @0x1;
const FREIGHTER: address = @0x2;
const OTHER: address = @0x3;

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

fun post_bonded(s: &mut ts::Scenario, src: ID, dest: ID, designated: Option<address>): ID {
    wf::create_bonded(
        s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), 0, 0, designated, wf::min_window(),
    )
}

fun accept_bonded(s: &mut ts::Scenario, job_id: ID, src: ID, dest: ID, who: address) {
    ts::next_tx(s, who);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let cfg = wf::take_cfg(s);
    let mut exposure = wf::take_exposure(s);
    let acl = ts::take_shared<AdminACL>(s);
    let source = ts::take_shared_by_id<Entity>(s, src);
    let dest_e = ts::take_shared_by_id<Entity>(s, dest);
    let clk = sui::clock::create_for_testing(s.ctx());
    let need = job::terms_required_bond(job::terms(&job));
    bonded::accept(
        &mut job, &cfg, &mut exposure, option::none(), &acl, &source, &dest_e,
        wf::mint_sui(need, s.ctx()), &clk, s.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_shared(acl);
    ts::return_shared(source);
    ts::return_shared(dest_e);
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

fun identity_of(s: &mut ts::Scenario, job_id: ID): vector<u8> {
    ts::next_tx(s, OWNER);
    let job = ts::take_shared_by_id<Job>(s, job_id);
    let id = job::seal_identity(&job);
    ts::return_shared(job);
    id
}

fun approve_as(s: &mut ts::Scenario, who: address, job_id: ID, id: vector<u8>) {
    ts::next_tx(s, who);
    let job = ts::take_shared_by_id<Job>(s, job_id);
    job::seal_approve(id, &job, s.ctx());
    ts::return_shared(job);
}

fun cancel_open(s: &mut ts::Scenario, job_id: ID) {
    ts::next_tx(s, OWNER);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let mut cfg = wf::take_cfg(s);
    let clk = sui::clock::create_for_testing(s.ctx());
    job::cancel_job(&mut job, &mut cfg, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);
}

fun reclaim_unpicked(s: &mut ts::Scenario, job_id: ID) {
    ts::next_tx(s, OWNER);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let mut cfg = wf::take_cfg(s);
    let mut exposure = wf::take_exposure(s);
    let mut clk = sui::clock::create_for_testing(s.ctx());
    let reclaim_at = pelusium_jobs::approval::unpicked_reclaim_deadline_ms(&job, &clk);
    wf::set_clock_at_least(&mut clk, reclaim_at + 1);
    bonded::reclaim_unpicked(&mut job, &mut cfg, &mut exposure, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

#[test]
fun poster_may_approve_open_job() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = post_bonded(&mut s, src, dest, option::some(FREIGHTER));
    let id = identity_of(&mut s, job_id);
    approve_as(&mut s, OWNER, job_id, id);
    ts::end(s);
}

#[test, expected_failure(abort_code = job::ENotSealApprover)]
fun designated_freighter_cannot_approve_before_accept() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = post_bonded(&mut s, src, dest, option::some(FREIGHTER));
    let id = identity_of(&mut s, job_id);
    approve_as(&mut s, FREIGHTER, job_id, id);
    ts::end(s);
}

#[test, expected_failure(abort_code = job::ENotSealApprover)]
fun stranger_cannot_approve_open_job() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = post_bonded(&mut s, src, dest, option::none());
    let id = identity_of(&mut s, job_id);
    approve_as(&mut s, OTHER, job_id, id);
    ts::end(s);
}

#[test]
fun assigned_freighter_may_approve_after_accept() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = post_bonded(&mut s, src, dest, option::some(FREIGHTER));
    accept_bonded(&mut s, job_id, src, dest, FREIGHTER);
    let id = identity_of(&mut s, job_id);
    approve_as(&mut s, FREIGHTER, job_id, id);
    ts::end(s);
}

#[test]
fun poster_may_approve_after_accept() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = post_bonded(&mut s, src, dest, option::some(FREIGHTER));
    accept_bonded(&mut s, job_id, src, dest, FREIGHTER);
    let id = identity_of(&mut s, job_id);
    approve_as(&mut s, OWNER, job_id, id);
    ts::end(s);
}

#[test, expected_failure(abort_code = job::ENotSealApprover)]
fun stranger_cannot_approve_after_accept() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = post_bonded(&mut s, src, dest, option::some(FREIGHTER));
    accept_bonded(&mut s, job_id, src, dest, FREIGHTER);
    let id = identity_of(&mut s, job_id);
    approve_as(&mut s, OTHER, job_id, id);
    ts::end(s);
}

#[test, expected_failure(abort_code = job::ESealIdentityMismatch)]
fun wrong_identity_aborts_even_for_poster() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = post_bonded(&mut s, src, dest, option::none());
    ts::next_tx(&mut s, OWNER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    job::seal_approve(vector[1, 2, 3], &job, s.ctx());
    ts::return_shared(job);
    ts::end(s);
}

#[test, expected_failure(abort_code = job::ESealIdentityMismatch)]
fun other_job_identity_cannot_approve_this_job() {
    let (mut s, src, dest, _ship) = boot();
    let job_a = post_bonded(&mut s, src, dest, option::none());
    let job_b = post_bonded(&mut s, src, dest, option::none());
    let id_b = identity_of(&mut s, job_b);
    approve_as(&mut s, OWNER, job_a, id_b);
    ts::end(s);
}

#[test]
fun poster_may_approve_after_cancel() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = post_bonded(&mut s, src, dest, option::some(FREIGHTER));
    let id = identity_of(&mut s, job_id);
    cancel_open(&mut s, job_id);
    approve_as(&mut s, OWNER, job_id, id);
    ts::end(s);
}

#[test, expected_failure(abort_code = job::ENotSealApprover)]
fun designated_cannot_approve_after_cancel() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = post_bonded(&mut s, src, dest, option::some(FREIGHTER));
    let id = identity_of(&mut s, job_id);
    cancel_open(&mut s, job_id);
    approve_as(&mut s, FREIGHTER, job_id, id);
    ts::end(s);
}

#[test, expected_failure(abort_code = job::ENotSealApprover)]
fun old_freighter_cannot_approve_after_reclaim() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = post_bonded(&mut s, src, dest, option::none());
    accept_bonded(&mut s, job_id, src, dest, FREIGHTER);
    let id = identity_of(&mut s, job_id);
    reclaim_unpicked(&mut s, job_id);
    approve_as(&mut s, FREIGHTER, job_id, id);
    ts::end(s);
}

#[test]
fun poster_may_approve_after_reclaim() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = post_bonded(&mut s, src, dest, option::none());
    accept_bonded(&mut s, job_id, src, dest, FREIGHTER);
    let id = identity_of(&mut s, job_id);
    reclaim_unpicked(&mut s, job_id);
    approve_as(&mut s, OWNER, job_id, id);
    ts::end(s);
}

#[test, expected_failure(abort_code = job::ENotSealApprover)]
fun walkup_freighter_cannot_approve_before_pickup() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    let id = identity_of(&mut s, job_id);
    approve_as(&mut s, FREIGHTER, job_id, id);
    ts::end(s);
}

#[test]
fun walkup_freighter_may_approve_after_pickup() {
    let (mut s, src, dest, ship) = boot();
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    wf::approve_now(&mut s, job_id, OWNER, src, wf::min_window());
    let bond = qty::slice_bond(0, wf::default_qty(), wf::default_qty());
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), bond);
    let id = identity_of(&mut s, job_id);
    approve_as(&mut s, FREIGHTER, job_id, id);
    ts::end(s);
}
