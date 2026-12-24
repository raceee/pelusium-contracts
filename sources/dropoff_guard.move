/// D15: a freighter must not be able to take cargo back out of the dest SSU
/// it delivers to. Ported from pelusium-delivery::dropoff_guard.
module pelusium_jobs::dropoff_guard;

use core::access_cap::{Self, AccessCap, Owner};
use core::action::Action;
use core::admin_service::{Self, Admin, AdminACL};
use core::entity::Entity;
use inventory::inventory::Withdrawal;

#[error(code = 0)]
const ENotDropoffOwner: vector<u8> = b"the cap is not the dest SSU's current AccessCap";
#[error(code = 1)]
const EDropoffUnproven: vector<u8> = b"the poster has not proven it owns the dest SSU yet";
#[error(code = 2)]
const EDropoffOwnerChanged: vector<u8> = b"the dest SSU's AccessCap changed since it was proven";
#[error(code = 3)]
const EDropoffWithdrawOpen: vector<u8> =
    b"the dest SSU has a withdraw action not gated by its owner or a world admin";
#[error(code = 4)]
const ECourierIsAdmin: vector<u8> = b"a world admin cannot carry to a dest SSU it could empty";
#[error(code = 5)]
const EWrongDropoff: vector<u8> = b"this entity is not the job's dest SSU";

/// The poster's proof: `cap` is `dropoff`'s current cap. Returns the cap id to record.
public fun prove_owner(dropoff: &Entity, cap: &AccessCap): ID {
    let cap_id = object::id(cap);
    assert!(access_cap::entity(cap) == dropoff.id(), ENotDropoffOwner);
    assert!(dropoff.access_cap_id() == option::some(cap_id), ENotDropoffOwner);
    cap_id
}

public fun assert_safe(
    dropoff: &Entity,
    dropoff_id: ID,
    proven_cap: &Option<ID>,
    acl: &AdminACL,
    courier: address,
) {
    assert!(dropoff.id() == dropoff_id, EWrongDropoff);
    assert!(option::is_some(proven_cap), EDropoffUnproven);
    assert!(dropoff.access_cap_id() == *proven_cap, EDropoffOwnerChanged);
    assert!(!admin_service::is_admin(acl, courier), ECourierIsAdmin);
    assert!(withdraw_gated(dropoff), EDropoffWithdrawOpen);
}

/// Dest became unsafe on the owner's or a world admin's side: cap remint or
/// an ungated withdraw (M-4). `BridgeOut` is not counted here: world-core
/// `inventory::chain_item_to_game_inventory` dynamically sponsor-gates it.
public fun blocked_by_owner(dropoff: &Entity, dropoff_id: ID, proven_cap: &Option<ID>): bool {
    assert!(dropoff.id() == dropoff_id, EWrongDropoff);
    if (option::is_none(proven_cap)) return false;
    dropoff.access_cap_id() != *proven_cap || !withdraw_gated(dropoff)
}

public fun withdraw_gated(dropoff: &Entity): bool {
    let owner_names = dropoff.owner_action_names();
    let mut i = 0;
    while (i < owner_names.length()) {
        if (!action_gated(dropoff.owner_action(owner_names[i]))) return false;
        i = i + 1;
    };
    let admin_names = dropoff.admin_action_names();
    let mut j = 0;
    while (j < admin_names.length()) {
        if (!action_gated(dropoff.admin_action(admin_names[j]))) return false;
        j = j + 1;
    };
    true
}

/// An action is unsafe only when it statically requires `Withdrawal` without
/// `Owner` or `Admin`. Live Stillness `bridge_out_<component_id>` actions
/// require only `BridgeOut`; that is not a static withdraw, because
/// `chain_item_to_game_inventory` already dynamically requires an AdminACL
/// gas sponsor.
public fun action_gated(action: &Action): bool {
    let reqs = action.requirements();
    let mut moves_out = false;
    let mut gated = false;
    let mut i = 0;
    while (i < reqs.length()) {
        let r = &reqs[i];
        if (r.is<Withdrawal>()) moves_out = true;
        if (r.is<Owner>() || r.is<Admin>()) gated = true;
        i = i + 1;
    };
    !moves_out || gated
}
