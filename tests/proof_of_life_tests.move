#[test_only]
/// Permissionless proof-of-life challenge for a deleted source/dest Entity.
/// Written before the Move implementation (planning tests).
module pelusium_jobs::proof_of_life_tests;

use core::admin_service::AdminACL;
use core::entity::Entity;
use pelusium_jobs::bonded;
use pelusium_jobs::config;
use pelusium_jobs::deliver;
use pelusium_jobs::drawdown;
use pelusium_jobs::events::{SliceSettled, SourceMissingChallenged, DestMissingChallenged};
use pelusium_jobs::job::{Self, Job};
use pelusium_jobs::qty;
use pelusium_jobs::receive_rule;
use pelusium_jobs::world_fixtures as wf;
use sui::clock::Clock;
use sui::coin::Coin;
use sui::event;
use sui::object::ID;
use sui::sui::SUI;
use sui::test_scenario as ts;

const OWNER: address = @0x1;
const FREIGHTER: address = @0x2;
const BUYER: address = @0x1;
const SELLER: address = @0x3;
const ANYONE: address = @0x4;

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

fun goods_ready(s: &mut ts::Scenario, src: ID, dest: ID): ID {
    let id = wf::create_drawdown_goods(
        s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(),
    );
    wf::approve_now(s, id, OWNER, src, wf::min_window() * 4);
    id
}

fun bid_boot(): (ts::Scenario, ID, ID) {
    let mut s = ts::begin(wf::admin());
    wf::setup_world(&mut s);
    let src = wf::build_hangar(&mut s, 1, SELLER);
    let dest = wf::build_dropoff(&mut s, 2, BUYER);
    wf::bridge_in(&mut s, src, SELLER, wf::type_a(), wf::default_qty(), 1);
    (s, src, dest)
}

fun accept_bonded(s: &mut ts::Scenario, job_id: ID, src: ID, dest: ID) {
    ts::next_tx(s, FREIGHTER);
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

fun challenge_drawdown(s: &mut ts::Scenario, who: address, job_id: ID) {
    ts::next_tx(s, who);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let cfg = wf::take_cfg(s);
    let clk = sui::clock::create_for_testing(s.ctx());
    drawdown::challenge_source_missing(&mut job, &cfg, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);
}

fun refute_drawdown(s: &mut ts::Scenario, who: address, job_id: ID, src: ID) {
    ts::next_tx(s, who);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let cfg = wf::take_cfg(s);
    let source = ts::take_shared_by_id<Entity>(s, src);
    let clk = sui::clock::create_for_testing(s.ctx());
    drawdown::refute_source_missing(&mut job, &cfg, &source, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(source);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

fun mature_ms(opened_at: u64, fix_window: u64, other: u64): u64 {
    let a = opened_at + fix_window;
    if (a > other) { a } else { other }
}

fun take_sui(s: &mut ts::Scenario, who: address): u64 {
    ts::next_tx(s, who);
    let ids = ts::ids_for_address<Coin<SUI>>(who);
    let mut total = 0;
    let mut i = 0;
    while (i < ids.length()) {
        let c = ts::take_from_address_by_id<Coin<SUI>>(s, who, ids[i]);
        total = total + sui::coin::value(&c);
        ts::return_to_address(who, c);
        i = i + 1;
    };
    total
}

fun clk_at(s: &mut ts::Scenario, t: u64): Clock {
    let mut clk = sui::clock::create_for_testing(s.ctx());
    wf::set_clock_at_least(&mut clk, t);
    clk
}

// --- 1. drawdown: unrefuted past fix_window → expire_claim / abandon_claim ---

#[test]
fun pol_drawdown_unrefuted_expire_claim_returns_bond() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = goods_ready(&mut s, src, dest);
    wf::claim_remainder(&mut s, FREIGHTER, job_id, src, 0);
    challenge_drawdown(&mut s, FREIGHTER, job_id);
    assert!(event::events_by_type<SourceMissingChallenged>().length() > 0);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut exposure = wf::take_exposure(&s);
    let opened = job::source_missing_opened_at(&job);
    let fix = job::terms_fix_window(job::terms(&job));
    let deadline = job::claim_deadline(option::borrow(job::claim_ref(&job)));
    let mut clk = clk_at(&mut s, mature_ms(opened, fix, deadline + 1));
    drawdown::expire_claim(&mut job, &cfg, &mut exposure, &clk, s.ctx());
    assert!(!job::has_claim(&job));
    assert!(!job::has_source_missing(&job));
    assert!(job::cooldown_until(&job, FREIGHTER) == 0);
    assert!(job::bond_held(&job) == 0);
    assert!(job::trust_outstanding(&job) == 0);
    clk.destroy_for_testing();
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
    assert!(take_sui(&mut s, FREIGHTER) > 0);
    ts::end(s);
}

#[test]
fun pol_drawdown_unrefuted_abandon_claim_returns_bond() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = goods_ready(&mut s, src, dest);
    wf::claim_remainder(&mut s, FREIGHTER, job_id, src, 0);
    challenge_drawdown(&mut s, FREIGHTER, job_id);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut exposure = wf::take_exposure(&s);
    let opened = job::source_missing_opened_at(&job);
    let fix = job::terms_fix_window(job::terms(&job));
    let deadline = job::claim_deadline(option::borrow(job::claim_ref(&job)));
    let mut clk = clk_at(&mut s, mature_ms(opened, fix, deadline + 1));
    drawdown::abandon_claim(&mut job, &cfg, &mut exposure, &clk, s.ctx());
    assert!(!job::has_claim(&job));
    assert!(!job::has_source_missing(&job));
    assert!(job::cooldown_until(&job, FREIGHTER) == 0);
    assert!(job::bond_held(&job) == 0);
    clk.destroy_for_testing();
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
    assert!(take_sui(&mut s, FREIGHTER) > 0);
    ts::end(s);
}

#[test, expected_failure(abort_code = drawdown::EChallengeOpen)]
fun pol_drawdown_expire_claim_paused_during_fix_window() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = goods_ready(&mut s, src, dest);
    wf::claim_remainder(&mut s, FREIGHTER, job_id, src, 0);
    challenge_drawdown(&mut s, FREIGHTER, job_id);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut exposure = wf::take_exposure(&s);
    let deadline = job::claim_deadline(option::borrow(job::claim_ref(&job)));
    let opened = job::source_missing_opened_at(&job);
    let fix = job::terms_fix_window(job::terms(&job));
    assert!(deadline + 1 < opened + fix);
    let mut clk = clk_at(&mut s, deadline + 1);
    drawdown::expire_claim(&mut job, &cfg, &mut exposure, &clk, s.ctx());
    abort 0
}

