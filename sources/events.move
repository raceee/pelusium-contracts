/// One event family keyed by job_id (+ slice_id).
module pelusium_jobs::events;

use sui::event;
use sui::object::ID;

public struct JobCreated has copy, drop {
    job_id: ID,
    mode: u8,
    kind: u8,
    poster: address,
    seller: Option<address>,
    source_ssu: ID,
    dest_ssu: ID,
    type_id: u64,
    total_qty: u64,
    freight_funded: u64,
    goods_funded: u64,
    collateral_mist: u64,
    deadline_ms: u64,
    origin_bid: Option<ID>,
    designated_freighter: Option<address>,
}

public struct BidLocked has copy, drop {
    bid_id: ID,
    poster: address,
    dest_ssu: ID,
    type_id: u64,
    qty: u64,
    freight: u64,
    goods: u64,
    collateral_mist: u64,
    single_haul: bool,
    strict_dual_fill: bool,
}

public struct BidFilled has copy, drop {
    bid_id: ID,
    job_id: ID,
    seller: address,
    source_ssu: ID,
}

public struct BidCancelled has copy, drop { bid_id: ID, poster: address }

public struct PickupApproved has copy, drop {
    job_id: ID,
    approver: address,
    freighter: Option<address>,
    expires_at_ms: u64,
    window_ms: u64,
}

public struct PickupRevoked has copy, drop {
    job_id: ID,
    revoker: address,
    claim_bond_returned: bool,
}

public struct ClaimOpened has copy, drop {
    job_id: ID,
    claim_id: u64,
    freighter: address,
    qty: u64,
    bond_mist: u64,
    pickup_deadline_ms: u64,
}

public struct ClaimClosed has copy, drop {
    job_id: ID,
    claim_id: u64,
    freighter: address,
    bond_to_treasury: bool,
    bond_returned: bool,
}

public struct Accepted has copy, drop {
    job_id: ID,
    freighter: address,
    bond_mist: u64,
    sla_deadline_ms: u64,
}

public struct SlicePickedUp has copy, drop {
    job_id: ID,
    slice_id: u64,
    freighter: address,
    qty: u64,
    ship: ID,
    bond_mist: u64,
    from_claim: bool,
    sla_deadline_ms: u64,
}

public struct SliceSettled has copy, drop {
    job_id: ID,
    slice_id: u64,
    freighter: address,
    qty: u64,
    freight_paid: u64,
    fee_paid: u64,
    goods_paid: u64,
    goods_fee_paid: u64,
    bond_returned: u64,
    receive_blocked: bool,
}

public struct SliceExpired has copy, drop {
    job_id: ID,
    slice_id: u64,
    freighter: address,
    qty: u64,
    bond_to_seller: u64,
    bond_to_poster: u64,
    bond_to_treasury: u64,
    goods_fee: u64,
}

public struct SourceBlocked has copy, drop {
    job_id: ID,
    reporter: address,
    blocked_at_ms: u64,
}

public struct DropoffBlocked has copy, drop {
    job_id: ID,
    slice_id: u64,
    reporter: address,
    blocked_at_ms: u64,
}

public struct DropoffBlockCleared has copy, drop {
    job_id: ID,
    slice_id: u64,
    cleared_at_ms: u64,
}

public struct SourceMissingChallenged has copy, drop {
    job_id: ID,
    claim_id: u64,
    freighter: address,
    opened_at_ms: u64,
}

public struct DestMissingChallenged has copy, drop {
    job_id: ID,
    slice_id: u64,
    freighter: address,
    opened_at_ms: u64,
}

public struct SourceMissingRefuted has copy, drop {
    job_id: ID,
    claim_id: u64,
    refuter: address,
    refuted_at_ms: u64,
}

public struct DestMissingRefuted has copy, drop {
    job_id: ID,
    slice_id: u64,
    refuter: address,
    refuted_at_ms: u64,
}

public struct JobClosed has copy, drop {
    job_id: ID,
    status: u8,
    refunded: u64,
    cancelled_qty: u64,
}

public struct RemainderCancelled has copy, drop {
    job_id: ID,
    qty: u64,
    refunded: u64,
}

public(package) fun emit_job_created(
    job_id: ID, mode: u8, kind: u8, poster: address, seller: Option<address>,
    source_ssu: ID, dest_ssu: ID, type_id: u64, total_qty: u64,
    freight_funded: u64, goods_funded: u64, collateral_mist: u64, deadline_ms: u64, origin_bid: Option<ID>,
    designated_freighter: Option<address>,
) {
    event::emit(JobCreated {
        job_id, mode, kind, poster, seller, source_ssu, dest_ssu, type_id, total_qty,
        freight_funded, goods_funded, collateral_mist, deadline_ms, origin_bid, designated_freighter,
    })
}

