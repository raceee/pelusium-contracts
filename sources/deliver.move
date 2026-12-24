/// Deliver, blocked-dropoff (M-4 includes !withdraw_gated), expire_slice.
/// Blocked dropoff that stays blocked through the fix window settles as delivery.
module pelusium_jobs::deliver;

use core::entity::Entity;
use core::request::Request;
use inventory::inventory;
use inventory::item::Item;
use sui::clock::{Self, Clock};
use sui::tx_context::{Self, TxContext};
use pelusium_jobs::approval;
use pelusium_jobs::config::{Self, Config};
use pelusium_jobs::dock_access;
use pelusium_jobs::courier_trust::CourierExposure;
use pelusium_jobs::events;
use pelusium_jobs::forfeit;
use pelusium_jobs::job::{Self, Job};
use pelusium_jobs::proofs;
use pelusium_jobs::receive_rule;

#[error(code = 0)]
const ENoSlice: vector<u8> = b"This slice does not exist on the job.";
#[error(code = 1)]
const EWrongFreighter: vector<u8> = b"Only this slice's freighter can deliver it.";
#[error(code = 2)]
const EWrongItem: vector<u8> = b"The item does not match this slice.";
#[error(code = 3)]
const ENotBlocked: vector<u8> = b"Dropoff is not blocked, so this call does not apply.";
#[error(code = 4)]
const EStillBlocked: vector<u8> = b"Dropoff is still blocked; wait until it is ready to receive.";
#[error(code = 5)]
const EFixWindow: vector<u8> = b"The blocked-dropoff fix window has not elapsed yet.";
#[error(code = 6)]
const ENotExpired: vector<u8> = b"The slice SLA has not elapsed yet; wait until the delivery window ends.";
#[error(code = 7)]
const EBlocked: vector<u8> = b"This slice is in a blocked-dropoff window and cannot be delivered this way.";
#[error(code = 8)]
const EWrongDest: vector<u8> = b"This dest entity is not the job's dest SSU.";
#[error(code = 9)]
const EAlreadyCleared: vector<u8> = b"This slice's dropoff block was already cleared once.";
#[error(code = 10)]
const EAlreadyChallenged: vector<u8> =
    b"a dest-missing challenge was already opened for this slice";
#[error(code = 11)]
const ENoChallenge: vector<u8> = b"no open dest-missing challenge";
#[error(code = 12)]
const EChallengeOpen: vector<u8> =
    b"an unrefuted dest-missing challenge blocks expire_slice; settle_dest_missing instead";
#[error(code = 13)]
const EAfterDeadline: vector<u8> =
    b"dest-missing challenge must be opened before the slice is expirable";
#[error(code = 14)]
const ETerminal: vector<u8> = b"job is already terminal";

public fun deliver(
    job: &mut Job,
    cfg: &mut Config,
    exposure: &mut CourierExposure,
    dest: &mut Entity,
    req: &mut Request,
    item: Item,
    slice_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    config::assert_deliver_not_paused(cfg, clock);
    job::assert_config(job, cfg);
    assert!(job::has_slice(job, slice_id), ENoSlice);
    let sender = tx_context::sender(ctx);
    {
        let s = job::slice_ref(job, slice_id);
        assert!(job::slice_freighter(s) == sender, EWrongFreighter);
        assert!(item.quantity() == job::slice_qty(s), EWrongItem);
        assert!(pelusium_jobs::item_type::from_key(&item.key()) == job::slice_type_id(s), EWrongItem);
        assert!(item.source() == job::slice_ship(s), EWrongItem);
        let blocked_at = job::slice_blocked_at(s);
        let cleared_at = job::slice_block_cleared_at(s);
        assert!(blocked_at == 0 || cleared_at >= blocked_at, EBlocked);
    };
    proofs::assert_dest_ready(
        dest,
        job::dest_ssu(job),
        job::proofs_dest_cap_id(job),
        job::proofs_dest_component(job),
        job::unit_volume(job),
        item.quantity(),
        job::qty_decimals(job),
        clock,
    );
    receive_rule::spawn_deposit(
        dest,
        job::dest_ssu(job),
        job::type_id(job),
        item.quantity(),
        job::proofs_dest_component(job),
        req,
    );
    inventory::deposit(dest, req, item);
    settle_ok(job, cfg, exposure, slice_id, false, ctx);
}