// --- 2. drawdown: false challenge → refute ready → no re-open, no extension, forfeit ---

#[test]
fun pol_drawdown_false_challenge_refute_ready_forfeit() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = goods_ready(&mut s, src, dest);
    wf::claim_remainder(&mut s, FREIGHTER, job_id, src, 0);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let deadline_before = job::claim_deadline(option::borrow(job::claim_ref(&job)));
    let cfg = wf::take_cfg(&s);
    let clk = sui::clock::create_for_testing(s.ctx());
    drawdown::challenge_source_missing(&mut job, &cfg, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    refute_drawdown(&mut s, ANYONE, job_id, src);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(job::has_source_missing(&job));
    assert!(job::source_missing_refuted(&job));
    assert!(job::claim_deadline(option::borrow(job::claim_ref(&job))) == deadline_before);
    let cfg = wf::take_cfg(&s);
    let mut exposure = wf::take_exposure(&s);
    let deadline = job::claim_deadline(option::borrow(job::claim_ref(&job)));
    let mut clk = clk_at(&mut s, deadline + 1);
    drawdown::expire_claim(&mut job, &cfg, &mut exposure, &clk, s.ctx());
    assert!(!job::has_claim(&job));
    assert!(!job::has_source_missing(&job));
    assert!(job::cooldown_until(&job, FREIGHTER) > 0);
    clk.destroy_for_testing();
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
    assert!(take_sui(&mut s, wf::treasury()) > 0);
    ts::end(s);
}

#[test, expected_failure(abort_code = drawdown::EAlreadyChallenged)]
fun pol_drawdown_rechallenge_after_refute_aborts() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = goods_ready(&mut s, src, dest);
    wf::claim_remainder(&mut s, FREIGHTER, job_id, src, 0);
    challenge_drawdown(&mut s, FREIGHTER, job_id);
    refute_drawdown(&mut s, ANYONE, job_id, src);
    challenge_drawdown(&mut s, FREIGHTER, job_id);
    abort 0
}

// --- 3. drawdown: refute unready → blocked_at → bond returned ---

