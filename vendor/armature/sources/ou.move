/// Membership-read stub matching live Cycle 8 `armature::ou` public signatures
/// used by Pelusium. Test constructors are `#[test_only]`.
module armature::ou;

use sui::object::{Self, ID, UID};
use sui::transfer;
use sui::tx_context::TxContext;
use sui::vec_set::{Self, VecSet};

public struct OU has key, store {
    id: UID,
    staked: bool,
    controller_cap_id: Option<ID>,
    members: VecSet<address>,
}

public fun is_governance_member(self: &OU, addr: address): bool {
    if (self.staked) {
        false
    } else {
        self.members.contains(&addr)
    }
}

public fun id(self: &OU): ID { object::id(self) }

public fun is_staked(self: &OU): bool { self.staked }

public fun controller_cap_id(self: &OU): &Option<ID> { &self.controller_cap_id }

#[test_only]
public fun share_board(members: vector<address>, ctx: &mut TxContext): ID {
    share_ou(false, option::none(), members, ctx)
}

#[test_only]
public fun share_staked(ctx: &mut TxContext): ID {
    share_ou(true, option::none(), vector[], ctx)
}

#[test_only]
public fun share_team(controller_cap_id: ID, members: vector<address>, ctx: &mut TxContext): ID {
    share_ou(false, option::some(controller_cap_id), members, ctx)
}

#[test_only]
public fun remove_member(self: &mut OU, addr: address) {
    if (self.members.contains(&addr)) {
        self.members.remove(&addr);
    };
}

fun share_ou(
    staked: bool,
    controller_cap_id: Option<ID>,
    members: vector<address>,
    ctx: &mut TxContext,
): ID {
    let mut set = vec_set::empty<address>();
    members.do!(|addr| {
        if (!set.contains(&addr)) { set.insert(addr); };
    });
    let ou = OU {
        id: object::new(ctx),
        staked,
        controller_cap_id,
        members: set,
    };
    let ou_id = object::id(&ou);
    transfer::share_object(ou);
    ou_id
}
