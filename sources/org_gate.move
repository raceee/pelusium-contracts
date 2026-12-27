/// Compatible org/team designation on `Job` via a dynamic field.
/// Membership is Armature board membership (`ou::is_governance_member`), live
/// at accept. Staked OUs have no member list and cannot be a gate.
module pelusium_jobs::org_gate;

use armature::capability_vault::CapabilityVault;
use armature::ou::{Self, OU};
use sui::dynamic_field;
use sui::event;
use sui::object::{Self, ID};
use sui::tx_context::{Self, TxContext};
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

/// Restrict Accept to the current board of `org`.
public fun set_org_gate(job: &mut Job, org: &OU, ctx: &TxContext) {
    assert_poster_open(job, ctx);
    assert!(!ou::is_staked(org), EStakedOu);
    write_gate(job, ou::id(org), option::none());
}

/// Restrict Accept to the current board of `team`, a direct SubOU of `org`.
/// `org_vault` must be that organization's capability vault and hold the
/// team's registered controller (nested teams are not a direct child).
public fun set_team_gate(
    job: &mut Job,
    org: &OU,
    team: &OU,
    org_vault: &CapabilityVault,
    ctx: &TxContext,
) {
    assert_poster_open(job, ctx);
    assert!(!ou::is_staked(org), EStakedOu);
    assert!(!ou::is_staked(team), EStakedOu);
    let org_id = ou::id(org);
    let team_id = ou::id(team);
    assert!(org_id != team_id, ETeamIsOrg);
    let control = ou::controller_cap_id(team);
    assert!(option::is_some(control), ETeamNotSubOu);
    assert!(org_vault.ou_id() == org_id, EWrongVault);
    assert!(org_vault.contains(*option::borrow(control)), ETeamNotInOrg);
    write_gate(job, org_id, option::some(team_id));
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

fun designated_ok(job: &Job, sender: address): bool {
    let designated = job::designated_freighter(job);
    option::is_some(&designated) && *option::borrow(&designated) == sender
}

/// Old accept/claim: designated wallet, or ungated job. Org-gated jobs abort.
public(package) fun assert_may_accept(job: &Job, sender: address) {
    if (designated_ok(job, sender)) return;
    if (has_gate(job)) abort EOrgObjectRequired;
    if (option::is_some(&job::designated_freighter(job))) abort ENotDesignated;
}

/// Org/team accept: designated wallet, or current board of the gate OU.
public(package) fun assert_may_accept_unit(job: &Job, sender: address, unit: &OU) {
    if (designated_ok(job, sender)) return;
    if (has_gate(job)) {
        let expected = option::destroy_some(gate_unit(job));
        assert!(ou::id(unit) == expected, EOrgMismatch);
        assert!(ou::is_governance_member(unit, sender), ENotOrgMember);
        return
    };
    if (option::is_some(&job::designated_freighter(job))) abort ENotDesignated;
}
