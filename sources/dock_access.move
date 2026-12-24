/// Pelusium-managed dock-only Manifest per registered DES.
///
/// The owner points the upgraded world's `Dock` permission at this Manifest
/// (`access::set_listed_rule<Dock>`). Pelusium holds the `ManifestCap` and
/// never returns it. Cargo, power, and fuel stay owner-only.
///
/// Grant/release is one keyed lookup on the same per-character table used for
/// membership. The world `Manifest.characters` Table is written only when the
/// character is first listed or fully released (refcount hits zero).
module pelusium_jobs::dock_access;

use core::access_cap::AccessCap;
use core::entity::Entity;
use core::manifest::{Self, Manifest, ManifestCap};
use std::option;
use std::string;
use sui::clock::{Self, Clock};
use sui::dynamic_field;
use sui::object::{Self, ID, UID};
use sui::table::{Self, Table};
use sui::transfer;
use sui::tx_context::{Self, TxContext};
use pelusium_jobs::config::{Self, Config};
use pelusium_jobs::job::{Self, Job};

const WALKUP_TTL_MS: u64 = 86_400_000;
const MAX_UNUSED_WALKUP: u64 = 4;
const MAX_SWEEP: u64 = 50;
const KIND_WALKUP: u8 = 0;
const KIND_HAUL: u8 = 1;
const MANIFEST_NAME: vector<u8> = b"pelusium.dock";

#[error(code = 0)]
const EAlreadySetup: vector<u8> = b"this DES already has a Pelusium dock roster";
#[error(code = 1)]
const EWrongEntity: vector<u8> = b"roster is not for this job's pickup or drop-off DES";
#[error(code = 2)]
const EWrongManifest: vector<u8> = b"manifest does not belong to this roster";
#[error(code = 3)]
const EWrongCap: vector<u8> = b"AccessCap is not this character's current cap";
#[error(code = 4)]
const EWrongFreighter: vector<u8> = b"sender is not the job's current freighter";
#[error(code = 5)]
const ENoGrant: vector<u8> = b"no live dock grant on this job";
#[error(code = 6)]
const EAlreadyGranted: vector<u8> = b"this job already granted dock access";
#[error(code = 7)]
const EWalkupCap: vector<u8> = b"unused walk-up dock grants for this character are at the cap";
#[error(code = 8)]
const ENotDrawdown: vector<u8> = b"walk-up dock grant is Drawdown only";
#[error(code = 9)]
const ETerminal: vector<u8> = b"job is already terminal";
#[error(code = 10)]
const ENoRoom: vector<u8> = b"no remaining quantity for a walk-up dock grant";
#[error(code = 11)]
const EGrantOutstanding: vector<u8> = b"release dock access before closing this haul";
#[error(code = 12)]
const EUnknownEntity: vector<u8> = b"no dock roster is registered for this DES";
#[error(code = 13)]
const EUnauthorized: vector<u8> = b"only this haul's recorded freighter can release a live grant; poster or anyone may release after that freighter is no longer live";
#[error(code = 14)]
const ENoPickup: vector<u8> = b"convert walk-up dock only after this caller picked up this job";
#[error(code = 15)]
const ERegistryExists: vector<u8> = b"DockRegistry already recorded on Config";
#[error(code = 16)]
const ENotSeed: vector<u8> = b"character is not this roster's setup seed";
#[error(code = 17)]
const ESeedListed: vector<u8> = b"the DES seed character cannot be unlisted";

/// Shared index: DES entity id → DockRoster object id.
public struct DockRegistry has key {
    id: UID,
    by_entity: Table<ID, ID>,
}

/// Wraps the world ManifestCap. Never returned.
public struct DockRoster has key {
    id: UID,
    entity_id: ID,
    manifest_id: ID,
    /// DES entity listed so the owner can `access::set_listed_rule<Dock>`.
    /// Never unlisted when haul refs hit zero.
    seed_character: ID,
    cap: ManifestCap,
    grants: Table<ID, Grant>,
}

