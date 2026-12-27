#[test_only]
/// Organization / team designation: poster may restrict Accept to the current
/// board of an Armature OU, or to a direct team SubOU. Membership is live at
/// accept. Individual designated_freighter still bypasses the OU object.
/// Seal stays poster + live assigned freighter — membership alone cannot decrypt.
module pelusium_jobs::org_gate_tests;

use armature::capability_vault::{Self, CapabilityVault};
use armature::ou::{Self, OU};
use core::admin_service::AdminACL;
use core::entity::Entity;
use pelusium_jobs::bonded;
use pelusium_jobs::drawdown;
use pelusium_jobs::job::{Self, Job};
use pelusium_jobs::org_gate;
use pelusium_jobs::world_fixtures as wf;
use sui::object::{Self, ID};
use sui::test_scenario as ts;

const OWNER: address = @0x1;
const MEMBER: address = @0x2;
const OTHER: address = @0x3;
const CONTROL: address = @0xca11;

fun boot(): (ts::Scenario, ID, ID) {
    let mut s = ts::begin(wf::admin());
    wf::setup_world(&mut s);
    let src = wf::build_hangar(&mut s, 1, OWNER);
    let dest = wf::build_dropoff(&mut s, 2, OWNER);
    wf::bridge_in(&mut s, src, OWNER, wf::type_a(), wf::default_qty(), 1);
    (s, src, dest)
}

fun post_bonded(s: &mut ts::Scenario, src: ID, dest: ID, designated: Option<address>): ID {
    wf::create_bonded(
        s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), 0, 0, designated, wf::min_window(),
    )
}

fun post_drawdown(s: &mut ts::Scenario, src: ID, dest: ID): ID {
    wf::create_drawdown(
        s, OWNER, src, dest, wf::type_a(), wf::default_qty(),
        wf::default_freight(), 0, 0,
    )
}

fun share_org(s: &mut ts::Scenario, members: vector<address>): ID {
    ts::next_tx(s, OWNER);
    ou::share_board(members, s.ctx())
}

fun share_staked(s: &mut ts::Scenario): ID {
    ts::next_tx(s, OWNER);
    ou::share_staked(s.ctx())
}

fun share_team_under(
    s: &mut ts::Scenario,
    org_id: ID,
    members: vector<address>,
): (ID, ID) {
    ts::next_tx(s, OWNER);
    let control = object::id_from_address(CONTROL);
    let team_id = ou::share_team(control, members, s.ctx());
    let vault_id = capability_vault::share_vault(org_id, vector[control], s.ctx());
    (team_id, vault_id)
}

fun set_org(s: &mut ts::Scenario, job_id: ID, org_id: ID) {
    ts::next_tx(s, OWNER);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let org = ts::take_shared_by_id<OU>(s, org_id);
    org_gate::set_org_gate(&mut job, &org, s.ctx());
    ts::return_shared(org);
    ts::return_shared(job);
}

fun set_team(s: &mut ts::Scenario, job_id: ID, org_id: ID, team_id: ID, vault_id: ID) {
    ts::next_tx(s, OWNER);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let org = ts::take_shared_by_id<OU>(s, org_id);
    let team = ts::take_shared_by_id<OU>(s, team_id);
    let vault = ts::take_shared_by_id<CapabilityVault>(s, vault_id);
    org_gate::set_team_gate(&mut job, &org, &team, &vault, s.ctx());
    ts::return_shared(vault);
    ts::return_shared(team);
    ts::return_shared(org);
    ts::return_shared(job);
}

