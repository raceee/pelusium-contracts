/// begin_pickup / confirm_pickup. M-2: walk-up posts slice_bond; claim posts
/// a 0 coin and moves the claim bond; BondedHaul posts 0 and moves the
/// assignment bond. H-1: claim intent does not re-check approval.
module pelusium_jobs::pickup;

use core::admin_service::AdminACL;
use core::entity::Entity;
use core::request::Request;
use inventory::inventory;
use inventory::item::Item;
use sui::balance::Balance;
use sui::clock::{Self, Clock};
use sui::coin::{Self, Coin};
use sui::object::{Self, ID};
use sui::sui::SUI;
use sui::tx_context::{Self, TxContext};
use armature::ou::OU;
use pelusium_jobs::approval;
use pelusium_jobs::config::{Self, Config};
use pelusium_jobs::courier_trust::{CourierExposure, VerifiedTrust};
use pelusium_jobs::drawdown;
use pelusium_jobs::events;
use pelusium_jobs::job::{Self, Job};
use pelusium_jobs::org_gate::{Self, Ancestry};
use pelusium_jobs::pickup_rule;
use pelusium_jobs::proofs;
use pelusium_jobs::qty;

const INTENT_WALKUP: u8 = 0;
const INTENT_CLAIM: u8 = 1;
const INTENT_ASSIGNED: u8 = 2;

#[error(code = 0)]
const EWrongIntent: vector<u8> = b"pickup intent does not match job state";
#[error(code = 1)]
const EWrongBond: vector<u8> = b"posted bond does not match the required amount";
#[error(code = 2)]
const EWrongFreighter: vector<u8> = b"sender is not the claim or assigned freighter";
#[error(code = 3)]
const EClaimExpired: vector<u8> = b"exclusive claim pickup deadline has passed";
#[error(code = 4)]
const EWrongQty: vector<u8> = b"pickup qty does not match the claim or assignment";
#[error(code = 5)]
const EHasClaim: vector<u8> = b"walk-up is blocked while an exclusive claim is live";
#[error(code = 6)]
const EWrongItem: vector<u8> = b"withdrawn item does not match the pickup ticket";
#[error(code = 7)]
const EWrongShip: vector<u8> = b"ship cannot be the dest SSU";
#[error(code = 8)]
const EWrongTicket: vector<u8> = b"pickup ticket is not for this job";
#[error(code = 9)]
const ESliceCap: vector<u8> = b"active slice cap reached";
#[error(code = 10)]
const ETerminal: vector<u8> = b"job is already terminal";
#[error(code = 11)]
const EWrongMode: vector<u8> = b"walk-up pickup is Drawdown only";
#[error(code = 12)]
const EDeadline: vector<u8> = b"now + min slice sla exceeds the job deadline";
#[error(code = 13)]
const EPartial: vector<u8> = b"this job does not allow a partial walk-up pickup";

/// Hot potato. No drop / copy / store / key: must be consumed by confirm_pickup.
public struct PickupTicket {
    job_id: ID,
    slice_seq: u64,
    source_id: ID,
    type_id: u64,
    qty: u64,
    freighter: address,
    bond: Balance<SUI>,
    from_claim: bool,
    from_assigned: bool,
    trust_value_mist: u64,
}

public fun begin_pickup(
    job: &mut Job,
    cfg: &Config,
    exposure: &mut CourierExposure,
    mut trust: Option<VerifiedTrust>,
    acl: &AdminACL,
    source: &mut Entity,
    req: &mut Request,
    qty: u64,
    bond: Coin<SUI>,
    intent: u8,
    clock: &Clock,
    ctx: &mut TxContext,
): PickupTicket {
    config::assert_pickup_not_paused(cfg, clock);
    job::assert_config(job, cfg);
    assert!(!job::is_terminal(job), ETerminal);
    let freighter = tx_context::sender(ctx);
    let now = clock::timestamp_ms(clock);
    proofs::assert_not_self_dealing(
        freighter,
        job::poster(job),
        job::seller(job),
        job::proofs_source_prover(job),
        job::proofs_dest_prover(job),
        acl,
    );
    proofs::assert_source_unchanged(source, job::source_ssu(job), job::proofs_source_cap_id(job));
    assert!(
        now + job::terms_min_slice_sla_ms(job::terms(job)) <= job::deadline_ms(job),
        EDeadline,
    );
    if (intent == INTENT_WALKUP) {
        org_gate::assert_may_accept(job, freighter);
    };
    begin_pickup_after_gate(
        job, exposure, trust, source, req, qty, bond, intent, freighter, now,
    )
}