/// Per-character refcount on the same key used for Manifest membership.
public struct Grant has store, drop {
    haul_refs: u64,
    walkup_unused: u64,
    walkup_expires_at_ms: u64,
}

public struct DockHeldKey has copy, drop, store {}

/// One haul grant on a shared drawdown job. Stored per character so a second
/// freighter can be released when *their* haul ends.
public struct HeldGrant has store, drop {
    character: ID,
    freighter: address,
}

public struct DockHeld has store {
    grants: vector<HeldGrant>,
}

public struct RosterCreated has copy, drop {
    roster_id: ID,
    manifest_id: ID,
    entity_id: ID,
    owner: address,
}

public struct DockRegistryCreated has copy, drop {
    registry_id: ID,
}

public struct DockGranted has copy, drop {
    roster_id: ID,
    manifest_id: ID,
    entity_id: ID,
    character_id: ID,
    job_id: ID,
    kind: u8,
    expires_at_ms: u64,
    haul_refs: u64,
    walkup_unused: u64,
    listed: bool,
}

public struct DockReleased has copy, drop {
    roster_id: ID,
    manifest_id: ID,
    entity_id: ID,
    character_id: ID,
    job_id: ID,
    haul_refs: u64,
    walkup_unused: u64,
    unlisted: bool,
}

public struct DockProofUnlisted has copy, drop {
    roster_id: ID,
    manifest_id: ID,
    entity_id: ID,
    character_id: ID,
}

/// First publish used to share an unrecorded registry here, which let
/// `create_registry` create a second. Init is a no-op; admin calls
/// `create_registry` on first publish and after upgrade so Config always
/// records the one registry.
fun init(_ctx: &mut TxContext) {}

/// Admin-only, once. Live upgrades do not run `init`, so this is the create
/// path for both a fresh publish and a migrate. Records the shared object id
/// on `Config` so a second call cannot create another registry.
public fun create_registry(cfg: &mut Config, _: &config::AdminCap, ctx: &mut TxContext) {
    config::assert_version(cfg);
    assert!(!config::has_dock_registry(cfg), ERegistryExists);
    let registry = DockRegistry {
        id: object::new(ctx),
        by_entity: table::new(ctx),
    };
    let registry_id = object::id(&registry);
    config::record_dock_registry(cfg, registry_id);
    sui::event::emit(DockRegistryCreated { registry_id });
    transfer::share_object(registry);
}

public fun registry_created_id(e: &DockRegistryCreated): ID { e.registry_id }

public fun seed_character(roster: &DockRoster): ID { roster.seed_character }

public fun walkup_ttl_ms(): u64 { WALKUP_TTL_MS }
public fun max_unused_walkup(): u64 { MAX_UNUSED_WALKUP }
public fun max_sweep(): u64 { MAX_SWEEP }
public fun kind_walkup(): u8 { KIND_WALKUP }
public fun kind_haul(): u8 { KIND_HAUL }

public fun granted_listed(e: &DockGranted): bool { e.listed }
public fun granted_haul_refs(e: &DockGranted): u64 { e.haul_refs }
public fun granted_walkup_unused(e: &DockGranted): u64 { e.walkup_unused }
public fun released_unlisted(e: &DockReleased): bool { e.unlisted }
public fun proof_unlisted_character(e: &DockProofUnlisted): ID { e.character_id }

public fun entity_id(roster: &DockRoster): ID { roster.entity_id }
public fun manifest_id(roster: &DockRoster): ID { roster.manifest_id }
public fun id(roster: &DockRoster): ID { object::id(roster) }

public fun roster_id_of(registry: &DockRegistry, entity: ID): Option<ID> {
    if (table::contains(&registry.by_entity, entity)) {
        option::some(*table::borrow(&registry.by_entity, entity))
    } else {
        option::none()
    }
}

public fun has_roster(registry: &DockRegistry, entity: ID): bool {
    table::contains(&registry.by_entity, entity)
}

public fun grant_haul_refs(roster: &DockRoster, character: ID): u64 {
    if (!table::contains(&roster.grants, character)) return 0;
    table::borrow(&roster.grants, character).haul_refs
}

