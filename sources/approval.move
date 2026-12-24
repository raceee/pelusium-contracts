/// Pickup approval helper.
/// Drawdown: job-scoped gate (freighter = None). No LIVE_REVOKED / UNUSED_EXPIRED /
/// SLA+72h / reclaim_unpicked (v2 M-1). Revoking a live claim returns the claim
/// bond, releases trust, no cooldown (v2 H-1).
/// BondedHaul: freighter-bound; sticky / LIVE_REVOKED as r2–r7.
module pelusium_jobs::approval;

use core::access_cap::AccessCap;
use core::entity::Entity;
use sui::clock::{Self, Clock};
use sui::dynamic_field;
use sui::object;
use sui::tx_context::{Self, TxContext};
use pelusium_jobs::config::{Self, Config};
use pelusium_jobs::courier_trust::{Self, CourierExposure};
use pelusium_jobs::dropoff_guard;
use pelusium_jobs::events;
use pelusium_jobs::forfeit;
use pelusium_jobs::job::{Self, Job, PickupApproval, UnusedExpiredPickupApproval};
use pelusium_jobs::proofs;

#[error(code = 0)]
const ENotSourceOwner: vector<u8> = b"only the source cap holder / prover may approve or revoke";
#[error(code = 1)]
const EWindowTooShort: vector<u8> = b"approval window is below the snapshotted minimum";
#[error(code = 2)]
const ENoApproval: vector<u8> = b"no live pickup approval";
#[error(code = 3)]
const EApprovalExpired: vector<u8> = b"pickup approval expired";
#[error(code = 4)]
const EWrongFreighter: vector<u8> = b"approval is bound to a different freighter";
#[error(code = 5)]
const ENotAssigned: vector<u8> = b"BondedHaul approval requires an assigned freighter";
#[error(code = 6)]
const EWrongTrust: vector<u8> = b"exposure object does not match the job trust policy";

const UNPICKED_RECLAIM_GRACE_MS: u64 = 259_200_000;

public fun approve_pickup(
    job: &mut Job,
    cfg: &Config,
    source: &Entity,
    source_cap: &AccessCap,
    window_ms: u64,
    clock: &Clock,
    ctx: &TxContext,
) {
    config::assert_pickup_not_paused(cfg, clock);
    job::assert_config(job, cfg);
    proofs::assert_source_unchanged(source, job::source_ssu(job), job::proofs_source_cap_id(job));
    let _ = dropoff_guard::prove_owner(source, source_cap);
    let sender = tx_context::sender(ctx);
    assert!(sender == job::proofs_source_prover(job), ENotSourceOwner);
    let min_w = job::terms_min_pickup_window(job::terms(job));
    assert!(window_ms >= min_w, EWindowTooShort);
    let now = clock::timestamp_ms(clock);
    if (job::is_bonded(job)) {
        record_unused_if_expired(job, now);
    };
    let bound = if (job::is_bonded(job)) {
        assert!(job::has_assignment(job), ENotAssigned);
        option::some(job::assignment_freighter(option::borrow(job::assignment_ref(job))))
    } else {
        option::none()
    };
    replace_approval(job, bound, sender, now, now + window_ms, min_w);
    events::emit_pickup_approved(job::id(job), sender, bound, now + window_ms, window_ms);
}

public fun revoke_pickup(
    job: &mut Job,
    cfg: &Config,
    source: &Entity,
    source_cap: &AccessCap,
    exposure: &mut CourierExposure,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    job::assert_config(job, cfg);
    proofs::assert_source_unchanged(source, job::source_ssu(job), job::proofs_source_cap_id(job));
    let _ = dropoff_guard::prove_owner(source, source_cap);
    let sender = tx_context::sender(ctx);
    assert!(sender == job::proofs_source_prover(job), ENotSourceOwner);
    let now = clock::timestamp_ms(clock);
    let mut claim_returned = false;
    if (job::is_drawdown(job) && job::has_claim(job)) {
        let mut c = option::extract(job::claim_mut(job));
        let freighter = job::claim_freighter(&c);
        let trust = job::claim_trust(&c);
        let bond = job::extract_claim_bond(&mut c);
        job::sub_bond_held(job, forfeit::return_bond(bond, freighter, ctx));
        job::queue_release(job, freighter, trust);
        apply_pending(job, exposure);
        job::destroy_claim(c);
        job::clear_source_missing(job);
        let next = if (job::delivered(job) > 0 || job::in_custody(job) > 0) {
            job::status_drawing_down()
        } else {
            job::status_open()
        };
        job::set_status(job, next);
        claim_returned = true;
    };
    if (job::is_bonded(job)) {
        record_unused_if_expired(job, now);
        if (is_live(job, now) && !job::has_unused_expired(job)) {
            mark_live_revoked(job);
        };
    };
    remove_approval(job);
    events::emit_pickup_revoked(job::id(job), sender, claim_returned);
}