/// M-4: blocked if dest not ready OR dest withdraw is ungated OR dest cap reminted.
public fun report_dropoff_blocked(
    job: &mut Job,
    cfg: &Config,
    dest: &Entity,
    slice_id: u64,
    clock: &Clock,
    ctx: &TxContext,
) {
    job::assert_config(job, cfg);
    assert!(dest.id() == job::dest_ssu(job), EWrongDest);
    assert!(job::has_slice(job, slice_id), ENoSlice);
    let sender = tx_context::sender(ctx);
    let dest_ssu = job::dest_ssu(job);
    let dest_cap = job::proofs_dest_cap_id(job);
    let dest_comp = job::proofs_dest_component(job);
    let unit_vol = job::unit_volume(job);
    let decimals = job::qty_decimals(job);
    let job_id = job::id(job);
    let (freighter, qty) = {
        let s = job::slice_ref(job, slice_id);
        (job::slice_freighter(s), job::slice_qty(s))
    };
    assert!(freighter == sender, EWrongFreighter);
    let blocked = proofs::dropoff_blocked(
        dest, dest_ssu, dest_cap, dest_comp, unit_vol, qty, decimals, clock,
    );
    assert!(blocked, ENotBlocked);
    let now = clock::timestamp_ms(clock);
    job::stamp_slice_blocked(job::slice_mut(job, slice_id), now);
    job::refute_dest_missing_if_open(job, slice_id);
    events::emit_dropoff_blocked(job_id, slice_id, sender, now);
}

/// Freighter-only, no `&Entity`. Opens a one-shot proof-of-life challenge
/// when the dest SSU cannot be passed because it was deleted.
public fun challenge_dest_missing(
    job: &mut Job,
    cfg: &Config,
    slice_id: u64,
    clock: &Clock,
    ctx: &TxContext,
) {
    job::assert_config(job, cfg);
    assert!(!job::is_terminal(job), ETerminal);
    assert!(job::has_slice(job, slice_id), ENoSlice);
    let sender = tx_context::sender(ctx);
    let now = clock::timestamp_ms(clock);
    let freighter = job::slice_freighter(job::slice_ref(job, slice_id));
    assert!(freighter == sender, EWrongFreighter);
    let replacing = if (job::has_dest_missing(job, slice_id)) {
        assert!(job::dest_missing_refuted(job, slice_id), EAlreadyChallenged);
        let blocked_at = job::slice_blocked_at(job::slice_ref(job, slice_id));
        let opened = job::dest_missing_opened_at(job, slice_id);
        assert!(job::dest_missing_claim_id(job, slice_id) == slice_id, ENoSlice);
        assert!(job::dest_missing_freighter(job, slice_id) == freighter, EWrongFreighter);
        // One reopen: a pre-block challenge that was converted to blocked_at,
        // then dest was deleted while blocked. Post-block challenges stay one-shot.
        assert!(blocked_at > 0 && opened < blocked_at, EAlreadyChallenged);
        true
    } else { false };
    let deadline = slice_expire_deadline(job, cfg, slice_id, clock);
    assert!(now <= deadline, EAfterDeadline);
    if (replacing) {
        job::replace_dest_missing(job, slice_id, freighter, now);
    } else {
        job::open_dest_missing(job, slice_id, freighter, now);
    };
    events::emit_dest_missing_challenged(job::id(job), slice_id, freighter, now);
}

