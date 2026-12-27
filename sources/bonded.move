/// BondedHaul accept / reclaim. Sticky UNUSED_EXPIRED / LIVE_REVOKED and the
/// SLA+72h reclaim grace live here only (v2 M-1). Drawdown never calls this.
module pelusium_jobs::bonded;

use armature::ou::OU;
use core::admin_service::AdminACL;
use core::entity::Entity;
use sui::clock::{Self, Clock};
use sui::coin::{Self, Coin};
use sui::object;
use sui::sui::SUI;
use sui::tx_context::{Self, TxContext};
use pelusium_jobs::approval;
use pelusium_jobs::config::{Self, Config};
use pelusium_jobs::courier_trust::{Self, CourierExposure, VerifiedTrust};
use pelusium_jobs::events;
use pelusium_jobs::forfeit;
use pelusium_jobs::job::{Self, Job};
use pelusium_jobs::org_gate::{Self, Ancestry};
use pelusium_jobs::proofs;
use pelusium_jobs::qty;

#[error(code = 0)]
const ENotBonded: vector<u8> = b"this path is BondedHaul only";
#[error(code = 1)]
const EHasAssignment: vector<u8> = b"job is already assigned";
#[error(code = 2)]
const ENoAssignment: vector<u8> = b"job is not assigned";
#[error(code = 3)]
const EWrongBond: vector<u8> = b"assignment bond is not the required amount";
#[error(code = 4)]
const ETooEarly: vector<u8> = b"unpicked reclaim is not yet due";
#[error(code = 5)]
const EInCustody: vector<u8> = b"cannot reclaim after pickup";
#[error(code = 6)]
#[allow(unused_const)]
const EDesignated: vector<u8> = b"only the designated freighter may accept";
#[error(code = 7)]
const ETerminal: vector<u8> = b"job is already terminal";
#[error(code = 8)]
const EWrongTrust: vector<u8> = b"missing or wrong courier trust";
#[error(code = 9)]
const EWrongFreighter: vector<u8> = b"sender is not the assigned freighter";
#[error(code = 10)]
const EWrongSource: vector<u8> = b"source entity is not the job source SSU";
#[error(code = 11)]
const EAlreadyChallenged: vector<u8> =
    b"a source-missing challenge was already opened for this assignment";
#[error(code = 12)]
const ENoChallenge: vector<u8> = b"no open source-missing challenge";
#[error(code = 13)]
const EAfterDeadline: vector<u8> =
    b"source-missing challenge must be opened before the unpicked reclaim deadline";

public fun accept(
    job: &mut Job,
    cfg: &Config,
    exposure: &mut CourierExposure,
    trust: Option<VerifiedTrust>,
    acl: &AdminACL,
    source: &Entity,
    dest: &Entity,
    bond: Coin<SUI>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let freighter = tx_context::sender(ctx);
    org_gate::assert_may_accept(job, freighter);
    accept_body(job, cfg, exposure, trust, acl, source, dest, bond, clock, ctx)
}

public fun accept_for_org(
    job: &mut Job,
    cfg: &Config,
    exposure: &mut CourierExposure,
    trust: Option<VerifiedTrust>,
    acl: &AdminACL,
    source: &Entity,
    dest: &Entity,
    org: &OU,
    ancestry: Ancestry,
    bond: Coin<SUI>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let freighter = tx_context::sender(ctx);
    org_gate::assert_may_accept_unit(job, freighter, org, ancestry);
    accept_body(job, cfg, exposure, trust, acl, source, dest, bond, clock, ctx)
}

fun accept_body(
    job: &mut Job,
    cfg: &Config,
    exposure: &mut CourierExposure,
    mut trust: Option<VerifiedTrust>,
    acl: &AdminACL,
    source: &Entity,
    dest: &Entity,
    bond: Coin<SUI>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    config::assert_accept_not_paused(cfg);
    job::assert_config(job, cfg);
    assert!(job::is_bonded(job), ENotBonded);
    assert!(!job::is_terminal(job), ETerminal);
    assert!(!job::has_assignment(job), EHasAssignment);
    job::clear_source_missing(job);
    let freighter = tx_context::sender(ctx);
    proofs::assert_not_self_dealing(
        freighter,
        job::poster(job),
        job::seller(job),
        job::proofs_source_prover(job),
        job::proofs_dest_prover(job),
        acl,
    );
    proofs::assert_source_unchanged(source, job::source_ssu(job), job::proofs_source_cap_id(job));
    proofs::assert_dest_unchanged(dest, job::dest_ssu(job), job::proofs_dest_cap_id(job));
    let need = job::terms_required_bond(job::terms(job));
    assert!(coin::value(&bond) == need, EWrongBond);
    let q = job::total(job);
    let trust_value = qty::trust_value(job::freight_funded(job), job::goods_funded(job), q, q);
    let admitted = admit(job, exposure, &mut trust, freighter, trust_value);
    let _ = trust;
    let now = clock::timestamp_ms(clock);
    let sla = now + job::terms_sla_ms(job::terms(job));
    let a = job::new_assignment(freighter, coin::into_balance(bond), now, sla);
    job::add_bond_held(job, need);
    if (admitted > 0) { job::add_trust_outstanding(job, admitted); };
    option::fill(job::assignment_mut(job), a);
    job::set_status(job, job::status_assigned());
    events::emit_accepted(job::id(job), freighter, need, sla);
}