fun accept_plain(s: &mut ts::Scenario, job_id: ID, src: ID, dest: ID, who: address) {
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

fun accept_org(s: &mut ts::Scenario, job_id: ID, src: ID, dest: ID, unit_id: ID, who: address) {
    ts::next_tx(s, who);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let cfg = wf::take_cfg(s);
    let mut exposure = wf::take_exposure(s);
    let acl = ts::take_shared<AdminACL>(s);
    let source = ts::take_shared_by_id<Entity>(s, src);
    let dest_e = ts::take_shared_by_id<Entity>(s, dest);
    let unit = ts::take_shared_by_id<OU>(s, unit_id);
    let clk = sui::clock::create_for_testing(s.ctx());
    let need = job::terms_required_bond(job::terms(&job));
    bonded::accept_for_org(
        &mut job, &cfg, &mut exposure, option::none(), &acl, &source, &dest_e,
        &unit, wf::mint_sui(need, s.ctx()), &clk, s.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_shared(unit);
    ts::return_shared(acl);
    ts::return_shared(source);
    ts::return_shared(dest_e);
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

fun claim_plain(s: &mut ts::Scenario, job_id: ID, src: ID, who: address) {
    ts::next_tx(s, who);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let cfg = wf::take_cfg(s);
    let mut exposure = wf::take_exposure(s);
    let acl = ts::take_shared<AdminACL>(s);
    let source = ts::take_shared_by_id<Entity>(s, src);
    let clk = sui::clock::create_for_testing(s.ctx());
    let q = job::available(&job);
    let need = pelusium_jobs::qty::claim_bond(
        job::freight_funded(&job), job::bond_base(&job), q, job::total(&job),
        job::terms_claim_bond_bps(job::terms(&job)),
        job::terms_claim_bond_floor(job::terms(&job)),
    );
    drawdown::claim_remainder(
        &mut job, &cfg, &mut exposure, option::none(), &acl, &source,
        wf::mint_sui(need, s.ctx()), 0, &clk, s.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_shared(acl);
    ts::return_shared(source);
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

fun claim_org(s: &mut ts::Scenario, job_id: ID, src: ID, unit_id: ID, who: address) {
    ts::next_tx(s, who);
    let mut job = ts::take_shared_by_id<Job>(s, job_id);
    let cfg = wf::take_cfg(s);
    let mut exposure = wf::take_exposure(s);
    let acl = ts::take_shared<AdminACL>(s);
    let source = ts::take_shared_by_id<Entity>(s, src);
    let unit = ts::take_shared_by_id<OU>(s, unit_id);
    let clk = sui::clock::create_for_testing(s.ctx());
    let q = job::available(&job);
    let need = pelusium_jobs::qty::claim_bond(
        job::freight_funded(&job), job::bond_base(&job), q, job::total(&job),
        job::terms_claim_bond_bps(job::terms(&job)),
        job::terms_claim_bond_floor(job::terms(&job)),
    );
    drawdown::claim_remainder_for_org(
        &mut job, &cfg, &mut exposure, option::none(), &acl, &source, &unit,
        wf::mint_sui(need, s.ctx()), 0, &clk, s.ctx(),
    );
    clk.destroy_for_testing();
    ts::return_shared(unit);
    ts::return_shared(acl);
    ts::return_shared(source);
    ts::return_shared(exposure);
    ts::return_shared(cfg);
    ts::return_shared(job);
}

fun approve_seal(s: &mut ts::Scenario, who: address, job_id: ID) {
    ts::next_tx(s, who);
    let job = ts::take_shared_by_id<Job>(s, job_id);
    let id = job::seal_identity(&job);
    job::seal_approve(id, &job, s.ctx());
    ts::return_shared(job);
}

#[test]
fun ungated_job_still_accepts() {
    let (mut s, src, dest) = boot();
    let job_id = post_bonded(&mut s, src, dest, option::none());
    accept_plain(&mut s, job_id, src, dest, MEMBER);
    ts::end(s);
}

/// Restriction must exist in the same transaction that shares the job.
#[test]
fun org_gate_present_when_job_is_shared() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = wf::create_bonded_for_org(&mut s, OWNER, src, dest, org_id, option::none());
    ts::next_tx(&mut s, OWNER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(org_gate::has_gate(&job));
    assert!(option::destroy_some(org_gate::designated_org(&job)) == org_id);
    assert!(option::is_none(&org_gate::designated_team(&job)));
    ts::return_shared(job);
    ts::end(s);
}

#[test, expected_failure(abort_code = org_gate::EOrgObjectRequired)]
fun outsider_cannot_accept_job_created_for_org() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = wf::create_bonded_for_org(&mut s, OWNER, src, dest, org_id, option::none());
    accept_plain(&mut s, job_id, src, dest, OTHER);
    ts::end(s);
}

#[test]
fun member_accepts_job_created_for_org() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = wf::create_bonded_for_org(&mut s, OWNER, src, dest, org_id, option::none());
    accept_org(&mut s, job_id, src, dest, org_id, MEMBER);
    ts::end(s);
}

#[test]
fun team_gate_present_when_job_is_shared() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[OWNER]);
    let (team_id, vault_id) = share_team_under(&mut s, org_id, vector[MEMBER]);
    let job_id = wf::create_bonded_for_team(
        &mut s, OWNER, src, dest, org_id, team_id, vault_id, option::none(),
    );
    ts::next_tx(&mut s, OWNER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(org_gate::has_gate(&job));
    assert!(option::destroy_some(org_gate::gate_unit(&job)) == team_id);
    ts::return_shared(job);
    ts::end(s);
}

#[test]
fun drawdown_org_gate_present_from_create() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = wf::create_drawdown_for_org(&mut s, OWNER, src, dest, org_id);
    ts::next_tx(&mut s, OWNER);
    let job = ts::take_shared_by_id<Job>(&s, job_id);
    assert!(org_gate::has_gate(&job));
    ts::return_shared(job);
    ts::end(s);
}

#[test, expected_failure(abort_code = org_gate::EStakedOu)]
fun staked_org_create_aborts() {
    let (mut s, src, dest) = boot();
    let org_id = share_staked(&mut s);
    wf::create_bonded_for_org(&mut s, OWNER, src, dest, org_id, option::none());
    ts::end(s);
}

#[test]
fun org_member_accepts_for_org() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = post_bonded(&mut s, src, dest, option::none());
    set_org(&mut s, job_id, org_id);
    accept_org(&mut s, job_id, src, dest, org_id, MEMBER);
    ts::end(s);
}

