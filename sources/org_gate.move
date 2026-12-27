/// Compatible org/team designation on `Job` via a dynamic field.
/// Membership is live Armature board membership (`ou::is_governance_member`)
/// of the gate unit or a current descendant SubOU. Parent-child is the live
/// vault proof: parent `CapabilityVault` holds the child's `controller_cap_id`.
/// Client-supplied ids are not trusted; each hop is checked against those objects.
/// Staked OUs have no member list and cannot be a gate.
module pelusium_jobs::org_gate;

use armature::capability_vault::CapabilityVault;
use armature::ou::{Self, OU};
use core::access_cap::AccessCap;
use core::entity::Entity;
use sui::clock::Clock;
use sui::coin::{Self, Coin};
use sui::dynamic_field;
use sui::event;
use sui::object::ID;
use sui::sui::SUI;
use sui::tx_context::{Self, TxContext};
use variant::variant::Variant;
use pelusium_jobs::config::Config;
use pelusium_jobs::job::{Self, Job};

const ORG_GATE_DF: vector<u8> = b"org_gate_v1";

#[error(code = 0)]
const ENotPoster: vector<u8> = b"only the poster may set this organization gate";
#[error(code = 1)]
const ETerminal: vector<u8> = b"job is already terminal";
#[error(code = 2)]
const EHasClaim: vector<u8> = b"live exclusive claim blocks this action";
#[error(code = 3)]
const EHasAssignment: vector<u8> = b"assigned BondedHaul cannot change this gate";
#[error(code = 4)]
const EStakedOu: vector<u8> = b"this organization has no member list";
#[error(code = 5)]
const ETeamNotSubOu: vector<u8> = b"team must be a nested unit of the organization";
#[error(code = 6)]
const ETeamNotInOrg: vector<u8> = b"team is not a unit of this organization";
#[error(code = 7)]
const EWrongVault: vector<u8> = b"vault does not belong to this organization";
#[error(code = 8)]
const EOrgMismatch: vector<u8> = b"organization object does not match this job";
#[error(code = 9)]
const EOrgObjectRequired: vector<u8> =
    b"this job is restricted to an organization; pass that organization";
#[error(code = 10)]
const ENotOrgMember: vector<u8> =
    b"sender is not a current member of the designated organization";
#[error(code = 11)]
const EAlreadyGated: vector<u8> = b"organization gate is already set";
#[error(code = 12)]
const ETeamIsOrg: vector<u8> = b"team must be different from the organization";
#[error(code = 13)]
const ENotOpen: vector<u8> = b"organization gate can only be set while the job is Open";
#[error(code = 14)]
const ENotDesignated: vector<u8> = b"only the designated freighter may accept";
#[error(code = 15)]
const EAncestryTooDeep: vector<u8> = b"organization ancestry is too deep";
#[error(code = 16)]
const EAncestryIncomplete: vector<u8> = b"team designation needs a parent hop to the organization";

const MAX_ANCESTRY_HOPS: u8 = 16;

/// Hot-potato proof that `descendant` sits at or under `ancestor` in the
/// current Armature parent-child tree. `ancestry_start` is the unit itself;
/// `ancestry_extend` walks toward the root using live vault membership.
public struct Ancestry {
    descendant: ID,
    ancestor: ID,
    hops: u8,
}

public struct OrgGate has store, copy, drop {
    org: ID,
    team: Option<ID>,
}

public struct OrgGateSet has copy, drop {
    job_id: ID,
    org: ID,
    team: Option<ID>,
}

fun assert_poster_open(job: &Job, ctx: &TxContext) {
    assert!(tx_context::sender(ctx) == job::poster(job), ENotPoster);
    assert!(!job::is_terminal(job), ETerminal);
    assert!(!job::has_claim(job), EHasClaim);
    assert!(!job::has_assignment(job), EHasAssignment);
    assert!(job::status(job) == job::status_open(), ENotOpen);
    assert!(!has_gate(job), EAlreadyGated);
}

fun write_gate(job: &mut Job, org: ID, team: Option<ID>) {
    dynamic_field::add(job::uid_mut(job), ORG_GATE_DF, OrgGate { org, team });
    event::emit(OrgGateSet { job_id: job::id(job), org, team });
}

fun take_goods(goods: &mut Option<Coin<SUI>>, ctx: &mut TxContext): Coin<SUI> {
    if (option::is_some(goods)) { option::extract(goods) } else { coin::zero(ctx) }
}

fun share_org_gated(mut job: Job, org: &OU, ctx: &TxContext) {
    set_org_gate(&mut job, org, ctx);
    job::share_created(job);
}

fun share_team_gated(mut job: Job, org: &OU, team: &OU, ancestry: Ancestry, ctx: &TxContext) {
    set_team_gate(&mut job, org, team, ancestry, ctx);
    job::share_created(job);
}