fun replace_approval(job: &mut Job, bound: Option<address>, approver: address, now: u64, expires: u64, min_w: u64) {
    let had = job::has_approval_df(job);
    if (had) {
        let _: PickupApproval = dynamic_field::remove(job::uid_mut(job), job::approval_key());
    };
    let source_ssu = job::source_ssu(job);
    let type_id = job::type_id(job);
    let total = job::total(job);
    dynamic_field::add(
        job::uid_mut(job),
        job::approval_key(),
        job::new_approval(bound, source_ssu, type_id, total, approver, now, expires, min_w),
    );
    if (!had) { job::bump_markers(job, 1, true); };
}

fun remove_approval(job: &mut Job) {
    if (job::has_approval_df(job)) {
        let _: PickupApproval = dynamic_field::remove(job::uid_mut(job), job::approval_key());
        job::bump_markers(job, 1, false);
    };
}

public(package) fun live_job_scoped(job: &Job, now: u64): bool {
    if (!job::has_approval_df(job)) return false;
    let a: &PickupApproval = dynamic_field::borrow(job::uid_ref(job), job::approval_key());
    now <= job::approval_expires(a) && option::is_none(&job::approval_freighter(a))
}

public(package) fun live_for_freighter(job: &Job, freighter: address, now: u64): bool {
    if (!job::has_approval_df(job)) return false;
    let a: &PickupApproval = dynamic_field::borrow(job::uid_ref(job), job::approval_key());
    if (now > job::approval_expires(a)) return false;
    let bound = job::approval_freighter(a);
    option::is_none(&bound) || *option::borrow(&bound) == freighter
}

public(package) fun approval_expires_now(job: &Job): u64 {
    if (!job::has_approval_df(job)) return 0;
    let a: &PickupApproval = dynamic_field::borrow(job::uid_ref(job), job::approval_key());
    job::approval_expires(a)
}

public(package) fun assert_live_for(job: &Job, freighter: address, now: u64) {
    assert!(job::has_approval_df(job), ENoApproval);
    assert!(live_for_freighter(job, freighter, now), EApprovalExpired);
    if (job::is_bonded(job)) {
        let a: &PickupApproval = dynamic_field::borrow(job::uid_ref(job), job::approval_key());
        let bound = job::approval_freighter(a);
        assert!(option::is_some(&bound) && *option::borrow(&bound) == freighter, EWrongFreighter);
    };
}

fun is_live(job: &Job, now: u64): bool {
    if (!job::has_approval_df(job)) return false;
    let a: &PickupApproval = dynamic_field::borrow(job::uid_ref(job), job::approval_key());
    now <= job::approval_expires(a)
}

fun window_ok(a: &PickupApproval): bool {
    let w = if (job::approval_expires(a) > job::approval_approved_at(a)) {
        job::approval_expires(a) - job::approval_approved_at(a)
    } else { 0 };
    w >= job::approval_min_window(a)
}

public(package) fun record_unused_if_expired(job: &mut Job, now: u64) {
    if (!job::is_bonded(job)) return;
    if (job::has_live_revoked(job)) return;
    if (!job::has_approval_df(job)) return;
    let should;
    {
        let a: &PickupApproval = dynamic_field::borrow(job::uid_ref(job), job::approval_key());
        should = job::approval_expires(a) < now && window_ok(a);
    };
    if (should && !job::has_unused_expired(job)) {
        let sticky = {
            let a: &PickupApproval = dynamic_field::borrow(job::uid_ref(job), job::approval_key());
            job::new_unused_expired(a)
        };
        dynamic_field::add(job::uid_mut(job), job::unused_expired_key(), sticky);
        job::bump_markers(job, 1, true);
    };
}

