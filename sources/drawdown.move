/// Drawdown exclusive claim. H-1: approval is checked here, not again at
/// begin_pickup. Pickup deadline is capped at the live approval expiry.
/// M-3: every unpicked claim end releases trust (or queues if no exposure).
module pelusium_jobs::drawdown;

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
use pelusium_jobs::dock_access;
use pelusium_jobs::courier_trust::{Self, CourierExposure, VerifiedTrust};
use pelusium_jobs::events;
use pelusium_jobs::forfeit;
use pelusium_jobs::job::{Self, Job};
use pelusium_jobs::org_gate::{Self, Ancestry};
use pelusium_jobs::proofs;
use pelusium_jobs::qty;

#[error(code = 0)]
const ENotDrawdown: vector<u8> = b"exclusive claim is Drawdown only";
#[error(code = 1)]
const EHasClaim: vector<u8> = b"a live exclusive claim already exists";
#[error(code = 2)]
const ENoClaim: vector<u8> = b"no live exclusive claim";
#[error(code = 3)]
const EWrongFreighter: vector<u8> = b"sender is not the claim freighter";
#[error(code = 4)]
const EWrongBond: vector<u8> = b"claim bond is not the required amount";
#[error(code = 5)]
const ENotOverdue: vector<u8> = b"claim pickup deadline has not passed";
#[error(code = 6)]
const ETerminal: vector<u8> = b"job is already terminal";
#[error(code = 7)]
const ENoRoom: vector<u8> = b"no remaining quantity to claim";
#[error(code = 8)]
const ETtl: vector<u8> = b"claim ttl is above the snapshotted max";
#[error(code = 9)]
const EWrongTrust: vector<u8> = b"missing or wrong courier trust for this claim";
#[error(code = 10)]
const EWrongSource: vector<u8> = b"source entity is not the job source SSU";
#[error(code = 11)]
const EAlreadyChallenged: vector<u8> =
    b"a source-missing challenge was already opened for this claim";
#[error(code = 12)]
const ENoChallenge: vector<u8> = b"no open source-missing challenge";
#[error(code = 13)]
const EChallengeOpen: vector<u8> =
    b"an unrefuted source-missing challenge is still inside the fix window";
#[error(code = 14)]
const EAfterDeadline: vector<u8> =
    b"source-missing challenge must be opened before the pickup deadline";

/// Open an exclusive claim on remaining available qty. Goods and origin-bid
/// jobs need a live job-scoped approval; pickup_deadline is min(now+ttl,
/// approval expiry) (H-1).
public fun claim_remainder(
    job: &mut Job,
    cfg: &Config,
    exposure: &mut CourierExposure,
    trust: Option<VerifiedTrust>,
    acl: &AdminACL,
    source: &Entity,
    bond: Coin<SUI>,
    ttl_ms: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let freighter = tx_context::sender(ctx);
    org_gate::assert_may_accept(job, freighter);
    claim_remainder_body(job, cfg, exposure, trust, acl, source, bond, ttl_ms, clock, ctx)
}

public fun claim_remainder_for_org(
    job: &mut Job,
    cfg: &Config,
    exposure: &mut CourierExposure,
    trust: Option<VerifiedTrust>,
    acl: &AdminACL,
    source: &Entity,
    org: &OU,
    ancestry: Ancestry,
    bond: Coin<SUI>,
    ttl_ms: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let freighter = tx_context::sender(ctx);
    org_gate::assert_may_accept_unit(job, freighter, org, ancestry);
    claim_remainder_body(job, cfg, exposure, trust, acl, source, bond, ttl_ms, clock, ctx)
}

