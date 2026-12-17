---
change_id: 2612171402-workspace-owner-change
type: feat
issue_url: https://untill.atlassian.net/jira/browse/AIR-5534
domains: [prod]
---

# Change request: Child workspace owner change

Refs:

- [AIR-5534: voedger: implement workspace owner change](./issue-AIR-5534.md)

## Why

Voedger cannot move an existing child workspace to another parent and keep its WSID. Air needs this to transfer a payments location from one reseller to another without losing the location's data, log, descendants, or references.

## What

The Voedger application platform (`prod` domain, workspace management) lets a Client change the owner of a child workspace:

- System or a WorkspaceOwner of the child workspace can request a new parent of the same kind in the same application and cluster, and the change then runs asynchronously
- The child workspace keeps its WSID, name, data, log, descendants, and references, while access inherited from the parent moves from the source parent to the destination parent
- The Client can read the status of each accepted change by its document ID and distinguish in progress, completed, and failed
- Invalid or conflicting requests, such as a missing parent, a hierarchy cycle, a taken name, or another change in progress, are rejected with an explanatory error and no data changes
- An interrupted change resumes without duplicate records, and a permanent failure before the switch leaves the source parent as the owner
- Once the source parent releases the child, its name can be used again there, and workspace deactivation cannot conflict with an owner change in progress

## How

Decisions:

- Protect the owner fields, link records, and owner change document with validators in the command processor, so that one set of rules covers every write path
- Base these rules on the executing command and the current record instead of the System role, because workspace creation and deactivation also write these records as System through `c.sys.CUD`
- Use one shared set of read-only checks for request validation, the recheck at the switch, and the final verification, so that the three stages cannot apply different rules
- Read other workspaces directly from application storage and use federation only for writes, so that a command never waits for another command processor
- Use federation without its own retries in the new projector, as workspace deactivation does, and let the asynchronous actualizer be the only retry loop
- Return the conflict code as structured data in `sys.Error`, and let the projector start cleanup only for known permanent codes received before the switch. It retries every other failure
- Keep the standard actualizer order: an owner change that cannot finish delays later owner changes in the same partition. Log each failed step with its identifiers so that an operator can find the cause
- Leave authentication unchanged, because it reads the owner from the descriptor on each request, and prove the access switch with integration tests
- Make only additive schema changes, with no data migration and no feature flag, and deliver the public command together with all guards in one release
- Specify the behavior in the `apps` context as a feature file with a technical design based on the issue, and verify it with feature tests. Use unit tests with a federation test double for lost responses and repeated deliveries

Assumptions:

- No existing client changes the workspace descriptor's owner fields or the allocation records directly, although WorkspaceOwner currently has permission to do so
- All nodes of a cluster run the new version before the first owner change is requested, because older nodes do not enforce the guards
- On existing partitions, one full read of the event log at the first start of the new projector is acceptable
- Link inconsistencies after the switch are rare enough that delaying other owner changes in the partition is acceptable

Out of scope:

- Updates to the reseller data that Air stores outside the workspace owner fields, such as the payments beneficiary and split rules
- A tool that repairs inconsistent links

References:

- [System schema and WorkspaceOwner grants](../../../pkg/sys/sys.vsql)
- [Workspace creation and its System writes](../../../pkg/sys/workspace/impl.go)
- [Workspace deactivation and its federation calls](../../../pkg/sys/workspace/impl_deactivate.go)
- [Registration of system validators](../../../pkg/sys/sysprovide/provide.go)
- [Validator execution in the command processor](../../../pkg/processors/command/impl.go)
- [Record reads from other workspaces](../../../pkg/sys/storages/impl_records_storage.go)
- [Asynchronous actualizer retries and log position](../../../pkg/processors/actualizers/async.go)
- [Owner checks during authentication](../../../pkg/iauthnzimpl/impl.go)
- [Federation test double for workspace creation](../../../pkg/sys/workspace/impl_test.go)
- [Integration tests for access through the parent](../../../pkg/sys/it/impl_childworkspace_test.go)

## Functional design

- [x] create: [apps/change-workspace-owner.feature](../../specs/prod/apps/change-workspace-owner.feature)
  - Feature specification for changing the owner of a child workspace: requests and their validation, preserved identity and data, status of an accepted change, access before and after the switch, repeated and competing requests, failure and recovery, name lookup and reuse, conflicts with workspace deactivation, and rejection of direct writes to protected owner data
