# Change of the parent of a workspace

Technical design for [AIR-5388](https://untill.atlassian.net/browse/AIR-5388) · [ASD-STE100 Issue 9](https://www.asd-ste100.org/assets/files/ASD-STE100_ISSUE9.pdf) · [Original design](./change-workspace-owner--td.md)

**Voedger cannot change the parent of an existing child workspace and keep its workspace identifier (WSID).** An `air.UntillPayments` location has an `air.Reseller` parent. The initial design permitted only a `sys.UserProfile` destination. That restriction prevents a move between resellers.

The proposed command `c.sys.InitiateWorkspaceOwnerChange` starts an asynchronous move. The moving workspace keeps its WSID, name, descriptor ID, kind and initialization data. Its data, log, children and references stay the same.

**Access from the parent changes at the switch.** The switch changes all four owner fields in `sys.WorkspaceDescriptor` together.

**The move is complete only after the link checks.** The projector deactivates the source links and publishes the destination link before these checks.

## Components

```text
Caller
    +-- *Client
    |
    v
Workspace operations
    +-- [/c.sys.InitiateWorkspaceOwnerChange/]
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

| Term | Meaning |
| --- | --- |
| `Moving WSID` | WSID from the command route |
| `SrcWSID` | Source parent WSID from `OwnerWSID` before the switch |
| `DstWSID` | Destination parent WSID from `ToOwnerWSID` |
| `WSName` | Name from the descriptor of the moving workspace |
| `WDocWorkspaceOwnerChangeID` | Record ID of `wdoc.sys.WorkspaceOwnerChange` |
| `dstws.cdoc.sys.ChildWorkspace.ID` | ID of the child record at `DstWSID` |
| `appws.cdoc.sys.WorkspaceID.ID` | Record ID for the destination key `(DstWSID,WSName)` |

The Air backend is the client. It uses the System principal in the application. It sends only one move request at a time for each location.

| Storage | Record | Index |
| --- | --- | --- |
| Moving workspace | `sys.WorkspaceDescriptor` | No change |
| Moving workspace | `wdoc.sys.WorkspaceOwnerChange` | `UNIQUE(WSID)` |
| Source and destination parents | `sys.ChildWorkspace` | `ChildWorkspaceIdx(1,WSName)` |
| [`sys.AppWorkspace`](../../../../pkg/sys/sys.vsql) | `appws.cdoc.sys.WorkspaceID` | `WorkspaceIDIdx(OwnerWSID,WSName)` |

In this design, `appws.cdoc.sys.WorkspaceID` identifies the `sys.WorkspaceID` CDoc in an `AppWorkspace`. It relates a parent WSID and a workspace name to `Moving WSID`.

### Data for one move

Each accepted move has one move document (`wdoc.sys.WorkspaceOwnerChange`). This is the only new document type. The pair `(Moving WSID, WDocWorkspaceOwnerChangeID)` identifies the attempt.

The command sets these values when it accepts the move. They do not change.

- `WSID int64 NOT NULL` from the route and `ToOwnerWSID` from the request
- The name and kind of the moving workspace
- The initial owner fields (`OwnerApp`, `OwnerWSID`, `OwnerQName2` and `OwnerID`)
- The ID of the source `appws.cdoc.sys.WorkspaceID` and the physical WSID of each applicable `AppWorkspace`

Only `Status`, `WSError` and `sys.IsActive` can change. [`ApplyUniques`](../../../../pkg/sys/uniques/impl.go) keeps one active document for the WSID. The command uses [`uniques.GetRecordIDByUniqueCombination`](../../../../pkg/sys/uniques/utils.go) to find that document.

At `Completed` or `Failed`, one internal update sets the final status and `sys.IsActive=false`. This update releases the unique value. The system rejects reactivation of the document. `q.sys.SqlQuery` uses [`readRecords`](../../../../pkg/sys/sqlquery/impl_records.go) to read the document by ID. The [`TestUniquesUpdate`](../../../../pkg/sys/it/impl_uniques_test.go) test examines this index change.

### Fields on the links

| Record | New optional fields |
| --- | --- |
| `sys.ChildWorkspace` | `MovingWSID`, `WDocWorkspaceOwnerChangeID`, `Released` |
| `appws.cdoc.sys.WorkspaceID` | `WDocWorkspaceOwnerChangeID` |

The projector uses `MovingWSID` and `WDocWorkspaceOwnerChangeID` to identify the reservation on a retry.

| Field in `dstws.cdoc.sys.ChildWorkspace` | During reservation | After publication |
| --- | --- | --- |
| `WSID` | `0` | `Moving WSID` |
| `MovingWSID` | `Moving WSID` | `Moving WSID` |
| `WDocWorkspaceOwnerChangeID` | Document ID | Document ID |

The `appws.cdoc.sys.WorkspaceID` record uses its `WSID` field. Both destination records keep `WDocWorkspaceOwnerChangeID`. The source child has `Released=true` after the move releases its name. Ordinary deactivation does not release the name.

### Access to the commands

Only System can use the two new commands and the new document. Each handler calls `iauthnz.IsSystemPrincipal` for the WSID on its route. The [workspace owner grants](../../../../pkg/sys/sys.vsql) do not apply to these commands or the document. The CRecord collection does not include WDocs. The status query uses table and field permissions.

The [command processor](../../../../pkg/processors/command/provide.go) must validate each event. This rule includes events from generic CUD and API v2 requests. The checks apply to the document, link fields, owner fields and lifecycle state. Creation and deactivation can change a record only in the permitted state. A late creation callback cannot change a reservation or a released record.

## Command and status

```text
*Client
  -> [/c.sys.InitiateWorkspaceOwnerChange/] at Moving WSID with ToOwnerWSID = DstWSID
      -> [(Moving workspace)] resolve the active wdoc.sys.WorkspaceOwnerChange before comparing the current owner
      -> out Accepted, Completed or a validation error
  -> [/q.sys.SqlQuery/] at Moving WSID for an accepted transfer
      -> [(Moving workspace)] read wdoc.sys.WorkspaceOwnerChange by ID, including after later moves
```

### Request

```http
POST /api/untill/airs-bp/140737488555328/c.sys.InitiateWorkspaceOwnerChange
Content-Type: application/json

{"args":{"ToOwnerWSID":140737488555320}}
```

The only argument is `ToOwnerWSID int64`. Its value must be a positive WSID. A pseudo-WSID is not permitted. The route gives the application and `Moving WSID`.

The [route check](../../../../pkg/processors/command/impl.go) can reject a missing or uninitialized workspace. System bypasses the usual activity check. Thus, the handler must examine the lifecycle state.

### Decision for each request

The command processor at `Moving WSID` serializes the requests. The command first reads the unique index for the active document. The descriptor can contain `DstWSID` before the projector completes the move.

| State at `Moving WSID` | Requested parent | HTTP result |
| --- | --- | --- |
| `SrcWSID → DstWSID` is in progress | `DstWSID` | 200 `Accepted`, same document ID |
| `SrcWSID → DstWSID` is in progress | Other WSID, including `SrcWSID` | 409 `MoveInProgress`, destination and document ID |
| No move in progress | Current parent | 200 `Completed` after the link checks |
| No move in progress | Different parent | 200 `Accepted` after all checks, new document ID |

The first two rows also apply during cleanup. For the current parent, the command examines the lifecycle, the four owner fields and both indexed records. The name and the `appws.cdoc.sys.WorkspaceID` record can stay in use. The command writes no data.

If a move created the links, both links must identify the same completed move. The command gives the client that document ID. For ordinary creation, the result has no `WDocWorkspaceOwnerChangeID`.

For a new move, the command reads `SrcWSID` from the descriptor. After all checks, it inserts the document with `Status=Accepted` and an empty `WSError`. The synchronous index identifies the document for the next request.

### Errors

A rejected command writes no data.

| HTTP | Condition or error code |
| --- | --- |
| 400 | Incorrect or missing input, `UnsupportedWorkspace`, `HierarchyCycle` |
| 401 | Incorrect credentials |
| 403 | No permission, missing workspace or incomplete initialization |
| 404 | `ParentNotFound` |
| 409 | `MoveInProgress`, `LifecycleConflict`, `InconsistentLinks`, `NameTaken`, `AllocationTaken` |
| 503 | `ReadUnavailable` (temporary error) |

### Result

The result contains `Status`, `WSName`, `ToOwnerWSID` and an optional `WDocWorkspaceOwnerChangeID`. The [command processor](../../../../pkg/processors/command/provide.go) prepares the result before it assigns record IDs. For a new document, [`sendResponse`](../../../../pkg/processors/command/impl.go) gives the ID in `NewIDs["1"]`. For an existing document, the ID is in `Result.WDocWorkspaceOwnerChangeID`.

If the command gives `Completed`, the requested parent is the current parent. For `Accepted`, the client keeps the WSID and the document ID together.

### Procedure to read the status

```http
POST /api/untill/airs-bp/140737488555328/q.sys.SqlQuery
Content-Type: application/json

{"args":{"Query":"SELECT ToOwnerWSID, WSName, Status, WSError FROM sys.WorkspaceOwnerChange WHERE ID = 202501"},"elements":[{"fields":["Result"]}]}
```

1. Replace `202501` with `WDocWorkspaceOwnerChangeID`
2. Send [`q.sys.SqlQuery`](../../../../pkg/sys/sqlquery/impl.go) as System to `Moving WSID`
3. Read the JSON in `Result`
4. Compare `ToOwnerWSID` with the destination of the request
5. If the status is `Accepted`, send the query again with backoff until the time limit

| `Status` | `WSError` | Meaning |
| --- | --- | --- |
| `Accepted` | Empty | The move is in progress |
| `Accepted` | Error message | Cleanup is in progress |
| `Completed` | Empty | The owner fields and links agree |
| `Failed` | Error message | Cleanup is complete. The source remains the owner |

After a timeout, the status is unknown. The client can read the same document again after a subsequent move. A previous status cannot identify the current parent.

### Lost response

The client reads the document by ID. If the ID is unknown, the client can examine the [WLog](../../../../pkg/sys/sqlquery/impl.go) for the request interval. The [`CUDs` entries](../../../../pkg/sys/it/impl_sqlquery_test.go) identify the insert for the command and destination. If the client finds one applicable insert, it reads the document by that record ID. If the result is unclear, the request stays open.

Before a retry, the client must make sure that the same move is necessary. After `Failed`, a retry can start a new move. The client must prevent late retries after a subsequent move.

| Parent history | New request | Effect |
| --- | --- | --- |
| `SrcWSID → DstWSID` | `DstWSID` | No change |
| `SrcWSID → DstWSID → SrcWSID` | Initial `DstWSID` | New move from `SrcWSID` |
| `SrcWSID → DstWSID`, then a third parent | Initial `DstWSID` | New move from the third parent |

A late request and a new request for the same parent have the same input. Internal retries always use the same document ID.

## Checks before the move

```text
[/c.sys.InitiateWorkspaceOwnerChange/]
  -> [(Moving workspace)] read descriptor and derive the source after resolving any live attempt
  -> [(Parents and ancestors of Moving WSID)] check SrcWSID and DstWSID, then follow the parent chain from DstWSID
  -> [(AppWorkspace)] resolve the records for (SrcWSID,WSName) and (DstWSID,WSName)
  -> [(Moving workspace)] insert wdoc.sys.WorkspaceOwnerChange after validation
```

### Workspace kind and state

The three workspaces must be in the same application and in the supported cluster. Each descriptor must identify its workspace. Each workspace must have its kind singleton.

| Item | Necessary condition |
| --- | --- |
| Moving workspace | Ordinary child with a valid `OwnerID` |
| `OwnerApp` | Application on the route |
| `OwnerQName2` | `sys.ChildWorkspace` |
| Both parents | Same registered kind |
| All three descriptors | Active, `Status=Active` and `InitCompletedAtMs>0` |
| `CreateError` and `InitError` | Empty |

The handler uses `OwnerQName` only if `OwnerQName2` is missing. If both fields have values, the values must agree. It also rejects `ToBeDeactivated` and `Inactive`.

The command rejects roots, application workspaces, user profiles and device profiles as moving workspaces. It also rejects workspaces with a registry login as owner. Both parents can be user profiles or ordinary children of the same application kind. Thus, two `air.Reseller` workspaces can be parents. Device profiles and `sys.AppWorkspace` cannot be parents.

### Prevention of cycles

The command follows the owner fields from `DstWSID` to the application root or a profile with a registry login. It rejects a broken link, a different application, an unknown root or a repeated WSID. If the path contains `Moving WSID`, the move causes a cycle.

At each workspace, the command examines the active move before it reads the parent. At `Switch`, the command does this test again with the new document active. For two opposite moves, the second test finds the other active move or its new parent link.

An active move on this path causes HTTP 409 before acceptance. After acceptance, this conflict starts cleanup before the switch. If the path is uncertain, the projector reads the current data again.

### Child name and `appws.cdoc.sys.WorkspaceID`

The source index `ChildWorkspaceIdx(1,WSName)` must identify the initial `OwnerID`. The child must be active. It must have no error and no release marker. Its name, kind, cluster and public WSID must agree with the moving workspace.

| Destination key | Permitted state |
| --- | --- |
| `ChildWorkspaceIdx(1,WSName)` | No entry or inactive child with `Released=true` |
| `WorkspaceIDIdx(DstWSID,WSName)` | No entry or an inactive `appws.cdoc.sys.WorkspaceID` record |

An incomplete creation, a reservation or an ordinary inactive child keeps the name. The command examines both keys. These reads do not reserve the name.

### Procedure to find `appws.cdoc.sys.WorkspaceID`

Use this procedure for each parent `P` (`SrcWSID` and `DstWSID`). The two keys can use one `AppWorkspace` or different instances.

1. Get `clusterID` from `Moving WSID`
2. Calculate `pseudo` with [`GetPseudoWSID(P,WSName,clusterID)`](../../../../pkg/coreutils/appwsid.go)
3. For federation, use the [pseudo route](../../../../pkg/router/impl_validation.go)
4. For a direct read, use `PseudoWSIDToAppWSID(pseudo, numAppWorkspaces)`
5. Read [`WorkspaceIDIdx(P,WSName)`](../../../../pkg/sys/storages/impl_view_records_storage.go) in that `AppWorkspace`
6. If the index has `IDOfCDocWorkspaceID`, read the [`appws.cdoc.sys.WorkspaceID` record](../../../../pkg/sys/storages/impl_records_storage.go) by that ID

For an index entry without the record ID, the handler reads `CollectionView(PartKey=1,DocQName=sys.WorkspaceID)` in the same workspace. It compares the owner fields, name and indexed WSID. It reads each applicable record again by ID.

The index for `(SrcWSID,WSName)` must identify one active `appws.cdoc.sys.WorkspaceID` record. The record ID, WSID, owner fields and index must agree. No active `appws.cdoc.sys.WorkspaceID` record can have the key `(DstWSID,WSName)`. If the data are missing or do not agree, the handler rejects the request. The handler keeps the physical WSIDs and the source record ID.

## Move across partitions

```text
[ap.sys.ApplyWorkspaceOwnerChange]
  -> [(Moving workspace)] read the inserted wdoc.sys.WorkspaceOwnerChange and current descriptor
  -> [/c.sys.AdvanceWorkspaceOwnerChange/] reapply the move against the actual records
      -> out matching effect, newly applied effect or conflict
  -> [(Moving workspace)] verify the result and set Status on wdoc.sys.WorkspaceOwnerChange
```

The only new asynchronous projector is `ap.sys.ApplyWorkspaceOwnerChange`. Its trigger is `AFTER INSERT ON (WorkspaceOwnerChange)`. The event gives `Moving WSID` from `event.Workspace()` and `WDocWorkspaceOwnerChangeID` from `rec.ID()`.

Each time the projector receives the event, it reads the document by ID. For `Completed` or `Failed`, it stops immediately. For `Accepted`, it reads the descriptor and the links again.

| Owner fields and document | Projector operation |
| --- | --- |
| Source, empty `WSError` | Steps 1 to 8 |
| Source, nonempty `WSError` | Cleanup of the destination links |
| Destination, correct child ID and move ID | Steps 5 to 8 after the destination checks |
| Other data or a conflict | Active document and error report with the IDs |

### Conditions for each write

The projector sends `c.sys.AdvanceWorkspaceOwnerChange` as System by federation. The projector uses the workspace for each step as the receiver. The input contains the WSID and document ID of the move, the operation and the applicable record IDs.

The receiver accepts only the operations in this design. In one serialized command, it reads the move document by ID at `Moving WSID`. It also reads the local records. The document gives the permitted workspace, key and field values. The receiver compares these values with the request, descriptor and local records before the write.

- The document must have `Status=Accepted` and `sys.IsActive=true`
- The unique index at `Moving WSID` must give the same document ID
- Before a destination insert, the initial owner fields must agree and `WSError` must be empty
- Before source link removal or publication, the new owner fields and both destination records must agree with this move

The receiver rejects a previous attempt or a record conflict with HTTP 409. The same command must make the write. A subsequent generic CUD is not permitted. Each write makes one local [command event](../../../../pkg/processors/command/provide.go). The write becomes permanent when the PLog stores the event.

The projector must read the record and the synchronous index before the next step. If the projector cannot read all the data, it tries again.

### Steps and proof of completion

| Step | Receiver | Proof after a retry |
| --- | --- | --- |
| 1. `CheckSource` | `SrcWSID` | Source links agree |
| 2. `Reserve` | `DstWSID` | Same reservation and move ID |
| 3. `Register` | `AppWorkspace` for `(DstWSID,WSName)` | Same `appws.cdoc.sys.WorkspaceID` record and index |
| 4. `Switch` | `Moving WSID` | New owner fields and correct child ID |
| 5. `RetireAllocation` | `AppWorkspace` for `(SrcWSID,WSName)` | Source `appws.cdoc.sys.WorkspaceID` inactive |
| 6. `ReleaseChild` | `SrcWSID` | Source child inactive and released |
| 7. `Publish` | `DstWSID` | Public WSID equals `Moving WSID` |
| 8. `Complete` | `Moving WSID` | Document status `Completed` |

**Step 1 — Source**

At `SrcWSID`, the command queue serializes `CheckSource` with deactivation. The command examines the source state, the initial child ID and `ChildWorkspaceIdx(1,WSName)`. It reads the source `appws.cdoc.sys.WorkspaceID` record by the saved ID.

**Step 2 — Reservation**

The receiver examines the destination state and the child index again. It can use a reservation only for the same move. It inserts `ChildWorkspace` with the initial metadata and `WDocWorkspaceOwnerChangeID`. It sets `MovingWSID` to `Moving WSID`, `WSID` to zero and `WSError` to an empty string. The index gives `dstws.cdoc.sys.ChildWorkspace.ID`. A record for a different attempt causes a conflict.

**Step 3 — Registration**

The receiver examines the reservation by `dstws.cdoc.sys.ChildWorkspace.ID`. It reads `WorkspaceIDIdx(DstWSID,WSName)`. It inserts `appws.cdoc.sys.WorkspaceID` with the initial metadata, `WSID=Moving WSID` and the same `WDocWorkspaceOwnerChangeID`. The record uses the four owner fields in step 4. The index gives `Moving WSID` and `appws.cdoc.sys.WorkspaceID.ID`.

For a new record, the projector gets the ID from `NewIDs["1"]`. The receiver can use a previous insert only if the record, index and move document agree. Then it gives the ID in `Result.RecordID`. HTTP 409 alone does not show that the write is complete.

**Step 4 — Switch**

The receiver examines the lifecycle, parent path, source links and destination records again. It compares all four descriptor fields with the initial values. If the initial values agree and `WSError` is empty, one event changes all four fields.

| Descriptor field | Value after `Switch` |
| --- | --- |
| `OwnerApp` | Same application |
| `OwnerWSID` | `DstWSID` |
| `OwnerQName2` | `sys.ChildWorkspace` |
| `OwnerID` | `dstws.cdoc.sys.ChildWorkspace.ID` |

**Step 5 — Deactivation of the source `appws.cdoc.sys.WorkspaceID`**

The receiver reads the source `appws.cdoc.sys.WorkspaceID` by the saved record ID. It compares the owner fields, `WSName`, `Moving WSID` and the index. It sets `sys.IsActive=false`. The inactive record keeps its name and owner fields.

**Step 6 — Source child**

The receiver must first find the inactive source `appws.cdoc.sys.WorkspaceID` record. It compares the saved child ID, index, name, kind and WSID. It sets `Released=true` and `sys.IsActive=false` together. Then the source parent can use the name again.

For steps 5 and 6, the receiver always examines the saved record ID first. If that record shows completion, the receiver makes no change to a replacement record.

**Step 7 — Publication**

Both source records must be inactive. The destination `appws.cdoc.sys.WorkspaceID` record must be active. The child index must select `dstws.cdoc.sys.ChildWorkspace.ID` for this attempt. If the public WSID is zero, the receiver sets it to `Moving WSID`. The field `WSError` stays empty.

**Step 8 — Completion**

The receiver compares the new owner fields with the two active destination records and their indexes. It reads both source records by ID. Both must have `sys.IsActive=false`. One update of `wdoc.sys.WorkspaceOwnerChange` sets `Status=Completed` and `sys.IsActive=false`.

## Recovery

```text
[ap.sys.ApplyWorkspaceOwnerChange]
  -> [(Moving workspace)] verify the tuple and write the permanent error to WSError before the switch
  -> [/c.sys.AdvanceWorkspaceOwnerChange/] reconcile each possible destination write
  -> [(Moving workspace)] verify cleanup before setting Status=Failed on wdoc.sys.WorkspaceOwnerChange
```

### Temporary error or lost response

A temporary error causes the [asynchronous actualizer](../../../../pkg/processors/actualizers/async.go) to send the same insert event again. Temporary errors and timeouts do not change `WSError`. A timeout does not end the move. If `Register` wrote the record before the timeout, the projector finds the same `dstws.cdoc.sys.ChildWorkspace.ID` and `appws.cdoc.sys.WorkspaceID.ID`.

After `Switch`, the projector completes the move to `DstWSID`. It does not change the owner back to `SrcWSID`. If the records disagree, it reports `Moving WSID`, `WDocWorkspaceOwnerChangeID`, the operation and the record IDs. The document stays active. After repair, the projector tries again.

### Permanent error before the switch

If a creation command uses the name after the first checks, `Reserve` reports a conflict. The projector must keep the records of the other command.

| Operation | Receiver | Result |
| --- | --- | --- |
| `BeginAbort` | `Moving WSID` | Permanent error message in `WSError` |
| `CancelRegistration` | Destination `AppWorkspace` | No active `appws.cdoc.sys.WorkspaceID` for this attempt |
| `CancelReservation` | `DstWSID` | No active reservation for this attempt |
| `Fail` | `Moving WSID` | `Status=Failed` and `sys.IsActive=false` |

The moving workspace serializes `BeginAbort` with `Switch`. Only one can change the data. If the owner fields agree with the initial values, `BeginAbort` writes the permanent error message to `WSError`. If the projector does not receive a response, it reads the same document again.

The permanent error prevents `Reserve`, `Register` and `Switch` for this attempt. The projector sends both cancellation commands in the sequence in the table. This rule also applies after a lost insert response. Each receiver requires a nonempty `WSError` on the same move document. It examines the indexed record and deactivates only the `appws.cdoc.sys.WorkspaceID` or unpublished child for this attempt.

Each cancellation uses the same queue as the insert. An insert that starts first ends before the cancellation examines the record. A subsequent insert reads the error and stops. An empty key also shows that cleanup is complete for that key. A record that the receiver can identify as part of a different attempt also permits cleanup to end.

If the result is unknown, the document stays active. After a timeout, the projector does the cleanup again. Both receivers must report that cleanup is complete. The moving workspace must also compare the source links and owner fields with the initial data. Only then can `Fail` release the unique value for a new attempt.

### Late callback

The receiver reads the document with the previous `WDocWorkspaceOwnerChangeID`. The status `Completed` or `Failed` prevents the write. A different active ID also prevents the write. This rule applies if the name is free again.

## Sequence of the move

```mermaid
sequenceDiagram
    participant C as *Client
    participant Moving as [(Moving workspace)]
    participant P as [ap.sys.ApplyWorkspaceOwnerChange]
    participant H as [(Parents and ancestors of Moving WSID)]
    participant I as [(AppWorkspace)]
    C->>Moving: InitiateWorkspaceOwnerChange(ToOwnerWSID = DstWSID)
    Moving-->>C: Accepted with WDocWorkspaceOwnerChangeID in NewIDs["1"]
    Moving-->>P: wdoc.sys.WorkspaceOwnerChange inserted
    P->>Moving: Reload wdoc.sys.WorkspaceOwnerChange and descriptor on every delivery
    P->>H: Verify the link at SrcWSID and reserve the name at DstWSID
    P->>I: Insert appws.cdoc.sys.WorkspaceID for DstWSID with Moving WSID
    P->>Moving: Switch the descriptor if OwnerWSID still equals SrcWSID
    Note over Moving,H: New authorizations use DstWSID while SrcWSID may still list Moving WSID
    P->>I: Deactivate appws.cdoc.sys.WorkspaceID for SrcWSID by saved record ID
    P->>H: Release the child at SrcWSID, then publish it at DstWSID
    P->>Moving: Verify links and set Status=Completed on wdoc.sys.WorkspaceOwnerChange
    C->>Moving: SqlQuery by WDocWorkspaceOwnerChangeID
    Moving-->>C: Completed
```

## Access and deactivation

### Access at the switch

After `Switch`, [`Authenticate`](../../../../pkg/iauthnzimpl/impl.go) uses `DstWSID`. A profile with the same WSID as `OwnerWSID` gets `WorkspaceOwner`. Reseller members must have the applicable roles.

| Access | Effect of the switch |
| --- | --- |
| `RoleScopeWorkspacesOwnedBy` for `SrcWSID` | No access from the source parent |
| `RoleScopeWorkspacesOwnedBy` for `DstWSID` | Access from the destination parent |
| `Subject`, global roles, `RoleScopeWorkspace` | No change to explicit grants |
| Workspace API tokens and device policy | No change |
| Invitations, memberships and `JoinedWorkspace` | Same `Moving WSID` |
| Descendants | Same immediate parent for each descendant |

The [role checks](../../../../pkg/sys/authnz/impl_enrichprincipaltoken.go) also apply to tokens from before the switch. An operation that has authorization can finish. Before the next protected action, the system must refresh cached principals or do the authorization check again.

Tokens keep their usual expiry and revocation rules. API tokens bypass the descriptor check. A move back to the source can restore access through a source token before expiry or revocation. The move does not revoke explicit grants.

The [`TestForeignAuthorization`](../../../../pkg/sys/it/impl_childworkspace_test.go) test examines parent access. The [`TestAuthenticate` and `TestIssueAPITokenScopes` tests](../../../../pkg/iauthnzimpl/impl_test.go) examine token scope. The [`handleApplyJoinWorkspace`](../../../../pkg/sys/invite/impl_applyinviteevents.go) function uses `Moving WSID`.

### Deactivation during a move

Before `InitiateDeactivateWorkspace` sets `ToBeDeactivated`, it examines the active move in the same command. At a parent, it also reads the active children in [`CollectionView`](../../../../pkg/sys/collection/collection.go). It uses `WSID` for a published child and `MovingWSID` for a reservation. It ignores ordinary incomplete creation if both values are zero.

If a move is in progress at the workspace, the command rejects deactivation with HTTP 409. It also rejects deactivation if the active document identifies the parent and child record. For the source, it compares the initial owner fields. For the destination, it compares the parent, name, `Moving WSID` and `WDocWorkspaceOwnerChangeID`. If the command cannot read the data, deactivation stops.

If deactivation starts first, `CheckSource` or `Reserve` finds the state change and starts cleanup. After `CheckSource`, the source parent cannot deactivate before `ReleaseChild`. The destination parent cannot deactivate between reservation and completion. A subsequent deactivation of the child uses `DstWSID`.

| [Callback parameters](../../../../pkg/sys/workspace/impl_deactivate.go) | New optional fields |
| --- | --- |
| `OnWorkspaceDeactivatedParams` | `ExpectedWSID`, `ExpectedOwnerID` |
| `OnChildWorkspaceDeactivatedParams` | `ExpectedWSID` |

Each callback compares the WSID, child record ID, descriptor state and local record. For a callback without IDs, the descriptor of the indexed workspace must identify the same deactivation. Without that proof the receiver ignores the callback. Registry login routing stays the same.

## Compatibility

### Creation and initialization

Each insert starts its synchronous index projector. The command validates the move fields before the write. The [creation projectors](../../../../pkg/sys/workspace/impl.go) `invokeCreateWorkspaceIDProjector` and `invokeCreateWorkspaceProjector` ignore only inserts with correct move fields. A descriptor update cannot start `InitializeWorkspace`.

Missing fields on old records have zero or false values. Before the projector sends a creation request again, it reads the child record by ID. For `sys.ChildWorkspace`, `CreateWorkspaceID` compares that ID with the current child index. It rejects a different ID, a released child, a move reservation or a published child.

Ordinary creation and [registry login creation](../../../../pkg/registry/impl_invokecreateworkspaceid.go) keep `ApplyInvokeCreateWorkspaceID`, WSID allocation, templates and initialization. The registry uses `GetPseudoWSID(NullWSID,wsName,profileCluster)`. The command input and [`waitForWorkspace`](../../../../pkg/vit/utils.go) stay the same.

### Name lookup

[`QueryChildWorkspaceByName`](../../../../pkg/sys/workspace/impl_childworkspace.go) reads the record that the index identifies. A reservation or a released record gives HTTP 404. Ordinary creation can give a zero WSID.

| Time | Source name | Destination name |
| --- | --- | --- |
| After reservation | `Moving WSID` | 404 |
| After the switch, before release | `Moving WSID` | 404 |
| After release, before publication | 404 or a new child | 404 |
| After publication | 404 or a new child | `Moving WSID` |

A directory entry gives no access. A new insert can replace the index entry only if the previous child has `Released=true`. Creation and moves use the same lookup for old `appws.cdoc.sys.WorkspaceID` records.

A generic collection can include previous records and reservations. The [lists and detail queries](https://github.com/untillpro/web-portals/blob/main/resellersportal/src/features/locations/api.ts#L292-L419) must select only active children with a nonzero WSID, no release marker and no error.

## Verification matrix

| Test condition | Expected result |
| --- | --- |
| Move across partitions | Same WSID, data, log, children and references |
| Both keys in one `AppWorkspace` | One active `appws.cdoc.sys.WorkspaceID` and child at the destination |
| Pause at each change of visibility | Access changes at `Switch`. Lookup follows the table above |
| Name reuse and previous callbacks | Replacement records stay active |
| Incorrect input, caller or generic write | Rejection without data changes |
| Broken source link | `InconsistentLinks` |
| `WorkspaceIDIdx` without a record ID | One active source record with the correct values |
| Cycle, opposite moves or change of an ancestor | No cycle or second switch |
| Deactivation at each of the three workspaces | At most one conflicting operation succeeds |
| Same or different destination during the move or cleanup | Same document ID or HTTP 409 |
| Current parent after creation, success or failure | `Completed` without a new document |
| Late request after a return move | New move. Previous document available by ID |
| Lost response or restart after each step | Same record IDs. No duplicate writes |
| Name conflict after the first checks | No change to other records |
| Temporary error during the move | `WSError` stays empty. The projector retries the move |
| Interruption during cleanup | `WSError` keeps the error. The projector retries cleanup |
| New attempt before cleanup is complete | No new document |
| Previous callback after a new attempt | No write |
| Previous tokens, grants and invitations | Only access from the parent changes |
| Ordinary child ([`TestBasicUsage_Workspace`](../../../../pkg/sys/it/impl_workspace_test.go)) | Normal initialization |
| Registry login ([`TestAuthnTechnical_LoginCreation`](../../../../pkg/sys/it/authn_test.go)) | Normal profile creation |
| Previous events and a templated child | No WSID allocation, template or initialization for a move |

## Voedger implementation procedure

1. Add the two commands and their access checks
2. Add `wdoc.sys.WorkspaceOwnerChange` with `UNIQUE(WSID)`
3. Add the optional fields to the link records and callbacks
4. Use the same name and `appws.cdoc.sys.WorkspaceID` checks for creation and moves
5. Send each index write error from `workspaceIDIdxProjector` to the caller
6. Add the asynchronous projector for the move
7. Install the index readers, creation filters and lifecycle checks on all writers
8. Use VIT and simulated federation errors for the tests in the verification matrix
9. After the tests, enable the move command