public fun grant_walkup_unused(roster: &DockRoster, character: ID): u64 {
    if (!table::contains(&roster.grants, character)) return 0;
    table::borrow(&roster.grants, character).walkup_unused
}

public fun grant_walkup_expires_at(roster: &DockRoster, character: ID): u64 {
    if (!table::contains(&roster.grants, character)) return 0;
    table::borrow(&roster.grants, character).walkup_expires_at_ms
}

public fun has_dock_held(job: &Job): bool {
    dynamic_field::exists_(job::uid_ref(job), DockHeldKey {})
}

public fun held_has_character(job: &Job, character: ID): bool {
    if (!has_dock_held(job)) return false;
    let held = dynamic_field::borrow<DockHeldKey, DockHeld>(job::uid_ref(job), DockHeldKey {});
    let mut i = 0;
    let n = held.grants.length();
    while (i < n) {
        if (held.grants[i].character == character) return true;
        i = i + 1;
    };
    false
}

public fun held_has_freighter(job: &Job, who: address): bool {
    if (!has_dock_held(job)) return false;
    let held = dynamic_field::borrow<DockHeldKey, DockHeld>(job::uid_ref(job), DockHeldKey {});
    let mut i = 0;
    let n = held.grants.length();
    while (i < n) {
        if (held.grants[i].freighter == who) return true;
        i = i + 1;
    };
    false
}

/// Owner of `entity` creates a dock-only Manifest, wraps its cap (never
/// returned), and registers the roster. Stores the DES as the setup seed so a
/// follow-up `list_seed_character` can list it; the owner then calls
/// `access::set_listed_rule<Dock>` against the upgraded world package (the
/// new Manifest is shared, so `&Manifest` is not available in this PTB).
public fun setup_roster(
    registry: &mut DockRegistry,
    cfg: &Config,
    entity: &Entity,
    owner_cap: &AccessCap,
    ctx: &mut TxContext,
): ID {
    config::assert_version(cfg);
    assert_current_cap(entity, owner_cap);
    let entity_id = entity.id();
    assert!(!table::contains(&registry.by_entity, entity_id), EAlreadySetup);
    let cap = manifest::new(string::utf8(MANIFEST_NAME), ctx);
    let manifest_id = manifest::manifest_id(&cap);
    let roster = DockRoster {
        id: object::new(ctx),
        entity_id,
        manifest_id,
        seed_character: entity_id,
        cap,
        grants: table::new(ctx),
    };
    let roster_id = object::id(&roster);
    table::add(&mut registry.by_entity, entity_id, roster_id);
    sui::event::emit(RosterCreated {
        roster_id,
        manifest_id,
        entity_id,
        owner: tx_context::sender(ctx),
    });
    transfer::share_object(roster);
    manifest_id
}

/// After `setup_roster`, list the DES (seed, never unlisted) and `character`
/// so the owner can `access::set_listed_rule<Dock>` with a different object
/// than the DES (`&mut Entity` and `&Entity` cannot be the same).
public fun list_seed_character(
    cfg: &Config,
    roster: &DockRoster,
    manifest: &mut Manifest,
    entity: &Entity,
    owner_cap: &AccessCap,
    character: &Entity,
    character_cap: &AccessCap,
) {
    config::assert_version(cfg);
    assert!(object::id(manifest) == roster.manifest_id, EWrongManifest);
    assert!(entity.id() == roster.entity_id, EWrongEntity);
    assert!(entity.id() == roster.seed_character, ENotSeed);
    assert_current_cap(entity, owner_cap);
    assert_current_cap(character, character_cap);
    let _ = ensure_listed(roster, manifest, roster.seed_character);
    if (character.id() != roster.seed_character) {
        let _ = ensure_listed(roster, manifest, character.id());
    };
}

