---
change_id: 2612070957-change-workspace-owner
type: feat
domains: [prod]
scope: [apps, auth]
---

# Change request: Child workspace owner change

## Why

Air needs to transfer an existing `air.UntillPayments` location between `air.Reseller` workspaces. Its WSID identifies its data, children and external references. The descriptor's `OwnerWSID` selects the reseller used for split configuration, inherited access and later deactivation. Voedger supports nested creation but lacks an operation that changes the owner and updates the existing directory and allocation links.

## What

- System or `WorkspaceOwner` calls `c.sys.InitiateWorkspaceOwnerChange` at the child workspace's WSID (`Moving WSID`) with `ToOwnerWSID` as the sole argument. Voedger reads the source parent WSID (`SrcWSID`) from `WorkspaceDescriptor.OwnerWSID` and takes the destination parent WSID (`DstWSID`) from `ToOwnerWSID`
- Return HTTP 400 for invalid input, a missing parent, an unsupported workspace or a hierarchy cycle. Explain each failure in `sys.Error.Message`
- Support active, initialized parents of the same eligible kind in one application and cluster, including reseller-to-reseller and user-profile-to-user-profile transfers. Keep Air business eligibility in Air
- Preserve the workspace's WSID, name, data, descendants, explicit grants, invitations and references. Parent-derived access changes when the full descriptor owner tuple switches
- Insert one `wdoc.sys.WorkspaceOwnerChange` per accepted owner change. Repeating the active destination returns the same `WDocWorkspaceOwnerChangeID`. A competing destination returns 409. With no pending transfer, the current owner returns `Completed` and a different destination starts a new owner change after validation
- Release the original name after retiring its allocation. Publish destination discovery and verify both sides before setting `IsDone=true` with an empty `WSError` on `wdoc.sys.WorkspaceOwnerChange`. System and `WorkspaceOwner` can read the document by ID in the child workspace
- Allow name reuse after ordinary child deactivation, an owner change or cancellation of a reservation. Return HTTP 404 for inactive children and unpublished reservations for owner changes in `QueryChildWorkspaceByName`

## How

### Decisions

