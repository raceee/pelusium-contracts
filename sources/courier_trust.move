/// Step 3 courier trust limits: on-chain enforcement (D3).
///
/// A freighter may hold at most `cap_mist` of on-chain cargo value at once,
/// summed across every job. Value is `ceil((freight+goods)*q/total)` and is
/// never poster-declared. Exposure is released only on delivery or
/// receive-blocked settle, never on forfeit. Unpicked claim ends queue a
/// release (M-3).
///
/// Source + tests only. Not published; publishing is the Step 4 upgrade.
/// SPDX-License-Identifier: MIT
#[allow(duplicate_alias)]
module pelusium_jobs::courier_trust;

use std::bcs;
use sui::clock::{Self, Clock};
use sui::object::{Self, ID, UID};
use sui::table::{Self, Table};
use sui::transfer;
use sui::tx_context::{Self, TxContext};
use core::sig_verify;
use pelusium_jobs::config::{Self, AdminCap, Config};

/// Domain tag inside every signed limit, so a signature over another message
/// type from the same backend key can never parse as a trust limit.
const TRUST_LIMIT_DOMAIN: vector<u8> = b"pelusium:trust_limit:v1";

#[error(code = 0)]
const EBadSignature: vector<u8> = b"trust limit signature invalid";
#[error(code = 1)]
const EWrongCourier: vector<u8> = b"trust limit is for a different courier";
#[error(code = 2)]
const EExpired: vector<u8> = b"trust limit expired";
#[error(code = 3)]
const ETtlTooLong: vector<u8> = b"trust limit lifetime exceeds the configured maximum";
#[error(code = 4)]
const EPolicyVersion: vector<u8> = b"trust limit policy version is not current";
#[error(code = 5)]
const EWrongExposure: vector<u8> = b"trust limit or exposure table is not this deployment's";
#[error(code = 6)]
const EPaused: vector<u8> = b"trust admissions are paused";
#[error(code = 7)]
const EExposureUnderflow: vector<u8> = b"exposure release exceeds recorded exposure";
#[error(code = 8)]
const EZeroTtl: vector<u8> = b"max trust limit lifetime must be positive";
#[error(code = 9)]
const ENoRoom: vector<u8> = b"trust cap has no room for this load";

/// Shared. Who signs limits, which policy version is current, and how long a
/// limit may live. Bumping `policy_version` invalidates every outstanding limit.
public struct TrustConfig has key {
    id: UID,
    signer_addr: address,
    policy_version: u64,
    max_ttl_ms: u64,
    exposure_id: ID,
    paused: bool,
}

/// Shared. In-custody declared value (mist) per courier, across all shipments.
public struct CourierExposure has key {
    id: UID,
    config_id: ID,
    by_courier: Table<address, u64>,
}

/// What the backend signs: BCS of this struct, as a Sui personal message.
public struct TrustLimit has copy, drop, store {
    domain: vector<u8>,
    exposure_id: ID,
    courier: address,
    cap_mist: u64,
    policy_version: u64,
    expires_ms: u64,
}

/// A limit checked in this transaction for its sender. No `copy`/`store`:
/// each admission consumes one, and it cannot outlive the transaction.
public struct VerifiedTrust has drop {
    exposure_id: ID,
    courier: address,
    cap_mist: u64,
}

// === Admin ===

/// Create and share the config and its exposure table (once, after the upgrade).
public fun create(
    protocol: &Config,
    _cap: &AdminCap,
    signer_addr: address,
    policy_version: u64,
    max_ttl_ms: u64,
    ctx: &mut TxContext,
) {
    config::assert_version(protocol);
    let (cfg, exposure) = new_pair(signer_addr, policy_version, max_ttl_ms, ctx);
    transfer::share_object(cfg);
    transfer::share_object(exposure);
}

public fun set_signer(protocol: &Config, cfg: &mut TrustConfig, _cap: &AdminCap, signer_addr: address) {
    config::assert_version(protocol);
    cfg.signer_addr = signer_addr;
}

/// Invalidates every outstanding limit (e.g. after a config change or key rotation).
public fun set_policy_version(protocol: &Config, cfg: &mut TrustConfig, _cap: &AdminCap, policy_version: u64) {
    config::assert_version(protocol);
    cfg.policy_version = policy_version;
}

public fun set_max_ttl_ms(protocol: &Config, cfg: &mut TrustConfig, _cap: &AdminCap, max_ttl_ms: u64) {
    config::assert_version(protocol);
    assert!(max_ttl_ms > 0, EZeroTtl);
    cfg.max_ttl_ms = max_ttl_ms;
}

/// Pausing blocks new admissions only. Deliveries, strands and releases still work.
public fun set_paused(protocol: &Config, cfg: &mut TrustConfig, _cap: &AdminCap, paused: bool) {
    config::assert_version(protocol);
    cfg.paused = paused;
}

fun new_pair(signer_addr: address, policy_version: u64, max_ttl_ms: u64, ctx: &mut TxContext): (TrustConfig, CourierExposure) {
    assert!(max_ttl_ms > 0, EZeroTtl);
    let cfg_uid = object::new(ctx);
    let exposure_uid = object::new(ctx);
    let cfg = TrustConfig {
        id: cfg_uid,
        signer_addr,
        policy_version,
        max_ttl_ms,
        exposure_id: object::uid_to_inner(&exposure_uid),
        paused: false,
    };
    let exposure = CourierExposure {
        id: exposure_uid,
        config_id: object::id(&cfg),
        by_courier: table::new(ctx),
    };
    (cfg, exposure)
}

// === Limits ===