/// DES owner unlists a proof character from this roster's Manifest. The DES
/// seed stays listed. Aborts if that character still has a walk-up or haul ref.
public fun unlist_proof_character(
    cfg: &Config,
    roster: &mut DockRoster,
    manifest: &mut Manifest,
    entity: &Entity,
    owner_cap: &AccessCap,
    character_id: ID,
) {
    config::assert_version(cfg);
    assert!(object::id(manifest) == roster.manifest_id, EWrongManifest);
    assert!(entity.id() == roster.entity_id, EWrongEntity);
    assert_current_cap(entity, owner_cap);
    assert!(character_id != roster.seed_character, ESeedListed);
    if (table::contains(&roster.grants, character_id)) {
        let g = table::borrow(&roster.grants, character_id);
        assert!(g.haul_refs == 0 && g.walkup_unused == 0, EGrantOutstanding);
        let Grant { haul_refs: _, walkup_unused: _, walkup_expires_at_ms: _ } =
            table::remove(&mut roster.grants, character_id);
    };
    if (manifest::contains(manifest, character_id)) {
        manifest::remove_characters(manifest, &roster.cap, vector[character_id]);
    };
    sui::event::emit(DockProofUnlisted {
        roster_id: object::id(roster),
        manifest_id: roster.manifest_id,
        entity_id: roster.entity_id,
        character_id,
    });
}

/// After bonded accept or exclusive claim, in the same PTB. Caller must be the
/// job's current freighter. Does not change accept/claim signatures.
public fun grant_dock_for_job(
    job: &mut Job,
    cfg: &Config,
    pickup: &mut DockRoster,
    pickup_manifest: &mut Manifest,
    dropoff: &mut DockRoster,
    dropoff_manifest: &mut Manifest,
    character: &Entity,
    character_cap: &AccessCap,
    clock: &Clock,
    ctx: &TxContext,
) {
    config::assert_version(cfg);
    job::assert_config(job, cfg);
    assert!(!job::is_terminal(job), ETerminal);
    let sender = tx_context::sender(ctx);
    let live = job::live_freighter(job);
    assert!(option::is_some(&live) && *option::borrow(&live) == sender, EWrongFreighter);
    assert_current_cap(character, character_cap);
    bind_rosters(job, pickup, pickup_manifest, dropoff, dropoff_manifest);
    let character_id = character.id();
    assert!(!held_has_character(job, character_id), EAlreadyGranted);
    let job_id = job::id(job);
    grant_haul(pickup, pickup_manifest, character_id, job_id, clock);
    grant_haul(dropoff, dropoff_manifest, character_id, job_id, clock);
    add_held(job, character_id, sender);
}

/// Walk-up declaration: dock access only. Does not reserve cargo or take a bond.
public fun grant_walkup_dock(
    job: &Job,
    cfg: &Config,
    pickup: &mut DockRoster,
    pickup_manifest: &mut Manifest,
    dropoff: &mut DockRoster,
    dropoff_manifest: &mut Manifest,
    character: &Entity,
    character_cap: &AccessCap,
    clock: &Clock,
    ctx: &TxContext,
) {
    config::assert_version(cfg);
    config::assert_pickup_not_paused(cfg, clock);
    job::assert_config(job, cfg);
    assert!(job::is_drawdown(job), ENotDrawdown);
    assert!(!job::is_terminal(job), ETerminal);
    assert!(job::available(job) > 0, ENoRoom);
    let _sender = tx_context::sender(ctx);
    assert_current_cap(character, character_cap);
    bind_rosters(job, pickup, pickup_manifest, dropoff, dropoff_manifest);
    let character_id = character.id();
    let job_id = job::id(job);
    grant_walkup(pickup, pickup_manifest, character_id, job_id, clock);
    grant_walkup(dropoff, dropoff_manifest, character_id, job_id, clock);
}

