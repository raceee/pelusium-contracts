#[test_only]
/// Pelusium-managed dock-only Manifest: keyed grant/refcount, walk-up expiry,
/// Manifest written only on 0↔1, cap never returned.
module pelusium_jobs::dock_access_tests;

use core::access_cap::AccessCap;
use core::entity::Entity;
use core::manifest::{Manifest, ManifestCap};
use pelusium_jobs::bonded;
use pelusium_jobs::config;
use pelusium_jobs::dock_access::{Self, DockGranted, DockRegistry, DockReleased, DockRoster};
use pelusium_jobs::job::{Self, Job};
use pelusium_jobs::world_fixtures as wf;
use sui::clock::Clock;
use sui::event;
use sui::object::{Self, ID};
use sui::test_scenario as ts;

const OWNER: address = @0x1;
const FREIGHTER: address = @0x2;
const STRANGER: address = @0x4;

fun boot(): (ts::Scenario, ID, ID, ID) {
    let mut s = ts::begin(wf::admin());
    wf::setup_world(&mut s);
    ts::next_tx(&mut s, wf::admin());
    let mut cfg = wf::take_cfg(&s);
    let cap = wf::take_admin_cap(&s);
    dock_access::create_registry(&mut cfg, &cap, s.ctx());
    ts::return_to_address(wf::admin(), cap);
    ts::return_shared(cfg);
    let src = wf::build_hangar(&mut s, 1, OWNER);
    let dest = wf::build_dropoff(&mut s, 2, OWNER);
    let ship = wf::build_hangar(&mut s, 3, FREIGHTER);
    wf::bridge_in(&mut s, src, OWNER, wf::type_a(), wf::default_qty(), 1);
    (s, src, dest, ship)
}

fun setup_rosters(s: &mut ts::Scenario, src: ID, dest: ID): (ID, ID, ID, ID) {
    ts::next_tx(s, OWNER);
    let mut registry = ts::take_shared<DockRegistry>(s);
    let cfg = wf::take_cfg(s);
    let src_e = ts::take_shared_by_id<Entity>(s, src);
    let dest_e = ts::take_shared_by_id<Entity>(s, dest);
    let src_cap = ts::take_from_sender_by_id<AccessCap>(s, *option::borrow(&src_e.access_cap_id()));
    let dest_cap = ts::take_from_sender_by_id<AccessCap>(s, *option::borrow(&dest_e.access_cap_id()));
    dock_access::setup_roster(&mut registry, &cfg, &src_e, &src_cap, s.ctx());
    dock_access::setup_roster(&mut registry, &cfg, &dest_e, &dest_cap, s.ctx());
    ts::return_shared(cfg);
    ts::return_to_sender(s, src_cap);
    ts::return_to_sender(s, dest_cap);
    ts::return_shared(src_e);
    ts::return_shared(dest_e);
    ts::return_shared(registry);

    ts::next_tx(s, OWNER);
    let registry = ts::take_shared<DockRegistry>(s);
    let pickup_roster = option::destroy_some(dock_access::roster_id_of(&registry, src));
    let dropoff_roster = option::destroy_some(dock_access::roster_id_of(&registry, dest));
    let pickup = ts::take_shared_by_id<DockRoster>(s, pickup_roster);
    let dropoff = ts::take_shared_by_id<DockRoster>(s, dropoff_roster);
    let pickup_manifest = dock_access::manifest_id(&pickup);
    let dropoff_manifest = dock_access::manifest_id(&dropoff);
    ts::return_shared(pickup);
    ts::return_shared(dropoff);
    ts::return_shared(registry);
    (pickup_roster, pickup_manifest, dropoff_roster, dropoff_manifest)
}

fun clk_at(s: &mut ts::Scenario, now_ms: u64): Clock {
    wf::testing_clock_at(s.ctx(), now_ms)
}