#[test]
fun pol_drawdown_refute_unready_converts_to_blocked() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = goods_ready(&mut s, src, dest);
    wf::claim_remainder(&mut s, FREIGHTER, job_id, src, 0);
    challenge_drawdown(&mut s, FREIGHTER, job_id);
    wf::block_cargo_out_for(&mut s, src, OWNER, pelusium_jobs::pickup_rule::action_name());
    refute_drawdown(&mut s, ANYONE, job_id, src);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(job::has_source_missing(&job));
    assert!(job::source_missing_refuted(&job));
    assert!(job::claim_blocked_at(option::borrow(job::claim_ref(&job))) > 0);
    let cfg = wf::take_cfg(&s);
    let mut exposure = wf::take_exposure(&s);
    let deadline = job::claim_deadline(option::borrow(job::claim_ref(&job)));
    let mut clk = clk_at(&mut s, deadline + 1);
    drawdown::expire_claim(&mut job, &cfg, &mut exposure, &clk, s.ctx());
    assert!(!job::has_claim(&job));
    assert!(job::cooldown_until(&job, FREIGHTER) == 0);
    clk.destroy_for_testing();
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
    assert!(take_sui(&mut s, FREIGHTER) > 0);
    ts::end(s);
}

// --- 4. bonded: unrefuted reclaim returns bond (resting-bid); refuted path forfeits ---

#[test]
fun pol_bonded_unrefuted_reclaim_returns_bond() {
    let (mut s, src, dest) = bid_boot();
    wf::lock_dest_bid(
        &mut s, BUYER, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(), true, false, option::none(),
    );
    let job_id = wf::fill_dest_bid(&mut s, SELLER, src, dest, wf::type_a(), wf::default_qty());
    accept_bonded(&mut s, job_id, src, dest);
    wf::approve_now(&mut s, job_id, SELLER, src, wf::min_window());

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let clk = sui::clock::create_for_testing(s.ctx());
    bonded::challenge_source_missing(&mut job, &cfg, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let mut cfg = wf::take_cfg(&s);
    let mut exposure = wf::take_exposure(&s);
    let opened = job::source_missing_opened_at(&job);
    let fix = job::terms_fix_window(job::terms(&job));
    let mut clk = sui::clock::create_for_testing(s.ctx());
    let reclaim_at = pelusium_jobs::approval::unpicked_reclaim_deadline_ms(&job, &clk);
    wf::set_clock_at_least(&mut clk, mature_ms(opened, fix, reclaim_at + 1));
    bonded::reclaim_unpicked(&mut job, &mut cfg, &mut exposure, &clk, s.ctx());
    assert!(!job::has_assignment(&job));
    assert!(!job::has_source_missing(&job));
    assert!(job::bond_held(&job) == 0);
    clk.destroy_for_testing();
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
    assert!(take_sui(&mut s, FREIGHTER) > 0);
    ts::end(s);
}

#[test]
fun pol_bonded_false_challenge_refute_then_reclaim_forfeits() {
    let (mut s, src, dest) = bid_boot();
    wf::lock_dest_bid(
        &mut s, BUYER, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(), true, false, option::none(),
    );
    let job_id = wf::fill_dest_bid(&mut s, SELLER, src, dest, wf::type_a(), wf::default_qty());
    accept_bonded(&mut s, job_id, src, dest);
    wf::approve_now(&mut s, job_id, SELLER, src, wf::min_window());

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let clk = sui::clock::create_for_testing(s.ctx());
    bonded::challenge_source_missing(&mut job, &cfg, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let source = ts::take_shared_by_id<Entity>(&s, src);
    let clk = sui::clock::create_for_testing(s.ctx());
    bonded::refute_source_missing(&mut job, &cfg, &source, &clk, s.ctx());
    assert!(job::source_missing_refuted(&job));
    clk.destroy_for_testing();
    ts::return_shared(source);
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let mut cfg = wf::take_cfg(&s);
    let mut exposure = wf::take_exposure(&s);
    let mut clk = sui::clock::create_for_testing(s.ctx());
    let reclaim_at = pelusium_jobs::approval::unpicked_reclaim_deadline_ms(&job, &clk);
    wf::set_clock_at_least(&mut clk, reclaim_at + 1);
    bonded::reclaim_unpicked(&mut job, &mut cfg, &mut exposure, &clk, s.ctx());
    assert!(!job::has_source_missing(&job));
    clk.destroy_for_testing();
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
    assert!(take_sui(&mut s, wf::treasury()) > 0);
    ts::end(s);
}

// --- 5. deliver: challenge blocks expire_slice; unrefuted settle_dest_missing ---

#[test, expected_failure(abort_code = deliver::EChallengeOpen)]
fun pol_deliver_expire_slice_aborts_while_unrefuted() {
    let (mut s, src, dest, ship) = boot();
    let job_id = goods_ready(&mut s, src, dest);
    let bond = qty::slice_bond(wf::default_goods(), wf::default_qty(), wf::default_qty());
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), bond);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let clk = sui::clock::create_for_testing(s.ctx());
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let sla = job::slice_sla(job::slice_ref(&job, 0));
    let mut cfg = wf::take_cfg(&s);
    let mut clk = clk_at(&mut s, sla + 1);
    deliver::expire_slice(&mut job, &mut cfg, 0, &clk, s.ctx());
    abort 0
}