/// Build a limit (PTBs cannot construct structs). The domain tag is fixed.
public fun new_trust_limit(
    exposure_id: ID,
    courier: address,
    cap_mist: u64,
    policy_version: u64,
    expires_ms: u64,
): TrustLimit {
    TrustLimit { domain: TRUST_LIMIT_DOMAIN, exposure_id, courier, cap_mist, policy_version, expires_ms }
}

/// The exact bytes the backend signs (then wraps as a Sui personal message).
public fun trust_limit_message(limit: &TrustLimit): vector<u8> {
    bcs::to_bytes(limit)
}

public fun signature_valid(cfg: &TrustConfig, limit: &TrustLimit, signature: vector<u8>): bool {
    sig_verify::verify_signature(bcs::to_bytes(limit), signature, cfg.signer_addr)
}

/// Check a signed limit for this transaction's sender.
public fun verify(
    cfg: &TrustConfig,
    exposure: &CourierExposure,
    limit: TrustLimit,
    signature: vector<u8>,
    clock: &Clock,
    ctx: &TxContext,
): VerifiedTrust {
    assert!(signature_valid(cfg, &limit, signature), EBadSignature);
    check_fields(cfg, exposure, &limit, clock::timestamp_ms(clock), tx_context::sender(ctx))
}

fun check_fields(cfg: &TrustConfig, exposure: &CourierExposure, limit: &TrustLimit, now: u64, sender: address): VerifiedTrust {
    assert!(!cfg.paused, EPaused);
    assert!(object::id(exposure) == cfg.exposure_id && limit.exposure_id == cfg.exposure_id, EWrongExposure);
    assert!(limit.domain == TRUST_LIMIT_DOMAIN, EBadSignature);
    assert!(limit.courier == sender, EWrongCourier);
    assert!(limit.policy_version == cfg.policy_version, EPolicyVersion);
    assert!(now <= limit.expires_ms, EExpired);
    assert!(limit.expires_ms - now <= cfg.max_ttl_ms, ETtlTooLong);
    VerifiedTrust { exposure_id: cfg.exposure_id, courier: sender, cap_mist: limit.cap_mist }
}

// === Exposure (package) ===

public(package) fun verified_courier(v: &VerifiedTrust): address { v.courier }
public(package) fun verified_cap(v: &VerifiedTrust): u64 { v.cap_mist }
public(package) fun verified_exposure_id(v: &VerifiedTrust): ID { v.exposure_id }

/// Value the courier can still take on: cap minus current exposure, floor 0.
public(package) fun room(v: &VerifiedTrust, exposure: &CourierExposure): u64 {
    let used = exposure_of(exposure, v.courier);
    if (used >= v.cap_mist) { 0 } else { v.cap_mist - used }
}

public(package) fun assert_room(v: &VerifiedTrust, exposure: &CourierExposure, value: u64) {
    assert!(room(v, exposure) >= value, ENoRoom);
}

public(package) fun add(exposure: &mut CourierExposure, courier: address, value: u64) {
    if (value == 0) {
        return
    };
    if (table::contains(&exposure.by_courier, courier)) {
        let cur = table::borrow_mut(&mut exposure.by_courier, courier);
        *cur = *cur + value;
    } else {
        table::add(&mut exposure.by_courier, courier, value);
    }
}

public(package) fun release(exposure: &mut CourierExposure, courier: address, value: u64) {
    if (value == 0) {
        return
    };
    assert!(table::contains(&exposure.by_courier, courier), EExposureUnderflow);
    let cur = *table::borrow(&exposure.by_courier, courier);
    assert!(cur >= value, EExposureUnderflow);
    if (cur == value) {
        table::remove(&mut exposure.by_courier, courier);
    } else {
        *table::borrow_mut(&mut exposure.by_courier, courier) = cur - value;
    }
}

// === Reads ===

public fun exposure_of(exposure: &CourierExposure, courier: address): u64 {
    if (table::contains(&exposure.by_courier, courier)) { *table::borrow(&exposure.by_courier, courier) } else { 0 }
}
public fun exposure_table_id(cfg: &TrustConfig): ID { cfg.exposure_id }
public fun exposure_config_id(exposure: &CourierExposure): ID { exposure.config_id }
public fun trust_signer(cfg: &TrustConfig): address { cfg.signer_addr }
public fun policy_version(cfg: &TrustConfig): u64 { cfg.policy_version }
public fun max_ttl_ms(cfg: &TrustConfig): u64 { cfg.max_ttl_ms }
public fun is_paused(cfg: &TrustConfig): bool { cfg.paused }

// === Test only ===

#[test_only]
public fun new_for_test(signer_addr: address, policy_version: u64, max_ttl_ms: u64, ctx: &mut TxContext): (TrustConfig, CourierExposure) {
    new_pair(signer_addr, policy_version, max_ttl_ms, ctx)
}

#[test_only]
public fun share_for_test(cfg: TrustConfig, exposure: CourierExposure) {
    transfer::share_object(cfg);
    transfer::share_object(exposure);
}

/// Every check except the signature, for flow tests (signatures are tested with fixed vectors).
#[test_only]
public fun verify_unsigned_for_test(
    cfg: &TrustConfig,
    exposure: &CourierExposure,
    limit: TrustLimit,
    clock: &Clock,
    ctx: &TxContext,
): VerifiedTrust {
    check_fields(cfg, exposure, &limit, clock::timestamp_ms(clock), tx_context::sender(ctx))
}

#[test_only]
public fun release_for_test(exposure: &mut CourierExposure, courier: address, value: u64) {
    release(exposure, courier, value)
}
