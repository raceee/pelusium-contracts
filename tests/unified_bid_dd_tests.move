#[test_only]
/// Resting-bid fill (source_ready including stock) and cancel.
module pelusium_jobs::unified_bid_dd_tests;

use core::access_cap::AccessCap;
use core::entity::Entity;
use pelusium_jobs::job::{Self, Job};
use pelusium_jobs::resting_bid::{Self, RestingBid};
use pelusium_jobs::world_fixtures as wf;
use sui::object::ID;
use sui::test_scenario as ts;
use variant::variant::Variant;

const BUYER: address = @0x1;
const SELLER: address = @0x3;

fun boot(): (ts::Scenario, ID, ID) {
    let mut s = ts::begin(wf::admin());
    wf::setup_world(&mut s);
    let src = wf::build_hangar(&mut s, 1, SELLER);
    let dest = wf::build_dropoff(&mut s, 2, BUYER);
    (s, src, dest)
}

#[test]
fun unified_bid_dd_fill_creates_job() {
    let (mut s, src, dest) = boot();
    wf::bridge_in(&mut s, src, SELLER, wf::type_a(), wf::default_qty(), 1);
    let record_id = wf::units_record(&mut s, wf::type_a());
    ts::next_tx(&mut s, BUYER);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let cap = ts::take_from_sender_by_id<AccessCap>(&s, *option::borrow(&dest_e.access_cap_id()));
    let cfg = wf::take_cfg(&s);
    let variant = ts::take_immutable_by_id<Variant>(&s, record_id);
    let clk = sui::clock::create_for_testing(s.ctx());
    resting_bid::lock_bid(
        &cfg, &dest_e, &cap, &variant, wf::type_a(), wf::default_qty(),
        wf::mint_sui(wf::default_freight(), s.ctx()),
        option::some(wf::mint_sui(wf::default_goods(), s.ctx())),
        false, false, option::none(), 0, wf::far_deadline(), 0, 0, &clk, s.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_immutable(variant);
    ts::return_to_sender(&s, cap);
    ts::return_shared(dest_e);
    ts::return_shared(cfg);

    ts::next_tx(&mut s, SELLER);
    let mut bid = ts::take_shared<RestingBid>(&s);
    let mut cfg = wf::take_cfg(&s);
    let source = ts::take_shared_by_id<Entity>(&s, src);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let cap = ts::take_from_sender_by_id<AccessCap>(&s, *option::borrow(&source.access_cap_id()));
    let variant = ts::take_immutable_by_id<Variant>(&s, record_id);
    let clk = sui::clock::create_for_testing(s.ctx());
    let job_id = resting_bid::fill_bid(
        &mut bid, &mut cfg, &source, &cap, &dest_e, &variant, wf::default_qty(), &clk, s.ctx(),
    );
    assert!(resting_bid::filled(&bid));
    clk.destroy_for_testing();
    ts::return_immutable(variant);
    ts::return_to_sender(&s, cap);
    ts::return_shared(source);
    ts::return_shared(dest_e);
    ts::return_shared(cfg);
    ts::return_shared(bid);
    ts::next_tx(&mut s, SELLER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(job::poster(&job) == BUYER);
    assert!(job::mode_u8(job::mode(&job)) == 0);
    ts::return_shared(job);
    ts::end(s);
}

#[test, expected_failure]
fun fill_without_stock_aborts() {
    let (mut s, src, dest) = boot();
    let record_id = wf::units_record(&mut s, wf::type_a());
    ts::next_tx(&mut s, BUYER);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let cap = ts::take_from_sender_by_id<AccessCap>(&s, *option::borrow(&dest_e.access_cap_id()));
    let cfg = wf::take_cfg(&s);
    let variant = ts::take_immutable_by_id<Variant>(&s, record_id);
    let clk = sui::clock::create_for_testing(s.ctx());
    resting_bid::lock_bid(
        &cfg, &dest_e, &cap, &variant, wf::type_a(), wf::default_qty(),
        wf::mint_sui(wf::default_freight(), s.ctx()),
        option::some(wf::mint_sui(wf::default_goods(), s.ctx())),
        false, false, option::none(), 0, wf::far_deadline(), 0, 0, &clk, s.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_immutable(variant);
    ts::return_to_sender(&s, cap);
    ts::return_shared(dest_e);
    ts::return_shared(cfg);

    ts::next_tx(&mut s, SELLER);
    let mut bid = ts::take_shared<RestingBid>(&s);
    let mut cfg = wf::take_cfg(&s);
    let source = ts::take_shared_by_id<Entity>(&s, src);
    let dest_e = ts::take_shared_by_id<Entity>(&s, dest);
    let cap = ts::take_from_sender_by_id<AccessCap>(&s, *option::borrow(&source.access_cap_id()));
    let variant = ts::take_immutable_by_id<Variant>(&s, record_id);
    let clk = sui::clock::create_for_testing(s.ctx());
    let _ = resting_bid::fill_bid(
        &mut bid, &mut cfg, &source, &cap, &dest_e, &variant, wf::default_qty(), &clk, s.ctx(),
    );
    abort 0
}

#[test]
fun unified_bid_dd_no_markers_written() {
    let (mut s, src, dest) = boot();
    wf::bridge_in(&mut s, src, SELLER, wf::type_a(), wf::default_qty(), 1);
    wf::lock_dest_bid(
        &mut s, BUYER, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(), false, false, option::none(),
    );
    let job_id = wf::fill_dest_bid(&mut s, SELLER, src, dest, wf::type_a(), wf::default_qty());
    wf::approve_now(&mut s, job_id, SELLER, src, wf::min_window());
    ts::next_tx(&mut s, SELLER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let mut exposure = wf::take_exposure(&s);
    let source = ts::take_shared_by_id<Entity>(&s, src);
    let cap = ts::take_from_sender_by_id<AccessCap>(&s, *option::borrow(&source.access_cap_id()));
    let clk = sui::clock::create_for_testing(s.ctx());
    let cfg = wf::take_cfg(&s);
    pelusium_jobs::approval::revoke_pickup(&mut job, &cfg, &source, &cap, &mut exposure, &clk, s.ctx());
    ts::return_shared(cfg);
    assert!(!job::has_live_revoked(&job));
    assert!(!job::has_unused_expired(&job));
    clk.destroy_for_testing();
    ts::return_to_sender(&s, cap);
    ts::return_shared(source);
    ts::return_shared(exposure);
    ts::return_shared(job);
    ts::end(s);
}

#[test]
fun unified_bid_dd_buyer_cancel_anytime_no_claim() {
    let (mut s, src, dest) = boot();
    wf::bridge_in(&mut s, src, SELLER, wf::type_a(), wf::default_qty(), 1);
    wf::lock_dest_bid(
        &mut s, BUYER, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(), false, false, option::none(),
    );
    let job_id = wf::fill_dest_bid(&mut s, SELLER, src, dest, wf::type_a(), wf::default_qty());
    ts::next_tx(&mut s, BUYER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let mut cfg = wf::take_cfg(&s);
    let clk = sui::clock::create_for_testing(s.ctx());
    job::cancel_remainder(&mut job, &mut cfg, wf::default_qty(), &clk, s.ctx());
    assert!(job::cancelled(&job) == wf::default_qty());
    clk.destroy_for_testing();
    ts::return_shared(cfg);
    ts::return_shared(job);
    ts::end(s);
}

#[test, expected_failure]
fun unified_bid_dd_cancel_blocked_while_claim_live() {
    let (mut s, src, dest) = boot();
    wf::bridge_in(&mut s, src, SELLER, wf::type_a(), wf::default_qty(), 1);
    wf::lock_dest_bid(
        &mut s, BUYER, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(), false, false, option::none(),
    );
    let job_id = wf::fill_dest_bid(&mut s, SELLER, src, dest, wf::type_a(), wf::default_qty());
    wf::approve_now(&mut s, job_id, SELLER, src, wf::min_window());
    wf::claim_remainder(&mut s, @0x2, job_id, src, 0);
    ts::next_tx(&mut s, BUYER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let mut cfg = wf::take_cfg(&s);
    let clk = sui::clock::create_for_testing(s.ctx());
    job::cancel_remainder(&mut job, &mut cfg, wf::default_qty(), &clk, s.ctx());
    abort 0
}