/// Permissionless. Live dest Entity proves the challenge false, or converts
/// it into the normal `slice.blocked_at` stamp when dest is alive but blocked.
public fun refute_dest_missing(
    job: &mut Job,
    cfg: &Config,
    dest: &Entity,
    slice_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    job::assert_config(job, cfg);
    assert!(dest.id() == job::dest_ssu(job), EWrongDest);
    assert!(job::has_slice(job, slice_id), ENoSlice);
    assert!(job::has_dest_missing(job, slice_id), ENoChallenge);
    assert!(!job::dest_missing_refuted(job, slice_id), EAlreadyChallenged);
    let dest_ssu = job::dest_ssu(job);
    let dest_cap = job::proofs_dest_cap_id(job);
    let dest_comp = job::proofs_dest_component(job);
    let unit_vol = job::unit_volume(job);
    let decimals = job::qty_decimals(job);
    let job_id = job::id(job);
    let (freighter, qty, blocked_at, cleared_at) = {
        let s = job::slice_ref(job, slice_id);
        (
            job::slice_freighter(s),
            job::slice_qty(s),
            job::slice_blocked_at(s),
            job::slice_block_cleared_at(s),
        )
    };
    assert!(job::dest_missing_claim_id(job, slice_id) == slice_id, ENoSlice);
    assert!(job::dest_missing_freighter(job, slice_id) == freighter, EWrongFreighter);
    let blocked = proofs::dropoff_blocked(
        dest, dest_ssu, dest_cap, dest_comp, unit_vol, qty, decimals, clock,
    );
    let now = clock::timestamp_ms(clock);
    let refuter = tx_context::sender(ctx);
    if (!blocked) {
        job::mark_dest_missing_refuted(job, slice_id);
        skim_false_challenge(job, slice_id, ctx);
        events::emit_dest_missing_refuted(job_id, slice_id, refuter, now);
    } else {
        job::mark_dest_missing_refuted(job, slice_id);
        if (blocked_at == 0 && cleared_at == 0) {
            let opened = job::dest_missing_opened_at(job, slice_id);
            let stamp = if (now > opened) { now } else { opened + 1 };
            job::stamp_slice_blocked(job::slice_mut(job, slice_id), stamp);
            events::emit_dropoff_blocked(job_id, slice_id, refuter, stamp);
        } else {
            events::emit_dest_missing_refuted(job_id, slice_id, refuter, now);
        };
    };
}

/// Permissionless. After `opened_at + fix_window_ms`, an unrefuted dest-missing
/// challenge settles as receive-blocked (no `&Entity`).
public fun settle_dest_missing(
    job: &mut Job,
    cfg: &mut Config,
    exposure: &mut CourierExposure,
    slice_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    config::assert_exit_allowed(cfg);
    job::assert_config(job, cfg);
    assert!(job::has_slice(job, slice_id), ENoSlice);
    assert!(job::has_unrefuted_dest_missing(job, slice_id), ENoChallenge);
    let freighter = job::slice_freighter(job::slice_ref(job, slice_id));
    assert!(job::dest_missing_claim_id(job, slice_id) == slice_id, ENoSlice);
    assert!(job::dest_missing_freighter(job, slice_id) == freighter, EWrongFreighter);
    let now = clock::timestamp_ms(clock);
    let opened = job::dest_missing_opened_at(job, slice_id);
    assert!(now >= opened + job::terms_fix_window(job::terms(job)), EFixWindow);
    settle_ok(job, cfg, exposure, slice_id, true, ctx);
}

public fun clear_dropoff_blocked(
    job: &mut Job,
    cfg: &Config,
    dest: &Entity,
    slice_id: u64,
    clock: &Clock,
) {
    job::assert_config(job, cfg);
    assert!(dest.id() == job::dest_ssu(job), EWrongDest);
    assert!(job::has_slice(job, slice_id), ENoSlice);
    let dest_ssu = job::dest_ssu(job);
    let dest_cap = job::proofs_dest_cap_id(job);
    let dest_comp = job::proofs_dest_component(job);
    let unit_vol = job::unit_volume(job);
    let decimals = job::qty_decimals(job);
    let job_id = job::id(job);
    let (blocked_at, qty) = {
        let s = job::slice_ref(job, slice_id);
        (job::slice_blocked_at(s), job::slice_qty(s))
    };
    assert!(blocked_at > 0, ENotBlocked);
    assert!(job::slice_block_cleared_at(job::slice_ref(job, slice_id)) == 0, EAlreadyCleared); // r3 N-3
    proofs::assert_dest_ready(dest, dest_ssu, dest_cap, dest_comp, unit_vol, qty, decimals, clock);
    let now = clock::timestamp_ms(clock);
    job::clear_slice_block(job::slice_mut(job, slice_id), now);
    job::refute_dest_missing_if_open(job, slice_id);
    events::emit_dropoff_block_cleared(job_id, slice_id, now);
}

