#[test_only]
/// Poster-set `collateral_mist`: create validation, slice/claim bond, RestingBid
/// forward, and post-pickup forfeit routing (freight to poster, floors and
/// goods surcharge to treasury).
module pelusium_jobs::collateral_mist_tests;

use core::access_cap::AccessCap;
use core::admin_service::AdminACL;
use core::entity::Entity;
use pelusium_jobs::bonded;
use pelusium_jobs::events::{Self, BidLocked, SliceExpired};
use pelusium_jobs::job::{Self, Job};
use pelusium_jobs::pickup;
use pelusium_jobs::pickup_rule;
use pelusium_jobs::qty;
use pelusium_jobs::resting_bid::{Self, RestingBid};
use pelusium_jobs::world_fixtures as wf;
use sui::clock;
use sui::coin::Coin;
use sui::event;
use sui::object::{Self, ID};
use sui::sui::SUI;
use sui::test_scenario as ts;
use variant::variant::Variant;

const OWNER: address = @0x1;
const FREIGHTER: address = @0x2;
const BUYER: address = @0x1;
const SELLER: address = @0x3;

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

fun bid_boot(): (ts::Scenario, ID, ID) {
    let mut s = ts::begin(wf::admin());
    wf::setup_world(&mut s);
    let src = wf::build_hangar(&mut s, 1, SELLER);
    let dest = wf::build_dropoff(&mut s, 2, BUYER);
    wf::bridge_in(&mut s, src, SELLER, wf::type_a(), wf::default_qty(), 1);
    (s, src, dest)
}