/// Proof that `unit` is its own ancestor (direct member of that unit).
public fun ancestry_start(unit: &OU): Ancestry {
    let id = ou::id(unit);
    Ancestry { descendant: id, ancestor: id, hops: 0 }
}

/// One live parent hop: `parent_vault` belongs to `parent` and currently
/// holds `child`'s controller cap. The incoming proof's ancestor must be `child`.
public fun ancestry_extend(
    proof: Ancestry,
    parent: &OU,
    parent_vault: &CapabilityVault,
    child: &OU,
): Ancestry {
    assert!(proof.hops < MAX_ANCESTRY_HOPS, EAncestryTooDeep);
    assert!(ou::id(child) == proof.ancestor, EOrgMismatch);
    assert!(!ou::is_staked(parent), EStakedOu);
    assert!(!ou::is_staked(child), EStakedOu);
    let control = ou::controller_cap_id(child);
    assert!(option::is_some(control), ETeamNotSubOu);
    assert!(parent_vault.ou_id() == ou::id(parent), EWrongVault);
    assert!(parent_vault.contains(*option::borrow(control)), ETeamNotInOrg);
    let Ancestry { descendant, ancestor: _, hops } = proof;
    Ancestry {
        descendant,
        ancestor: ou::id(parent),
        hops: hops + 1,
    }
}

fun destroy_ancestry(proof: Ancestry) {
    let Ancestry { descendant: _, ancestor: _, hops: _ } = proof;
}

fun assert_team_under_org(org: &OU, team: &OU, proof: Ancestry) {
    assert!(ou::id(team) != ou::id(org), ETeamIsOrg);
    assert!(ou::id(team) == proof.descendant, EOrgMismatch);
    assert!(ou::id(org) == proof.ancestor, EOrgMismatch);
    assert!(proof.hops >= 1, EAncestryIncomplete);
    destroy_ancestry(proof);
}

/// Restrict Accept to the current board of `org` and every current descendant team.
public fun set_org_gate(job: &mut Job, org: &OU, ctx: &TxContext) {
    assert_poster_open(job, ctx);
    assert!(!ou::is_staked(org), EStakedOu);
    write_gate(job, ou::id(org), option::none());
}

/// Restrict Accept to `team` and its current descendant subteams. `ancestry`
/// must prove `team` sits under `org` via live vault hops (direct child is one hop).
public fun set_team_gate(
    job: &mut Job,
    org: &OU,
    team: &OU,
    ancestry: Ancestry,
    ctx: &TxContext,
) {
    assert_poster_open(job, ctx);
    assert!(!ou::is_staked(org), EStakedOu);
    assert!(!ou::is_staked(team), EStakedOu);
    assert_team_under_org(org, team, ancestry);
    write_gate(job, ou::id(org), option::some(ou::id(team)));
}

/// Drawdown create with an organization gate. Gate is set before share, so
/// abort cannot leave an unrestricted job.
public fun create_job_for_org(
    cfg: &mut Config,
    freight: Coin<SUI>,
    mut goods: Option<Coin<SUI>>,
    source: &Entity,
    source_cap: &AccessCap,
    dest: &Entity,
    dest_cap: &AccessCap,
    variant: &Variant,
    type_id: u64,
    total_qty: u64,
    allow_partial: bool,
    deadline_ms: u64,
    min_slice: u64,
    collateral_mist: u64,
    org: &OU,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let goods_coin = take_goods(&mut goods, ctx);
    option::destroy_none(goods);
    share_org_gated(
        job::create_inner(
            cfg, freight, goods_coin, source, source_cap, dest, dest_cap,
            variant, type_id, total_qty, allow_partial, option::none(), 0, deadline_ms, min_slice,
            job::mode_drawdown(), option::none(), collateral_mist, clock, ctx,
        ),
        org,
        ctx,
    );
}

/// Drawdown create restricted to `team` and its descendant subteams.
public fun create_job_for_team(
    cfg: &mut Config,
    freight: Coin<SUI>,
    mut goods: Option<Coin<SUI>>,
    source: &Entity,
    source_cap: &AccessCap,
    dest: &Entity,
    dest_cap: &AccessCap,
    variant: &Variant,
    type_id: u64,
    total_qty: u64,
    allow_partial: bool,
    deadline_ms: u64,
    min_slice: u64,
    collateral_mist: u64,
    org: &OU,
    team: &OU,
    ancestry: Ancestry,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let goods_coin = take_goods(&mut goods, ctx);
    option::destroy_none(goods);
    share_team_gated(
        job::create_inner(
            cfg, freight, goods_coin, source, source_cap, dest, dest_cap,
            variant, type_id, total_qty, allow_partial, option::none(), 0, deadline_ms, min_slice,
            job::mode_drawdown(), option::none(), collateral_mist, clock, ctx,
        ),
        org,
        team,
        ancestry,
        ctx,
    );
}