fun claim_remainder_body(
    job: &mut Job,
    cfg: &Config,
    exposure: &mut CourierExposure,
    mut trust: Option<VerifiedTrust>,
    acl: &AdminACL,
    source: &Entity,
    bond: Coin<SUI>,
    ttl_ms: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    config::assert_claim_not_paused(cfg, clock);
    job::assert_config(job, cfg);
    assert!(job::is_drawdown(job), ENotDrawdown);
    assert!(!job::is_terminal(job), ETerminal);
    assert!(!job::has_claim(job), EHasClaim);
    assert!(job::available(job) > 0, ENoRoom);
    job::clear_source_missing(job);
    let freighter = tx_context::sender(ctx);
    let now = clock::timestamp_ms(clock);
    job::assert_no_cooldown(job, freighter, now);
    proofs::assert_not_self_dealing(
        freighter,
        job::poster(job),
        job::seller(job),
        job::proofs_source_prover(job),
        job::proofs_dest_prover(job),
        acl,
    );
    proofs::assert_source_unchanged(source, job::source_ssu(job), job::proofs_source_cap_id(job));

    let terms = job::terms(job);
    let ttl = if (ttl_ms == 0) { job::terms_claim_ttl_default(terms) } else { ttl_ms };
    assert!(ttl <= job::terms_claim_ttl_max(terms), ETtl);

    let mut pickup_deadline = now + ttl;
    if (job::needs_drawdown_approval(job)) {
        approval::assert_live_for(job, freighter, now);
        let exp = approval::approval_expires_now(job);
        if (exp > 0 && pickup_deadline > exp) { pickup_deadline = exp };
    };

    let q = job::available(job);
    let need = qty::claim_bond(
        job::freight_funded(job),
        job::bond_base(job),
        q,
        job::total(job),
        job::terms_claim_bond_bps(terms),
        job::terms_claim_bond_floor(terms),
    );
    assert!(coin::value(&bond) == need, EWrongBond);
    let trust_value = qty::trust_value(job::freight_funded(job), job::goods_funded(job), q, job::total(job));
    let admitted = admit(job, exposure, &mut trust, freighter, trust_value);
    let _ = trust;

    let claim_id = job::inc_slices(job);
    job::dec_slices(job);
    let c = job::new_claim(
        claim_id,
        freighter,
        q,
        coin::into_balance(bond),
        now,
        pickup_deadline,
        approval::approval_expires_now(job),
        admitted,
    );
    job::add_bond_held(job, need);
    if (admitted > 0) { job::add_trust_outstanding(job, admitted); };
    option::fill(job::claim_mut(job), c);
    job::set_status(job, job::status_claimed());
    events::emit_claim_opened(job::id(job), claim_id, freighter, q, need, pickup_deadline);
}

/// Freighter gives up a live claim. Bond to treasury (unpicked); trust released
/// (M-3); no cooldown.
public fun abandon_claim(
    job: &mut Job,
    cfg: &Config,
    exposure: &mut CourierExposure,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    job::assert_config(job, cfg);
    let sender = tx_context::sender(ctx);
    dock_access::assert_no_grant_for(job, sender);
    assert!(job::has_claim(job), ENoClaim);
    let now = clock::timestamp_ms(clock);
    if (job::has_source_missing(job)) {
        let c = option::borrow(job::claim_ref(job));
        assert!(job::source_missing_claim_id(job) == job::claim_id(c), ENoClaim);
        assert!(job::source_missing_freighter(job) == job::claim_freighter(c), EWrongFreighter);
    };
    let return_bond = job::source_missing_mature(
        job, now, job::terms_fix_window(job::terms(job)),
    );
    let c = option::extract(job::claim_mut(job));
    assert!(job::claim_freighter(&c) == sender, EWrongFreighter);
    close_unpicked(job, exposure, c, return_bond, false, clock, ctx);
}

/// Anyone may expire an overdue unpicked claim. Forfeit 100% treasury unless
/// source was reported blocked (then bond returned). Trust released (M-3).
public fun expire_claim(
    job: &mut Job,
    cfg: &Config,
    exposure: &mut CourierExposure,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    job::assert_config(job, cfg);
    expire_if_overdue(job, cfg, exposure, clock, ctx);
}

