---
change_id: 2612070957-change-workspace-owner
type: feat
domains: [prod]
scope: [apps, auth]
---

# Change request: Child workspace owner change

## Why

Air needs to transfer an existing `air.UntillPayments` location between `air.Reseller` workspaces. Its WSID identifies its data, children and external references. The descriptor's `OwnerWSID` selects the reseller used for split configuration, inherited access and later deactivation. Voedger supports nested creation but lacks an operation that also moves the existing directory and allocation links.

## What

- System calls `c.sys.ChangeWorkspaceOwner` at the moving workspace's WSID (`Moving WSID`) with `ToOwnerWSID` as the sole argument. Voedger reads the source parent WSID (`SrcWSID`) from `WorkspaceDescriptor.OwnerWSID` and takes the destination parent WSID (`DstWSID`) from `ToOwnerWSID`
- Support active, initialized parents of the same eligible kind in one application and cluster, including reseller-to-reseller and user-profile-to-user-profile transfers. Keep Air business eligibility in Air
- Preserve the workspace's WSID, name, data, descendants, explicit grants, invitations and references. Parent-derived access changes when the full descriptor owner tuple switches
- Insert one `wdoc.sys.WorkspaceOwnerChange` per accepted move. Repeating the active destination returns the same `WDocWorkspaceOwnerChangeID`. A competing destination returns 409. With no pending transfer, the current owner returns `Completed` and a different destination starts a fresh move after validation
- Release the original name after retiring its allocation. Publish destination discovery and verify both sides before setting `IsDone=true` with an empty `WSError` on `wdoc.sys.WorkspaceOwnerChange`. Air reads the document by ID in the moving workspace
- Allow name reuse after ordinary child deactivation, a move or cancellation of a reservation. Return HTTP 404 for inactive children and unpublished move reservations in `QueryChildWorkspaceByName`

## How

### Decisions