fun sui_of(s: &mut ts::Scenario, who: address): u64 {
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

fun accept_bonded(s: &mut ts::Scenario, job_id: ID, src: ID, dest: ID) {
    ts::next_tx(s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let cfg = wf::take_cfg(s);
    let mut exposure = wf::take_exposure(s);
    let acl = ts::take_shared<AdminACL>(s);
    let source = ts::take_shared_by_id<Entity>(s, src);
    let dest_e = ts::take_shared_by_id<Entity>(s, dest);
    let clk = clock::create_for_testing(s.ctx());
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

fun pickup_assigned(s: &mut ts::Scenario, job_id: ID, src: ID, ship: ID) {
    ts::next_tx(s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let cfg = wf::take_cfg(s);
    let mut exposure = wf::take_exposure(s);
    let acl = ts::take_shared<AdminACL>(s);
    let mut src_e = ts::take_shared_by_id<Entity>(s, src);
    let mut ship_e = ts::take_shared_by_id<Entity>(s, ship);
    let cap = ts::take_from_sender_by_id<AccessCap>(s, *option::borrow(&ship_e.access_cap_id()));
    let clk = clock::create_for_testing(s.ctx());
    let q = job::total(&job);
    let mut req = src_e.interact(pickup_rule::action_name_str(), s.ctx());
    let ticket = pickup::begin_pickup(
        &mut job, &cfg, &mut exposure, option::none(), &acl, &mut src_e, &mut req,
        q, wf::mint_sui(0, s.ctx()), pickup::intent_assigned(), &clk, s.ctx(),
    );
    let item = wf::finish_withdraw(s, &mut src_e, req, job::type_id(&job), q);
    let mut dep = ship_e.interact(std::string::utf8(b"deposit"), s.ctx());
    ship_e.verify_caller(&mut dep, &cap);
    pickup::confirm_pickup(&mut job, &cfg, &mut ship_e, &mut dep, item, ticket, &clk, s.ctx());
    wf::finish_request(s, &mut ship_e, dep);
    clk.destroy_for_testing();
    ts::return_to_sender(s, cap);
    ts::return_shared(src_e);
    ts::return_shared(ship_e);
    ts::return_shared(acl);
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

#[test]
fun slice_bond_uses_bond_base_not_goods() {
    assert!(qty::slice_bond(0, 50, 100) == 0);
    assert!(qty::slice_bond(5_000_000_000, 1, 4) == 1_250_000_000);
    assert!(qty::slice_bond(100, 1, 3) == 34);
    assert!(qty::slice_bond(100, 2, 3) == 67);
    assert!(qty::slice_bond(100, 3, 3) == 100);
}

#[test]
fun claim_bond_uses_bond_base_slice() {
    // 25% of 1000 = 250; bond_base 10; floor 100 → 250
    assert!(qty::claim_bond(1000, 10, 100, 100, 2500, 100) == 250);
    // freight-only with poster collateral 900 dominates 25% freight
    assert!(qty::claim_bond(1000, 900, 100, 100, 2500, 100) == 900);
    // collateral 0: floor still applies
    assert!(qty::claim_bond(10, 0, 10, 10, 2500, 50) == 50);
}

#[test]
fun trust_value_ignores_collateral() {
    assert!(qty::trust_value(100, 50, 1, 3) == 50);
    assert!(qty::trust_value(100, 0, 1, 2) == 50);
}

#[test]
fun goods_collateral_zero_defaults_to_goods_funded() {
    let (mut s, src, dest, _ship) = boot();
    let job_id = wf::create_drawdown(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(), 0,
    );
    ts::next_tx(&mut s, OWNER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(job::collateral_mist(&job) == 0);
    assert!(job::bond_base(&job) == wf::default_goods());
    ts::return_shared(job);
    ts::end(s);
}

#[test, expected_failure(abort_code = job::ECollateralBelowGoods)]
fun goods_collateral_below_goods_funded_aborts() {
    let (mut s, src, dest, _ship) = boot();
    let _ = wf::create_drawdown(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(), wf::default_goods() - 1,
    );
    abort 0
}

#[test]
fun freight_walkup_proportional_bond_forfeit_to_poster() {
    let (mut s, src, dest, ship) = boot();
    let collateral = 4_000_000_000;
    let job_id = wf::create_drawdown(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), 0, collateral,
    );
    ts::next_tx(&mut s, OWNER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(job::bond_base(&job) == collateral);
    ts::return_shared(job);
    let q = wf::default_qty() / 2;
    let need = qty::slice_bond(collateral, q, wf::default_qty());
    assert!(need == collateral / 2);
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, q, need);
    let poster_before = sui_of(&mut s, OWNER);
    let tre_before = sui_of(&mut s, wf::treasury());
    wf::expire_slice0(&mut s, FREIGHTER, job_id, wf::far_deadline());
    let evs = event::events_by_type<SliceExpired>();
    let last = &evs[evs.length() - 1];
    assert!(events::slice_expired_to_treasury(last) == 0);
    assert!(sui_of(&mut s, OWNER) - poster_before == need);
    assert!(sui_of(&mut s, wf::treasury()) == tre_before);
    ts::end(s);
}

#[test]
fun freight_zero_collateral_claim_floor_forfeit_to_treasury() {
    let (mut s, src, dest, ship) = boot();
    let job_id = wf::create_drawdown(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), 0, 0,
    );
    ts::next_tx(&mut s, OWNER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(job::bond_base(&job) == 0);
    let need = qty::claim_bond(
        job::freight_funded(&job), job::bond_base(&job),
        job::available(&job), job::total(&job),
        job::terms_claim_bond_bps(job::terms(&job)),
        job::terms_claim_bond_floor(job::terms(&job)),
    );
    assert!(need > 0);
    ts::return_shared(job);
    wf::claim_remainder(&mut s, FREIGHTER, job_id, src, 0);
    wf::fulfil_claim(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty());
    wf::expire_slice0(&mut s, FREIGHTER, job_id, wf::far_deadline());
    let evs = event::events_by_type<SliceExpired>();
    let last = &evs[evs.length() - 1];
    assert!(events::slice_expired_to_poster(last) == 0);
    assert!(events::slice_expired_to_treasury(last) == need);
    ts::end(s);
}

#[test]
fun freight_zero_collateral_bonded_floor_forfeit_to_treasury() {
    let (mut s, src, dest, ship) = boot();
    let job_id = wf::create_bonded(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), 0, 0, option::none(), wf::min_window(),
    );
    ts::next_tx(&mut s, OWNER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    let need = job::terms_required_bond(job::terms(&job));
    assert!(need >= 10_000_000);
    assert!(job::bond_base(&job) == 0);
    ts::return_shared(job);
    accept_bonded(&mut s, job_id, src, dest);
    wf::approve_now(&mut s, job_id, OWNER, src, wf::min_window());
    pickup_assigned(&mut s, job_id, src, ship);
    wf::expire_latest_slice(&mut s, FREIGHTER, job_id);
    let evs = event::events_by_type<SliceExpired>();
    let last = &evs[evs.length() - 1];
    assert!(events::slice_expired_to_poster(last) == 0);
    assert!(events::slice_expired_to_treasury(last) == need);
    ts::end(s);
}

#[test]
fun freight_bonded_collateral_forfeit_to_poster_floor_excess_to_treasury() {
    let (mut s, src, dest, ship) = boot();
    let collateral = 5_000_000;
    let job_id = wf::create_bonded(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), 0, collateral, option::none(), wf::min_window(),
    );
    ts::next_tx(&mut s, OWNER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    let need = job::terms_required_bond(job::terms(&job));
    assert!(need > collateral);
    ts::return_shared(job);
    accept_bonded(&mut s, job_id, src, dest);
    wf::approve_now(&mut s, job_id, OWNER, src, wf::min_window());
    pickup_assigned(&mut s, job_id, src, ship);
    wf::expire_latest_slice(&mut s, FREIGHTER, job_id);
    let evs = event::events_by_type<SliceExpired>();
    let last = &evs[evs.length() - 1];
    assert!(events::slice_expired_to_poster(last) == collateral);
    assert!(events::slice_expired_to_treasury(last) == need - collateral);
    ts::end(s);
}

#[test]
fun goods_surcharge_forfeit_excess_to_treasury() {
    let (mut s, src, dest, ship) = boot();
    let goods = wf::default_goods();
    let collateral = goods + goods / 4; // 125%
    let job_id = wf::create_drawdown(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), goods, collateral,
    );
    wf::approve_now(&mut s, job_id, OWNER, src, wf::min_window());
    let need = qty::slice_bond(collateral, wf::default_qty(), wf::default_qty());
    assert!(need == collateral);
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), need);
    wf::expire_slice0(&mut s, FREIGHTER, job_id, wf::far_deadline());
    let goods_share = qty::slice_bond(goods, wf::default_qty(), wf::default_qty());
    let fee = qty::mul_div_u128(goods_share, 200, 10_000);
    let excess = collateral - goods_share;
    let evs = event::events_by_type<SliceExpired>();
    let last = &evs[evs.length() - 1];
    assert!(events::slice_expired_to_seller(last) == goods_share - fee);
    assert!(events::slice_expired_to_treasury(last) == excess);
    assert!(events::slice_expired_goods_fee(last) == fee);
    ts::end(s);
}

#[test]
fun resting_bid_forwards_collateral_mist() {
    let (mut s, src, dest) = bid_boot();
    let goods = wf::default_goods();
    let collateral = goods + 1_000_000;
    wf::lock_dest_bid_collateral(
        &mut s, BUYER, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), goods, collateral, false, false, option::none(),
    );
    let locked = event::events_by_type<BidLocked>();
    assert!(locked.length() >= 1);
    let last_lock = &locked[locked.length() - 1];
    assert!(events::bid_locked_collateral(last_lock) == collateral);
    ts::next_tx(&mut s, BUYER);
    let bid = ts::take_shared<RestingBid>(&s);
    assert!(resting_bid::collateral_mist(&bid) == collateral);
    ts::return_shared(bid);
    let job_id = wf::fill_dest_bid(&mut s, SELLER, src, dest, wf::type_a(), wf::default_qty());
    ts::next_tx(&mut s, SELLER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(job::collateral_mist(&job) == collateral);
    assert!(job::bond_base(&job) == collateral);
    ts::return_shared(job);
    ts::end(s);
}

#[test, expected_failure(abort_code = job::ECollateralBelowGoods)]
fun resting_bid_goods_collateral_below_goods_aborts() {
    let (mut s, _src, dest) = bid_boot();
    wf::lock_dest_bid_collateral(
        &mut s, BUYER, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), wf::default_goods(), wf::default_goods() - 1,
        false, false, option::none(),
    );
    abort 0
}

#[test]
fun partial_slice_bond_rounds_up_and_sums() {
    let (mut s, src, dest, ship) = boot();
    let collateral = 100;
    let total = 3;
    wf::bridge_in(&mut s, src, OWNER, wf::type_a(), total, 1);
    let job_id = wf::create_drawdown(
        &mut s, OWNER, src, dest, wf::type_a(), total,
        wf::default_freight(), 0, collateral,
    );
    let first = qty::slice_bond(collateral, 1, total);
    let second = qty::slice_bond(collateral, 1, total);
    let third = qty::slice_bond(collateral, 1, total);
    assert!(first == 34);
    assert!(first + second + third == 102); // ceil-per-slice can overshoot the base
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, 1, first);
    wf::expire_slice0(&mut s, FREIGHTER, job_id, wf::far_deadline());
    let poster_got = sui_of(&mut s, OWNER);
    assert!(poster_got >= first);
    ts::end(s);
}