/// BondedHaul create with an organization gate. Gate is set before share.
public fun create_single_haul_job_for_org(
    cfg: &mut Config,
    freight: Coin<SUI>,
    mut goods: Option<Coin<SUI>>,
    source: &Entity,
    source_cap: &AccessCap,
    dest: &Entity,
    dest_cap: &AccessCap,
    variant: &Variant,
    type_id: u64,
    total_qty: u64,
    designated: Option<address>,
    sla_ms: u64,
    deadline_ms: u64,
    collateral_mist: u64,
    org: &OU,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let goods_coin = take_goods(&mut goods, ctx);
    option::destroy_none(goods);
    share_org_gated(
        job::create_inner(
            cfg, freight, goods_coin, source, source_cap, dest, dest_cap,
            variant, type_id, total_qty, false, designated, sla_ms, deadline_ms, total_qty,
            job::mode_bonded(), option::none(), collateral_mist, clock, ctx,
        ),
        org,
        ctx,
    );
}

/// BondedHaul create restricted to `team` and its descendant subteams.
public fun create_single_haul_job_for_team(
    cfg: &mut Config,
    freight: Coin<SUI>,
    mut goods: Option<Coin<SUI>>,
    source: &Entity,
    source_cap: &AccessCap,
    dest: &Entity,
    dest_cap: &AccessCap,
    variant: &Variant,
    type_id: u64,
    total_qty: u64,
    designated: Option<address>,
    sla_ms: u64,
    deadline_ms: u64,
    collateral_mist: u64,
    org: &OU,
    team: &OU,
    ancestry: Ancestry,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let goods_coin = take_goods(&mut goods, ctx);
    option::destroy_none(goods);
    share_team_gated(
        job::create_inner(
            cfg, freight, goods_coin, source, source_cap, dest, dest_cap,
            variant, type_id, total_qty, false, designated, sla_ms, deadline_ms, total_qty,
            job::mode_bonded(), option::none(), collateral_mist, clock, ctx,
        ),
        org,
        team,
        ancestry,
        ctx,
    );
}

public fun has_gate(job: &Job): bool {
    dynamic_field::exists_(job::uid_ref(job), ORG_GATE_DF)
}

fun borrow_gate(job: &Job): OrgGate {
    *dynamic_field::borrow<vector<u8>, OrgGate>(job::uid_ref(job), ORG_GATE_DF)
}

public fun designated_org(job: &Job): Option<ID> {
    if (!has_gate(job)) {
        option::none()
    } else {
        option::some(borrow_gate(job).org)
    }
}

public fun designated_team(job: &Job): Option<ID> {
    if (!has_gate(job)) {
        option::none()
    } else {
        borrow_gate(job).team
    }
}

public fun gate_unit(job: &Job): Option<ID> {
    if (!has_gate(job)) {
        option::none()
    } else {
        let g = borrow_gate(job);
        if (option::is_some(&g.team)) {
            g.team
        } else {
            option::some(g.org)
        }
    }
}

/// Named freighter is exclusive: only that wallet may take the job.
/// Returns true when a designated wallet is set and `sender` is that wallet.
fun assert_designated_exclusive(job: &Job, sender: address): bool {
    let designated = job::designated_freighter(job);
    if (option::is_none(&designated)) return false;
    assert!(*option::borrow(&designated) == sender, ENotDesignated);
    true
}

/// Old accept/claim/walk-up: designated wallet, or ungated job. Org-gated jobs abort.
public(package) fun assert_may_accept(job: &Job, sender: address) {
    if (assert_designated_exclusive(job, sender)) return;
    if (has_gate(job)) abort EOrgObjectRequired;
}

/// Org/team take: designated wallet, or current member of `unit` whose
/// ancestry ancestor is the gate (the team if set, else the organization).
public(package) fun assert_may_accept_unit(
    job: &Job,
    sender: address,
    unit: &OU,
    ancestry: Ancestry,
) {
    if (assert_designated_exclusive(job, sender)) {
        destroy_ancestry(ancestry);
        return
    };
    if (has_gate(job)) {
        let expected = option::destroy_some(gate_unit(job));
        assert!(ou::id(unit) == ancestry.descendant, EOrgMismatch);
        assert!(ancestry.ancestor == expected, EOrgMismatch);
        assert!(ou::is_governance_member(unit, sender), ENotOrgMember);
        destroy_ancestry(ancestry);
        return
    };
    destroy_ancestry(ancestry);
}

public(package) fun destroy_ancestry_for_pickup(proof: Ancestry) {
    destroy_ancestry(proof);
}