public(package) fun expire_if_overdue(
    job: &mut Job,
    cfg: &Config,
    exposure: &mut CourierExposure,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    job::assert_config(job, cfg);
    if (!job::has_claim(job)) return;
    let now = clock::timestamp_ms(clock);
    let overdue = {
        let c = option::borrow(job::claim_ref(job));
        now > job::claim_deadline(c)
    };
    if (!overdue) return;
    if (job::has_source_missing(job)) {
        let c = option::borrow(job::claim_ref(job));
        assert!(job::source_missing_claim_id(job) == job::claim_id(c), ENoClaim);
        assert!(job::source_missing_freighter(job) == job::claim_freighter(c), EWrongFreighter);
    };
    if (job::has_unrefuted_source_missing(job)) {
        let opened = job::source_missing_opened_at(job);
        assert!(
            now >= opened + job::terms_fix_window(job::terms(job)),
            EChallengeOpen,
        );
    };
    let c = option::extract(job::claim_mut(job));
    let blocked = job::claim_blocked_at(&c) > 0;
    let claimed_at = job::claim_claimed_at(&c);
    let deadline = job::claim_deadline(&c);
    let pause_hit = config::claim_pause_overlapped_window(cfg, claimed_at, deadline, clock)
        || config::pickup_pause_overlapped_window(cfg, claimed_at, deadline, clock);
    let missing_ok = job::source_missing_mature(
        job, now, job::terms_fix_window(job::terms(job)),
    );
    let return_bond = blocked || pause_hit || missing_ok;
    close_unpicked(job, exposure, c, return_bond, !return_bond, clock, ctx);
}

/// Freighter reports source not ready. Stamps the live claim so expire returns the bond.
public fun report_source_blocked(
    job: &mut Job,
    cfg: &Config,
    source: &Entity,
    clock: &Clock,
    ctx: &TxContext,
) {
    job::assert_config(job, cfg);
    assert!(source.id() == job::source_ssu(job), EWrongSource);
    assert!(job::has_claim(job), ENoClaim);
    let sender = tx_context::sender(ctx);
    let min_q = pelusium_jobs::item_type::min_quantity(job::qty_decimals(job));
    let source_ssu = job::source_ssu(job);
    let source_cap = job::proofs_source_cap_id(job);
    let source_comp = job::proofs_source_component(job);
    let type_id = job::type_id(job);
    let job_id = job::id(job);
    let (freighter, claim_qty) = {
        let c = option::borrow(job::claim_ref(job));
        (job::claim_freighter(c), job::claim_qty(c))
    };
    assert!(freighter == sender, EWrongFreighter);
    let ready = proofs::source_ready(
        source, source_ssu, source_cap, source_comp,
        proofs::packed_key_on(source, type_id), claim_qty, min_q, clock,
    );
    assert!(!ready, ENotOverdue);
    let now = clock::timestamp_ms(clock);
    job::stamp_claim_blocked(option::borrow_mut(job::claim_mut(job)), now);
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
    assert!(job::is_drawdown(job), ENotDrawdown);
    assert!(job::has_claim(job), ENoClaim);
    let sender = tx_context::sender(ctx);
    let now = clock::timestamp_ms(clock);
    let (freighter, claim_id, deadline, blocked_at) = {
        let c = option::borrow(job::claim_ref(job));
        (
            job::claim_freighter(c),
            job::claim_id(c),
            job::claim_deadline(c),
            job::claim_blocked_at(c),
        )
    };
    assert!(freighter == sender, EWrongFreighter);
    assert!(now <= deadline, EAfterDeadline);
    assert!(blocked_at == 0, EAlreadyChallenged);
    assert!(!job::has_source_missing(job), EAlreadyChallenged);
    job::open_source_missing(job, claim_id, freighter, now);
    events::emit_source_missing_challenged(job::id(job), claim_id, freighter, now);
}

