---
change_id: 2612070957-change-workspace-owner
type: feat
domains: [prod]
scope: [apps]
---

# Change request: Child workspace owner change

## Why

An operator needs to hand an existing child Workspace to another User without recreating the Workspace or moving its data. The owner relationship determines where clients discover the Workspace and which parent records later deactivation updates.

## What

- A System caller can change the owner of an initialized child Workspace to an active user profile in the same Application, preserving the Workspace ID, name and contents
- Both `FromOwnerWSID` and `ToOwnerWSID` are required. Omitting either returns HTTP 400. A fresh move from a stale `FromOwnerWSID` returns HTTP 409
- If the Workspace already has the requested owner, the command returns HTTP 200 even when the caller supplies the old `FromOwnerWSID`. Repeating the call creates no additional work
- The caller receives validation errors in the initiating command response, including a name already occupied under the destination profile
- The caller can poll the new owner's child-by-name query even when the first response is 404. The moved workspace reports an error if the change fails before the new child entry exists
- The former parent releases the moved child's name after its allocation has been retired
- Existing invitations and memberships continue their ordinary lifecycle in the same Workspace

## How

### Decisions

- Call `c.sys.ChangeWorkspaceOwner` in the workspace being moved. Pass `FromOwnerWSID` and `ToOwnerWSID` in the command body. The route identifies the child and its Application
- After checking authorization, inputs and workspace eligibility, compare the descriptor's `OwnerWSID` with `ToOwnerWSID` before checking the expected owner or name availability. On equality, return `Completed`, or `Accepted` if a move to this owner still has work pending
- For a fresh move, read the source and destination records and both owner/name allocation mappings synchronously. Return validation failures to the caller before accepting any work
- Record acceptance and original link IDs in the moved workspace. Extend the existing `InvokeCreateWorkspaceID` projector to handle that receipt. It calls `InitChildWorkspace`, `CreateWorkspaceID` and `CreateWorkspace` in move mode, then uses `c.sys.CUD` for old-link cleanup and publication. `ChangeWorkspaceOwner` is the only new command
- Mark the destination child with `MoveWorkspaceWSID` and `MoveReceiptID`. The allocation stores the existing WSID and the same receipt ID. Missing move fields select ordinary creation for existing callers and stored records
- Reuse the creation waiter and `q.sys.QueryChildWorkspaceByName` in the new owner's profile. In move mode a child-name 404 or zero WSID can be pending. Publish the exact moved WSID only after old-link cleanup. If the lookup is unresolved, System reads the receipt in the moved workspace through the existing `q.sys.SqlQuery` to distinguish a delay from failure before attachment
- Use ordinary child creation's name-availability rule for inactive links, including the separately scoped requirement for reuse after deactivation. Release moved-out links after cleanup and preserve invitation membership

### Assumptions

- The first release serves System callers moving an ordinary child to a user profile accessible in the same application storage

### References

- [Command validation, apply sequence, replay and waiter diagrams](../../specs/prod/apps/change-workspace-owner--td.md)
- [Current parent-name lookup and uniqueness checks](../../../pkg/sys/workspace/impl_childworkspace.go)
- [Current workspace creation waiter](../../../pkg/vit/utils.go)

## Technical design

- [x] create: [apps/change-workspace-owner--td.md](../../specs/prod/apps/change-workspace-owner--td.md)
  - Feature technical design for synchronous validation, idempotent ownership changes and completion through the child-by-name query

## Construction

### Tests

- [ ] Update [sys/it/impl_childworkspace_test.go](../../../pkg/sys/it/impl_childworkspace_test.go)
  - Move an initialized child between two user profiles through its own WSID. Verify that its WSID, documents and children are preserved, the new owner can discover it, and the former parent can reuse the released name
  - Expect 400 for a missing owner argument, 403 for a non-System caller, and 409 for a stale source or occupied name. Verify rejected calls create no receipt. Two identical accepted calls must produce one receipt, one destination child and one live destination allocation
  - Poll before attachment, after attachment and after old-link cleanup. Verify a child-name 404, a nonzero `MoveWorkspaceWSID` alongside zero `WSID`, and finally the two equal WSIDs. Have another child take the name before attachment and verify that the waiter reports the moved workspace's error
  - Check move-only arguments on the existing commands and attempts to write move markers through `c.sys.CUD` as an ordinary workspace owner. Verify the denied calls preserve the existing ownership
  - Cover a move across partitions, both allocation keys resolving to the same app workspace, and a delayed retry after a subsequent transfer. Exercise ordinary child creation and login profile creation with the same system schema
- [ ] Update [sys/workspace/impl_test.go](../../../pkg/sys/workspace/impl_test.go)
  - Exercise the real projector with the existing federation test double. Simulate a successful write followed by a lost reply at attachment, descriptor switch and publication. Verify replay uses the original record IDs and preserves replacement rows after name reuse
  - Exercise a name claimed after acceptance and a retryable federation error. Verify the former records a failure on the moved workspace and the latter leaves the receipt pending. Verify a move never allocates a new WSID or invokes workspace initialization
- [ ] Update [sys/it/impl_deactivateworkspace_test.go](../../../pkg/sys/it/impl_deactivateworkspace_test.go)
  - Accept an outstanding invitation after the move, then deactivate the moved workspace. Verify the new owner's child and allocation are deactivated and a replacement under the old name survives