public fun job_created_designated(e: &JobCreated): Option<address> { e.designated_freighter }
public fun job_created_collateral(e: &JobCreated): u64 { e.collateral_mist }
public(package) fun emit_bid_locked(
    bid_id: ID, poster: address, dest_ssu: ID, type_id: u64, qty: u64,
    freight: u64, goods: u64, collateral_mist: u64, single_haul: bool, strict_dual_fill: bool,
) {
    event::emit(BidLocked {
        bid_id, poster, dest_ssu, type_id, qty, freight, goods, collateral_mist, single_haul, strict_dual_fill,
    })
}
public fun bid_locked_collateral(e: &BidLocked): u64 { e.collateral_mist }
public(package) fun emit_bid_filled(bid_id: ID, job_id: ID, seller: address, source_ssu: ID) {
    event::emit(BidFilled { bid_id, job_id, seller, source_ssu })
}
public(package) fun emit_bid_cancelled(bid_id: ID, poster: address) {
    event::emit(BidCancelled { bid_id, poster })
}
public(package) fun emit_pickup_approved(job_id: ID, approver: address, freighter: Option<address>, expires_at_ms: u64, window_ms: u64) {
    event::emit(PickupApproved { job_id, approver, freighter, expires_at_ms, window_ms })
}
public(package) fun emit_pickup_revoked(job_id: ID, revoker: address, claim_bond_returned: bool) {
    event::emit(PickupRevoked { job_id, revoker, claim_bond_returned })
}
public(package) fun emit_claim_opened(job_id: ID, claim_id: u64, freighter: address, qty: u64, bond_mist: u64, pickup_deadline_ms: u64) {
    event::emit(ClaimOpened { job_id, claim_id, freighter, qty, bond_mist, pickup_deadline_ms })
}
public(package) fun emit_claim_closed(job_id: ID, claim_id: u64, freighter: address, bond_to_treasury: bool, bond_returned: bool) {
    event::emit(ClaimClosed { job_id, claim_id, freighter, bond_to_treasury, bond_returned })
}
public(package) fun emit_accepted(job_id: ID, freighter: address, bond_mist: u64, sla_deadline_ms: u64) {
    event::emit(Accepted { job_id, freighter, bond_mist, sla_deadline_ms })
}
public(package) fun emit_slice_picked_up(
    job_id: ID, slice_id: u64, freighter: address, qty: u64, ship: ID,
    bond_mist: u64, from_claim: bool, sla_deadline_ms: u64,
) {
    event::emit(SlicePickedUp { job_id, slice_id, freighter, qty, ship, bond_mist, from_claim, sla_deadline_ms })
}
public(package) fun emit_slice_settled(
    job_id: ID, slice_id: u64, freighter: address, qty: u64,
    freight_paid: u64, fee_paid: u64, goods_paid: u64, goods_fee_paid: u64,
    bond_returned: u64, receive_blocked: bool,
) {
    event::emit(SliceSettled {
        job_id, slice_id, freighter, qty, freight_paid, fee_paid, goods_paid, goods_fee_paid,
        bond_returned, receive_blocked,
    })
}
public(package) fun emit_slice_expired(
    job_id: ID, slice_id: u64, freighter: address, qty: u64,
    bond_to_seller: u64, bond_to_poster: u64, bond_to_treasury: u64,
    goods_fee: u64,
) {
    event::emit(SliceExpired {
        job_id, slice_id, freighter, qty, bond_to_seller, bond_to_poster, bond_to_treasury, goods_fee,
    })
}

public fun slice_expired_goods_fee(e: &SliceExpired): u64 { e.goods_fee }
public fun slice_expired_to_treasury(e: &SliceExpired): u64 { e.bond_to_treasury }
public fun slice_expired_to_poster(e: &SliceExpired): u64 { e.bond_to_poster }
public fun slice_expired_to_seller(e: &SliceExpired): u64 { e.bond_to_seller }
public(package) fun emit_source_blocked(job_id: ID, reporter: address, blocked_at_ms: u64) {
    event::emit(SourceBlocked { job_id, reporter, blocked_at_ms })
}
public(package) fun emit_dropoff_blocked(job_id: ID, slice_id: u64, reporter: address, blocked_at_ms: u64) {
    event::emit(DropoffBlocked { job_id, slice_id, reporter, blocked_at_ms })
}
public(package) fun emit_dropoff_block_cleared(job_id: ID, slice_id: u64, cleared_at_ms: u64) {
    event::emit(DropoffBlockCleared { job_id, slice_id, cleared_at_ms })
}
public(package) fun emit_source_missing_challenged(
    job_id: ID, claim_id: u64, freighter: address, opened_at_ms: u64,
) {
    event::emit(SourceMissingChallenged { job_id, claim_id, freighter, opened_at_ms })
}
public(package) fun emit_dest_missing_challenged(
    job_id: ID, slice_id: u64, freighter: address, opened_at_ms: u64,
) {
    event::emit(DestMissingChallenged { job_id, slice_id, freighter, opened_at_ms })
}
public(package) fun emit_source_missing_refuted(
    job_id: ID, claim_id: u64, refuter: address, refuted_at_ms: u64,
) {
    event::emit(SourceMissingRefuted { job_id, claim_id, refuter, refuted_at_ms })
}
public(package) fun emit_dest_missing_refuted(
    job_id: ID, slice_id: u64, refuter: address, refuted_at_ms: u64,
) {
    event::emit(DestMissingRefuted { job_id, slice_id, refuter, refuted_at_ms })
}
#[test_only]
public fun slice_settled_receive_blocked(e: &SliceSettled): bool { e.receive_blocked }
public(package) fun emit_job_closed(job_id: ID, status: u8, refunded: u64, cancelled_qty: u64) {
    event::emit(JobClosed { job_id, status, refunded, cancelled_qty })
}
public(package) fun emit_remainder_cancelled(job_id: ID, qty: u64, refunded: u64) {
    event::emit(RemainderCancelled { job_id, qty, refunded })
}