/// After the unpicked reclaim deadline, poster (or anyone) reclaims. Bond
/// forfeits to treasury only when `should_forfeit_resting_bid_unpicked_bond`
/// (r2–r7). Source-blocked assignments always return the bond. Does not
/// require the assignee's dock grant to be gone first; after reclaim the
/// assignee is no longer live, so anyone can `release_dock_for_job`.
public fun reclaim_unpicked(
    job: &mut Job,
    cfg: &mut Config,
    exposure: &mut CourierExposure,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    config::assert_exit_allowed(cfg);
    job::assert_config(job, cfg);
    assert!(job::is_bonded(job), ENotBonded);
    assert!(!job::is_terminal(job), ETerminal);
    assert!(job::status(job) == job::status_assigned(), ENoAssignment);
    assert!(job::has_assignment(job), ENoAssignment);
    assert!(job::in_custody(job) == 0 && job::active_slices(job) == 0, EInCustody);
    let now = clock::timestamp_ms(clock);
    let deadline = approval::unpicked_reclaim_deadline_ms(job, clock);
    assert!(deadline > 0 && now > deadline, ETooEarly);
    if (job::has_source_missing(job)) {
        let a = option::borrow(job::assignment_ref(job));
        assert!(job::source_missing_claim_id(job) == 0, ENoAssignment);
        assert!(
            job::source_missing_freighter(job) == job::assignment_freighter(a),
            EWrongFreighter,
        );
    };
    if (job::has_unrefuted_source_missing(job)) {
        let opened = job::source_missing_opened_at(job);
        assert!(now >= opened + job::terms_fix_window(job::terms(job)), ETooEarly);
    };
    let mut a = option::extract(job::assignment_mut(job));
    let freighter = job::assignment_freighter(&a);
    let blocked = job::assignment_blocked_at(&a) > 0
        || job::source_missing_mature(job, now, job::terms_fix_window(job::terms(job)));
    let forfeit_it = !blocked && approval::should_forfeit_resting_bid_unpicked_bond(job, cfg, clock);
    let bond = job::extract_assignment_bond(&mut a);
    let amt = if (forfeit_it) {
        forfeit::forfeit_unpicked_to_treasury(bond, job::terms_treasury(job::terms(job)), ctx)
    } else {
        forfeit::return_bond(bond, freighter, ctx)
    };
    job::sub_bond_held(job, amt);
    let trust = qty::trust_value(
        job::freight_funded(job), job::goods_funded(job), job::total(job), job::total(job),
    );
    let admitted = if (job::terms_trust_exposure_id(job::terms(job)) == object::id_from_address(@0x0)) {
        0
    } else { trust };
    job::queue_release(job, freighter, admitted);
    job::clear_source_missing(job);
    approval::apply_pending(job, exposure);
    job::destroy_assignment(a);
    job::mark_available_cancelled(job);
    job::refund_remaining(job, ctx);
    job::set_status(job, job::status_expired());
    job::release_stage_cap(job, cfg);
}

public fun report_source_blocked(
    job: &mut Job,
    cfg: &Config,
    source: &Entity,
    clock: &Clock,
    ctx: &TxContext,
) {
    job::assert_config(job, cfg);
    assert!(source.id() == job::source_ssu(job), EWrongSource);
    assert!(job::has_assignment(job), ENoAssignment);
    let sender = tx_context::sender(ctx);
    let min_q = pelusium_jobs::item_type::min_quantity(job::qty_decimals(job));
    let source_ssu = job::source_ssu(job);
    let source_cap = job::proofs_source_cap_id(job);
    let source_comp = job::proofs_source_component(job);
    let type_id = job::type_id(job);
    let total = job::total(job);
    let job_id = job::id(job);
    let freighter = job::assignment_freighter(option::borrow(job::assignment_ref(job)));
    assert!(freighter == sender, EWrongFreighter);
    let ready = proofs::source_ready(
        source, source_ssu, source_cap, source_comp,
        proofs::packed_key_on(source, type_id), total, min_q, clock,
    );
    assert!(!ready, ETooEarly);
    let now = clock::timestamp_ms(clock);
    job::stamp_assignment_blocked(option::borrow_mut(job::assignment_mut(job)), now);
    job::refute_source_missing_if_open(job);
    events::emit_source_blocked(job_id, sender, now);
}