/// After walk-up pickup: unused walk-up becomes a haul ref (no extra Manifest write).
/// Requires this caller to have a slice in custody on this job. Converts only
/// when both sides have an unexpired unused walk-up, so a later release cannot
/// decrement a haul ref that belongs to another live job.
public fun convert_walkup_on_pickup(
    job: &mut Job,
    cfg: &Config,
    pickup: &mut DockRoster,
    dropoff: &mut DockRoster,
    character: &Entity,
    character_cap: &AccessCap,
    clock: &Clock,
    ctx: &TxContext,
) {
    config::assert_version(cfg);
    job::assert_config(job, cfg);
    let sender = tx_context::sender(ctx);
    assert!(job::has_live_slice_for(job, sender), ENoPickup);
    assert_current_cap(character, character_cap);
    assert!(pickup.entity_id == job::source_ssu(job), EWrongEntity);
    assert!(dropoff.entity_id == job::dest_ssu(job), EWrongEntity);
    let character_id = character.id();
    if (held_has_character(job, character_id)) return;
    if (grant_walkup_unused(pickup, character_id) == 0 || grant_walkup_unused(dropoff, character_id) == 0) {
        return
    };
    let now = clock::timestamp_ms(clock);
    let exp_p = grant_walkup_expires_at(pickup, character_id);
    let exp_d = grant_walkup_expires_at(dropoff, character_id);
    if ((exp_p > 0 && now > exp_p) || (exp_d > 0 && now > exp_d)) {
        return
    };
    let converted_p = convert_one(pickup, character_id, now);
    let converted_d = convert_one(dropoff, character_id, now);
    if (converted_p && converted_d) {
        add_held(job, character_id, sender);
        emit_convert(pickup, character_id, job::id(job));
        emit_convert(dropoff, character_id, job::id(job));
    };
}

/// Release this character's haul grant from both DES lists. The recorded
/// freighter may end it while live; anyone may end it once that freighter is
/// no longer live. No-op when this character was never held. Does not require
/// the DES Entity.
public fun release_dock_for_job(
    job: &mut Job,
    cfg: &Config,
    pickup: &mut DockRoster,
    pickup_manifest: &mut Manifest,
    dropoff: &mut DockRoster,
    dropoff_manifest: &mut Manifest,
    character_id: ID,
    ctx: &TxContext,
) {
    config::assert_version(cfg);
    job::assert_config(job, cfg);
    if (!held_has_character(job, character_id)) return;
    remove_held(job, character_id, ctx);
    bind_rosters(job, pickup, pickup_manifest, dropoff, dropoff_manifest);
    let job_id = job::id(job);
    release_haul(pickup, pickup_manifest, character_id, job_id);
    release_haul(dropoff, dropoff_manifest, character_id, job_id);
}

/// Permissionless bounded sweep of unused walk-up grants. Indexer supplies the
/// character ids. Does not require the DES Entity.
public fun sweep_expired(
    cfg: &Config,
    roster: &mut DockRoster,
    manifest: &mut Manifest,
    characters: vector<ID>,
    clock: &Clock,
) {
    config::assert_version(cfg);
    assert!(object::id(manifest) == roster.manifest_id, EWrongManifest);
    let now = clock::timestamp_ms(clock);
    let mut i = 0;
    let n = characters.length();
    let cap = if (n > MAX_SWEEP) { MAX_SWEEP } else { n };
    while (i < cap) {
        let character = characters[i];
        i = i + 1;
        if (table::contains(&roster.grants, character)) {
            let (unused, expires) = {
                let g = table::borrow(&roster.grants, character);
                (g.walkup_unused, g.walkup_expires_at_ms)
            };
            if (unused > 0 && now > expires) {
                let mut grant = table::remove(&mut roster.grants, character);
                grant.walkup_unused = 0;
                grant.walkup_expires_at_ms = 0;
                if (grant.haul_refs == 0) {
                    if (character != roster.seed_character && manifest::contains(manifest, character)) {
                        manifest::remove_characters(manifest, &roster.cap, vector[character]);
                    };
                    sui::event::emit(DockReleased {
                        roster_id: object::id(roster),
                        manifest_id: roster.manifest_id,
                        entity_id: roster.entity_id,
                        character_id: character,
                        job_id: object::id_from_address(@0x0),
                        haul_refs: 0,
                        walkup_unused: 0,
                        unlisted: true,
                    });
                } else {
                    let haul_refs = grant.haul_refs;
                    table::add(&mut roster.grants, character, grant);
                    sui::event::emit(DockGranted {
                        roster_id: object::id(roster),
                        manifest_id: roster.manifest_id,
                        entity_id: roster.entity_id,
                        character_id: character,
                        job_id: object::id_from_address(@0x0),
                        kind: KIND_WALKUP,
                        expires_at_ms: 0,
                        haul_refs,
                        walkup_unused: 0,
                        listed: true,
                    });
                };
            };
        };
    };
}