fun grant_walkup(
    s: &mut ts::Scenario,
    who: address,
    job_id: ID,
    ship: ID,
    pickup_roster: ID,
    pickup_manifest: ID,
    dropoff_roster: ID,
    dropoff_manifest: ID,
    now_ms: u64,
) {
    ts::next_tx(s, who);
    let job = ts::take_shared_by_id<Job>(s, job_id);
    let cfg = wf::take_cfg(s);
    let mut pickup = ts::take_shared_by_id<DockRoster>(s, pickup_roster);
    let mut pickup_m = ts::take_shared_by_id<Manifest>(s, pickup_manifest);
    let mut dropoff = ts::take_shared_by_id<DockRoster>(s, dropoff_roster);
    let mut dropoff_m = ts::take_shared_by_id<Manifest>(s, dropoff_manifest);
    let character = ts::take_shared_by_id<Entity>(s, ship);
    let cap = ts::take_from_sender_by_id<AccessCap>(s, *option::borrow(&character.access_cap_id()));
    let clk = clk_at(s, now_ms);
    dock_access::grant_walkup_dock(
        &job, &cfg, &mut pickup, &mut pickup_m, &mut dropoff, &mut dropoff_m,
        &character, &cap, &clk, s.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_to_sender(s, cap);
    ts::return_shared(character);
    ts::return_shared(pickup_m);
    ts::return_shared(dropoff_m);
    ts::return_shared(pickup);
    ts::return_shared(dropoff);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

fun grant_haul(
    s: &mut ts::Scenario,
    who: address,
    job_id: ID,
    ship: ID,
    pickup_roster: ID,
    pickup_manifest: ID,
    dropoff_roster: ID,
    dropoff_manifest: ID,
    now_ms: u64,
) {
    ts::next_tx(s, who);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let cfg = wf::take_cfg(s);
    let mut pickup = ts::take_shared_by_id<DockRoster>(s, pickup_roster);
    let mut pickup_m = ts::take_shared_by_id<Manifest>(s, pickup_manifest);
    let mut dropoff = ts::take_shared_by_id<DockRoster>(s, dropoff_roster);
    let mut dropoff_m = ts::take_shared_by_id<Manifest>(s, dropoff_manifest);
    let character = ts::take_shared_by_id<Entity>(s, ship);
    let cap = ts::take_from_sender_by_id<AccessCap>(s, *option::borrow(&character.access_cap_id()));
    let clk = clk_at(s, now_ms);
    dock_access::grant_dock_for_job(
        &mut job, &cfg, &mut pickup, &mut pickup_m, &mut dropoff, &mut dropoff_m,
        &character, &cap, &clk, s.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_to_sender(s, cap);
    ts::return_shared(character);
    ts::return_shared(pickup_m);
    ts::return_shared(dropoff_m);
    ts::return_shared(pickup);
    ts::return_shared(dropoff);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

fun release_grant(
    s: &mut ts::Scenario,
    who: address,
    job_id: ID,
    character: ID,
    pickup_roster: ID,
    pickup_manifest: ID,
    dropoff_roster: ID,
    dropoff_manifest: ID,
) {
    ts::next_tx(s, who);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let cfg = wf::take_cfg(s);
    let mut pickup = ts::take_shared_by_id<DockRoster>(s, pickup_roster);
    let mut pickup_m = ts::take_shared_by_id<Manifest>(s, pickup_manifest);
    let mut dropoff = ts::take_shared_by_id<DockRoster>(s, dropoff_roster);
    let mut dropoff_m = ts::take_shared_by_id<Manifest>(s, dropoff_manifest);
    dock_access::release_dock_for_job(
        &mut job, &cfg, &mut pickup, &mut pickup_m, &mut dropoff, &mut dropoff_m,
        character, s.ctx(),
    );
    ts::return_shared(pickup_m);
    ts::return_shared(dropoff_m);
    ts::return_shared(pickup);
    ts::return_shared(dropoff);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

fun accept_bonded(s: &mut ts::Scenario, job_id: ID, src: ID, dest: ID) {
    ts::next_tx(s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let cfg = wf::take_cfg(s);
    let mut exposure = wf::take_exposure(s);
    let acl = ts::take_shared<core::admin_service::AdminACL>(s);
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

#[test]
fun setup_wraps_cap_and_never_returns_it() {
    let (mut s, src, dest, _ship) = boot();
    let (_pr, pm, _dr, _dm) = setup_rosters(&mut s, src, dest);
    ts::next_tx(&mut s, OWNER);
    assert!(!ts::has_most_recent_for_sender<ManifestCap>(&s));
    let manifest = ts::take_shared_by_id<Manifest>(&s, pm);
    assert!(!core::manifest::contains(&manifest, src));
    ts::return_shared(manifest);
    ts::end(s);
}

#[test]
fun walkup_lists_once_then_haul_is_refcount_only() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    grant_walkup(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    ts::next_tx(&mut s, FREIGHTER);
    let pickup = ts::take_shared_by_id<DockRoster>(&s, pr);
    let pickup_m = ts::take_shared_by_id<Manifest>(&s, pm);
    assert!(core::manifest::contains(&pickup_m, ship));
    assert!(dock_access::grant_walkup_unused(&pickup, ship) == 1);
    assert!(dock_access::grant_haul_refs(&pickup, ship) == 0);
    ts::return_shared(pickup_m);
    ts::return_shared(pickup);

    wf::claim_remainder(&mut s, FREIGHTER, job_id, src, 0);
    grant_haul(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);

    ts::next_tx(&mut s, FREIGHTER);
    let pickup = ts::take_shared_by_id<DockRoster>(&s, pr);
    let pickup_m = ts::take_shared_by_id<Manifest>(&s, pm);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(core::manifest::contains(&pickup_m, ship));
    assert!(dock_access::grant_haul_refs(&pickup, ship) == 1);
    assert!(dock_access::grant_walkup_unused(&pickup, ship) == 1);
    assert!(dock_access::has_dock_held(&job));
    ts::return_shared(job);
    ts::return_shared(pickup_m);
    ts::return_shared(pickup);
    ts::end(s);
}

#[test]
fun release_keeps_list_while_walkup_live() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    grant_walkup(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    wf::claim_remainder(&mut s, FREIGHTER, job_id, src, 0);
    grant_haul(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    release_grant(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm);

    ts::next_tx(&mut s, FREIGHTER);
    let pickup = ts::take_shared_by_id<DockRoster>(&s, pr);
    let pickup_m = ts::take_shared_by_id<Manifest>(&s, pm);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(core::manifest::contains(&pickup_m, ship));
    assert!(dock_access::grant_haul_refs(&pickup, ship) == 0);
    assert!(dock_access::grant_walkup_unused(&pickup, ship) == 1);
    assert!(!dock_access::has_dock_held(&job));
    ts::return_shared(job);
    ts::return_shared(pickup_m);
    ts::return_shared(pickup);
    ts::end(s);
}

#[test]
fun sweep_expired_batch_does_not_need_des_entity() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    grant_walkup(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);

    ts::next_tx(&mut s, STRANGER);
    let mut pickup = ts::take_shared_by_id<DockRoster>(&s, pr);
    let mut pickup_m = ts::take_shared_by_id<Manifest>(&s, pm);
    let clk = clk_at(&mut s, 1_000 + dock_access::walkup_ttl_ms() + 1);
    let cfg = wf::take_cfg(&s);
    dock_access::sweep_expired(&cfg, &mut pickup, &mut pickup_m, vector[ship], &clk);
    clk.destroy_for_testing();
    assert!(!core::manifest::contains(&pickup_m, ship));
    assert!(dock_access::grant_walkup_unused(&pickup, ship) == 0);
    ts::return_shared(cfg);
    ts::return_shared(pickup_m);
    ts::return_shared(pickup);
    let (_dr, _dm) = (dr, dm);
    ts::end(s);
}

#[test]
fun sweep_skips_unexpired() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    grant_walkup(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);

    ts::next_tx(&mut s, STRANGER);
    let mut pickup = ts::take_shared_by_id<DockRoster>(&s, pr);
    let mut pickup_m = ts::take_shared_by_id<Manifest>(&s, pm);
    let clk = clk_at(&mut s, 1_000 + dock_access::walkup_ttl_ms());
    let cfg = wf::take_cfg(&s);
    dock_access::sweep_expired(&cfg, &mut pickup, &mut pickup_m, vector[ship], &clk);
    clk.destroy_for_testing();
    assert!(core::manifest::contains(&pickup_m, ship));
    assert!(dock_access::grant_walkup_unused(&pickup, ship) == 1);
    ts::return_shared(cfg);
    ts::return_shared(pickup_m);
    ts::return_shared(pickup);
    let (_dr, _dm) = (dr, dm);
    ts::end(s);
}

#[test, expected_failure(abort_code = dock_access::EWrongFreighter)]
fun wrong_freighter_cannot_grant_haul() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_bonded(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), 0, 0, option::none(), wf::min_window(),
    );
    accept_bonded(&mut s, job_id, src, dest);
    let stranger_ship = wf::build_hangar(&mut s, 4, STRANGER);
    grant_haul(&mut s, STRANGER, job_id, stranger_ship, pr, pm, dr, dm, 1_000);
    abort 0
}

#[test]
fun convert_walkup_becomes_haul_ref_without_manifest_write() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    grant_walkup(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    ts::next_tx(&mut s, FREIGHTER);
    let j0 = ts::take_shared_by_id<Job>(&s, job_id);
    let bond = pelusium_jobs::qty::slice_bond(job::bond_base(&j0), wf::default_qty(), wf::default_qty());
    ts::return_shared(j0);
    wf::dock_at(&mut s, src, ship);
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), bond);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut pickup = ts::take_shared_by_id<DockRoster>(&s, pr);
    let pickup_m = ts::take_shared_by_id<Manifest>(&s, pm);
    let mut dropoff = ts::take_shared_by_id<DockRoster>(&s, dr);
    let character = ts::take_shared_by_id<Entity>(&s, ship);
    let cap = ts::take_from_sender_by_id<AccessCap>(&s, *option::borrow(&character.access_cap_id()));
    assert!(core::manifest::contains(&pickup_m, ship));
    let clk = clk_at(&mut s, 1_000);
    dock_access::convert_walkup_on_pickup(
        &mut job, &cfg, &mut pickup, &mut dropoff, &character, &cap, &clk, s.ctx(),
    );
    clk.destroy_for_testing();
    assert!(core::manifest::contains(&pickup_m, ship));
    assert!(dock_access::grant_haul_refs(&pickup, ship) == 1);
    assert!(dock_access::grant_walkup_unused(&pickup, ship) == 0);
    assert!(dock_access::has_dock_held(&job));
    ts::return_to_sender(&s, cap);
    ts::return_shared(character);
    ts::return_shared(pickup_m);
    ts::return_shared(pickup);
    ts::return_shared(dropoff);
    ts::return_shared(cfg);
    ts::return_shared(job);
    let _ = dm;
    ts::end(s);
}

#[test, expected_failure(abort_code = dock_access::EGrantOutstanding)]
fun live_grant_blocks_close() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_bonded(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), 0, 0, option::none(), wf::min_window(),
    );
    accept_bonded(&mut s, job_id, src, dest);
    grant_haul(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    ts::next_tx(&mut s, FREIGHTER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    dock_access::assert_no_live_grant(&job);
    abort 0
}

#[test]
fun release_is_noop_without_held() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    release_grant(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm);
    ts::next_tx(&mut s, FREIGHTER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    dock_access::assert_no_live_grant(&job);
    ts::return_shared(job);
    ts::end(s);
}

#[test, expected_failure(abort_code = dock_access::EWalkupCap)]
fun unused_walkup_cap_aborts() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    let mut i = 0;
    while (i < dock_access::max_unused_walkup()) {
        grant_walkup(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
        i = i + 1;
    };
    grant_walkup(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    abort 0
}

#[test, expected_failure(abort_code = dock_access::EAlreadySetup)]
fun second_setup_aborts() {
    let (mut s, src, dest, _ship) = boot();
    setup_rosters(&mut s, src, dest);
    ts::next_tx(&mut s, OWNER);
    let mut registry = ts::take_shared<DockRegistry>(&s);
    let cfg = wf::take_cfg(&s);
    let src_e = ts::take_shared_by_id<Entity>(&s, src);
    let src_cap = ts::take_from_sender_by_id<AccessCap>(&s, *option::borrow(&src_e.access_cap_id()));
    dock_access::setup_roster(&mut registry, &cfg, &src_e, &src_cap, s.ctx());
    abort 0
}

#[test]
fun walkup_does_not_open_a_claim_or_hold_dock() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    grant_walkup(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    ts::next_tx(&mut s, FREIGHTER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(!job::has_claim(&job));
    assert!(job::available(&job) == wf::default_qty());
    assert!(!dock_access::has_dock_held(&job));
    ts::return_shared(job);
    ts::end(s);
}

#[test]
fun version_is_3() {
    assert!(config::package_version() == 3);
}

#[test]
fun second_grant_emits_listed_true() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    grant_walkup(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    wf::claim_remainder(&mut s, FREIGHTER, job_id, src, 0);
    grant_haul(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    let granted = event::events_by_type<DockGranted>();
    let last = &granted[granted.length() - 1];
    assert!(dock_access::granted_listed(last));
    ts::next_tx(&mut s, FREIGHTER);
    let pickup_m = ts::take_shared_by_id<Manifest>(&s, pm);
    assert!(core::manifest::contains(&pickup_m, ship));
    ts::return_shared(pickup_m);
    ts::end(s);
}

#[test]
fun two_freighters_held_and_released_separately() {
    let (mut s, src, dest, ship) = boot();
    let ship_b = wf::build_hangar(&mut s, 4, STRANGER);
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    grant_walkup(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    grant_walkup(&mut s, STRANGER, job_id, ship_b, pr, pm, dr, dm, 1_000);
    ts::next_tx(&mut s, FREIGHTER);
    let j0 = ts::take_shared_by_id<Job>(&s, job_id);
    let half = wf::default_qty() / 2;
    let bond = pelusium_jobs::qty::slice_bond(job::bond_base(&j0), half, wf::default_qty());
    ts::return_shared(j0);
    wf::dock_at(&mut s, src, ship);
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, half, bond);
    wf::dock_at(&mut s, src, ship_b);
    wf::walkup_pickup(&mut s, STRANGER, job_id, src, ship_b, half, bond);

    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut pickup = ts::take_shared_by_id<DockRoster>(&s, pr);
    let mut dropoff = ts::take_shared_by_id<DockRoster>(&s, dr);
    let character = ts::take_shared_by_id<Entity>(&s, ship);
    let cap = ts::take_from_sender_by_id<AccessCap>(&s, *option::borrow(&character.access_cap_id()));
    let clk = clk_at(&mut s, 1_000);
    dock_access::convert_walkup_on_pickup(
        &mut job, &cfg, &mut pickup, &mut dropoff, &character, &cap, &clk, s.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_to_sender(&s, cap);
    ts::return_shared(character);
    ts::return_shared(pickup);
    ts::return_shared(dropoff);
    ts::return_shared(cfg);
    ts::return_shared(job);

    ts::next_tx(&mut s, STRANGER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut pickup = ts::take_shared_by_id<DockRoster>(&s, pr);
    let mut dropoff = ts::take_shared_by_id<DockRoster>(&s, dr);
    let character = ts::take_shared_by_id<Entity>(&s, ship_b);
    let cap = ts::take_from_sender_by_id<AccessCap>(&s, *option::borrow(&character.access_cap_id()));
    let clk = clk_at(&mut s, 1_000);
    dock_access::convert_walkup_on_pickup(
        &mut job, &cfg, &mut pickup, &mut dropoff, &character, &cap, &clk, s.ctx(),
    );
    clk.destroy_for_testing();
    assert!(dock_access::held_has_character(&job, ship));
    assert!(dock_access::held_has_character(&job, ship_b));
    ts::return_to_sender(&s, cap);
    ts::return_shared(character);
    ts::return_shared(pickup);
    ts::return_shared(dropoff);
    ts::return_shared(cfg);
    ts::return_shared(job);

    release_grant(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm);
    ts::next_tx(&mut s, FREIGHTER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    let pickup_m = ts::take_shared_by_id<Manifest>(&s, pm);
    assert!(!dock_access::held_has_character(&job, ship));
    assert!(dock_access::held_has_character(&job, ship_b));
    assert!(core::manifest::contains(&pickup_m, ship_b));
    ts::return_shared(pickup_m);
    ts::return_shared(job);
    let _ = dm;
    ts::end(s);
}

#[test, expected_failure(abort_code = dock_access::EUnauthorized)]
fun stranger_cannot_release_live_grant() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_bonded(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), 0, 0, option::none(), wf::min_window(),
    );
    accept_bonded(&mut s, job_id, src, dest);
    grant_haul(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    release_grant(&mut s, STRANGER, job_id, ship, pr, pm, dr, dm);
    abort 0
}

#[test, expected_failure(abort_code = dock_access::EUnauthorized)]
fun poster_cannot_release_live_grant() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_bonded(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), 0, 0, option::none(), wf::min_window(),
    );
    accept_bonded(&mut s, job_id, src, dest);
    grant_haul(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    release_grant(&mut s, OWNER, job_id, ship, pr, pm, dr, dm);
    abort 0
}

#[test]
fun poster_can_release_after_freighter_not_live() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    grant_walkup(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    ts::next_tx(&mut s, FREIGHTER);
    let j0 = ts::take_shared_by_id<Job>(&s, job_id);
    let bond = pelusium_jobs::qty::slice_bond(job::bond_base(&j0), wf::default_qty(), wf::default_qty());
    ts::return_shared(j0);
    wf::dock_at(&mut s, src, ship);
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), bond);
    wf::undock_from(&mut s, src, ship);
    wf::dock_at(&mut s, dest, ship);
    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut pickup = ts::take_shared_by_id<DockRoster>(&s, pr);
    let mut dropoff = ts::take_shared_by_id<DockRoster>(&s, dr);
    let character = ts::take_shared_by_id<Entity>(&s, ship);
    let cap = ts::take_from_sender_by_id<AccessCap>(&s, *option::borrow(&character.access_cap_id()));
    let clk = clk_at(&mut s, 1_000);
    dock_access::convert_walkup_on_pickup(
        &mut job, &cfg, &mut pickup, &mut dropoff, &character, &cap, &clk, s.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_to_sender(&s, cap);
    ts::return_shared(character);
    ts::return_shared(pickup);
    ts::return_shared(dropoff);
    ts::return_shared(cfg);
    ts::return_shared(job);
    wf::deliver_slice0(&mut s, FREIGHTER, job_id, ship, dest, wf::default_qty());
    release_grant(&mut s, OWNER, job_id, ship, pr, pm, dr, dm);
    ts::next_tx(&mut s, OWNER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(!dock_access::has_dock_held(&job));
    ts::return_shared(job);
    ts::end(s);
}

#[test]
fun recorded_freighter_can_release_while_live() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_bonded(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), 0, 0, option::none(), wf::min_window(),
    );
    accept_bonded(&mut s, job_id, src, dest);
    grant_haul(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    release_grant(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm);
    ts::next_tx(&mut s, FREIGHTER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(!dock_access::has_dock_held(&job));
    ts::return_shared(job);
    ts::end(s);
}

#[test]
fun convert_emits_granted() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    grant_walkup(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);
    ts::next_tx(&mut s, FREIGHTER);
    let j0 = ts::take_shared_by_id<Job>(&s, job_id);
    let bond = pelusium_jobs::qty::slice_bond(job::bond_base(&j0), wf::default_qty(), wf::default_qty());
    ts::return_shared(j0);
    wf::dock_at(&mut s, src, ship);
    wf::walkup_pickup(&mut s, FREIGHTER, job_id, src, ship, wf::default_qty(), bond);
    ts::next_tx(&mut s, FREIGHTER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let cfg = wf::take_cfg(&s);
    let mut pickup = ts::take_shared_by_id<DockRoster>(&s, pr);
    let mut dropoff = ts::take_shared_by_id<DockRoster>(&s, dr);
    let character = ts::take_shared_by_id<Entity>(&s, ship);
    let cap = ts::take_from_sender_by_id<AccessCap>(&s, *option::borrow(&character.access_cap_id()));
    let clk = clk_at(&mut s, 1_000);
    dock_access::convert_walkup_on_pickup(
        &mut job, &cfg, &mut pickup, &mut dropoff, &character, &cap, &clk, s.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_to_sender(&s, cap);
    ts::return_shared(character);
    ts::return_shared(pickup);
    ts::return_shared(dropoff);
    ts::return_shared(cfg);
    ts::return_shared(job);
    let granted = event::events_by_type<DockGranted>();
    let last = &granted[granted.length() - 1];
    assert!(dock_access::granted_listed(last));
    assert!(dock_access::granted_haul_refs(last) == 1);
    assert!(dock_access::granted_walkup_unused(last) == 0);
    let _ = dm;
    ts::end(s);
}

#[test]
fun sweep_emits_and_bounds_character_vector() {
    let (mut s, src, dest, ship) = boot();
    let (pr, pm, dr, dm) = setup_rosters(&mut s, src, dest);
    let job_id = wf::create_drawdown_freight(
        &mut s, OWNER, src, dest, wf::type_a(), wf::default_qty(), wf::default_freight(),
    );
    grant_walkup(&mut s, FREIGHTER, job_id, ship, pr, pm, dr, dm, 1_000);

    ts::next_tx(&mut s, STRANGER);
    let mut pickup = ts::take_shared_by_id<DockRoster>(&s, pr);
    let mut pickup_m = ts::take_shared_by_id<Manifest>(&s, pm);
    let clk = clk_at(&mut s, 1_000 + dock_access::walkup_ttl_ms() + 1);
    let mut padded = vector[];
    let mut i = 0;
    while (i < dock_access::max_sweep()) {
        padded.push_back(object::id_from_address(@0xBEEF));
        i = i + 1;
    };
    padded.push_back(ship);
    let cfg = wf::take_cfg(&s);
    dock_access::sweep_expired(&cfg, &mut pickup, &mut pickup_m, padded, &clk);
    assert!(core::manifest::contains(&pickup_m, ship));
    assert!(dock_access::grant_walkup_unused(&pickup, ship) == 1);
    assert!(event::events_by_type<DockReleased>().is_empty());
    dock_access::sweep_expired(&cfg, &mut pickup, &mut pickup_m, vector[ship], &clk);
    ts::return_shared(cfg);
    clk.destroy_for_testing();
    assert!(!core::manifest::contains(&pickup_m, ship));
    let released = event::events_by_type<DockReleased>();
    assert!(released.length() > 0);
    assert!(dock_access::released_unlisted(&released[released.length() - 1]));
    ts::return_shared(pickup_m);
    ts::return_shared(pickup);
    let (_dr, _dm) = (dr, dm);
    ts::end(s);
}
