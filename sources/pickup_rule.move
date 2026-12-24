/// Job-scoped Pelusium pickup action on a seller's / poster's SSU.
/// Action name is `pelusium.pickup`. Shape is exactly `[PickupRule(component)]`.
module pelusium_jobs::pickup_rule;

use core::action::{Self, Action};
use core::entity::Entity;
use core::request::Request;
use core::requirement::{Self, Requirement};
use inventory::inventory;
use std::internal;
use std::string::{Self, String};
use pelusium_jobs::item_type;

#[error(code = 0)]
const EPickupNotEnabled: vector<u8> = b"this SSU hasn't enabled Pelusium pickup";
#[error(code = 1)]
const EActionShadowed: vector<u8> = b"an admin action shadows Pelusium's pickup action";
#[error(code = 2)]
const EWrongActionShape: vector<u8> = b"the Pelusium pickup action has the wrong shape";
#[error(code = 3)]
const EWrongPickupEntity: vector<u8> = b"this request does not target the job's pickup SSU";
#[error(code = 4)]
const EWrongComponent: vector<u8> = b"pickup rule component does not match the job proof";

public struct PickupRule has drop {}

public fun action_name(): vector<u8> { b"pelusium.pickup" }

public fun action_name_str(): String { string::utf8(action_name()) }

public fun pickup_requirement(component_id: u64): Requirement {
    requirement::from_config(option::some(component_id), PickupRule {})
}

public fun pickup_action(component_id: u64): Action {
    action::new(vector[pickup_requirement(component_id)])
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
    assert!(entity.has_owner_action(name), EPickupNotEnabled);
    assert!(shape_ok(entity.owner_action(name)), EWrongActionShape);
}

/// Stored requirements are reverse declaration order. Pickup is `[PickupRule]`.
public fun shape_ok(action: &Action): bool {
    let reqs = action.requirements();
    if (reqs.length() != 1) return false;
    reqs[0].is<PickupRule>() && reqs[0].component_id().is_some()
}

public fun component_id_of(entity: &Entity): Option<u64> {
    if (!is_ready(entity)) return option::none();
    entity.owner_action(action_name_str()).requirements()[0].component_id()
}

/// Take `PickupRule` and spawn an exact-type, exact-quantity withdraw.
public(package) fun spawn_withdraw(
    pickup: &mut Entity,
    pickup_id: ID,
    type_id: u64,
    quantity: u64,
    expected_component: u64,
    req: &mut Request,
) {
    assert!(req.entity_id() == option::some(pickup.id()), EWrongPickupEntity);
    assert!(pickup.id() == pickup_id, EWrongPickupEntity);
    assert!(req.action() == option::some(action_name_str()), EWrongPickupEntity);
    assert_ready(pickup);
    let (requirement, mut frame) = req.take_next(internal::permit<PickupRule>());
    let component_id = requirement.component_id().destroy_or!(abort EWrongActionShape);
    assert!(component_id == expected_component, EWrongComponent);
    frame.require(inventory::withdraw_requirement(
        component_id,
        option::some(item_type::base(type_id)),
        option::some(item_type::variant_id(type_id)),
        option::some(quantity),
        option::some(quantity),
    ));
    req.enqueue(frame);
}
