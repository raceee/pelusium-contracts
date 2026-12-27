/// Membership-read stub matching live Cycle 8 `armature::capability_vault`
/// `ou_id` / `contains` used to prove a team is a direct SubOU of an org.
module armature::capability_vault;

use sui::object::{Self, ID, UID};
use sui::transfer;
use sui::tx_context::TxContext;
use sui::vec_set::{Self, VecSet};

public struct CapabilityVault has key, store {
    id: UID,
    ou_id: ID,
    cap_ids: VecSet<ID>,
}

public fun ou_id(self: &CapabilityVault): ID { self.ou_id }

public fun contains(self: &CapabilityVault, cap_id: ID): bool {
    self.cap_ids.contains(&cap_id)
}

#[test_only]
public fun remove_cap(self: &mut CapabilityVault, cap_id: ID) {
    if (self.cap_ids.contains(&cap_id)) {
        self.cap_ids.remove(&cap_id);
    };
}

#[test_only]
public fun share_vault(ou_id: ID, cap_ids: vector<ID>, ctx: &mut TxContext): ID {
    let mut set = vec_set::empty<ID>();
    cap_ids.do!(|id| {
        if (!set.contains(&id)) { set.insert(id); };
    });
    let vault = CapabilityVault {
        id: object::new(ctx),
        ou_id,
        cap_ids: set,
    };
    let vault_id = object::id(&vault);
    transfer::share_object(vault);
    vault_id
}