/// After fix_window, a still-blocked dropoff settles as a successful delivery.
public fun settle_receive_blocked(
    job: &mut Job,
    cfg: &mut Config,
    exposure: &mut CourierExposure,
    dest: &Entity,
    slice_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    config::assert_exit_allowed(cfg);
    job::assert_config(job, cfg);
    assert!(dest.id() == job::dest_ssu(job), EWrongDest);
    assert!(job::has_slice(job, slice_id), ENoSlice);
    let now = clock::timestamp_ms(clock);
    {
        let s = job::slice_ref(job, slice_id);
        let blocked_at = job::slice_blocked_at(s);
        assert!(blocked_at > 0, ENotBlocked);
        assert!(now >= blocked_at + job::terms_fix_window(job::terms(job)), EFixWindow);
        let still = proofs::dropoff_blocked(
            dest,
            job::dest_ssu(job),
            job::proofs_dest_cap_id(job),
            job::proofs_dest_component(job),
            job::unit_volume(job),
            job::slice_qty(s),
            job::qty_decimals(job),
            clock,
        );
        assert!(still, EStillBlocked);
    };
    settle_ok(job, cfg, exposure, slice_id, true, ctx);
}

/// SLA miss: post-pickup forfeit. Trust is not released (courier_trust D3).
public fun expire_slice(
    job: &mut Job,
    cfg: &mut Config,
    slice_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    config::assert_exit_allowed(cfg);
    job::assert_config(job, cfg);
    assert!(job::has_slice(job, slice_id), ENoSlice);
    if (job::has_dest_missing(job, slice_id)) {
        let s = job::slice_ref(job, slice_id);
        assert!(job::dest_missing_claim_id(job, slice_id) == slice_id, ENoSlice);
        assert!(job::dest_missing_freighter(job, slice_id) == job::slice_freighter(s), EWrongFreighter);
    };
    assert!(!job::has_unrefuted_dest_missing(job, slice_id), EChallengeOpen);
    let now = clock::timestamp_ms(clock);
    let mut s = job::take_slice(job, slice_id);
    let sla = job::slice_sla(&s);
    let picked_at = job::slice_picked_at(&s);
    let blocked_at = job::slice_blocked_at(&s);
    if (blocked_at > 0) {
        let grace = job::terms_fix_window(job::terms(job)) + job::terms_redeliver_grace(job::terms(job));
        assert!(now > blocked_at + grace, ENotExpired);
    } else {
        let extra = if (
            config::pickup_pause_overlapped_window(cfg, picked_at, sla, clock)
                || config::deliver_pause_overlapped_window(cfg, picked_at, sla, clock)
        ) {
            config::pause_max_duration_ms(cfg)
        } else { 0 };
        assert!(now > sla + extra, ENotExpired);
        // r2 N-1: a cleared block keeps a redeliver grace from the clear, so
        // dest cannot strip the stamp and expire in the same PTB after SLA.
        let cleared = job::slice_block_cleared_at(&s);
        if (cleared > 0) {
            assert!(now > cleared + job::terms_redeliver_grace(job::terms(job)), ENotExpired);
        };
    };
    let q = job::slice_qty(&s);
    let freighter = job::slice_freighter(&s);
    let from_claim = job::slice_from_claim(&s);
    let from_assigned = job::slice_from_assigned(&s);
    let bond = job::extract_slice_bond(&mut s);
    let split = forfeit::forfeit_post_pickup(
        bond,
        job::goods_funded(job),
        job::bond_base(job),
        q,
        job::total(job),
        from_claim,
        from_assigned,
        job::seller(job),
        job::poster(job),
        job::terms_treasury(job::terms(job)),
        job::terms_goods_fee_bps(job::terms(job)),
        ctx,
    );
    job::sub_bond_held(
        job,
        forfeit::to_seller(&split)
            + forfeit::to_poster(&split)
            + forfeit::to_treasury(&split)
            + forfeit::goods_fee(&split),
    );
    job::add_goods_fee_paid(job, forfeit::goods_fee(&split));
    job::custody_to_forfeited(job, q);
    job::dec_slices(job);
    job::clear_dest_missing(job, slice_id);
    job::destroy_slice(s);
    job::maybe_mark_terminal_after_slice(job, cfg, ctx);
    job::assert_qty(job);
    events::emit_slice_expired(
        job::id(job), slice_id, freighter, q,
        forfeit::to_seller(&split), forfeit::to_poster(&split), forfeit::to_treasury(&split),
        forfeit::goods_fee(&split),
    );
}