- Use a regular WDoc for each accepted move so status queries and delayed callbacks can identify the original attempt by ID
- Resolve the active `wdoc.sys.WorkspaceOwnerChange` through `UNIQUE(WSID)` before comparing `OwnerWSID`. The document stays active through publication or failure cleanup. One internal update sets `IsDone=true` and `sys.IsActive=false` together, releases the unique value and keeps the document readable by ID
- If the destination already owns the settled workspace, verify the live links and return `Completed` without writing. Otherwise insert one `wdoc.sys.WorkspaceOwnerChange` with `SrcWSID`, `SrcChildWorkspaceID` and `SrcWorkspaceIDRecordID` to identify the source and `ToOwnerWSID` to identify the destination. [Decision table](../../specs/prod/apps/change-workspace-owner--td.md#detect-an-active-or-completed-transfer)
- Interpret each public call against current state. After `SrcWSID → DstWSID` and a subsequent move to a third parent, requesting the original `DstWSID` starts a fresh move from that third parent. Air serializes submissions and suppresses delayed requests after intervening transfers
- Run `ap.sys.ApplyWorkspaceOwnerChange` when `wdoc.sys.WorkspaceOwnerChange` is inserted. On every delivery reload the document by ID, stop if `IsDone=true` and reapply unfinished work from the actual descriptor and links. Each System-only `c.sys.AdvanceWorkspaceOwnerChange` call verifies the active `wdoc.sys.WorkspaceOwnerChange` and the local records before writing
- Reuse the two synchronous indexes. Reserve the destination child name, register the existing WSID, switch the descriptor, retire the original allocation and child by their saved record IDs, publish the destination and verify completion
- For a permanent error before the switch, save the message in `WSError` and keep `IsDone=false`. Retry cleanup at both destination receivers. Set `IsDone=true` only after verifying cleanup and preserve the error. After the switch, finish the move at the destination. Temporary errors leave both fields unchanged
- Skip move-origin inserts in both provisioning projectors. Keep ordinary child and registry login creation, allocation, templates and initialization on their existing paths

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
  - Exercise the single-argument command, System-only status reads, rejection without side effects, simultaneous moves and cycle prevention
  - Request the same and different parents before and after the descriptor switch, during abort and after settlement. Check reuse of `WDocWorkspaceOwnerChangeID`, conflicts, verified no-ops, release of the unique value on success and failure, and historical reads by ID
  - Check all four combinations of `IsDone` and `WSError`. Expect `InProgress` during both the move and cleanup, then `Completed` on success or `Failed` after cleanup
  - Move a nested child across partitions and with colocated allocation keys. Assert stable data, descendants and references, exact directory and allocation records, name reuse and legacy index handling
  - After ordinary deactivation or reservation cancellation, verify HTTP 404 by name, recreate the child under the same name and check that `ChildWorkspaceIdx` points to the new ID. A request to reactivate the previous record must fail. Verify HTTP 409 for names held by active children or reservations
  - Verify ordinary provisioning, denied metadata writes and pre-issued parent-scoped versus workspace-scoped credentials at the switch
- [ ] Update [sys/workspace/impl_test.go](../../../pkg/sys/workspace/impl_test.go)
  - Drive the projector through the existing federation test double. Drop replies, race reservation, interrupt cleanup and redeliver stale commands. Check that replay preserves the WSID, reuses the existing record IDs, skips completed and failed moves, rejects delayed writes and avoids provisioning
- [ ] Update [sys/it/impl_deactivateworkspace_test.go](../../../pkg/sys/it/impl_deactivateworkspace_test.go)
  - Race deactivation against acceptance, reservation and switch, accept a pending invite and verify later deactivation through the new owner. Replay old deactivation and provisioning callbacks after name reuse
- [ ] Run [sys/it/authn_test.go](../../../pkg/sys/it/authn_test.go) and [iauthnzimpl/impl_test.go](../../../pkg/iauthnzimpl/impl_test.go)
  - Verify registry login provisioning and scope handling alongside the move tests

### Schema and command handling

- [ ] Update [pkg/sys/sys.vsql](../../../pkg/sys/sys.vsql), [sys/workspace/consts.go](../../../pkg/sys/workspace/consts.go) and [sys/workspace/provide.go](../../../pkg/sys/workspace/provide.go)
  - Declare and register the two restricted commands, `wdoc.sys.WorkspaceOwnerChange` with `UNIQUE(WSID)`, `IsDone bool` and `WSError`, optional move identifiers on the links, and the projector triggered by document insertion
  - Enforce the allowed writers for private state and protected ownership and lifecycle fields across command and generic mutation paths
- [ ] Create `pkg/sys/workspace/impl_changeowner.go`
  - Resolve the active `wdoc.sys.WorkspaceOwnerChange` using the existing unique lookup, then compare the requested destination with the current owner. Validate the route, owner tuple, hierarchy, lifecycle and both indexed mappings. Save `SrcWSID`, `SrcChildWorkspaceID` and `SrcWorkspaceIDRecordID` on that document
  - Derive each write from the active `wdoc.sys.WorkspaceOwnerChange` and actual records. Use the routed application for `OwnerApp` and `sys.ChildWorkspace` for the owner type. Recheck all four owner fields and ancestry at the switch and set `IsDone=true` only after verification
- [ ] Update [sys/workspace/impl_childworkspace.go](../../../pkg/sys/workspace/impl_childworkspace.go) and [sys/workspace/impl.go](../../../pkg/sys/workspace/impl.go)
  - Resolve the indexed child before creation or reservation. Allow a new insert if the key is absent or the child is inactive. Hide inactive children and unpublished reservations from name lookup. Preserve ordinary pending creation lookups and propagate index errors
  - Skip move inserts in the two asynchronous creation handlers and preserve both synchronous index writers. Reject late creation callbacks for inactive or replaced `ChildWorkspace` record IDs
- [ ] Update [sys/workspace/impl_deactivate.go](../../../pkg/sys/workspace/impl_deactivate.go)
  - Check active moves in the workspace and its live child links before initiation. Verify the deactivating workspace and owner identity in both callbacks, including legacy deliveries

### Execution and recovery

- [ ] Create `pkg/sys/workspace/impl_applyownerchange.go`
  - Reload the inserted `wdoc.sys.WorkspaceOwnerChange` by ID and recalculate both `AppWorkspace` routes on each retry. Reapply unfinished moves, reuse matching destination rows and retire the original rows by their saved record IDs
  - Verify each effect before advancing. Recover lost acknowledgements and reconcile partial work according to the [execution and recovery contract](../../specs/prod/apps/change-workspace-owner--td.md#the-projector-transfers-ownership-across-partitions)

## Quick start

After implementation, call as System at the Payments workspace WSID with the desired reseller WSID.

```http
POST /api/untill/airs-bp/140737488555328/c.sys.ChangeWorkspaceOwner
Content-Type: application/json

{"args":{"ToOwnerWSID":140737488555320}}
```

For `Result.Status=Accepted`, read the ID of `wdoc.sys.WorkspaceOwnerChange` from `NewIDs["1"]` on insertion or `Result.WDocWorkspaceOwnerChangeID` for a matching transfer in progress. Poll `q.sys.SqlQuery` as System in the same workspace by that ID. [Status query](../../specs/prod/apps/change-workspace-owner--td.md#air-submits-a-transfer-and-checks-its-status)

An immediate `Completed` means the destination already owns the workspace. For an accepted move, verify `ToOwnerWSID` on `wdoc.sys.WorkspaceOwnerChange` and poll until `IsDone=true`. While `IsDone=false`, the move is `InProgress` regardless of `WSError`. Once `IsDone=true`, an empty `WSError` means `Completed` and a nonempty `WSError` means `Failed`. If the initial reply is lost, confirm that Air still intends the same transfer before resubmitting. A settled failure allows a fresh attempt. [Lost reply recovery](../../specs/prod/apps/change-workspace-owner--td.md#recover-a-lost-acceptance-reply)