/// Freighter-only, no `&Entity`. Opens a one-shot proof-of-life challenge
/// when the source SSU cannot be passed because it was deleted.
public fun challenge_source_missing(
    job: &mut Job,
    cfg: &Config,
    clock: &Clock,
    ctx: &TxContext,
) {
    job::assert_config(job, cfg);
    assert!(!job::is_terminal(job), ETerminal);
    assert!(job::is_bonded(job), ENotBonded);
    assert!(job::has_assignment(job), ENoAssignment);
    let sender = tx_context::sender(ctx);
    let now = clock::timestamp_ms(clock);
    let (freighter, blocked_at) = {
        let a = option::borrow(job::assignment_ref(job));
        (job::assignment_freighter(a), job::assignment_blocked_at(a))
    };
    assert!(freighter == sender, EWrongFreighter);
    let deadline = approval::unpicked_reclaim_deadline_ms(job, clock);
    assert!(deadline > 0 && now <= deadline, EAfterDeadline);
    assert!(blocked_at == 0, EAlreadyChallenged);
    assert!(!job::has_source_missing(job), EAlreadyChallenged);
    job::open_source_missing(job, 0, freighter, now);
    events::emit_source_missing_challenged(job::id(job), 0, freighter, now);
}

/// Permissionless. Live source Entity proves the challenge false, or converts
/// it into the normal `source_blocked_at_ms` stamp when alive but unready.
public fun refute_source_missing(
    job: &mut Job,
    cfg: &Config,
    source: &Entity,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    job::assert_config(job, cfg);
    assert!(source.id() == job::source_ssu(job), EWrongSource);
    assert!(job::has_assignment(job), ENoAssignment);
    assert!(job::has_source_missing(job), ENoChallenge);
    assert!(!job::source_missing_refuted(job), EAlreadyChallenged);
    let min_q = pelusium_jobs::item_type::min_quantity(job::qty_decimals(job));
    let source_ssu = job::source_ssu(job);
    let source_cap = job::proofs_source_cap_id(job);
    let source_comp = job::proofs_source_component(job);
    let type_id = job::type_id(job);
    let total = job::total(job);
    let job_id = job::id(job);
    let (freighter, blocked_at) = {
        let a = option::borrow(job::assignment_ref(job));
        (job::assignment_freighter(a), job::assignment_blocked_at(a))
    };
    assert!(job::source_missing_claim_id(job) == 0, ENoAssignment);
    assert!(job::source_missing_freighter(job) == freighter, EWrongFreighter);
    let ready = proofs::source_ready(
        source, source_ssu, source_cap, source_comp,
        proofs::packed_key_on(source, type_id), total, min_q, clock,
    );
    let now = clock::timestamp_ms(clock);
    let refuter = tx_context::sender(ctx);
    if (ready) {
        job::mark_source_missing_refuted(job);
        skim_false_challenge(job, ctx);
        events::emit_source_missing_refuted(job_id, 0, refuter, now);
    } else {
        job::mark_source_missing_refuted(job);
        if (blocked_at == 0) {
            job::stamp_assignment_blocked(option::borrow_mut(job::assignment_mut(job)), now);
            events::emit_source_blocked(job_id, refuter, now);
        } else {
            events::emit_source_missing_refuted(job_id, 0, refuter, now);
        };
    };
}

fun skim_false_challenge(job: &mut Job, ctx: &mut TxContext) {
    let payee = job::false_challenge_payee(job);
    let penalty = {
        let a = option::borrow_mut(job::assignment_mut(job));
        forfeit::skim_penalty_bps(
            job::assignment_bond_mut(a),
            config::false_challenge_penalty_bps(),
            payee,
            ctx,
        )
    };
    if (penalty > 0) { job::sub_bond_held(job, penalty); };
}

fun admit(
    job: &Job,
    exposure: &mut CourierExposure,
    trust: &mut Option<VerifiedTrust>,
    freighter: address,
    value: u64,
): u64 {
    if (value == 0) return 0;
    let exp_id = job::terms_trust_exposure_id(job::terms(job));
    if (exp_id == object::id_from_address(@0x0)) return 0;
    assert!(option::is_some(trust), EWrongTrust);
    let v = option::extract(trust);
    assert!(courier_trust::verified_courier(&v) == freighter, EWrongTrust);
    assert!(courier_trust::verified_exposure_id(&v) == exp_id, EWrongTrust);
    courier_trust::assert_room(&v, exposure, value);
    courier_trust::add(exposure, freighter, value);
    value
}