/// Matches `expire_slice`: a dest-missing challenge may be opened while the
/// slice is not yet expirable, including `blocked_at > 0` and the redeliver
/// grace after a cleared block.
fun slice_expire_deadline(job: &Job, cfg: &Config, slice_id: u64, clock: &Clock): u64 {
    let s = job::slice_ref(job, slice_id);
    let sla = job::slice_sla(s);
    let picked_at = job::slice_picked_at(s);
    let blocked_at = job::slice_blocked_at(s);
    let cleared = job::slice_block_cleared_at(s);
    let extra = if (
        config::pickup_pause_overlapped_window(cfg, picked_at, sla, clock)
            || config::deliver_pause_overlapped_window(cfg, picked_at, sla, clock)
    ) {
        config::pause_max_duration_ms(cfg)
    } else { 0 };
    if (blocked_at > 0) {
        blocked_at
            + job::terms_fix_window(job::terms(job))
            + job::terms_redeliver_grace(job::terms(job))
    } else {
        let mut deadline = sla + extra;
        if (cleared > 0) {
            let grace_dl = cleared + job::terms_redeliver_grace(job::terms(job));
            if (grace_dl > deadline) { deadline = grace_dl };
        };
        deadline
    }
}

fun skim_false_challenge(job: &mut Job, slice_id: u64, ctx: &mut TxContext) {
    let payee = job::false_challenge_payee(job);
    let penalty = {
        let s = job::slice_mut(job, slice_id);
        forfeit::skim_penalty_bps(
            job::slice_bond_mut(s),
            config::false_challenge_penalty_bps(),
            payee,
            ctx,
        )
    };
    if (penalty > 0) { job::sub_bond_held(job, penalty); };
}

fun settle_ok(
    job: &mut Job,
    cfg: &mut Config,
    exposure: &mut CourierExposure,
    slice_id: u64,
    receive_blocked: bool,
    ctx: &mut TxContext,
) {
    let mut s = job::take_slice(job, slice_id);
    let q = job::slice_qty(&s);
    let freighter = job::slice_freighter(&s);
    let trust = job::slice_trust(&s);
    let bond = job::extract_slice_bond(&mut s);
    let returned = forfeit::return_bond(bond, freighter, ctx);
    job::sub_bond_held(job, returned);
    job::custody_to_delivered(job, q);
    let (freight_net, fee, goods_net, goods_fee) = job::pay_delivery_slice(job, q, freighter, ctx);
    job::queue_release(job, freighter, trust);
    approval::apply_pending(job, exposure);
    job::dec_slices(job);
    job::clear_dest_missing(job, slice_id);
    job::destroy_slice(s);
    job::maybe_mark_terminal_after_slice(job, cfg, ctx);
    job::assert_qty(job);
    events::emit_slice_settled(
        job::id(job), slice_id, freighter, q,
        freight_net, fee, goods_net, goods_fee, returned, receive_blocked,
    );
}