public fun begin_pickup_for_org(
    job: &mut Job,
    cfg: &Config,
    exposure: &mut CourierExposure,
    mut trust: Option<VerifiedTrust>,
    acl: &AdminACL,
    source: &mut Entity,
    req: &mut Request,
    qty: u64,
    bond: Coin<SUI>,
    intent: u8,
    org: &OU,
    ancestry: Ancestry,
    clock: &Clock,
    ctx: &mut TxContext,
): PickupTicket {
    config::assert_pickup_not_paused(cfg, clock);
    job::assert_config(job, cfg);
    assert!(!job::is_terminal(job), ETerminal);
    let freighter = tx_context::sender(ctx);
    let now = clock::timestamp_ms(clock);
    proofs::assert_not_self_dealing(
        freighter,
        job::poster(job),
        job::seller(job),
        job::proofs_source_prover(job),
        job::proofs_dest_prover(job),
        acl,
    );
    proofs::assert_source_unchanged(source, job::source_ssu(job), job::proofs_source_cap_id(job));
    assert!(
        now + job::terms_min_slice_sla_ms(job::terms(job)) <= job::deadline_ms(job),
        EDeadline,
    );
    if (intent == INTENT_WALKUP) {
        org_gate::assert_may_accept_unit(job, freighter, org, ancestry);
    } else {
        org_gate::destroy_ancestry_for_pickup(ancestry);
    };
    begin_pickup_after_gate(
        job, exposure, trust, source, req, qty, bond, intent, freighter, now,
    )
}

fun begin_pickup_after_gate(
    job: &mut Job,
    exposure: &mut CourierExposure,
    mut trust: Option<VerifiedTrust>,
    source: &mut Entity,
    req: &mut Request,
    qty: u64,
    bond: Coin<SUI>,
    intent: u8,
    freighter: address,
    now: u64,
): PickupTicket {
    let (from_claim, from_assigned, take_bond, trust_value, take_qty) = if (intent == INTENT_WALKUP) {
        assert!(job::is_drawdown(job), EWrongMode);
        assert!(!job::has_claim(job), EHasClaim);
        if (job::needs_drawdown_approval(job)) {
            approval::assert_live_for(job, freighter, now);
        };
        qty::assert_slice_qty(job::available(job), qty, job::terms_min_slice(job::terms(job)), job::qty_decimals(job));
        assert!(job::allow_partial(job) || qty == job::available(job), EPartial);
        let need = qty::slice_bond(job::bond_base(job), qty, job::total(job));
        assert!(coin::value(&bond) == need, EWrongBond);
        let tv = qty::trust_value(job::freight_funded(job), job::goods_funded(job), qty, job::total(job));
        let admitted = drawdown::admit_walkup(job, exposure, &mut trust, freighter, tv);
        if (admitted > 0) { job::add_trust_outstanding(job, admitted); };
        (false, false, coin::into_balance(bond), admitted, qty)
    } else if (intent == INTENT_CLAIM) {
        assert!(job::has_claim(job), EWrongIntent);
        assert!(coin::value(&bond) == 0, EWrongBond);
        coin::destroy_zero(bond);
        let mut c = option::extract(job::claim_mut(job));
        assert!(job::claim_freighter(&c) == freighter, EWrongFreighter);
        assert!(now <= job::claim_deadline(&c), EClaimExpired);
        assert!(qty == job::claim_qty(&c), EWrongQty);
        // H-1: do not re-check approval.
        let tv = job::claim_trust(&c);
        let b = job::extract_claim_bond(&mut c);
        job::destroy_claim(c);
        job::clear_source_missing(job);
        (true, false, b, tv, qty)
    } else {
        assert!(intent == INTENT_ASSIGNED, EWrongIntent);
        assert!(job::is_bonded(job), EWrongIntent);
        assert!(job::has_assignment(job), EWrongIntent);
        assert!(coin::value(&bond) == 0, EWrongBond);
        coin::destroy_zero(bond);
        approval::assert_live_for(job, freighter, now);
        let total = job::total(job);
        let ff = job::freight_funded(job);
        let gf = job::goods_funded(job);
        let mut a = option::extract(job::assignment_mut(job));
        assert!(job::assignment_freighter(&a) == freighter, EWrongFreighter);
        assert!(qty == total, EWrongQty);
        let tv = qty::trust_value(ff, gf, qty, qty);
        let admitted = if (job::terms_trust_exposure_id(job::terms(job)) == object::id_from_address(@0x0)) {
            0
        } else { tv };
        let b = job::extract_assignment_bond(&mut a);
        job::destroy_assignment(a);
        job::clear_source_missing(job);
        (false, true, b, admitted, qty)
    };
    let _ = trust;

    assert!(job::active_slices(job) < job::terms_max_active_slices(job::terms(job)), ESliceCap);
    pickup_rule::spawn_withdraw(
        source,
        job::source_ssu(job),
        job::type_id(job),
        take_qty,
        job::proofs_source_component(job),
        req,
    );
    job::take_available(job, take_qty);
    let slice_seq = job::inc_slices(job);
    // I-1: claim/assigned bonds are already in bond_held; walk-up posts a new coin.
    if (intent == INTENT_WALKUP) {
        job::add_bond_held(job, sui::balance::value(&take_bond));
    };
    PickupTicket {
        job_id: job::id(job),
        slice_seq,
        source_id: job::source_ssu(job),
        type_id: job::type_id(job),
        qty: take_qty,
        freighter,
        bond: take_bond,
        from_claim,
        from_assigned,
        trust_value_mist: trust_value,
    }
}

