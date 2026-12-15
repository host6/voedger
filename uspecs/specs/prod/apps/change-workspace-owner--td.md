# Feature technical design: Child workspace owner change

**AIR-5388 requires a new operation.** Voedger creates nested workspaces today, but its supported commands cannot reparent an existing one while keeping the WSID and reconciling both directories and allocations. The Payments location's immediate parent is **`air.Reseller`**. The original branch restriction to `sys.UserProfile` would reject the actual destination. Move the existing workspace in place. The descriptor switch changes parent-derived access. A move remains in progress until its `wdoc.sys.WorkspaceOwnerChange` reaches `Completed` or `Failed`. The command accepts only `ToOwnerWSID`. [AIR-5388](https://untill.atlassian.net/browse/AIR-5388) · [Air reseller transfer](https://github.com/untillpro/airs-design/blob/main/resellerportal/change-resellers.md#open-questions)

## Evidence from the current implementations

| Path | Observed behavior |
| --- | --- |
| Air creation | Reseller Portal `paymentsLocationCreate` posts `c.sys.InitChildWorkspace` to the reseller WSID (`companyId` in the portal) with `WSKind=air.UntillPayments`, a generated `WSName` and initialization data including `AirLocationWSID`. It uses the record ID from `NewIDs[1]` to find the reseller's `ChildWorkspace` row. `TestBasicUsage_UPLocationCreation` creates `air.Reseller`, calls `InitChildWorkspace(wsp, reseller)` and waits in that reseller. `air.Reseller` is the descriptor of `ResellerWS`. The Air proposal puts coordination in the separate `air.ResellersWS`. [Portal](https://github.com/untillpro/web-portals/blob/main/resellersportal/src/features/locations/api.ts#L467-L531) · [Schema](https://github.com/untillpro/airs-bp3/blob/89e66aceab40d47f5daa85253b98badac8d20c92/packages/air/reseller.vsql#L4-L6) · [Air integration test](https://github.com/untillpro/airs-bp3/blob/89e66aceab40d47f5daa85253b98badac8d20c92/packages/air/it/impl_untillpayments_test.go#L3261-L3430) |
| Air dependency | In the Payments workspace, `locationUPProfileFiller.applySplitCfg` reads the reseller's `UPProfile.BalanceAccountID` through `WorkspaceDescriptor.OwnerWSID` and builds split rules. `linkBackOffice` sends `LocationBoarded` there on `CompleteUPProfileCreation`. `storePaymentsBeneficiary` stores the reseller WSID in `PaymentsBeneficiary.ResellerID` when the profile is ready. Changing the account's reseller alone cannot redirect these reads. [Profile filler](https://github.com/untillpro/airs-bp3/blob/89e66aceab40d47f5daa85253b98badac8d20c92/packages/air/untillpayments/impl_fillupprofileprojector.go#L401-L445) · [Boarding](https://github.com/untillpro/airs-bp3/blob/89e66aceab40d47f5daa85253b98badac8d20c92/packages/air/untillpayments/impl_fillupprofileprojector.go#L547-L609) · [Beneficiary](https://github.com/untillpro/airs-bp3/blob/89e66aceab40d47f5daa85253b98badac8d20c92/packages/air/untillpayments/impl_storepaymentsbeneficaryprojector.go#L24-L71) |
| Child and discovery | `execCmdInitChildWorkspace` rejects **any** hit in `ChildWorkspaceIdx(1, WSName)`, checks `WorkspaceByDescriptor` and inserts `ChildWorkspace` in the caller's workspace. `childWorkspaceIdxProjector` indexes the `ChildWorkspace` record ID on insert. `qcwbnQryExec` follows that record ID without checking activity. `TestBasicUsage_ChildWorkspaces` exercises the missing name and duplicate. `TestCreateChildOfChildWorkspace` proves nested creation. [Handlers](../../../../pkg/sys/workspace/impl_childworkspace.go) · [Child tests](../../../../pkg/sys/it/impl_childworkspace_test.go) · [Nested test](../../../../pkg/sys/it/impl_workspace_test.go) |
| Allocation and initialization | `invokeCreateWorkspaceIDProjector` routes by parent and name. `execCmdCreateWorkspaceID` checks `WorkspaceIDIdx(OwnerWSID, WSName)`, permits an inactive allocation, calls `GetNextWSID` and inserts `WorkspaceID`. `workspaceIDIdxProjector` stores WSID and record ID. `invokeCreateWorkspaceProjector` calls `CreateWorkspace`, whose handler inserts the descriptor and kind singleton. `initializeWorkspaceProjector` runs `buildWorkspace`, post-init and `updateOwner`. Creation accepts HTTP 409 with a discarded body. `TestWorkspaceCreationErrors` covers retry exhaustion and error publication. [Creation](../../../../pkg/sys/workspace/impl.go) · [Allocator](../../../../pkg/sys/workspace/utils.go) · [Tests](../../../../pkg/sys/workspace/impl_test.go) |
| Access and deactivation | `Authenticate` compares profile and scoped roles to the current owner. `cmdInitiateDeactivateWorkspaceExec` sets `ToBeDeactivated`. `projectorApplyDeactivateWorkspace` reads the descriptor, updates joined workspaces, routes `OnWorkspaceDeactivated` by parent/name and `OnChildWorkspaceDeactivated` by `OwnerID`, then sets `Inactive`. A descriptor-only edit would strand source records and could deactivate the wrong link. [Authentication](../../../../pkg/iauthnzimpl/impl.go) · [Deactivation](../../../../pkg/sys/workspace/impl_deactivate.go) · [TestDeactivateJoinedWorkspace](../../../../pkg/sys/it/impl_deactivateworkspace_test.go) |

The [Jira comment](https://untill.atlassian.net/browse/AIR-5388?focusedCommentId=34528) and earlier branch draft propose move modes in three creation commands and completion by name. The [system declarations](../../../../pkg/sys/sys.vsql) and [registered handlers](../../../../pkg/sys/workspace/provide.go) implement creation and deactivation only for these transitions. Generic CUD supplies no multi-workspace reconciliation or retry identity. It also rejects mixing `sys.IsActive` and business fields in a client update. [TestIsActiveValidation](../../../../pkg/sys/it/impl_test.go)

**Design choice.** Reuse the canonical records, index writers, lookup and routing code. A dedicated projector reapplies unfinished moves using `wdoc.sys.WorkspaceOwnerChange` and the current descriptor and links. Replay costs additional reads but avoids progress writes after every step and keeps allocation, templates and initialization on the creation path. Extending creation would require alternate semantics for every insert, conflict and callback.

## External actors

- `*Client` is Air's trusted backend acting as System in the target application. It serializes requests per location and checks each accepted move by the ID of its `wdoc.sys.WorkspaceOwnerChange`

## Components

### Layers

```text
Caller
    +-- *Client
    |
    v
Workspace operations
    +-- [/c.sys.ChangeWorkspaceOwner/]
    +-- [ap.sys.ApplyWorkspaceOwnerChange]
    +-- [/c.sys.AdvanceWorkspaceOwnerChange/]
    +-- [/q.sys.SqlQuery/]
    |
    v
Workspace records
    +-- [(Moving workspace)]
    +-- [(Parents and ancestors of Moving WSID)]
    +-- [(AppWorkspace)]
```

### Workspace operations

- `[/c.sys.ChangeWorkspaceOwner/]` validates and accepts in the moving workspace. The route supplies the application and `Moving WSID`. At acceptance, `SrcWSID` is the current parent WSID from the descriptor's `OwnerWSID`, `DstWSID` is the requested parent WSID from `ToOwnerWSID` and `N` is the exact descriptor `WSName`
- `[ap.sys.ApplyWorkspaceOwnerChange]` is the only new asynchronous projector, triggered `AFTER INSERT ON (WorkspaceOwnerChange)`. For each inserted `wdoc.sys.WorkspaceOwnerChange`, `event.Workspace()` gives `Moving WSID` and `rec.ID()` gives `WDocWorkspaceOwnerChangeID`. Reload the document on every delivery. Stop if `IsDone=true`
- `[/c.sys.AdvanceWorkspaceOwnerChange/]` is an internal System-only command. The projector issues it by federation to the workspace owning each step, including the moving workspace. Each call accepts a closed set of operations and typed expectations. The command derives the permitted changes from `wdoc.sys.WorkspaceOwnerChange` at `Moving WSID`
- `[/q.sys.SqlQuery/]` already selects a WDoc by ID with table/field authorization. Use it as System at `Moving WSID` for status. [Query authorization](../../../../pkg/sys/sqlquery/impl.go) · [readRecords](../../../../pkg/sys/sqlquery/impl_records.go)

### Workspace records

| Storage | Proposed minimum state |
| --- | --- |
| `[(Moving workspace)]` | Keep `sys.WorkspaceDescriptor`. The only new document type is System-only `wdoc.sys.WorkspaceOwnerChange`. Save `WSID=Moving WSID`, `ToOwnerWSID=DstWSID`, `WSName`, kind, `SrcWSID`, `SrcChildWorkspaceID` and `SrcWorkspaceIDRecordID` as immutable fields. Store `IsDone bool`, `ErrorCode` and `WSError` on the same document. Only `IsDone` and `WSError` determine the move state |
| `[(Parents and ancestors of Moving WSID)]` | The cycle check follows the proposed parent chain from `DstWSID` to the root. The move changes `sys.ChildWorkspace` links only at `SrcWSID` and `DstWSID`. Keep `ChildWorkspaceIdx` and add optional `MoveWorkspaceWSID` and `WDocWorkspaceOwnerChangeID` to `sys.ChildWorkspace`. Both fields identify the attempt while the public `WSID` is zero and remain after publication. Only active children reserve names |
| `[(AppWorkspace)]` | Each `(parent WSID, N)` key routes to a [`sys.AppWorkspace`](../../../../pkg/sys/sys.vsql) that stores `sys.WorkspaceID` and `WorkspaceIDIdx`. `(SrcWSID,N)` and `(DstWSID,N)` can route to the same `AppWorkspace` or to different instances. Add optional `WDocWorkspaceOwnerChangeID` to `sys.WorkspaceID`. Existing `WSID` supplies the other half of the attempt identity. Retain the actual owner tuple and name on inactive history |

Use a regular WDoc for each accepted move. A singleton would overwrite the history that status queries and delayed callbacks need. `UNIQUE(WSID)` permits only one active attempt per workspace.

Declare `WSID int64 NOT NULL` on `wdoc.sys.WorkspaceOwnerChange`. Always set `WSID` from the route. Reuse `ApplyUniques` and `uniques.GetRecordIDByUniqueCombination` to find the single active document at `Moving WSID`. A single internal update sets `IsDone=true` and `sys.IsActive=false` after verification of the move or its cleanup, releasing the unique value while retaining the record for `q.sys.SqlQuery` by ID. Reject reactivation. [Unique lookup](../../../../pkg/sys/uniques/utils.go) · [Index maintenance](../../../../pkg/sys/uniques/impl.go) · [TestUniquesUpdate](../../../../pkg/sys/it/impl_uniques_test.go) · [Record reads](../../../../pkg/sys/sqlquery/impl_records.go)

WDocs stay outside the CRecord collection projection. Do not tag either new command or private table with the workspace-owner grants. Check `iauthnz.IsSystemPrincipal` for the routed WSID in both handlers. Enforce command-specific event validation for changes to `wdoc.sys.WorkspaceOwnerChange`, markers, ownership, lifecycle and links, including generic CUD and API v2. Permit the existing creation and deactivation writes only in their valid states. Prevent late creation callbacks from overwriting inactive children, reservations or replacement records. [Command pipeline](../../../../pkg/processors/command/provide.go) · [Grants and triggers](../../../../pkg/sys/sys.vsql)

## Scenarios

### Air submits a transfer and checks its status

```text
*Client
  -> [/c.sys.ChangeWorkspaceOwner/] at Moving WSID with ToOwnerWSID = DstWSID
      -> [(Moving workspace)] resolve the active wdoc.sys.WorkspaceOwnerChange before comparing the current owner
      -> out Accepted, Completed or a validation error
  -> [/q.sys.SqlQuery/] at Moving WSID for an accepted transfer
      -> [(Moving workspace)] read wdoc.sys.WorkspaceOwnerChange by ID, including after later moves
```

```http
POST /api/untill/airs-bp/140737488555328/c.sys.ChangeWorkspaceOwner
Content-Type: application/json

{"args":{"ToOwnerWSID":140737488555320}}
```

The caller specifies the desired parent with one required positive, concrete `ToOwnerWSID int64`. Invalid credentials return 401, an unauthorized caller receives 403 and missing or malformed input returns 400. The route initialization check can return 403 for a missing or uninitialized moving workspace. System bypasses the normal active check, so the handler checks lifecycle itself. [Processor checks](../../../../pkg/processors/command/impl.go)

#### Detect an active or completed transfer

In the serialized command at `Moving WSID`, look up the active `wdoc.sys.WorkspaceOwnerChange` before comparing `OwnerWSID`. The descriptor can already name `DstWSID` while the links at `SrcWSID` still need retiring. The active document remains authoritative through publication or failure cleanup.

| State at `Moving WSID` | Incoming `ToOwnerWSID` | Result |
| --- | --- | --- |
| `SrcWSID → DstWSID` is in progress | `DstWSID` | HTTP 200 `Accepted` with the same `WDocWorkspaceOwnerChangeID`, even after the switch or during cleanup |
| `SrcWSID → DstWSID` is in progress | Any other WSID | HTTP 409 `MoveInProgress` with `DstWSID` and the active `WDocWorkspaceOwnerChangeID`. This includes `SrcWSID` even before the switch |
| No active move | Equals the current `OwnerWSID` | Verify the published child and live allocation for the current parent. Return HTTP 200 `Completed` without writing. If a completed move created these links, return its `WDocWorkspaceOwnerChangeID` |
| No active move | Differs from the current `OwnerWSID` | Validate a fresh move with `SrcWSID=OwnerWSID` and `DstWSID=ToOwnerWSID`. On acceptance return HTTP 200 `Accepted` and the ID of the new `wdoc.sys.WorkspaceOwnerChange` |

A settled failure releases the active slot. The original owner remains current, so another request for the failed destination can start a fresh attempt. Air can still read any earlier `wdoc.sys.WorkspaceOwnerChange` by ID. Only the descriptor determines current ownership.

For a matching current owner, check lifecycle, the full owner tuple and both indexed records, skipping destination availability checks. For move-origin links require matching `(Moving WSID, WDocWorkspaceOwnerChangeID)` and verify that the corresponding document has `IsDone=true` and an empty `WSError`. For an ordinary child with no move history, omit `WDocWorkspaceOwnerChangeID`. A dangling reference or contradictory tuple returns 409 `InconsistentLinks`. An unavailable read returns retryable 503 `ReadUnavailable`.

For a different destination, read `SrcWSID` from the moving workspace's descriptor and run the complete preflight below. Return 404 `ParentNotFound` for a missing parent, 400 `UnsupportedWorkspace` or `HierarchyCycle` for an invalid target, and 409 `LifecycleConflict`, `InconsistentLinks`, `NameTaken`, `AllocationTaken` or `MoveInProgress` for conflicts. A rejected command writes nothing.

#### Accept and observe a move

For each newly accepted move, insert one active `wdoc.sys.WorkspaceOwnerChange` with `WSID=Moving WSID`, `IsDone=false`, empty `WSError`, `ToOwnerWSID=DstWSID` and the original source snapshot. The next command at `Moving WSID` uses the synchronous unique index to find the same document, including on a concurrent retry. At `Switch`, check `(OwnerApp,OwnerWSID,OwnerQName2,OwnerID)` against `(app,SrcWSID,sys.ChildWorkspace,SrcChildWorkspaceID)`. The route supplies `app` and the move supports only `sys.ChildWorkspace` owners.

The typed result contains `Status`, `WSName`, `ToOwnerWSID` and optional `WDocWorkspaceOwnerChangeID`. On insertion take the assigned ID from `NewIDs["1"]` because the result is built before ID allocation. For a matching existing attempt read `Result.WDocWorkspaceOwnerChangeID`. Persist the pair `(Moving WSID, WDocWorkspaceOwnerChangeID)` and poll as System when `Result.Status=Accepted`. This response also covers a matching request during cleanup. An immediate `Completed` confirms the verified current assignment. [sendResponse](../../../../pkg/processors/command/impl.go) · [Pipeline order](../../../../pkg/processors/command/provide.go)

```http
POST /api/untill/airs-bp/140737488555328/q.sys.SqlQuery
Content-Type: application/json

{"args":{"Query":"SELECT ToOwnerWSID, WSName, IsDone, ErrorCode, WSError FROM sys.WorkspaceOwnerChange WHERE ID = 202501"},"elements":[{"fields":["Result"]}]}
```

Substitute `WDocWorkspaceOwnerChangeID` for `202501`. Decode the `Result` JSON and verify the destination. Poll that ID with backoff while `IsDone=false`, even if `WSError` already contains an error. A timeout leaves the outcome unknown. Resume reading the same ID even after another move starts.

| Move state   | Condition                     | Meaning                                           |
|--------------|-------------------------------|---------------------------------------------------|
| `InProgress` | `!IsDone`                     | The move or its cleanup is still in progress      |
| `Completed`  | `IsDone && len(WSError) == 0` | The owner fields and links agree                  |
| `Failed`     | `IsDone && len(WSError) > 0`  | Cleanup is complete. The source remains the owner |

#### Recover a lost acceptance reply

If Air has `WDocWorkspaceOwnerChangeID`, query the document by that ID. Otherwise, while Air still owns the transfer and the desired destination remains valid, repeating the command joins a pending move or confirms the current assignment. After a settled failure it may start a fresh move. To recover the original move's status before deciding whether to retry, use the location's WLog over the submission interval. Find the `wdoc.sys.WorkspaceOwnerChange` insert for this command and destination in `CUDs` and query its stored ID. Keep Air pending if the result is ambiguous. [WLog projection](../../../../pkg/sys/sqlquery/impl.go) · [WLog query examples](../../../../pkg/sys/it/impl_sqlquery_test.go)

Idempotency is relative to the current state. After `SrcWSID → DstWSID` followed by a move to a third parent, a call for the original `DstWSID` requests a move back from that third parent. After `SrcWSID → DstWSID → SrcWSID`, the same call requests a new `SrcWSID → DstWSID` move. A delayed public request is indistinguishable from a deliberate return move. Callers must serialize submissions per workspace and suppress obsolete retries. Internal retries remain tied to `(Moving WSID, WDocWorkspaceOwnerChangeID)`.

### The command validates the hierarchy and both name mappings

```text
[/c.sys.ChangeWorkspaceOwner/]
  -> [(Moving workspace)] read descriptor and derive the source after resolving any live attempt
  -> [(Parents and ancestors of Moving WSID)] check SrcWSID and DstWSID, then follow the parent chain from DstWSID
  -> [(AppWorkspace)] resolve the records for (SrcWSID,N) and (DstWSID,N)
  -> [(Moving workspace)] insert wdoc.sys.WorkspaceOwnerChange after validation
```

1. Require one application and the current supported cluster. `Moving WSID` must identify a regular child with `OwnerApp` equal to the routed app, `OwnerQName2=sys.ChildWorkspace` and a real `OwnerID`. Exclude app workspaces, roots, user and device profiles, registry login ownership and cross-app links from moves. Read deprecated `OwnerQName` only when `OwnerQName2` is absent. Reject contradictory values
2. Require the parents at `SrcWSID` and `DstWSID` to have the same registered descriptor kind, either user profiles or ordinary children of an application-defined kind. Exclude `sys.AppWorkspace` and device profiles as parents. This admits `air.Reseller → air.Reseller` without a platform dependency on Air. Require all three descriptors to match their WSIDs, be active with `Status=Active`, `InitCompletedAtMs>0` and empty `CreateError` and `InitError`. Verify the kind singleton exists. Reject `ToBeDeactivated` and `Inactive`
3. Walk the descriptor chain from `DstWSID` up to a recognized root, following same-app child edges and stopping at the login-owned profile or app root. Reject the destination if the chain contains `Moving WSID`, repeats a WSID or reaches a broken link or an unrecognized boundary. This excludes self-parenting and moves under a descendant. Repeat this walk at `Switch` after the active `wdoc.sys.WorkspaceOwnerChange` is visible. At each hop check for an active move before reading its current owner. A confirmed overlap returns 409 at preflight or starts cleanup before the switch if already accepted. For reciprocal moves the later check sees the other active `wdoc.sys.WorkspaceOwnerChange` or the committed edge and rejects the cycle. Require current reads and retry if a consistent path cannot be established
4. Verify that `ChildWorkspaceIdx(1,N)` at `SrcWSID` identifies the descriptor's `OwnerID`. Save that ID as `SrcChildWorkspaceID` at acceptance. Require an active, error-free child with the correct name, kind, cluster and public `WSID=Moving WSID`. Require the active allocation for `SrcWSID`, indexed record ID, indexed WSID and full owner tuple to agree. Reject a dangling or ambiguous mapping
5. Derive `clusterID` from `Moving WSID`. Compute `GetPseudoWSID(P,N,clusterID)` independently for `P=SrcWSID` and `P=DstWSID`. Use the pseudo route for federation and `PseudoWSIDToAppWSID(pseudo, numAppWorkspaces)` for direct same-app reads. Read `WorkspaceIDIdx(P,N)` there, then the actual record. A legacy index without `IDOfCDocWorkspaceID` requires a lookup over `CollectionView(PartKey=1,DocQName=sys.WorkspaceID)` in that `AppWorkspace`. Match the exact owner, name and indexed WSID, then verify the record by ID. Require one live match for the source and proof of no live match for a free destination. Fail closed on ambiguity or missing evidence. Save the source `WorkspaceID` record ID as `SrcWorkspaceIDRecordID`. Recalculate both routes on retry. [Deployment validation](../../../../pkg/cluster/impl_deployapp.go) keeps `NumAppWorkspaces` fixed. [Routing helpers](../../../../pkg/coreutils/appwsid.go) · [Router](../../../../pkg/router/impl_validation.go) · [Record keys](../../../../pkg/sys/storages/impl_records_storage.go) · [View keys](../../../../pkg/sys/storages/impl_view_records_storage.go)
6. At `DstWSID`, `ChildWorkspaceIdx(1,N)` must be absent or point to an inactive child. Active children keep the name, including pending creations and move reservations. The `(DstWSID,N)` allocation key must be absent or point to a verified inactive record. Check both keys even when one is free. These preflight reads do not reserve either key

### The projector transfers ownership across partitions

```text
[ap.sys.ApplyWorkspaceOwnerChange]
  -> [(Moving workspace)] read the inserted wdoc.sys.WorkspaceOwnerChange and current descriptor
  -> [/c.sys.AdvanceWorkspaceOwnerChange/] reapply the move against the actual records
      -> out matching effect, newly applied effect or conflict
  -> [(Moving workspace)] verify the result and set IsDone=true on wdoc.sys.WorkspaceOwnerChange
```

On every delivery, use `(Moving WSID, WDocWorkspaceOwnerChangeID)` from the insert event to reload `wdoc.sys.WorkspaceOwnerChange`. Return immediately if `IsDone=true`. Otherwise, use the descriptor and `WSError` to resume the move or its cleanup.

| State at `Moving WSID` | What to reapply |
| --- | --- |
| Original owner tuple, empty `WSError` | Verify `SrcWSID`, reserve the name at `DstWSID`, register `Moving WSID` and switch. Continue with retirement and publication |
| Original owner tuple, nonempty `WSError` | Clean up this attempt's unpublished rows and verify failure |
| Empty `WSError` and destination tuple with the exact `ChildWorkspace` record ID for `WDocWorkspaceOwnerChangeID` at `DstWSID` | Verify both destination records. Retire the saved source links, publish the child at `DstWSID` and complete |
| Any other tuple or conflicting evidence | Keep the move pending and report the conflicting WSIDs and record IDs for repair |

**Receiving command.** The projector calls `c.sys.AdvanceWorkspaceOwnerChange` as System with `Moving WSID`, `WDocWorkspaceOwnerChangeID`, the operation and relevant record IDs. Inside the serialized command, read `wdoc.sys.WorkspaceOwnerChange` by that ID at `Moving WSID`. Require `IsDone=false`, `sys.IsActive=true` and the same document ID in the moving workspace's unique index. Derive the permitted workspace, key and expected values from the document and the routed application. Check the descriptor and local records before emitting intents. Create destination rows only while the original tuple is intact and the document has no error. Require the exact switched tuple and destination origin for source retirement and publication. Reject obsolete attempts or conflicting rows with 409. Use authoritative reads, retry unavailable or inconsistent materialization and never follow a check with an unchecked generic CUD. Each write below is one local command event. The PLog is the durability boundary. Confirm the record and synchronous index before proceeding. [Command pipeline](../../../../pkg/processors/command/provide.go)

| Operation and receiver | Local effect and replay condition |
| --- | --- |
| `CheckSource` at `SrcWSID` | After acceptance, check the source parent's active lifecycle, `SrcChildWorkspaceID` and `ChildWorkspaceIdx(1,N)` in its command queue. Verify the source allocation by `SrcWorkspaceIDRecordID`. This read serializes with a deactivation already underway |
| `Reserve` at `DstWSID` | Recheck the destination parent's lifecycle and `ChildWorkspaceIdx(1,N)`. Reuse an active reservation for this attempt. Any other active child conflicts. If the key is absent or the indexed child is inactive, insert a new `ChildWorkspace` with the original metadata, `MoveWorkspaceWSID=Moving WSID`, the same `WDocWorkspaceOwnerChangeID`, `WSID=0` and empty `WSError`. The synchronous index stores the new record ID, denoted `DstChildRecordID` |
| `Register` at the `AppWorkspace` for `(DstWSID,N)` | Verify the reservation by `DstChildRecordID` and resolve `WorkspaceIDIdx(DstWSID,N)`. Insert `WorkspaceID` with `WSID=Moving WSID`, the same `WDocWorkspaceOwnerChangeID`, original metadata and tuple `(app,DstWSID,sys.ChildWorkspace,DstChildRecordID)`. The synchronous index stores `Moving WSID` and the allocation record ID, denoted `DstAllocationRecordID`. Reuse only the matching live row and index |
| `Switch` at `Moving WSID` | Require an active `wdoc.sys.WorkspaceOwnerChange` with no error and the exact original descriptor tuple. Recheck lifecycles, ancestry, original links and both destination rows. Update `(OwnerApp,OwnerWSID,OwnerQName2,OwnerID)` together to `(app,DstWSID,sys.ChildWorkspace,DstChildRecordID)`. This changes parent-derived access. A matching destination tuple and origin prove the switch already happened |
| `RetireAllocation` at the `AppWorkspace` for `(SrcWSID,N)` | Require the switched descriptor. Read the original allocation by `SrcWorkspaceIDRecordID` and verify the tuple, `N`, `Moving WSID` and the live index before setting `sys.IsActive=false`. The same inactive row proves success even after name reuse |
| `ReleaseChild` at `SrcWSID` | Verify that the source allocation is inactive. Read the child by `SrcChildWorkspaceID`. If the original child is already inactive, the step is complete even after name reuse. Otherwise verify the source index, `N`, kind and `Moving WSID` before setting `sys.IsActive=false`. The parent can now reuse `N` |
| `Publish` at `DstWSID` | Require both source retirements and a live allocation at `DstAllocationRecordID`. Check the index still selects `DstChildRecordID`, the matching origin and zero public WSID. Set `WSID=Moving WSID` with empty `WSError`. An exact live publication already satisfies the step |
| `Complete` at `Moving WSID` | Verify the new tuple, live indexed child and allocation for `DstWSID`, and both saved inactive source records. Allow replacement rows under the old name at `SrcWSID`. Require an empty `WSError`. Set `IsDone=true` and `sys.IsActive=false` together on `wdoc.sys.WorkspaceOwnerChange` identified by `WDocWorkspaceOwnerChangeID`. A repeated delivery sees the terminal result |

`DstChildRecordID` and `DstAllocationRecordID` denote existing record IDs in this sequence. Recover each from `NewIDs["1"]` on insert or `Result.RecordID` after verifying an existing row. A 409 alone proves nothing. The two destination indexes and the original record IDs on `wdoc.sys.WorkspaceOwnerChange` supply everything needed for replay. Only the owner fields of the descriptor change. The moving workspace keeps its WSID, descriptor ID, kind singleton, name, initialization state, log, descendants and references.

### A receiver loses a reply or rejects a step

```text
[ap.sys.ApplyWorkspaceOwnerChange]
  -> [(Moving workspace)] verify the tuple and record a permanent pre-switch error
  -> [/c.sys.AdvanceWorkspaceOwnerChange/] reconcile each possible destination write
  -> [(Moving workspace)] verify cleanup before setting IsDone=true on wdoc.sys.WorkspaceOwnerChange
```

- **Lost reply or restart.** Return transient errors so the async actualizer redelivers the `wdoc.sys.WorkspaceOwnerChange` insert event. If registration committed, replay finds the same `DstChildRecordID` and `DstAllocationRecordID`. If the switch committed, replay observes `OwnerWSID=DstWSID` and finishes the move forward. A temporary error or timeout leaves `IsDone` and `WSError` unchanged. [Async actualizer](../../../../pkg/processors/actualizers/async.go)
- **Destination name taken.** If creation wins after validation, `Reserve` reports a conflict. `BeginAbort` at `Moving WSID` records `ErrorCode` and a nonempty `WSError` on the active `wdoc.sys.WorkspaceOwnerChange` only if the original tuple remains. `IsDone` stays false throughout cleanup. `Switch` and `BeginAbort` are mutually exclusive at `Moving WSID`. A lost abort reply is resolved by rereading the document by `WDocWorkspaceOwnerChangeID`. Preserve the winning child and allocation
- **Settle pending writes.** Once the error is durable, `Reserve`, `Register` and `Switch` reject further work for that `WDocWorkspaceOwnerChangeID`. Send `CancelRegistration` to the `AppWorkspace` for `(DstWSID,N)`, then `CancelReservation` to `DstWSID`, even when an insert reply never arrived. Each command must observe the error on the same document, inspect the exact indexed row and retire only this attempt's live allocation or unpublished child. Confirm absence when the key is empty or belongs to a verified unrelated occupant. Keep ambiguous cases pending
- **Why cleanup is safe.** Each cancellation runs through the same serialized receiver as its corresponding insert. An earlier insert finishes before cancellation examines the record. A queued insert that runs later rereads `wdoc.sys.WorkspaceOwnerChange` by ID and refuses the write. A timeout requires another cleanup pass. Only after both commands have acknowledged settlement and the moving workspace verifies the original tuple and source links may `Fail` atomically set `IsDone=true` and `sys.IsActive=false` on that document while preserving the original `WSError`
- **Delayed callback after replacement.** The receiving command reads the document identified by the old `WDocWorkspaceOwnerChangeID`. Either `IsDone=true` or a different active ID prevents the write, even if the same name is free again. Replaying a terminal insert also exits immediately. After switch, report any irreconcilable mismatch with `Moving WSID`, `WDocWorkspaceOwnerChangeID`, operation and record IDs and retry after repair. Keep `wdoc.sys.WorkspaceOwnerChange` active until publication and verification succeed

## Sequence diagrams

### Access, discovery and move completion

```mermaid
sequenceDiagram
    participant C as *Client
    participant Moving as [(Moving workspace)]
    participant P as [ap.sys.ApplyWorkspaceOwnerChange]
    participant H as [(Parents and ancestors of Moving WSID)]
    participant I as [(AppWorkspace)]
    C->>Moving: ChangeWorkspaceOwner(ToOwnerWSID = DstWSID)
    Moving-->>C: Accepted with WDocWorkspaceOwnerChangeID in NewIDs["1"]
    Moving-->>P: wdoc.sys.WorkspaceOwnerChange inserted
    P->>Moving: Reload wdoc.sys.WorkspaceOwnerChange and descriptor on every delivery
    P->>H: Verify the link at SrcWSID and reserve the name at DstWSID
    P->>I: Register Moving WSID under DstWSID
    P->>Moving: Switch the descriptor if all four source owner fields match
    Note over Moving,H: New authorizations use DstWSID while SrcWSID may still list Moving WSID
    P->>I: Retire the saved allocation for SrcWSID
    P->>H: Release the child at SrcWSID, then publish it at DstWSID
    P->>Moving: Verify links and set IsDone=true with empty WSError on wdoc.sys.WorkspaceOwnerChange
    C->>Moving: SqlQuery by WDocWorkspaceOwnerChangeID
    Moving-->>C: IsDone=true and empty WSError
```

## Cross-cutting concerns

### Authorization and lifecycle

- Every new authentication reading the switched descriptor uses `DstWSID`. A user profile matching `OwnerWSID` gains `WorkspaceOwner` directly. A reseller's members need applicable roles. A previously enriched `RoleScopeWorkspacesOwnedBy` claim for `SrcWSID` stops matching `Moving WSID` and one for `DstWSID` starts matching, even with tokens issued before the switch. Authorization already performed can finish. Refresh cached principals or reauthorize long-lived operations before their next protected action. [Authenticate](../../../../pkg/iauthnzimpl/impl.go) · [Enrichment](../../../../pkg/sys/authnz/impl_enrichprincipaltoken.go) · [TestForeignAuthorization](../../../../pkg/sys/it/impl_childworkspace_test.go)
- Every explicit grant follows its own lifetime. Retain active `Subject` roles, global roles, `RoleScopeWorkspace` claims for `Moving WSID`, workspace-scoped API tokens and normal device policy. API tokens bypass descriptor lookup. Tokens remain valid until normal expiry or revocation. An old parent-scoped token can match again after a return move if still valid. Keep pending invites, accepted memberships and `JoinedWorkspace` links keyed to `Moving WSID`. Descendants still compare their owner claims against their own immediate parent. Revoking explicit grants requires a separate operation. [TestAuthenticate and TestIssueAPITokenScopes](../../../../pkg/iauthnzimpl/impl_test.go) · [handleApplyJoinWorkspace](../../../../pkg/sys/invite/impl_applyinviteevents.go)
- `InitiateDeactivateWorkspace` checks the active `wdoc.sys.WorkspaceOwnerChange` at `Moving WSID` in its local command before setting `ToBeDeactivated`. At a parent, also inspect live `ChildWorkspace` rows via `CollectionView`. Resolve published children by `WSID` and move reservations by `MoveWorkspaceWSID`. Skip ordinary pending creates with neither value. Return 409 if the child's active `wdoc.sys.WorkspaceOwnerChange` identifies this parent and row by `(SrcWSID,SrcChildWorkspaceID)` or by the destination WSID, name and matching `(Moving WSID, WDocWorkspaceOwnerChangeID)` origin. Fail closed on unavailable reads. [Collection projection](../../../../pkg/sys/collection/collection.go)
- If deactivation started first, `CheckSource` at `SrcWSID` or `Reserve` at `DstWSID` observes the changed status and the move aborts before switching. Otherwise the source parent sees the active `wdoc.sys.WorkspaceOwnerChange` at `Moving WSID` until release, and the destination parent sees the reservation or published link until completion. After release the source parent can deactivate independently. Later deactivation of the moving workspace follows the owner tuple for `DstWSID`
- Bind deactivation's child and allocation callbacks to the deactivating workspace's WSID and the expected `ChildWorkspace` record ID (`OwnerID`), verify the descriptor's deactivation state and matching local row, and ignore an obsolete callback. Extend `OnWorkspaceDeactivatedParams` with optional `ExpectedWSID` and `ExpectedOwnerID`, and `OnChildWorkspaceDeactivatedParams` with optional `ExpectedWSID`. The current allocation callback takes only parent and name. For legacy callbacks lacking identity, require independent proof from the indexed workspace's descriptor before mutating a live row. Preserve registry login routing. [Deactivation handlers](../../../../pkg/sys/workspace/impl_deactivate.go)

### Discovery and compatibility

- Every move insert still runs its synchronous index projector. In `invokeCreateWorkspaceIDProjector` and `invokeCreateWorkspaceProjector` skip only the individual insert carrying a valid move origin. Validate markers at write time. Keep descriptor updates outside `InitializeWorkspace`. Propagate index writer errors currently skipped by `workspaceIDIdxProjector` and verify materialization on recovery. Deploy the index readers, insert filters and lifecycle checks before enabling moves on any writer. [Creation projectors](../../../../pkg/sys/workspace/impl.go)
- Missing move identifiers on historical records read as zero. On replay of an original child insert, check the current row by ID before dispatch. At `CreateWorkspaceID` reject stale child calls if the parent's indexed `ChildWorkspace` record ID has changed or if the child is inactive, reserved for a move or already published. This prevents a delayed creation call from allocating again between retirement and name reuse. Apply this check only to `sys.ChildWorkspace` owners. Ordinary child creation and registry `Login` keep using `ApplyInvokeCreateWorkspaceID`, the allocator, templates and initialization. Registry uses `GetPseudoWSID(NullWSID,wsName,profileCluster)`. Preserve the existing creation waiter and command payloads. [Registry projector](../../../../pkg/registry/impl_invokecreateworkspaceid.go) · [waitForWorkspace](../../../../pkg/vit/utils.go)
- `InitChildWorkspace` and move reservations can reuse a name after ordinary deactivation, a move or cancellation of a reservation. Resolve `ChildWorkspaceIdx(1,N)` before inserting. An active child blocks a new insert with HTTP 409. If the key is absent or the indexed child is inactive, the existing `childWorkspaceIdxProjector` writes the new `ChildWorkspaceID` at that key on insertion. The old record stays readable by ID. Reject reactivation of a child that the index no longer identifies. Share the legacy allocation resolver with creation so a retired pre-upgrade allocation can be replaced
- `QueryChildWorkspaceByName` returns HTTP 404 for a missing key, an inactive child or an unpublished move reservation. Keep ordinary pending creation's zero WSID behavior. After the switch, `SrcWSID` may briefly list `Moving WSID`. After release neither parent lists it until publication at `DstWSID`. Generic collection reads can expose history and reservations. Operational lists and detail lookups must require an active, error-free child with nonzero WSID. Directory visibility grants no access. [Child lookup](../../../../pkg/sys/workspace/impl_childworkspace.go) · [Portal list and detail](https://github.com/untillpro/web-portals/blob/main/resellersportal/src/features/locations/api.ts#L292-L419)

### Verification matrix

| Exercise | Observable result |
| --- | --- |
| Move a nested Payments-like child across partitions, then repeat with both keys in one `AppWorkspace` | Same `Moving WSID`, documents, log history, descendants, invitations and references. Exactly one live destination child and allocation, full tuple and indexes agree |
| Pause before switch, at switch, after release and after publication | `DstWSID` reserves the name yet returns 404 until published. Access derived from `SrcWSID` ends at switch. The directory at `SrcWSID` later returns 404. Only after verification does `wdoc.sys.WorkspaceOwnerChange` have `IsDone=true` with an empty `WSError` |
| Reuse the child name at `SrcWSID` immediately and replay old cleanup and deactivation | Fresh child and allocation survive. The original records stay inactive |
| Deactivate a child, look it up by name, then create another child with the same name | Lookup returns 404 before creation and the new child after initialization. The index points to the new record ID. The old record stays inactive |
| Try to create a child during an active move reservation, then retry after cancellation | The active record blocks creation with 409. A cancelled reservation permits name reuse |
| Try bad inputs, unauthorized commands, forged writes, inconsistent ownership, cycles, wrong kinds and dangling or legacy allocation indexes | Correct HTTP result and no accepted work on rejection. A legacy index is accepted when the lookup resolves exactly one live allocation record |
| Race competing destinations, reciprocal moves, ancestor changes and deactivation at `Moving WSID`, `SrcWSID` or `DstWSID` | At most one conflicting change commits. A settled attempt releases the unique value. No cycle or split ownership. Later deactivation targets `DstWSID` and its allocation |
| Request `DstWSID`, then `SrcWSID` and a third parent while `SrcWSID → DstWSID` is pending, including after switch and during abort | The request for `DstWSID` returns 200 `Accepted` with the original `WDocWorkspaceOwnerChangeID`. Both other requests return 409. Exactly one `wdoc.sys.WorkspaceOwnerChange` and one projector trigger |
| Request `DstWSID` after creation under `DstWSID`, after `SrcWSID → DstWSID` completes and after a failed move from `DstWSID` to a third parent | Each returns 200 `Completed` without inserting a new `wdoc.sys.WorkspaceOwnerChange`. Return `WDocWorkspaceOwnerChangeID` only for the move that created the current links |
| After `SrcWSID → DstWSID`, move to a third parent or back to `SrcWSID`, then request the original `DstWSID` again | Each different destination starts a fresh attempt from the current owner. Reading the old ID still returns its historical status |
| Drop acceptance and step replies and restart the projector after each write | Replaying the insert reuses the same child and allocation record IDs. Completed and failed inserts cause no further writes |
| Claim N after preflight, conflict after reservation, interrupt cleanup and deliver old callbacks after replacement | Winner preserved. The move stays `InProgress` throughout cleanup. Verified cleanup sets `IsDone=true`, preserves the nonempty `WSError` and permits a new move. Delayed reservations, publication and callbacks have no effect |
| Use pre-issued tokens enriched for `SrcWSID` and `DstWSID`, a direct profile, user and API tokens scoped to `Moving WSID`, explicit membership and a pending invite | Only parent-derived permissions change at switch. Independent access and invite acceptance still work |
| Create a plain child and registry login, replay old unmarked inserts and move a templated child | Ordinary initialization still runs. No allocator, template, post-init or descriptor insert for the move. [TestAuthnTechnical_LoginCreation](../../../../pkg/sys/it/authn_test.go) · [TestBasicUsage_Workspace](../../../../pkg/sys/it/impl_workspace_test.go) |

## Voedger implementation work

- Add the two commands, `wdoc.sys.WorkspaceOwnerChange` with `UNIQUE(WSID)` for active documents, optional link markers and a single replayable projector
- Share lookup and name checks, validate lifecycle callbacks and generic writes, and skip move inserts in both provisioning projectors
- Run the verification matrix through VIT and federation fault injection