fun mark_live_revoked(job: &mut Job) {
    if (!job::is_bonded(job)) return;
    if (option::is_none(&job::origin_bid(job))) return;
    if (job::has_live_revoked(job)) return;
    dynamic_field::add(job::uid_mut(job), job::live_revoked_key(), true);
    job::bump_markers(job, 1, true);
}

public(package) fun pickup_approval_keeps_reclaim_grace(job: &Job, now: u64): bool {
    if (job::has_unused_expired(job)) return true;
    if (job::has_live_revoked(job)) return false;
    if (job::has_approval_df(job)) {
        let a: &PickupApproval = dynamic_field::borrow(job::uid_ref(job), job::approval_key());
        if (now <= job::approval_expires(a)) return true;
        if (window_ok(a)) return true;
    };
    false
}

public fun unpicked_reclaim_deadline_ms(job: &Job, clock: &Clock): u64 {
    if (!job::has_assignment(job)) return 0;
    let a = option::borrow(job::assignment_ref(job));
    let sla_end = job::assignment_accepted_at(a) + job::terms_sla_ms(job::terms(job));
    let now = clock::timestamp_ms(clock);
    if (option::is_some(&job::origin_bid(job)) && !pickup_approval_keeps_reclaim_grace(job, now)) {
        sla_end
    } else {
        sla_end + UNPICKED_RECLAIM_GRACE_MS
    }
}

public(package) fun should_forfeit_resting_bid_unpicked_bond(job: &Job, cfg: &Config, clock: &Clock): bool {
    if (option::is_none(&job::origin_bid(job))) return false;
    if (job::has_unused_expired(job)) {
        return !pause_blocked(job, cfg, clock)
    };
    if (job::has_live_revoked(job)) return false;
    if (!had_unused(job, clock)) return false;
    if (pause_blocked(job, cfg, clock)) return false;
    true
}

fun had_unused(job: &Job, clock: &Clock): bool {
    if (job::has_unused_expired(job)) return true;
    if (job::has_approval_df(job)) {
        let a: &PickupApproval = dynamic_field::borrow(job::uid_ref(job), job::approval_key());
        clock::timestamp_ms(clock) > job::approval_expires(a) && window_ok(a)
    } else { false }
}

fun pause_blocked(job: &Job, cfg: &Config, clock: &Clock): bool {
    if (job::has_approval_df(job)) {
        let a: &PickupApproval = dynamic_field::borrow(job::uid_ref(job), job::approval_key());
        if (config::pickup_pause_overlapped_window(cfg, job::approval_approved_at(a), job::approval_expires(a), clock)) {
            return true
        };
    };
    if (job::has_unused_expired(job)) {
        let s: &UnusedExpiredPickupApproval = dynamic_field::borrow(job::uid_ref(job), job::unused_expired_key());
        if (config::pickup_pause_overlapped_window(cfg, job::sticky_approved_at(s), job::sticky_expires(s), clock)) {
            return true
        };
    };
    false
}

public(package) fun apply_pending(job: &mut Job, exposure: &mut CourierExposure) {
    let exp_id = job::terms_trust_exposure_id(job::terms(job));
    let configured = exp_id != object::id_from_address(@0x0);
    if (configured) {
        assert!(object::id(exposure) == exp_id, EWrongTrust);
    };
    while (job::trust_pending_count(job) > 0) {
        let r = option::destroy_some(job::pop_release(job));
        let courier = job::release_courier(&r);
        let value = job::release_value(&r);
        if (configured && value > 0 && courier_trust::exposure_of(exposure, courier) > 0) {
            courier_trust::release(exposure, courier, value);
        };
        if (configured) {
            job::sub_trust_outstanding(job, value);
        };
    };
}

public fun reclaim_grace_ms(): u64 { UNPICKED_RECLAIM_GRACE_MS }