public fun assert_no_live_grant(job: &Job) {
    assert!(!has_dock_held(job), EGrantOutstanding);
}

public fun assert_no_grant_for(job: &Job, who: address) {
    assert!(!held_has_freighter(job, who), EGrantOutstanding);
}

fun bind_rosters(
    job: &Job,
    pickup: &DockRoster,
    pickup_manifest: &Manifest,
    dropoff: &DockRoster,
    dropoff_manifest: &Manifest,
) {
    assert!(pickup.entity_id == job::source_ssu(job), EWrongEntity);
    assert!(dropoff.entity_id == job::dest_ssu(job), EWrongEntity);
    assert!(object::id(pickup_manifest) == pickup.manifest_id, EWrongManifest);
    assert!(object::id(dropoff_manifest) == dropoff.manifest_id, EWrongManifest);
}

fun assert_current_cap(entity: &Entity, cap: &AccessCap) {
    assert!(access_cap_entity(cap) == entity.id(), EWrongCap);
    let current = entity.access_cap_id();
    assert!(option::is_some(&current) && *option::borrow(&current) == object::id(cap), EWrongCap);
}

fun access_cap_entity(cap: &AccessCap): ID {
    core::access_cap::entity(cap)
}

fun grant_haul(
    roster: &mut DockRoster,
    manifest: &mut Manifest,
    character: ID,
    job_id: ID,
    clock: &Clock,
) {
    let listed = ensure_listed(roster, manifest, character);
    let g = borrow_grant_mut(roster, character);
    g.haul_refs = g.haul_refs + 1;
    emit_granted(roster, character, job_id, KIND_HAUL, 0, listed, clock);
}

fun grant_walkup(
    roster: &mut DockRoster,
    manifest: &mut Manifest,
    character: ID,
    job_id: ID,
    clock: &Clock,
) {
    let now = clock::timestamp_ms(clock);
    let listed = ensure_listed(roster, manifest, character);
    let g = borrow_grant_mut(roster, character);
    assert!(g.walkup_unused < MAX_UNUSED_WALKUP, EWalkupCap);
    g.walkup_unused = g.walkup_unused + 1;
    let exp = now + WALKUP_TTL_MS;
    if (exp > g.walkup_expires_at_ms) { g.walkup_expires_at_ms = exp };
    let expires = g.walkup_expires_at_ms;
    emit_granted(roster, character, job_id, KIND_WALKUP, expires, listed, clock);
}

fun convert_one(roster: &mut DockRoster, character: ID, now: u64): bool {
    if (!table::contains(&roster.grants, character)) return false;
    let g = table::borrow_mut(&mut roster.grants, character);
    if (g.walkup_unused == 0) return false;
    if (g.walkup_expires_at_ms > 0 && now > g.walkup_expires_at_ms) return false;
    g.walkup_unused = g.walkup_unused - 1;
    g.haul_refs = g.haul_refs + 1;
    if (g.walkup_unused == 0) { g.walkup_expires_at_ms = 0 };
    true
}

fun release_haul(
    roster: &mut DockRoster,
    manifest: &mut Manifest,
    character: ID,
    job_id: ID,
) {
    if (!table::contains(&roster.grants, character)) return;
    let mut grant = table::remove(&mut roster.grants, character);
    if (grant.haul_refs > 0) { grant.haul_refs = grant.haul_refs - 1 };
    let unlisted = grant.haul_refs == 0 && grant.walkup_unused == 0;
    if (unlisted) {
        if (character != roster.seed_character && manifest::contains(manifest, character)) {
            manifest::remove_characters(manifest, &roster.cap, vector[character]);
        };
        sui::event::emit(DockReleased {
            roster_id: object::id(roster),
            manifest_id: roster.manifest_id,
            entity_id: roster.entity_id,
            character_id: character,
            job_id,
            haul_refs: 0,
            walkup_unused: 0,
            unlisted: true,
        });
    } else {
        let haul_refs = grant.haul_refs;
        let walkup_unused = grant.walkup_unused;
        table::add(&mut roster.grants, character, grant);
        sui::event::emit(DockReleased {
            roster_id: object::id(roster),
            manifest_id: roster.manifest_id,
            entity_id: roster.entity_id,
            character_id: character,
            job_id,
            haul_refs,
            walkup_unused,
            unlisted: false,
        });
    };
}