#[test]
fun pol_deliver_unrefuted_settle_dest_missing() {
    let (mut s, src, dest, ship) = boot();
    let job_id = goods_ready(&mut s, src, dest);
    let bond = qty::slice_bond(wf::default_goods(), wf::default_qty(), wf::default_qty());
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), bond);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let clk = sui::clock::create_for_testing(s.ctx());
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    assert!(event::events_by_type<DestMissingChallenged>().length() > 0);
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let mut cfg = wf::take_cfg(&s);
    let mut exposure = wf::take_exposure(&s);
    let opened = job::dest_missing_opened_at(&job, 0);
    let fix = job::terms_fix_window(job::terms(&job));
    let mut clk = clk_at(&mut s, opened + fix);
    deliver::settle_dest_missing(&mut job, &mut cfg, &mut exposure, 0, &clk, s.ctx());
    assert!(job::delivered(&job) == wf::default_qty());
    assert!(job::goods_paid(&job) > 0);
    assert!(job::bond_held(&job) == 0);
    assert!(job::in_custody(&job) == 0);
    assert!(job::trust_outstanding(&job) == 0);
    assert!(!job::has_dest_missing(&job, 0));
    assert!(!job::has_slice(&job, 0));
    let settled = event::events_by_type<SliceSettled>();
    assert!(settled.length() > 0);
    assert!(pelusium_jobs::events::slice_settled_receive_blocked(&settled[settled.length() - 1]));
    clk.destroy_for_testing();
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
    assert!(take_sui(&mut s, FREIGHTER) > 0);
    ts::end(s);
}

// --- 6. deliver: false challenge → refute ready → no extension, expire_slice after SLA ---

#[test]
fun pol_deliver_false_challenge_refute_expire_slice() {
    let (mut s, src, dest, ship) = boot();
    let job_id = goods_ready(&mut s, src, dest);
    let bond = qty::slice_bond(wf::default_goods(), wf::default_qty(), wf::default_qty());
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), bond);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let sla_before = job::slice_sla(job::slice_ref(&job, 0));
    let cfg = wf::take_cfg(&s);
    let clk = sui::clock::create_for_testing(s.ctx());
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let clk = sui::clock::create_for_testing(s.ctx());
    deliver::refute_dest_missing(&mut job, &cfg, &dest_e, 0, &clk, s.ctx());
    assert!(job::dest_missing_refuted(&job, 0));
    assert!(job::slice_sla(job::slice_ref(&job, 0)) == sla_before);
    clk.destroy_for_testing();
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let sla = job::slice_sla(job::slice_ref(&job, 0));
    let mut cfg = wf::take_cfg(&s);
    let mut clk = clk_at(&mut s, sla + 1);
    deliver::expire_slice(&mut job, &mut cfg, 0, &clk, s.ctx());
    assert!(!job::has_slice(&job, 0));
    assert!(!job::has_dest_missing(&job, 0));
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);
    ts::end(s);
}

#[test, expected_failure(abort_code = deliver::EAlreadyChallenged)]
fun pol_deliver_rechallenge_after_refute_aborts() {
    let (mut s, src, dest, ship) = boot();
    let job_id = goods_ready(&mut s, src, dest);
    let bond = qty::slice_bond(wf::default_goods(), wf::default_qty(), wf::default_qty());
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), bond);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let clk = sui::clock::create_for_testing(s.ctx());
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let clk = sui::clock::create_for_testing(s.ctx());
    deliver::refute_dest_missing(&mut job, &cfg, &dest_e, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let clk = sui::clock::create_for_testing(s.ctx());
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    abort 0
}

// --- 7. deliver: refute blocked dest → slice.blocked_at ---

#[test]
fun pol_deliver_refute_blocked_converts_to_stamp() {
    let (mut s, src, dest, ship) = boot();
    let job_id = goods_ready(&mut s, src, dest);
    let bond = qty::slice_bond(wf::default_goods(), wf::default_qty(), wf::default_qty());
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), bond);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let clk = sui::clock::create_for_testing(s.ctx());
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    wf::disable_owner_action(&mut s, dest, OWNER, receive_rule::action_name());

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let clk = sui::clock::create_for_testing(s.ctx());
    deliver::refute_dest_missing(&mut job, &cfg, &dest_e, 0, &clk, s.ctx());
    assert!(job::has_dest_missing(&job, 0));
    assert!(job::dest_missing_refuted(&job, 0));
    assert!(job::slice_blocked_at(job::slice_ref(&job, 0)) > 0);
    clk.destroy_for_testing();
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::return_shared(job);
    ts::end(s);
}