#[test, expected_failure(abort_code = org_gate::ENotOrgMember)]
fun non_member_aborts() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = post_bonded(&mut s, src, dest, option::none());
    set_org(&mut s, job_id, org_id);
    accept_org(&mut s, job_id, src, dest, org_id, OTHER);
    ts::end(s);
}

#[test, expected_failure(abort_code = org_gate::EOrgObjectRequired)]
fun old_accept_cannot_bypass_org_gate() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = post_bonded(&mut s, src, dest, option::none());
    set_org(&mut s, job_id, org_id);
    accept_plain(&mut s, job_id, src, dest, MEMBER);
    ts::end(s);
}

#[test]
fun designated_freighter_accepts_without_ou() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = post_bonded(&mut s, src, dest, option::some(OTHER));
    set_org(&mut s, job_id, org_id);
    accept_plain(&mut s, job_id, src, dest, OTHER);
    ts::end(s);
}

#[test]
fun org_member_accepts_when_other_wallet_is_designated() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = post_bonded(&mut s, src, dest, option::some(OTHER));
    set_org(&mut s, job_id, org_id);
    accept_org(&mut s, job_id, src, dest, org_id, MEMBER);
    ts::end(s);
}

#[test]
fun team_member_accepts_team_gate() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[OWNER]);
    let (team_id, vault_id) = share_team_under(&mut s, org_id, vector[MEMBER]);
    let job_id = post_bonded(&mut s, src, dest, option::none());
    set_team(&mut s, job_id, org_id, team_id, vault_id);
    accept_org(&mut s, job_id, src, dest, team_id, MEMBER);
    ts::end(s);
}

#[test, expected_failure(abort_code = org_gate::ENotOrgMember)]
fun org_board_cannot_accept_team_gate() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[OWNER]);
    let (team_id, vault_id) = share_team_under(&mut s, org_id, vector[MEMBER]);
    let job_id = post_bonded(&mut s, src, dest, option::none());
    set_team(&mut s, job_id, org_id, team_id, vault_id);
    accept_org(&mut s, job_id, src, dest, team_id, OWNER);
    ts::end(s);
}

#[test, expected_failure(abort_code = org_gate::EOrgMismatch)]
fun org_object_rejected_on_team_gate() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let (team_id, vault_id) = share_team_under(&mut s, org_id, vector[MEMBER]);
    let job_id = post_bonded(&mut s, src, dest, option::none());
    set_team(&mut s, job_id, org_id, team_id, vault_id);
    accept_org(&mut s, job_id, src, dest, org_id, MEMBER);
    ts::end(s);
}