fun ensure_listed(roster: &DockRoster, manifest: &mut Manifest, character: ID): bool {
    if (!manifest::contains(manifest, character)) {
        manifest::add_characters(manifest, &roster.cap, vector[character]);
    };
    manifest::contains(manifest, character)
}

fun add_held(job: &mut Job, character: ID, freighter: address) {
    if (!has_dock_held(job)) {
        dynamic_field::add(
            job::uid_mut(job),
            DockHeldKey {},
            DockHeld { grants: vector[HeldGrant { character, freighter }] },
        );
        return
    };
    let held = dynamic_field::borrow_mut<DockHeldKey, DockHeld>(job::uid_mut(job), DockHeldKey {});
    held.grants.push_back(HeldGrant { character, freighter });
}

fun remove_held(job: &mut Job, character: ID, ctx: &TxContext) {
    let sender = tx_context::sender(ctx);
    let (empty, freighter) = {
        let held = dynamic_field::borrow_mut<DockHeldKey, DockHeld>(job::uid_mut(job), DockHeldKey {});
        let mut i = 0;
        let n = held.grants.length();
        let mut idx = n;
        while (i < n) {
            if (held.grants[i].character == character) {
                idx = i;
                i = n;
            } else {
                i = i + 1;
            };
        };
        assert!(idx < n, ENoGrant);
        let grant = held.grants.remove(idx);
        (held.grants.is_empty(), grant.freighter)
    };
    if (sender != freighter) {
        assert!(!job::freighter_is_live(job, freighter), EUnauthorized);
    };
    if (empty) {
        let DockHeld { grants } = dynamic_field::remove(job::uid_mut(job), DockHeldKey {});
        grants.destroy_empty();
    };
}

fun emit_convert(roster: &DockRoster, character: ID, job_id: ID) {
    if (!table::contains(&roster.grants, character)) return;
    let g = table::borrow(&roster.grants, character);
    sui::event::emit(DockGranted {
        roster_id: object::id(roster),
        manifest_id: roster.manifest_id,
        entity_id: roster.entity_id,
        character_id: character,
        job_id,
        kind: KIND_HAUL,
        expires_at_ms: g.walkup_expires_at_ms,
        haul_refs: g.haul_refs,
        walkup_unused: g.walkup_unused,
        listed: true,
    });
}

fun borrow_grant_mut(roster: &mut DockRoster, character: ID): &mut Grant {
    if (!table::contains(&roster.grants, character)) {
        table::add(&mut roster.grants, character, Grant {
            haul_refs: 0,
            walkup_unused: 0,
            walkup_expires_at_ms: 0,
        });
    };
    table::borrow_mut(&mut roster.grants, character)
}

fun emit_granted(
    roster: &DockRoster,
    character: ID,
    job_id: ID,
    kind: u8,
    expires_at_ms: u64,
    listed: bool,
    _clock: &Clock,
) {
    let g = table::borrow(&roster.grants, character);
    sui::event::emit(DockGranted {
        roster_id: object::id(roster),
        manifest_id: roster.manifest_id,
        entity_id: roster.entity_id,
        character_id: character,
        job_id,
        kind,
        expires_at_ms,
        haul_refs: g.haul_refs,
        walkup_unused: g.walkup_unused,
        listed,
    });
}

#[test_only]
public fun init_for_test(ctx: &mut TxContext) { init(ctx) }

#[test_only]
public fun take_shared_registry(scenario: &sui::test_scenario::Scenario): DockRegistry {
    sui::test_scenario::take_shared<DockRegistry>(scenario)
}