// --- 8. compatible-upgrade layout freeze ---

#[test]
fun pol_compatible_upgrade_layout_frozen() {
    // Job fields (name + order; a compatible upgrade must not add/remove/reorder):
    // id, mode, kind, poster, seller, origin_bid, source_ssu, dest_ssu, type_id,
    // variant_match, qty_decimals, unit_volume, allow_partial, designated_freighter,
    // deadline_ms, proofs, terms, qty, funds, agg, claim, assignment, next_slice_seq,
    // status, trust_pending
    job::freeze_exclusive_claim_layout();
    job::freeze_assignment_layout();
    job::freeze_slice_layout();
}

fun walkup_goods(s: &mut ts::Scenario, src: ID, dest: ID, ship: ID): ID {
    let job_id = goods_ready(s, src, dest);
    let bond = qty::slice_bond(wf::default_goods(), wf::default_qty(), wf::default_qty());
    wf::walkup_pickup(s, FREIGHTER, job_id, src, ship, wf::default_qty(), bond);
    job_id
}

fun report_dest_blocked(s: &mut ts::Scenario, job_id: ID, dest: ID, now: u64) {
    wf::disable_owner_action(s, dest, OWNER, receive_rule::action_name());
    ts::next_tx(s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let cfg = wf::take_cfg(s);
    let dest_e = ts::take_shared_by_id<Entity>(s, dest);
    let mut clk = clk_at(s, now);
    deliver::report_dropoff_blocked(&mut job, &cfg, &dest_e, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

fun clear_dest_block(s: &mut ts::Scenario, job_id: ID, dest: ID, now: u64) {
    wf::enable_pelusium_receive(s, dest, OWNER);
    ts::next_tx(s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let cfg = wf::take_cfg(s);
    let dest_e = ts::take_shared_by_id<Entity>(s, dest);
    let mut clk = clk_at(s, now);
    deliver::clear_dropoff_blocked(&mut job, &cfg, &dest_e, 0, &clk);
    clk.destroy_for_testing();
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

// --- C-1: VERSION == 4 and migrate ---

#[test]
fun pol_c1_version_is_4() {
    assert!(config::package_version() == 4);
    assert!(config::false_challenge_penalty_bps() == 500);
}

#[test]
fun pol_c1_migrate_v1_to_v4() {
    let (mut s, _src, _dest, _ship) = boot();
    ts::next_tx(&mut s, wf::admin());
    let mut cfg = wf::take_cfg(&s);
    let cap = wf::take_admin_cap(&s);
    config::set_version_for_test(&mut cfg, 1);
    config::migrate(&mut cfg, &cap);
    config::assert_version(&cfg);
    ts::return_to_address(wf::admin(), cap);
    ts::return_shared(cfg);
    ts::end(s);
}

#[test, expected_failure(abort_code = config::EWrongVersion)]
fun pol_c1_migrate_twice_aborts() {
    let (mut s, _src, _dest, _ship) = boot();
    ts::next_tx(&mut s, wf::admin());
    let mut cfg = wf::take_cfg(&s);
    let cap = wf::take_admin_cap(&s);
    config::migrate(&mut cfg, &cap);
    abort 0
}

// --- H-1: clear_dropoff_blocked refutes so settle_dest_missing aborts ---

#[test, expected_failure(abort_code = deliver::ENoChallenge)]
fun pol_h1_clear_dropoff_blocked_refutes_settle_aborts() {
    let (mut s, src, dest, ship) = boot();
    let job_id = walkup_goods(&mut s, src, dest, ship);

    ts::next_tx(&mut s, ANYONE);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    let sla = job::slice_sla(job::slice_ref(&job, 0));
    ts::return_shared(job);

    report_dest_blocked(&mut s, job_id, dest, sla - 1_000);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut clk = clk_at(&mut s, sla - 1_000);
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    clear_dest_block(&mut s, job_id, dest, sla - 500);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(job::dest_missing_refuted(&job, 0));
    let mut cfg = wf::take_cfg(&s);
    let mut exposure = wf::take_exposure(&s);
    let opened = job::dest_missing_opened_at(&job, 0);
    let fix = job::terms_fix_window(job::terms(&job));
    let mut clk = clk_at(&mut s, opened + fix);
    deliver::settle_dest_missing(&mut job, &mut cfg, &mut exposure, 0, &clk, s.ctx());
    abort 0
}

// --- H-2: blocked first, then dest-missing challenge + settle without slash ---

#[test]
fun pol_h2_blocked_then_dest_missing_settle() {
    let (mut s, src, dest, ship) = boot();
    let job_id = walkup_goods(&mut s, src, dest, ship);

    ts::next_tx(&mut s, ANYONE);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    let sla = job::slice_sla(job::slice_ref(&job, 0));
    ts::return_shared(job);

    report_dest_blocked(&mut s, job_id, dest, sla - 1_000);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(job::slice_blocked_at(job::slice_ref(&job, 0)) > 0);
    let cfg = wf::take_cfg(&s);
    let mut clk = clk_at(&mut s, sla - 1_000);
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let mut cfg = wf::take_cfg(&s);
    let mut exposure = wf::take_exposure(&s);
    let opened = job::dest_missing_opened_at(&job, 0);
    let fix = job::terms_fix_window(job::terms(&job));
    let mut clk = clk_at(&mut s, opened + fix);
    deliver::settle_dest_missing(&mut job, &mut cfg, &mut exposure, 0, &clk, s.ctx());
    assert!(job::delivered(&job) == wf::default_qty());
    assert!(job::bond_held(&job) == 0);
    assert!(!job::has_dest_missing(&job, 0));
    assert!(!job::has_slice(&job, 0));
    clk.destroy_for_testing();
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
    assert!(take_sui(&mut s, FREIGHTER) > 0);
    ts::end(s);
}

// --- M-1: cleared-block redeliver grace after SLA still allows challenge ---

#[test]
fun pol_m1_cleared_block_grace_challenge_settle() {
    let (mut s, src, dest, ship) = boot();
    let job_id = walkup_goods(&mut s, src, dest, ship);

    ts::next_tx(&mut s, ANYONE);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    let sla = job::slice_sla(job::slice_ref(&job, 0));
    let grace = job::terms_redeliver_grace(job::terms(&job));
    ts::return_shared(job);

    report_dest_blocked(&mut s, job_id, dest, sla - 1_000);
    clear_dest_block(&mut s, job_id, dest, sla + 10);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(job::slice_block_cleared_at(job::slice_ref(&job, 0)) > 0);
    assert!(job::slice_blocked_at(job::slice_ref(&job, 0)) == 0);
    let cfg = wf::take_cfg(&s);
    let t = sla + 100;
    assert!(t < sla + 10 + grace);
    let mut clk = clk_at(&mut s, t);
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let mut cfg = wf::take_cfg(&s);
    let mut exposure = wf::take_exposure(&s);
    let opened = job::dest_missing_opened_at(&job, 0);
    let fix = job::terms_fix_window(job::terms(&job));
    let mut clk = clk_at(&mut s, opened + fix);
    deliver::settle_dest_missing(&mut job, &mut cfg, &mut exposure, 0, &clk, s.ctx());
    assert!(job::delivered(&job) == wf::default_qty());
    assert!(!job::has_dest_missing(&job, 0));
    clk.destroy_for_testing();
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
    ts::end(s);
}

// --- M-2: refute after clear does not re-stamp blocked_at or reopen ---

#[test, expected_failure(abort_code = deliver::EAlreadyChallenged)]
fun pol_m2_refute_after_clear_no_restamp_no_reopen() {
    let (mut s, src, dest, ship) = boot();
    let job_id = walkup_goods(&mut s, src, dest, ship);

    ts::next_tx(&mut s, ANYONE);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    let sla = job::slice_sla(job::slice_ref(&job, 0));
    ts::return_shared(job);

    report_dest_blocked(&mut s, job_id, dest, sla - 1_000);
    clear_dest_block(&mut s, job_id, dest, sla - 500);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut clk = clk_at(&mut s, sla - 400);
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    wf::disable_owner_action(&mut s, dest, OWNER, receive_rule::action_name());

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let mut clk = clk_at(&mut s, sla - 400);
    deliver::refute_dest_missing(&mut job, &cfg, &dest_e, 0, &clk, s.ctx());
    assert!(job::has_dest_missing(&job, 0));
    assert!(job::dest_missing_refuted(&job, 0));
    assert!(job::slice_blocked_at(job::slice_ref(&job, 0)) == 0);
    assert!(job::slice_block_cleared_at(job::slice_ref(&job, 0)) > 0);
    clk.destroy_for_testing();
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut clk = clk_at(&mut s, sla - 400);
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    abort 0
}

// --- M-3: live-and-ready refute forfeits 5%; unready refute forfeits 0 ---

#[test]
fun pol_m3_ready_refute_5pct_penalty() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = goods_ready(&mut s, src, dest);
    wf::claim_remainder(&mut s, FREIGHTER, job_id, src, 0);
    challenge_drawdown(&mut s, FREIGHTER, job_id);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let bond_before = job::bond_held(&job);
    let penalty = qty::mul_div_u128(bond_before, config::false_challenge_penalty_bps(), 10_000);
    assert!(penalty > 0);
    let cfg = wf::take_cfg(&s);
    let source = ts::take_shared_by_id<Entity>(&s, src);
    let clk = sui::clock::create_for_testing(s.ctx());
    drawdown::refute_source_missing(&mut job, &cfg, &source, &clk, s.ctx());
    assert!(job::source_missing_refuted(&job));
    assert!(job::bond_held(&job) == bond_before - penalty);
    clk.destroy_for_testing();
    ts::return_shared(source);
    ts::return_shared(cfg);
    ts::return_shared(job);
    assert!(take_sui(&mut s, OWNER) == penalty);
    assert!(take_sui(&mut s, wf::treasury()) == 0);
    ts::end(s);
}

#[test]
fun pol_m3_unready_refute_zero_penalty() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = goods_ready(&mut s, src, dest);
    wf::claim_remainder(&mut s, FREIGHTER, job_id, src, 0);
    challenge_drawdown(&mut s, FREIGHTER, job_id);
    wf::block_cargo_out_for(&mut s, src, OWNER, pelusium_jobs::pickup_rule::action_name());

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let bond_before = job::bond_held(&job);
    let cfg = wf::take_cfg(&s);
    let source = ts::take_shared_by_id<Entity>(&s, src);
    let clk = sui::clock::create_for_testing(s.ctx());
    drawdown::refute_source_missing(&mut job, &cfg, &source, &clk, s.ctx());
    assert!(job::source_missing_refuted(&job));
    assert!(job::claim_blocked_at(option::borrow(job::claim_ref(&job))) > 0);
    assert!(job::bond_held(&job) == bond_before);
    clk.destroy_for_testing();
    ts::return_shared(source);
    ts::return_shared(cfg);
    ts::return_shared(job);
    assert!(take_sui(&mut s, wf::treasury()) == 0);
    ts::end(s);
}

// --- N-1: 5% penalty to seller/poster; SLA default does not reduce recovery ---

#[test]
fun pol_n1_goods_penalty_to_seller_sla_not_reduced() {
    let (mut s, src, dest, ship) = boot();
    let job_id = walkup_goods(&mut s, src, dest, ship);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let bond_before = job::bond_held(&job);
    let penalty = qty::mul_div_u128(bond_before, config::false_challenge_penalty_bps(), 10_000);
    let sla = job::slice_sla(job::slice_ref(&job, 0));
    let cfg = wf::take_cfg(&s);
    let clk = sui::clock::create_for_testing(s.ctx());
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let clk = sui::clock::create_for_testing(s.ctx());
    deliver::refute_dest_missing(&mut job, &cfg, &dest_e, 0, &clk, s.ctx());
    assert!(job::bond_held(&job) == bond_before - penalty);
    clk.destroy_for_testing();
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::return_shared(job);
    assert!(take_sui(&mut s, OWNER) == penalty);
    assert!(take_sui(&mut s, wf::treasury()) == 0);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let mut cfg = wf::take_cfg(&s);
    let mut clk = clk_at(&mut s, sla + 1);
    deliver::expire_slice(&mut job, &mut cfg, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    let remaining = bond_before - penalty;
    let goods_fee = qty::mul_div_u128(remaining, 200, 10_000);
    let expire_to_seller = remaining - goods_fee;
    let baseline_no_penalty = bond_before - qty::mul_div_u128(bond_before, 200, 10_000);
    let seller_total = take_sui(&mut s, OWNER);
    // Penalty already sat with the seller; SLA forfeit of the remaining 95%
    // plus job-close refunds cannot put them below an unpenalized SLA forfeit.
    assert!(seller_total >= penalty + expire_to_seller);
    assert!(seller_total >= baseline_no_penalty);
    ts::end(s);
}

#[test]
fun pol_n1_freight_penalty_to_poster_sla_not_reduced() {
    let (mut s, src, dest, ship) = boot();
    let collateral = wf::default_goods();
    let job_id = wf::create_drawdown(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), 0, collateral,
    );
    let bond = qty::slice_bond(collateral, wf::default_qty(), wf::default_qty());
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), bond);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let bond_before = job::bond_held(&job);
    let penalty = qty::mul_div_u128(bond_before, config::false_challenge_penalty_bps(), 10_000);
    let sla = job::slice_sla(job::slice_ref(&job, 0));
    let cfg = wf::take_cfg(&s);
    let clk = sui::clock::create_for_testing(s.ctx());
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let clk = sui::clock::create_for_testing(s.ctx());
    deliver::refute_dest_missing(&mut job, &cfg, &dest_e, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::return_shared(job);
    assert!(take_sui(&mut s, OWNER) == penalty);
    assert!(take_sui(&mut s, wf::treasury()) == 0);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let mut cfg = wf::take_cfg(&s);
    let mut clk = clk_at(&mut s, sla + 1);
    deliver::expire_slice(&mut job, &mut cfg, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    let poster_total = take_sui(&mut s, OWNER);
    assert!(poster_total >= bond_before);
    ts::end(s);
}

// --- N-2: blocked + pause overlap cannot challenge after expire_slice deadline ---

#[test, expected_failure(abort_code = deliver::EAfterDeadline)]
fun pol_n2_blocked_pause_cannot_challenge_after_expire_deadline() {
    let (mut s, src, dest, ship) = boot();
    let job_id = walkup_goods(&mut s, src, dest, ship);

    ts::next_tx(&mut s, ANYONE);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    let sla = job::slice_sla(job::slice_ref(&job, 0));
    let picked_at = job::slice_picked_at(job::slice_ref(&job, 0));
    let fix = job::terms_fix_window(job::terms(&job));
    let grace = job::terms_redeliver_grace(job::terms(&job));
    ts::return_shared(job);

    wf::pause_deliver(&mut s, true, picked_at);
    report_dest_blocked(&mut s, job_id, dest, sla - 1_000);

    ts::next_tx(&mut s, ANYONE);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    let blocked_at = job::slice_blocked_at(job::slice_ref(&job, 0));
    ts::return_shared(job);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut clk = clk_at(&mut s, blocked_at + fix + grace + 1);
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    abort 0
}

// --- N-3: one reopen after pre-block convert; never a second reopen ---

#[test]
fun pol_n3_reopen_once_after_preblock_convert_settle() {
    let (mut s, src, dest, ship) = boot();
    let job_id = walkup_goods(&mut s, src, dest, ship);

    wf::disable_owner_action(&mut s, dest, OWNER, receive_rule::action_name());

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut clk = clk_at(&mut s, 1_000);
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    let opened_pre = job::dest_missing_opened_at(&job, 0);
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let mut clk = clk_at(&mut s, 2_000);
    deliver::refute_dest_missing(&mut job, &cfg, &dest_e, 0, &clk, s.ctx());
    let blocked_at = job::slice_blocked_at(job::slice_ref(&job, 0));
    assert!(job::dest_missing_refuted(&job, 0));
    assert!(blocked_at > 0);
    assert!(opened_pre < blocked_at);
    clk.destroy_for_testing();
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut clk = clk_at(&mut s, blocked_at + 1);
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    assert!(!job::dest_missing_refuted(&job, 0));
    assert!(job::dest_missing_opened_at(&job, 0) >= blocked_at);
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let mut cfg = wf::take_cfg(&s);
    let mut exposure = wf::take_exposure(&s);
    let opened = job::dest_missing_opened_at(&job, 0);
    let fix = job::terms_fix_window(job::terms(&job));
    let mut clk = clk_at(&mut s, opened + fix);
    deliver::settle_dest_missing(&mut job, &mut cfg, &mut exposure, 0, &clk, s.ctx());
    assert!(job::delivered(&job) == wf::default_qty());
    assert!(!job::has_dest_missing(&job, 0));
    clk.destroy_for_testing();
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
    ts::end(s);
}

#[test, expected_failure(abort_code = deliver::EAlreadyChallenged)]
fun pol_n3_cannot_reopen_after_postblock_refute() {
    let (mut s, src, dest, ship) = boot();
    let job_id = walkup_goods(&mut s, src, dest, ship);

    wf::disable_owner_action(&mut s, dest, OWNER, receive_rule::action_name());

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut clk = clk_at(&mut s, 1_000);
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let mut clk = clk_at(&mut s, 2_000);
    deliver::refute_dest_missing(&mut job, &cfg, &dest_e, 0, &clk, s.ctx());
    let blocked_at = job::slice_blocked_at(job::slice_ref(&job, 0));
    clk.destroy_for_testing();
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut clk = clk_at(&mut s, blocked_at + 1);
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, ANYONE);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let mut clk = clk_at(&mut s, blocked_at + 1);
    deliver::refute_dest_missing(&mut job, &cfg, &dest_e, 0, &clk, s.ctx());
    assert!(job::dest_missing_refuted(&job, 0));
    clk.destroy_for_testing();
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut clk = clk_at(&mut s, blocked_at + 2);
    deliver::challenge_dest_missing(&mut job, &cfg, 0, &clk, s.ctx());
    abort 0
}