- Use a regular WDoc for each accepted owner change so status queries and delayed callbacks can identify the original attempt by ID
- Resolve the active `wdoc.sys.WorkspaceOwnerChange` through `UNIQUE(WSID)` before comparing `OwnerWSID`. The document stays active through publication or failure cleanup. One internal update sets `IsDone=true` and `sys.IsActive=false` together, releases the unique value and keeps the document readable by ID
- If the destination already owns the settled workspace, verify the live links and return `Completed` without writing. Otherwise insert one `wdoc.sys.WorkspaceOwnerChange` with `SrcWSID`, `SrcChildWorkspaceID` and `SrcWorkspaceIDRecordID` to identify the source and `ToOwnerWSID` to identify the destination. [Decision table](../../specs/prod/apps/change-workspace-owner--td.md#decision-for-each-request)
- Interpret each public call against current state. After `SrcWSID → DstWSID` and a subsequent owner change to a third parent, requesting the original `DstWSID` starts a new owner change from that third parent. Air serializes submissions and suppresses delayed requests after intervening transfers
- Run `ap.sys.ApplyWorkspaceOwnerChange` when `wdoc.sys.WorkspaceOwnerChange` is inserted. On every delivery reload the document by ID, stop if `IsDone=true` and reapply unfinished work from the actual descriptor and links. Each System-only `c.sys.AdvanceWorkspaceOwnerChange` call verifies the active `wdoc.sys.WorkspaceOwnerChange` and the local records before writing
- Reuse the two synchronous indexes. Reserve the destination child name, register the existing WSID, switch the descriptor, retire the original allocation and child by their saved record IDs, publish the destination and verify completion
- For a permanent error before the switch, save `ErrorCode` and the message in `WSError` and keep `IsDone=false`. Retry cleanup at both destination receivers. Set `IsDone=true` only after verifying cleanup and preserve both error fields. After the switch, finish the owner change at the destination. Temporary errors leave `IsDone`, `ErrorCode` and `WSError` unchanged
- Skip inserts from owner changes in both provisioning projectors. Keep ordinary child and registry login creation, allocation, templates and initialization on their existing paths

### References

- [AIR-5388](https://untill.atlassian.net/browse/AIR-5388)
- [Air reseller transfer](https://github.com/untillpro/airs-design/blob/main/resellerportal/change-resellers.md#open-questions)
- [Workspace schema](../../../pkg/sys/sys.vsql)
- [Parent lookup and uniqueness checks](../../../pkg/sys/workspace/impl_childworkspace.go)

## Technical design

- [x] update: [apps/change-workspace-owner--td.md](../../specs/prod/apps/change-workspace-owner--td.md)
  - Trace the Air and Voedger behavior and define the lifecycle of `wdoc.sys.WorkspaceOwnerChange`, execution sequence, concurrency safeguards and verification matrix

## Construction

### Tests

- [ ] Update [sys/it/impl_childworkspace_test.go](../../../pkg/sys/it/impl_childworkspace_test.go) and [sys/it/impl_workspace_test.go](../../../pkg/sys/it/impl_workspace_test.go)
  - Exercise the single-argument command and status reads as System and `WorkspaceOwner`. Verify that `WorkspaceOwner` cannot call `c.sys.AdvanceWorkspaceOwnerChange` or write the document directly
  - Check rejection without side effects, simultaneous owner changes and cycle prevention
  - Verify each [HTTP 400 response](../../specs/prod/apps/change-workspace-owner--td.md#http-400-responses) has `sys.Error.HTTPStatus` set to `400` and a descriptive `sys.Error.Message`. For a missing parent, check that the message includes its WSID
  - Request the same and different parents before and after the descriptor switch, during abort and after settlement. Check reuse of `WDocWorkspaceOwnerChangeID`, conflicts, verified no-ops, release of the unique value on success and failure, and historical reads by ID
  - Check all four combinations of `IsDone` and `WSError`. Verify that `ErrorCode` and `WSError` survive cleanup. Expect `InProgress` during both the owner change and cleanup, then `Completed` on success or `Failed` after cleanup
  - Change the owner of a nested child across partitions and with colocated allocation keys. Assert stable data, descendants and references, exact directory and allocation records, name reuse and legacy index handling
  - After ordinary deactivation or reservation cancellation, verify HTTP 404 by name, recreate the child under the same name and check that `ChildWorkspaceIdx` points to the new ID. A request to reactivate the previous record must fail. Verify HTTP 409 for names held by active children or reservations
  - Verify ordinary provisioning, denied metadata writes and pre-issued parent-scoped versus workspace-scoped credentials at the switch
- [ ] Update [sys/workspace/impl_test.go](../../../pkg/sys/workspace/impl_test.go)
  - Drive the projector through the existing federation test double. Drop replies, race reservation, interrupt cleanup and redeliver stale commands. Check that replay preserves the WSID, reuses the existing record IDs, skips completed and failed owner changes, rejects delayed writes and avoids provisioning
- [ ] Update [sys/it/impl_deactivateworkspace_test.go](../../../pkg/sys/it/impl_deactivateworkspace_test.go)
  - Race deactivation against acceptance, reservation and switch, accept a pending invite and verify later deactivation through the new owner. Replay old deactivation and provisioning callbacks after name reuse
- [ ] Run [sys/it/authn_test.go](../../../pkg/sys/it/authn_test.go) and [iauthnzimpl/impl_test.go](../../../pkg/iauthnzimpl/impl_test.go)
  - Verify registry login provisioning and scope handling alongside the owner change tests

### Schema and command handling

- [ ] Update [pkg/sys/sys.vsql](../../../pkg/sys/sys.vsql), [sys/workspace/consts.go](../../../pkg/sys/workspace/consts.go) and [sys/workspace/provide.go](../../../pkg/sys/workspace/provide.go)
  - Declare and register the two commands, `wdoc.sys.WorkspaceOwnerChange` with `UNIQUE(WSID)`, `IsDone bool`, `ErrorCode` and `WSError`, optional owner change identifiers on the links, and the projector triggered by document insertion
  - Grant `WorkspaceOwner` [execution of the public command and read-only access to the owner change document](../../specs/prod/apps/change-workspace-owner--td.md#access-to-the-commands-and-the-owner-change-document)
  - Enforce the allowed writers for owner change state and protected ownership and lifecycle fields across command and generic mutation paths
- [ ] Create `pkg/sys/workspace/impl_changeowner.go`
  - Resolve the active `wdoc.sys.WorkspaceOwnerChange` using the existing unique lookup, then compare the requested destination with the current owner. Validate the route, owner tuple, hierarchy, lifecycle and both indexed mappings. Save `SrcWSID`, `SrcChildWorkspaceID` and `SrcWorkspaceIDRecordID` on that document
  - Derive each write from the active `wdoc.sys.WorkspaceOwnerChange` and actual records. Use the routed application for `OwnerApp` and `sys.ChildWorkspace` for the owner type. Recheck all four owner fields and ancestry at the switch and set `IsDone=true` only after verification
- [ ] Update [sys/workspace/impl_childworkspace.go](../../../pkg/sys/workspace/impl_childworkspace.go) and [sys/workspace/impl.go](../../../pkg/sys/workspace/impl.go)
  - Resolve the indexed child before creation or reservation. Allow a new insert if the key is absent or the child is inactive. Hide inactive children and unpublished reservations from name lookup. Preserve ordinary pending creation lookups and propagate index errors
  - Skip inserts from owner changes in the two asynchronous creation handlers and preserve both synchronous index writers. Reject late creation callbacks for inactive or replaced `ChildWorkspace` record IDs
- [ ] Update [sys/workspace/impl_deactivate.go](../../../pkg/sys/workspace/impl_deactivate.go)
  - Check active owner changes in the workspace and its live child links before initiation. Verify the deactivating workspace and owner identity in both callbacks, including legacy deliveries

### Execution and recovery

- [ ] Create `pkg/sys/workspace/impl_applyownerchange.go`
  - Reload the inserted `wdoc.sys.WorkspaceOwnerChange` by ID and recalculate both `AppWorkspace` routes on each retry. Reapply unfinished owner changes, reuse matching destination rows and retire the original rows by their saved record IDs
  - Verify each effect before advancing. Recover lost acknowledgements and reconcile partial work according to the [execution steps](../../specs/prod/apps/change-workspace-owner--td.md#owner-change-across-partitions) and [recovery rules](../../specs/prod/apps/change-workspace-owner--td.md#recovery)

## Quick start

After implementation, call as System or `WorkspaceOwner` at the Payments workspace WSID with the desired reseller WSID.

```http
POST /api/untill/airs-bp/140737488555328/c.sys.InitiateWorkspaceOwnerChange
Content-Type: application/json

{"args":{"ToOwnerWSID":140737488555320}}
```

For `Result.Status=Accepted`, read the ID of `wdoc.sys.WorkspaceOwnerChange` from `NewIDs["1"]` on insertion or `Result.WDocWorkspaceOwnerChangeID` for a matching transfer in progress. Poll [`q.sys.SqlQuery`](../../specs/prod/apps/change-workspace-owner--td.md#procedure-to-read-the-status) by that ID in the same workspace. If access came only from the source parent, it ends at the switch. System or a current `WorkspaceOwner` can continue polling.

An immediate `Completed` means the destination already owns the workspace. For an accepted owner change, verify `ToOwnerWSID` on `wdoc.sys.WorkspaceOwnerChange` and poll until `IsDone=true`. While `IsDone=false`, the owner change is `InProgress` regardless of `WSError`. Once `IsDone=true`, an empty `WSError` means `Completed` and a nonempty `WSError` means `Failed`. If the initial reply is lost, confirm that Air still intends the same transfer before resubmitting. A settled failure allows a fresh attempt. [Lost reply recovery](../../specs/prod/apps/change-workspace-owner--td.md#lost-response)