/// Permissionless. Live source Entity proves the challenge false, or converts
/// it into the normal `blocked_at` stamp when the source is alive but unready.
public fun refute_source_missing(
    job: &mut Job,
    cfg: &Config,
    source: &Entity,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    job::assert_config(job, cfg);
    assert!(source.id() == job::source_ssu(job), EWrongSource);
    assert!(job::has_claim(job), ENoClaim);
    assert!(job::has_source_missing(job), ENoChallenge);
    assert!(!job::source_missing_refuted(job), EAlreadyChallenged);
    let min_q = pelusium_jobs::item_type::min_quantity(job::qty_decimals(job));
    let source_ssu = job::source_ssu(job);
    let source_cap = job::proofs_source_cap_id(job);
    let source_comp = job::proofs_source_component(job);
    let type_id = job::type_id(job);
    let job_id = job::id(job);
    let (claim_id, claim_qty, freighter, blocked_at) = {
        let c = option::borrow(job::claim_ref(job));
        (
            job::claim_id(c),
            job::claim_qty(c),
            job::claim_freighter(c),
            job::claim_blocked_at(c),
        )
    };
    assert!(job::source_missing_claim_id(job) == claim_id, ENoClaim);
    assert!(job::source_missing_freighter(job) == freighter, EWrongFreighter);
    let ready = proofs::source_ready(
        source, source_ssu, source_cap, source_comp,
        proofs::packed_key_on(source, type_id), claim_qty, min_q, clock,
    );
    let now = clock::timestamp_ms(clock);
    let refuter = tx_context::sender(ctx);
    if (ready) {
        job::mark_source_missing_refuted(job);
        skim_false_challenge(job, ctx);
        events::emit_source_missing_refuted(job_id, claim_id, refuter, now);
    } else {
        job::mark_source_missing_refuted(job);
        if (blocked_at == 0) {
            job::stamp_claim_blocked(option::borrow_mut(job::claim_mut(job)), now);
            events::emit_source_blocked(job_id, refuter, now);
        } else {
            events::emit_source_missing_refuted(job_id, claim_id, refuter, now);
        };
    };
}

fun skim_false_challenge(job: &mut Job, ctx: &mut TxContext) {
    let payee = job::false_challenge_payee(job);
    let penalty = {
        let c = option::borrow_mut(job::claim_mut(job));
        forfeit::skim_penalty_bps(
            job::claim_bond_mut(c),
            config::false_challenge_penalty_bps(),
            payee,
            ctx,
        )
    };
    if (penalty > 0) { job::sub_bond_held(job, penalty); };
}

fun close_unpicked(
    job: &mut Job,
    exposure: &mut CourierExposure,
    mut c: job::ExclusiveClaim,
    return_bond: bool,
    set_cooldown: bool,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let freighter = job::claim_freighter(&c);
    let claim_id = job::claim_id(&c);
    let trust = job::claim_trust(&c);
    let bond = job::extract_claim_bond(&mut c);
    let amt = if (return_bond) {
        forfeit::return_bond(bond, freighter, ctx)
    } else {
        forfeit::forfeit_unpicked_to_treasury(bond, job::terms_treasury(job::terms(job)), ctx)
    };
    job::sub_bond_held(job, amt);
    job::queue_release(job, freighter, trust);
    job::clear_source_missing(job);
    approval::apply_pending(job, exposure);
    if (set_cooldown) {
        let until = clock::timestamp_ms(clock) + job::terms_claim_ttl_default(job::terms(job));
        job::set_cooldown(job, freighter, until);
    };
    job::destroy_claim(c);
    let next = if (job::delivered(job) > 0 || job::in_custody(job) > 0) {
        job::status_drawing_down()
    } else {
        job::status_open()
    };
    job::set_status(job, next);
    events::emit_claim_closed(job::id(job), claim_id, freighter, !return_bond, return_bond);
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

public(package) fun admit_walkup(
    job: &Job,
    exposure: &mut CourierExposure,
    trust: &mut Option<VerifiedTrust>,
    freighter: address,
    value: u64,
): u64 {
    admit(job, exposure, trust, freighter, value)
}