#[test, expected_failure(abort_code = org_gate::ETeamNotInOrg)]
fun team_from_other_org_aborts_at_set() {
    let (mut s, src, dest) = boot();
    let org_a = share_org(&mut s, vector[OWNER]);
    let org_b = share_org(&mut s, vector[OWNER]);
    let (team_id, _vault_b) = share_team_under(&mut s, org_b, vector[MEMBER]);
    ts::next_tx(&mut s, OWNER);
    let vault_a = capability_vault::share_vault(org_a, vector[], s.ctx());
    let job_id = post_bonded(&mut s, src, dest, option::none());
    set_team(&mut s, job_id, org_a, team_id, vault_a);
    ts::end(s);
}

#[test, expected_failure(abort_code = org_gate::EStakedOu)]
fun staked_org_aborts_at_set() {
    let (mut s, src, dest) = boot();
    let org_id = share_staked(&mut s);
    let job_id = post_bonded(&mut s, src, dest, option::none());
    set_org(&mut s, job_id, org_id);
    ts::end(s);
}

#[test, expected_failure(abort_code = org_gate::ETeamNotSubOu)]
fun non_subou_as_team_aborts() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[OWNER]);
    let other_org = share_org(&mut s, vector[MEMBER]);
    ts::next_tx(&mut s, OWNER);
    let control = object::id_from_address(CONTROL);
    let vault_id = capability_vault::share_vault(org_id, vector[control], s.ctx());
    let job_id = post_bonded(&mut s, src, dest, option::none());
    set_team(&mut s, job_id, org_id, other_org, vault_id);
    ts::end(s);
}

#[test, expected_failure(abort_code = org_gate::ENotOrgMember)]
fun removed_member_cannot_accept() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER, OWNER]);
    let job_id = post_bonded(&mut s, src, dest, option::none());
    set_org(&mut s, job_id, org_id);
    ts::next_tx(&mut s, OWNER);
    let mut org = ts::take_shared_by_id<OU>(&s, org_id);
    ou::remove_member(&mut org, MEMBER);
    ts::return_shared(org);
    accept_org(&mut s, job_id, src, dest, org_id, MEMBER);
    ts::end(s);
}

#[test, expected_failure(abort_code = org_gate::ENotPoster)]
fun stranger_cannot_set_gate() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = post_bonded(&mut s, src, dest, option::none());
    ts::next_tx(&mut s, OTHER);
    let mut job = ts::take_shared_by_id<Job>(&s, job_id);
    let org = ts::take_shared_by_id<OU>(&s, org_id);
    org_gate::set_org_gate(&mut job, &org, s.ctx());
    ts::return_shared(org);
    ts::return_shared(job);
    ts::end(s);
}

#[test]
fun drawdown_member_claims_for_org() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = post_drawdown(&mut s, src, dest);
    set_org(&mut s, job_id, org_id);
    claim_org(&mut s, job_id, src, org_id, MEMBER);
    ts::end(s);
}

#[test, expected_failure(abort_code = org_gate::EOrgObjectRequired)]
fun drawdown_old_claim_cannot_bypass() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = post_drawdown(&mut s, src, dest);
    set_org(&mut s, job_id, org_id);
    claim_plain(&mut s, job_id, src, MEMBER);
    ts::end(s);
}

#[test, expected_failure(abort_code = job::ENotSealApprover)]
fun org_member_cannot_seal_before_accept() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = post_bonded(&mut s, src, dest, option::none());
    set_org(&mut s, job_id, org_id);
    approve_seal(&mut s, MEMBER, job_id);
    ts::end(s);
}

#[test]
fun org_member_can_seal_after_accept() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = post_bonded(&mut s, src, dest, option::none());
    set_org(&mut s, job_id, org_id);
    accept_org(&mut s, job_id, src, dest, org_id, MEMBER);
    approve_seal(&mut s, MEMBER, job_id);
    ts::end(s);
}

#[test, expected_failure(abort_code = org_gate::EAlreadyGated)]
fun cannot_set_gate_twice() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = post_bonded(&mut s, src, dest, option::none());
    set_org(&mut s, job_id, org_id);
    set_org(&mut s, job_id, org_id);
    ts::end(s);
}

#[test, expected_failure(abort_code = org_gate::EHasAssignment)]
fun cannot_set_gate_after_accept() {
    let (mut s, src, dest) = boot();
    let org_id = share_org(&mut s, vector[MEMBER]);
    let job_id = post_bonded(&mut s, src, dest, option::none());
    accept_plain(&mut s, job_id, src, dest, MEMBER);
    set_org(&mut s, job_id, org_id);
    ts::end(s);
}