public fun confirm_pickup(
    job: &mut Job,
    cfg: &Config,
    ship: &mut Entity,
    req: &mut Request,
    item: Item,
    ticket: PickupTicket,
    clock: &Clock,
    ctx: &TxContext,
) {
    job::assert_config(job, cfg);
    let PickupTicket {
        job_id, slice_seq, source_id, type_id, qty, freighter, bond, from_claim, from_assigned, trust_value_mist,
    } = ticket;
    assert!(job_id == job::id(job), EWrongTicket);
    assert!(tx_context::sender(ctx) == freighter, EWrongFreighter);
    assert!(ship.id() != job::dest_ssu(job), EWrongShip);
    assert!(ship.id() != job::source_ssu(job), EWrongShip);
    assert!(item.source() == source_id, EWrongItem);
    assert!(item.quantity() == qty, EWrongItem);
    assert!(pelusium_jobs::item_type::from_key(&item.key()) == type_id, EWrongItem);
    inventory::deposit(ship, req, item);
    let now = clock::timestamp_ms(clock);
    let mut sla = now + job::terms_slice_sla_ms(job::terms(job));
    if (sla > job::deadline_ms(job)) { sla = job::deadline_ms(job) };
    let bond_mist = sui::balance::value(&bond);
    let slice = job::new_slice(
        slice_seq, freighter, qty, type_id, ship.id(), now, sla, bond, trust_value_mist, from_claim, from_assigned,
    );
    job::add_slice(job, slice);
    if (job::is_bonded(job)) {
        job::set_status(job, job::status_picked_up());
    } else {
        job::set_status(job, job::status_drawing_down());
    };
    events::emit_slice_picked_up(job_id, slice_seq, freighter, qty, ship.id(), bond_mist, from_claim, sla);
}

public fun intent_walkup(): u8 { INTENT_WALKUP }
public fun intent_claim(): u8 { INTENT_CLAIM }
public fun intent_assigned(): u8 { INTENT_ASSIGNED }

#[test_only]
public fun destroy_ticket_for_test(ticket: PickupTicket) {
    let PickupTicket {
        job_id: _,
        slice_seq: _,
        source_id: _,
        type_id: _,
        qty: _,
        freighter: _,
        bond,
        from_claim: _,
        from_assigned: _,
        trust_value_mist: _,
    } = ticket;
    sui::balance::destroy_for_testing(bond);
}

public fun ticket_qty(t: &PickupTicket): u64 { t.qty }
public fun ticket_slice_seq(t: &PickupTicket): u64 { t.slice_seq }
public fun ticket_from_claim(t: &PickupTicket): bool { t.from_claim }