### Schema and command

- [ ] Update [pkg/sys/sys.vsql](../../../pkg/sys/sys.vsql)
  - Declare System-only `ChangeWorkspaceOwner(FromOwnerWSID, ToOwnerWSID)` with a typed result. Store each accepted request in `sys.WorkspaceOwnerChange` and its local reference in `WorkspaceDescriptor.LatestOwnerChange`
  - Add optional `MoveWorkspaceWSID` and `MoveReceiptID` to the destination child and the attachment and allocation commands. The allocation stores the existing WSID and the receipt ID. Give `CreateWorkspace` an optional receipt ID and expose `MoveWorkspaceWSID` in the child-name query result. Old rows and calls with omitted fields use ordinary creation
  - Include the existing child record ID in the `InitChildWorkspace` result for a replayed attachment. Add a moved-out flag to `ChildWorkspace` so old-name lookup and reuse can distinguish a transfer from ordinary deactivation
  - Extend the existing `InvokeCreateWorkspaceID` insertion trigger to include the receipt. Keep both synchronous index projectors. Restrict move-only inputs, receipt data and generic CUD writes to move metadata to System
- [ ] Update [sys/workspace/provide.go](../../../pkg/sys/workspace/provide.go) and [sys/workspace/consts.go](../../../pkg/sys/workspace/consts.go)
  - Register the new command with the existing workspace resources and define the record, field and command names used by the shared handlers
- [ ] Update [sys/workspace/impl_childworkspace.go](../../../pkg/sys/workspace/impl_childworkspace.go)
  - Validate the routed child, its original parent link, the destination user profile and child name, and both owner/name allocations before accepting a fresh move. Use the existing allocation routing and resolve each index entry to its actual record, including legacy entries without a record ID
  - For a matching pending request return its accepted result. If the destination already owns the child, return HTTP 200 even with a stale source. Otherwise an unexpected source returns 409. Insert the receipt and update the local descriptor reference together only on first acceptance
  - Reuse the child-name lookup and insertion in `InitChildWorkspace`. On insertion read the actual child ID from `NewIDs["1"]`. On replay return the ID already indexed for the same moved WSID and receipt in the move-mode command result. Keep the public child `WSID` zero until publication. Hide moved-out links in the by-name query and decode `MoveWorkspaceWSID` independently of `WSID`

### Projector and waiter

- [ ] Update [sys/workspace/impl.go](../../../pkg/sys/workspace/impl.go)
  - An inserted receipt drives one move in `InvokeCreateWorkspaceID`. Reuse the creation command payloads and federation calls. Call `InitChildWorkspace` in the destination profile, then `CreateWorkspaceID` in the destination allocation workspace, then `CreateWorkspace` in the moved workspace. Each command checks the receipt and its local records before writing
  - In move mode, register the existing WSID and update the existing descriptor's full owner tuple and receipt together. Skip the ordinary provisioning events for move-marked child and allocation inserts. A plain child or registry login continues through the normal allocation, descriptor insertion and initialization path
  - Inspect move responses. The existing creation calls accept HTTP 409 and discard the response body. A move requires proof that an existing row belongs to its receipt before advancing, and attachment must recover the actual child record ID
  - Retire the saved source allocation and detach the saved source child by ID using `c.sys.CUD`. Then publish the existing WSID through `updateOwner` and mark the receipt complete. Replay skips each effect already present. Before the switch, release only this receipt's partial attachment on permanent failure. After the switch, resume cleanup towards publication
- [ ] Update [pkg/vit/utils.go](../../../pkg/vit/utils.go)
  - Extend the shared creation wait loop with move context. Accept a child-name 404 before decoding a row, retry a pending zero WSID, and finish on the exact moved WSID with an empty `WSError`. Preserve the existing creation helper signatures and creation result fields
  - For an unresolved move lookup, use the existing `q.sys.SqlQuery` in the moved workspace to read `LatestOwnerChange` and its receipt by ID. Match the accepted owners and name, report a recorded failure even before attachment, and honor the wait deadline

## Quick start

As System, call the command in the workspace being moved. Here workspace `140737488555328` moves from profile `140737488555310` to profile `140737488555320`.

```http
POST /api/test1/app1/140737488555328/c.sys.ChangeWorkspaceOwner
Content-Type: application/json

{"args":{"FromOwnerWSID":140737488555310,"ToOwnerWSID":140737488555320}}
```

HTTP 200 with `Result.Outcome=Completed` finishes the request. For `Accepted`, poll the destination profile using the returned `Result.WSName`. For example, if it is `Shop`, use this query.

```http
POST /api/test1/app1/140737488555320/q.sys.QueryChildWorkspaceByName
Content-Type: application/json

{"args":{"WSName":"Shop"},"elements":[{"fields":["MoveWorkspaceWSID","WSID","WSError"]}]}
```

A child-name 404 can occur before attachment. A matching row with `WSID=0` is pending. The move is visible as complete when both WSID fields equal `140737488555328` and `WSError` is empty. The [waiter sequence](../../specs/prod/apps/change-workspace-owner--td.md#a-caller-waits-through-a-restart-or-a-lost-response) covers failures before attachment. If the command response was lost, retry the same two arguments in the same workspace.
