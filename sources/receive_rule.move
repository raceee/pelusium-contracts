/// Pelusium dropoff action on a buyer's / dest SSU.
/// Action name is `pelusium.dropoff`. Shape is exactly `[ReceiveRule(component)]`.
module pelusium_jobs::receive_rule;

use core::action::{Self, Action};
use core::entity::Entity;
use core::request::Request;
use core::requirement::{Self, Requirement};
use inventory::inventory;
use std::internal;
use std::string::{Self, String};
use pelusium_jobs::item_type;

#[error(code = 0)]
const EReceiveNotEnabled: vector<u8> = b"the dest SSU hasn't enabled Pelusium dropoff";
#[error(code = 1)]
const EActionShadowed: vector<u8> = b"an admin action shadows Pelusium's dropoff action";
#[error(code = 2)]
const EWrongActionShape: vector<u8> = b"the Pelusium dropoff action has the wrong shape";
#[error(code = 3)]
const EWrongDropoffEntity: vector<u8> = b"this request does not target the job's dest SSU";
#[error(code = 4)]
const EWrongComponent: vector<u8> = b"receive rule component does not match the job proof";

public struct ReceiveRule has drop {}

public fun action_name(): vector<u8> { b"pelusium.dropoff" }

public fun action_name_str(): String { string::utf8(action_name()) }

public fun receive_requirement(component_id: u64): Requirement {
    requirement::from_config(option::some(component_id), ReceiveRule {})
}

public fun receive_action(component_id: u64): Action {
    action::new(vector[receive_requirement(component_id)])
}

public fun is_ready(entity: &Entity): bool {
    let name = action_name_str();
    if (entity.has_admin_action(name)) return false;
    if (!entity.has_owner_action(name)) return false;
    shape_ok(entity.owner_action(name))
}

public fun assert_ready(entity: &Entity) {
    let name = action_name_str();
    assert!(!entity.has_admin_action(name), EActionShadowed);
    assert!(entity.has_owner_action(name), EReceiveNotEnabled);
    assert!(shape_ok(entity.owner_action(name)), EWrongActionShape);
}

public fun shape_ok(action: &Action): bool {
    let reqs = action.requirements();
    if (reqs.length() != 1) return false;
    reqs[0].is<ReceiveRule>() && reqs[0].component_id().is_some()
}

public fun component_id_of(entity: &Entity): Option<u64> {
    if (!is_ready(entity)) return option::none();
    entity.owner_action(action_name_str()).requirements()[0].component_id()
}

/// Take `ReceiveRule` and spawn an exact-type, exact-quantity deposit.
public(package) fun spawn_deposit(
    dropoff: &mut Entity,
    dropoff_id: ID,
    type_id: u64,
    quantity: u64,
    expected_component: u64,
    req: &mut Request,
) {
    assert!(req.entity_id() == option::some(dropoff.id()), EWrongDropoffEntity);
    assert!(dropoff.id() == dropoff_id, EWrongDropoffEntity);
    assert!(req.action() == option::some(action_name_str()), EWrongDropoffEntity);
    assert_ready(dropoff);
    let (requirement, mut frame) = req.take_next(internal::permit<ReceiveRule>());
    let component_id = requirement.component_id().destroy_or!(abort EWrongActionShape);
    assert!(component_id == expected_component, EWrongComponent);
    frame.require(inventory::deposit_requirement(
        component_id,
        option::some(item_type::base(type_id)),
        option::some(item_type::variant_id(type_id)),
        option::some(quantity),
        option::some(quantity),
    ));
    req.enqueue(frame);
}
