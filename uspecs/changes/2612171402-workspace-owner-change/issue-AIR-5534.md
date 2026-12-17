# voedger: implement workspace owner change

- URL: https://untill.atlassian.net/jira/browse/AIR-5534
- ID: AIR-5534
- State: in-progress
- Author: Denis Gribanov
- Labels: none
- Assignees: Denis Gribanov
- Linked issues: [AIR-5388](https://untill.atlassian.net/browse/AIR-5388) (parent)

## Feature technical design: Child workspace owner change

[AIR-5388](https://untill.atlassian.net/browse/AIR-5388) · [Air reseller transfer](https://github.com/untillpro/airs-design/blob/main/resellerportal/change-resellers.md#open-questions) · [ASD-STE100 Issue 9](https://www.asd-ste100.org/assets/files/ASD-STE100_ISSUE9.pdf)

**Voedger cannot change the parent of an existing child workspace and keep its workspace identifier (WSID).** An `air.UntillPayments` location has an `air.Reseller` parent. The initial design permitted only a `sys.UserProfile` destination. That restriction prevents an owner change between resellers.

The proposed command `c.sys.InitiateWorkspaceOwnerChange` starts an asynchronous owner change. Its only argument is `ToOwnerWSID`. The child workspace keeps its WSID, name, descriptor ID, kind singleton and initialization state. Its data, log, descendants and references stay the same.

**Access from the parent changes at the switch.** The switch changes all four owner fields in `sys.WorkspaceDescriptor` together.

**The owner change is complete only after the link checks.** The projector deactivates the source links and publishes the destination link before these checks. The client uses `IsDone` and `WSError` on `wdoc.sys.WorkspaceOwnerChange` to distinguish `InProgress`, `Completed` and `Failed`.

## External actors

- `*Client` is the Air backend. It uses the System principal in the target application. It requests one owner change at a time for each location and checks each accepted request by document ID

## Components

### Layers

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
    +-- [(Child workspace)]
    +-- [(Parents and ancestors of Moving WSID)]
    +-- [(AppWorkspace)]

```

### Workspace operations

- `[/c.sys.InitiateWorkspaceOwnerChange/]` checks the request in the child workspace and accepts a valid owner change
- `[ap.sys.ApplyWorkspaceOwnerChange]` reads the document and the current records on each delivery. It resumes the owner change or its cleanup
- `[/c.sys.AdvanceWorkspaceOwnerChange/]` checks and executes one operation in the workspace that owns the affected records
- `[/q.sys.SqlQuery/]` reads the status by document ID in the child workspace

### Workspace records

- `[(Child workspace)]` stores the descriptor and one document for each accepted owner change
- `[(Parents and ancestors of Moving WSID)]` supply the parent chain for the cycle check. Only the source and destination parents change their `sys.ChildWorkspace` records
- `[(AppWorkspace)]` stores the allocation and its index for each parent WSID and workspace name

The [current implementations](file:///c%3A/workspace/go/voedger/uspecs/specs/prod/apps/change-workspace-owner--td.md#evidence-from-the-current-implementations) supply the records, index writers, lookup functions and routing rules. A separate projector reads these records again on each retry. These additional reads let the projector resume without writing a progress record after each step.

## Sequence of the owner change

see the diagram at the end of the doc

```mermaid
sequenceDiagram
    participant C as *Client
    participant Child as [(Child workspace)]
    participant P as [ap.sys.ApplyWorkspaceOwnerChange]
    participant H as [(Parents and ancestors of Moving WSID)]
    participant I as [(AppWorkspace)]
    C->>Child: InitiateWorkspaceOwnerChange(ToOwnerWSID = DstWSID)
    Child-->>C: Accepted with WDocWorkspaceOwnerChangeID in NewIDs["1"]
    Child-->>P: Insert event for wdoc.sys.WorkspaceOwnerChange
    P->>Child: Read the document and the descriptor on each delivery
    P->>H: Examine the link at SrcWSID
    P->>H: Reserve the name at DstWSID
    P->>I: Insert appws.cdoc.sys.WorkspaceID for DstWSID with Moving WSID
    P->>Child: If the four source fields agree, change the owner fields
    Note over Child,H: Access through the parent changes to DstWSID. The directory at SrcWSID can show Moving WSID until release.
    P->>I: Deactivate the source allocation by record ID
    P->>H: Release the child at SrcWSID
    P->>H: Publish the child at DstWSID
    P->>Child: Examine the links
    P->>Child: Set IsDone=true with an empty WSError
    C->>Child: SqlQuery by WDocWorkspaceOwnerChangeID
    Child-->>C: IsDone=true and empty WSError
```

## Terms and records

| Term                               | Meaning                                               |
|------------------------------------|-------------------------------------------------------|
| `Moving WSID`                      | WSID of the child workspace whose owner changes       |
| `SrcWSID`                          | Source parent WSID from `OwnerWSID` before the switch |
| `DstWSID`                          | Destination parent WSID from `ToOwnerWSID`            |
| `WSName`                           | Name from the descriptor of the child workspace       |
| `WDocWorkspaceOwnerChangeID`       | Record ID of `wdoc.sys.WorkspaceOwnerChange`          |
| `dstws.cdoc.sys.ChildWorkspace.ID` | ID of the child record at `DstWSID`                   |
| `appws.cdoc.sys.WorkspaceID.ID`    | Record ID for the destination key `(DstWSID,WSName)`  |

| Record                          | Index                              | Stored at                      |
|---------------------------------|------------------------------------|--------------------------------|
| `sys.WorkspaceDescriptor`       | No change                          | Child workspace                |
| `wdoc.sys.WorkspaceOwnerChange` | `UNIQUE(WSID)`                     | Child workspace                |
| `sys.ChildWorkspace`            | `ChildWorkspaceIdx(1,WSName)`      | Source and destination parents |
| `appws.cdoc.sys.WorkspaceID`    | `WorkspaceIDIdx(OwnerWSID,WSName)` | `sys.AppWorkspace`             |

In this design, `appws.cdoc.sys.WorkspaceID` identifies the `sys.WorkspaceID` CDoc in an `AppWorkspace`. It relates a parent WSID and a workspace name to `Moving WSID`.

### New docs

`wdoc.sys.WorkspaceOwnerChange` is the only new document type. Each accepted owner change gets a separate WDoc. A singleton would overwrite the previous attempt. The pair `(Moving WSID, WDocWorkspaceOwnerChangeID)` identifies the attempt for status queries and retries.

The command sets these values when it accepts the owner change. They do not change.

- `WSID int64 NOT NULL` from the route and `ToOwnerWSID` from the request
- The exact `WSName` and kind of the child workspace from its descriptor
- `SrcWSID` from the descriptor's `OwnerWSID`
- `SrcChildWorkspaceID` from the descriptor's `OwnerID`. It identifies the original `sys.ChildWorkspace` at `SrcWSID`
- `SrcWorkspaceIDRecordID` from the ID of the original `appws.cdoc.sys.WorkspaceID` for `(SrcWSID,WSName)`

After the switch, the descriptor identifies the destination. If the source parent reuses the name, both indexes can point to new records. The saved IDs let the projector verify the original records on a retry.

Only `IsDone bool`, `ErrorCode`, `WSError` and `sys.IsActive` can change. `ErrorCode` identifies the cause of a permanent failure. Only `IsDone` and `WSError` determine the [state of the owner change](file:///c%3A/workspace/go/voedger/uspecs/specs/prod/apps/change-workspace-owner--td.md#procedure-to-read-the-status).

The document stays active while `IsDone=false`. `ApplyUniques` keeps one active document for the WSID. The command uses `uniques.GetRecordIDByUniqueCombination` to find that document.

After the projector verifies the owner change or its cleanup, one internal update sets `IsDone=true` and `sys.IsActive=false` together. This update releases the unique value. The system rejects reactivation of the document. `q.sys.SqlQuery` uses `readRecords` to read the document by ID. The `TestUniquesUpdate` test examines this index change.

### New fields in existing docs

| Record                       | New optional fields                        |
|------------------------------|--------------------------------------------|
| `sys.ChildWorkspace`         | `MovingWSID`, `WDocWorkspaceOwnerChangeID` |
| `appws.cdoc.sys.WorkspaceID` | `WDocWorkspaceOwnerChangeID`               |

The projector uses `MovingWSID` and `WDocWorkspaceOwnerChangeID` to identify the reservation on a retry.

| Field in `dstws.cdoc.sys.ChildWorkspace` | During reservation | After publication |
|------------------------------------------|--------------------|-------------------|
| `WSID`                                   | `0`                | `Moving WSID`     |
| `MovingWSID`                             | `Moving WSID`      | `Moving WSID`     |
| `WDocWorkspaceOwnerChangeID`             | Document ID        | Document ID       |

The `appws.cdoc.sys.WorkspaceID` record uses its `WSID` field. Both destination records keep `WDocWorkspaceOwnerChangeID`. An inactive `sys.ChildWorkspace` no longer reserves its name. This rule applies after ordinary deactivation, an owner change or cancellation of a reservation.

### Access to the commands and the owner change document

At `Moving WSID`, System and `WorkspaceOwner` can start an owner change and read its status. Use the [workspace owner grants](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/sys/sys.vsql) as follows.

- Add `WorkspaceOwnerFuncTag` to `c.sys.InitiateWorkspaceOwnerChange` to grant `EXECUTE`
- Give `WorkspaceOwner` read access with `GRANT SELECT ON TABLE WorkspaceOwnerChange TO WorkspaceOwner`. Omit `WorkspaceOwnerTableTag` because it also grants writes

Only System can call `c.sys.AdvanceWorkspaceOwnerChange`. Its handler checks `iauthnz.IsSystemPrincipal` for the WSID on its route.

`q.sys.SqlQuery` checks table and field permissions on each request. The CRecord collection does not include WDocs.

The [command processor](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/processors/command/provide.go) must validate each event. This rule includes events from generic CUD and API v2 requests. The checks apply to the document, link fields, owner fields and lifecycle state. Creation and deactivation can change a record only in the permitted state. A late callback cannot change an inactive child, a reservation or a replacement record.

## Command and status

```text
*Client
  -> [/c.sys.InitiateWorkspaceOwnerChange/] at Moving WSID with ToOwnerWSID = DstWSID
      -> [(Child workspace)] resolve the active wdoc.sys.WorkspaceOwnerChange before comparing the current owner
      -> out Accepted, Completed or a validation error
  -> [/q.sys.SqlQuery/] at Moving WSID for an accepted transfer
      -> [(Child workspace)] read wdoc.sys.WorkspaceOwnerChange by ID, including after later owner changes

```

### Request

```text
POST /api/untill/airs-bp/140737488555328/c.sys.InitiateWorkspaceOwnerChange
Content-Type: application/json

{"args":{"ToOwnerWSID":140737488555320}}

```

The only argument is `ToOwnerWSID int64`. Its value must be a positive WSID. A pseudo-WSID is not permitted. The route gives the application and `Moving WSID`.

The [route check](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/processors/command/impl.go) can reject a missing or uninitialized workspace. System bypasses the usual activity check. Thus, the handler must examine the lifecycle state.

### Decision for each request

The command processor at `Moving WSID` serializes the requests. The command reads the unique index for the active document before it compares `OwnerWSID` with `ToOwnerWSID`. The descriptor can already contain `DstWSID` while the source links are still active.

| State at `Moving WSID`             | Requested parent                | HTTP result                                         |
|------------------------------------|---------------------------------|-----------------------------------------------------|
| `SrcWSID → DstWSID` is in progress | `DstWSID`                       | 200 `Accepted`, same document ID                    |
| `SrcWSID → DstWSID` is in progress | Other WSID, including `SrcWSID` | 409 `OwnerChangeInProgress`, `DstWSID`, document ID |
| No owner change in progress        | Current parent                  | 200 `Completed` after the link checks               |
| No owner change in progress        | Different parent                | 200 `Accepted` after all checks, new document ID    |

The first two rows apply until publication and verification or failure cleanup are complete. This includes a request for `SrcWSID` before the switch.

If no attempt is active and the requested parent is the current owner, the command checks the lifecycle and all four owner fields. It verifies the published child and active allocation through their indexes. It skips the checks for a free destination name and allocation. It writes no data.

If an owner change created the links, both links must identify the same `(Moving WSID, WDocWorkspaceOwnerChangeID)`. The document must have `IsDone=true` and an empty `WSError`. The command returns that document ID. For ordinary creation, the result has no `WDocWorkspaceOwnerChangeID`.

A missing link record or inconsistent owner fields give HTTP 409 `InconsistentLinks`. If a read is temporarily unavailable, the command returns HTTP 503 `ReadUnavailable`. The client can retry the request.

For a new owner change, the command reads `SrcWSID` from the descriptor. After all checks, it inserts one active document with the [original source values](file:///c%3A/workspace/go/voedger/uspecs/specs/prod/apps/change-workspace-owner--td.md#new-docs), `IsDone=false` and empty `ErrorCode` and `WSError`. The synchronous index identifies the same document for a concurrent retry.

After a failed attempt completes cleanup, the original owner remains current. A request for the same destination can start a new attempt. The descriptor determines the current owner.

### Errors

A rejected command writes no data.

| HTTP | Condition or error code                                                                           |
|------|---------------------------------------------------------------------------------------------------|
| 400  | Invalid input, `ParentNotFound`, `UnsupportedWorkspace` or `HierarchyCycle`                       |
| 401  | Incorrect credentials                                                                             |
| 403  | No permission, missing child workspace or incomplete initialization                               |
| 409  | `OwnerChangeInProgress`, `LifecycleConflict`, `InconsistentLinks`, `NameTaken`, `AllocationTaken` |
| 503  | `ReadUnavailable` (temporary error)                                                               |

#### HTTP 400 responses

Every HTTP 400 response must include `sys.Error` with `HTTPStatus` set to `400` and a `Message` that explains why the request failed. Use the actual field, workspace ID or kind when applicable. The [command processor](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/processors/command/impl.go) supplies the diagnostic for malformed input.

| Condition                                              | Example `sys.Error.Message`                                                    |
|--------------------------------------------------------|--------------------------------------------------------------------------------|
| Malformed request body                                 | `failed to unmarshal request body: unexpected EOF`                             |
| Missing `ToOwnerWSID`                                  | `ToOwnerWSID is required`                                                      |
| Invalid type or value                                  | `ToOwnerWSID must be a positive 64-bit integer`                                |
| Pseudo-WSID                                            | `ToOwnerWSID must identify a workspace directly. A pseudo-WSID is not allowed` |
| `ParentNotFound`                                       | `Parent workspace 140737488555320 does not exist`                              |
| `UnsupportedWorkspace` for the child workspace         | `Only a child workspace can change its parent`                                 |
| `UnsupportedWorkspace` for a parent                    | `A device profile cannot be a parent workspace`                                |
| `UnsupportedWorkspace` for different parent kinds      | `The source and destination parents must have the same workspace kind`         |
| `UnsupportedWorkspace` across applications or clusters | `The child and both parents must belong to the same application and cluster`   |
| `HierarchyCycle` for the child or a descendant         | `A workspace cannot have itself or one of its descendants as its parent`       |
| `HierarchyCycle` for a repeated WSID                   | `The destination parent chain contains a cycle at workspace 140737488555320`   |

For a missing parent, the message identifies the workspace that could not be found.

```json
{"sys.Error":{"HTTPStatus":400,"Message":"Parent workspace 140737488555320 does not exist"}}

```

### Result

The result contains `Status`, `WSName`, `ToOwnerWSID` and an optional `WDocWorkspaceOwnerChangeID`. The [command processor](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/processors/command/provide.go) prepares the result before it assigns record IDs. For a new document, `sendResponse` gives the ID in `NewIDs["1"]`. For an existing document, the ID is in `Result.WDocWorkspaceOwnerChangeID`.

`Result.Status` describes the command response. `Completed` confirms the requested parent. `Accepted` identifies a new or ongoing owner change, including one in cleanup. The client keeps the WSID and the document ID together and reads the state of the owner change from the document.

### Procedure to read the status

```sql
POST /api/untill/airs-bp/140737488555328/q.sys.SqlQuery
Content-Type: application/json

{"args":{"Query":"SELECT ToOwnerWSID, WSName, IsDone, ErrorCode, WSError FROM sys.WorkspaceOwnerChange WHERE ID = 202501"},"elements":[{"fields":["Result"]}]}

```

1. Replace `202501` with `WDocWorkspaceOwnerChangeID`
2. Send `q.sys.SqlQuery` to `Moving WSID` as System or `WorkspaceOwner`
3. Read the JSON in `Result`
4. Compare `ToOwnerWSID` with the destination of the request
5. While `IsDone=false`, repeat the query with backoff until the time limit. Continue during cleanup even if `WSError` already contains an error

| Owner change state | Condition                     | Meaning                                           |
|--------------------|-------------------------------|---------------------------------------------------|
| `InProgress`       | `!IsDone`                     | The owner change or cleanup is in progress        |
| `Completed`        | `IsDone && len(WSError) == 0` | The owner fields and links agree                  |
| `Failed`           | `IsDone && len(WSError) > 0`  | Cleanup is complete. The source remains the owner |

At `Switch`, a caller with `WorkspaceOwner` only through `SrcWSID` loses access. The next status query returns HTTP 403. System or a current `WorkspaceOwner` can continue to read the same document by ID.

After a timeout, the status is unknown. An authorized client can read the same document again after a subsequent owner change. A previous status cannot identify the current parent.

### Lost response

The client reads the document by ID. If the ID is unknown, the client can examine the [WLog](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/sys/sqlquery/impl.go) for the request interval. The `CUDs`[ entries](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/sys/it/impl_sqlquery_test.go) identify the insert for the command and destination. If the client finds one applicable insert, it reads the document by that record ID. If the result is unclear, the request stays open.

Before a retry, the client must check that it still controls the transfer and that the requested destination is still valid. A retry can join the active attempt or confirm the current owner. After `Failed`, a retry can start a new attempt. The client must prevent late retries after a subsequent owner change.

| Parent history                           | New request       | Effect                   |
|------------------------------------------|-------------------|--------------------------|
| `SrcWSID → DstWSID`                      | `DstWSID`         | No change                |
| `SrcWSID → DstWSID → SrcWSID`            | Initial `DstWSID` | `SrcWSID → DstWSID`      |
| `SrcWSID → DstWSID`, then a third parent | Initial `DstWSID` | Third parent → `DstWSID` |

A late request and a new request for the same parent have the same input. Clients must serialize requests for each workspace. Internal retries always use the same `(Moving WSID, WDocWorkspaceOwnerChangeID)`.

## Checks before the owner change

```text
[/c.sys.InitiateWorkspaceOwnerChange/]
  -> [(Child workspace)] read descriptor and derive the source after resolving any live attempt
  -> [(Parents and ancestors of Moving WSID)] check SrcWSID and DstWSID, then follow the parent chain from DstWSID
  -> [(AppWorkspace)] resolve the records for (SrcWSID,WSName) and (DstWSID,WSName)
  -> [(Child workspace)] insert wdoc.sys.WorkspaceOwnerChange after validation

```

### Workspace kind and state

The three workspaces must be in the same application and in the supported cluster. Each descriptor must identify its workspace. Each workspace must have its kind singleton.

| Item                          | Necessary condition                               |
|-------------------------------|---------------------------------------------------|
| Child workspace               | Ordinary child with a valid `OwnerID`             |
| `OwnerApp`                    | Application on the route                          |
| `OwnerQName2`                 | `sys.ChildWorkspace`                              |
| Both parents                  | Same registered kind                              |
| All three descriptors         | Active, `Status=Active` and `InitCompletedAtMs>0` |
| `CreateError` and `InitError` | Empty                                             |

The handler uses `OwnerQName` only if `OwnerQName2` is missing. If both fields have values, the values must agree. It also rejects `ToBeDeactivated` and `Inactive`.

The command cannot change the owner of a root, an application workspace, a user profile or a device profile. It also rejects workspaces owned by a registry login. Both parents can be user profiles or ordinary children of the same application kind. Thus, two `air.Reseller` workspaces can be parents without an Air-specific check in Voedger. Device profiles and `sys.AppWorkspace` cannot be parents.

### Prevention of cycles

The command follows the owner fields from `DstWSID` to the application root or a profile with a registry login. It rejects a broken link, a different application, an unknown root or a repeated WSID. If the path contains `Moving WSID`, the owner change would create a cycle.

At each workspace, the command examines the active owner change before it reads the parent. At `Switch`, the command checks the full path again after the new active document is visible. If two workspaces try to become each other's parent, the second check detects the other active owner change or the new parent link.

An active owner change on this path causes HTTP 409 before acceptance. After acceptance, this conflict starts cleanup before the switch. If the path is uncertain, the projector reads the current data again.

### Child name and `appws.cdoc.sys.WorkspaceID`

The source index `ChildWorkspaceIdx(1,WSName)` must identify the initial `OwnerID`. The child record must be active and have no error. Its name, kind and cluster must agree with the child workspace. Its public `WSID` must equal `Moving WSID`.

| Destination key                  | Permitted state                                             |
|----------------------------------|-------------------------------------------------------------|
| `ChildWorkspaceIdx(1,WSName)`    | No entry or an inactive `sys.ChildWorkspace` record         |
| `WorkspaceIDIdx(DstWSID,WSName)` | No entry or an inactive `appws.cdoc.sys.WorkspaceID` record |

An active child keeps the name, including during creation or a reservation for an owner change. The command examines both keys. These reads do not reserve the name.

### Procedure to find `appws.cdoc.sys.WorkspaceID`

Calculate the route for each parent `P` (`SrcWSID` and `DstWSID`) on each attempt and retry. The two keys can use one `AppWorkspace` or different instances. [Deployment validation](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/cluster/impl_deployapp.go) prevents changes to `NumAppWorkspaces`, so the owner change document needs no physical `AppWorkspace` WSIDs.

1. Get `clusterID` from `Moving WSID`
2. Calculate `pseudo` with `GetPseudoWSID(P,WSName,clusterID)`
3. For federation, use the [pseudo route](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/router/impl_validation.go)
4. For a direct read, use `PseudoWSIDToAppWSID(pseudo, numAppWorkspaces)`
5. Read `WorkspaceIDIdx(P,WSName)` in that `AppWorkspace`
6. If the index has `IDOfCDocWorkspaceID`, read the `appws.cdoc.sys.WorkspaceID`[ record](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/sys/storages/impl_records_storage.go) by that ID

For an index entry without the record ID, the handler reads `CollectionView(PartKey=1,DocQName=sys.WorkspaceID)` in the same workspace. It compares the owner fields, name and indexed WSID. It reads each applicable record again by ID. If the result is ambiguous, the handler rejects the request.

The index for `(SrcWSID,WSName)` must identify one active `appws.cdoc.sys.WorkspaceID` record. The record ID, WSID, owner fields and index must agree. No active `appws.cdoc.sys.WorkspaceID` record can have the key `(DstWSID,WSName)`. If the data are missing or do not agree, the handler rejects the request. At acceptance, the handler saves the source record ID as `SrcWorkspaceIDRecordID`.

## Owner change across partitions

```text
[ap.sys.ApplyWorkspaceOwnerChange]
  -> [(Child workspace)] read the inserted wdoc.sys.WorkspaceOwnerChange and current descriptor
  -> [/c.sys.AdvanceWorkspaceOwnerChange/] reapply the owner change against the actual records
      -> out matching effect, newly applied effect or conflict
  -> [(Child workspace)] verify the result and set IsDone=true on wdoc.sys.WorkspaceOwnerChange

```

The only new asynchronous projector is `ap.sys.ApplyWorkspaceOwnerChange`. Its trigger is `AFTER INSERT ON (WorkspaceOwnerChange)`. The event gives `Moving WSID` from `event.Workspace()` and `WDocWorkspaceOwnerChangeID` from `rec.ID()`.

Each time the projector receives the event, it reads the document by ID. If `IsDone=true`, it stops immediately. Otherwise, it reads the descriptor and links again and uses `WSError` to select the next operation.

| Owner fields and owner change document                     | Projector operation                           |
|------------------------------------------------------------|-----------------------------------------------|
| Source, empty `WSError`                                    | Steps 1 to 8                                  |
| Source, nonempty `WSError`                                 | Cleanup of the destination links              |
| Destination, valid child and document IDs, empty `WSError` | Steps 5 to 8 after the destination checks     |
| Other data or a conflict                                   | Active document and error report with the IDs |

### Conditions for each write

The projector sends `c.sys.AdvanceWorkspaceOwnerChange` as System by federation. It sends each request to the workspace that controls the step, including the child workspace. The typed input contains `Moving WSID`, `WDocWorkspaceOwnerChangeID`, the operation and the expected record IDs for that operation.

The receiver accepts only the operations in this design. In one serialized command, it reads the owner change document by ID at `Moving WSID`. It derives the permitted workspace, key and field values from the document and the application on the route. It compares these values with the request, descriptor and local records before the write.

- The document must have `IsDone=false` and `sys.IsActive=true`
- The unique index at `Moving WSID` must give the same document ID
- Before a destination insert, all four owner fields must match the source values in step 4 and `WSError` must be empty
- Before source link removal, publication or completion, `WSError` must be empty and the new owner fields and both destination records must agree with this owner change

The receiver rejects a previous attempt or a record conflict with HTTP 409. The same command must make the write. A subsequent generic CUD is not permitted. Each write makes one local [command event](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/processors/command/provide.go). The write becomes permanent when the PLog stores the event.

Before the next step, the projector must verify the record and its synchronous index against current data. If a read fails or the index does not yet show the write, the projector tries again. It cannot infer completion from an HTTP 409 response.

### Steps and proof of completion

| Step                  | Receiver                              | Proof after a retry                                |
|-----------------------|---------------------------------------|----------------------------------------------------|
| 1. `CheckSource`      | `SrcWSID`                             | Source links agree                                 |
| 2. `Reserve`          | `DstWSID`                             | Same reservation and owner change document ID      |
| 3. `Register`         | `AppWorkspace` for `(DstWSID,WSName)` | Same `appws.cdoc.sys.WorkspaceID` record and index |
| 4. `Switch`           | `Moving WSID`                         | New owner fields and correct child ID              |
| 5. `RetireAllocation` | `AppWorkspace` for `(SrcWSID,WSName)` | Source `appws.cdoc.sys.WorkspaceID` inactive       |
| 6. `ReleaseChild`     | `SrcWSID`                             | Child at `SrcChildWorkspaceID` inactive            |
| 7. `Publish`          | `DstWSID`                             | Public WSID equals `Moving WSID`                   |
| 8. `Complete`         | `Moving WSID`                         | `IsDone=true` and empty `WSError`                  |

**Step 1 — Source**

At `SrcWSID`, the command queue serializes `CheckSource` with deactivation. The command verifies that the source parent is active and that `ChildWorkspaceIdx(1,WSName)` identifies `SrcChildWorkspaceID`. It verifies the active source allocation by `SrcWorkspaceIDRecordID` against the [source index and owner fields](file:///c%3A/workspace/go/voedger/uspecs/specs/prod/apps/change-workspace-owner--td.md#procedure-to-find-appwscdocsysworkspaceid).

**Step 2 — Reservation**

The receiver checks the destination state and the indexed child again. It reuses an active reservation for the same owner change. Any other active child causes a conflict. If the key is absent or the indexed child is inactive, the receiver inserts a new `sys.ChildWorkspace` with the initial metadata and `WDocWorkspaceOwnerChangeID`. It sets `MovingWSID` to `Moving WSID`, `WSID` to zero and `WSError` to an empty string. The index gives `dstws.cdoc.sys.ChildWorkspace.ID`.

**Step 3 — Registration**

The receiver verifies the reservation by `dstws.cdoc.sys.ChildWorkspace.ID`. It reads `WorkspaceIDIdx(DstWSID,WSName)`. For a free key, it inserts `appws.cdoc.sys.WorkspaceID` with the initial metadata, `WSID=Moving WSID` and the same `WDocWorkspaceOwnerChangeID`. The record uses the four destination owner fields in step 4. The index gives `Moving WSID` and `appws.cdoc.sys.WorkspaceID.ID`.

For both `Reserve` and `Register`, the projector gets a new record ID from `NewIDs["1"]`. On a retry, the receiver returns `Result.RecordID` only if the existing record is active and agrees with the index and the owner change document. The two destination indexes and the saved source IDs are sufficient for recovery.

**Step 4 — Switch**

The receiver examines the lifecycle, parent path, source links and destination records again. It checks all four descriptor fields against the source values below. If `OwnerQName2` is missing, it [checks ](file:///c%3A/workspace/go/voedger/uspecs/specs/prod/apps/change-workspace-owner--td.md#workspace-kind-and-state)`OwnerQName`. If all checks pass and `WSError` is empty, one event sets all four fields.

| Descriptor field | Before `Switch`          | After `Switch`                     |
|------------------|--------------------------|------------------------------------|
| `OwnerApp`       | Application on the route | Application on the route           |
| `OwnerWSID`      | `SrcWSID`                | `DstWSID`                          |
| `OwnerQName2`    | `sys.ChildWorkspace`     | `sys.ChildWorkspace`               |
| `OwnerID`        | `SrcChildWorkspaceID`    | `dstws.cdoc.sys.ChildWorkspace.ID` |

Only these four descriptor fields change. On a retry, the destination values and the matching destination records for this attempt prove that `Switch` succeeded.

**Step 5 — Deactivation of the source **`appws.cdoc.sys.WorkspaceID`

The receiver reads the source `appws.cdoc.sys.WorkspaceID` by `SrcWorkspaceIDRecordID`. It compares the owner fields, `WSName`, `Moving WSID` and the index. It sets `sys.IsActive=false`. The inactive record keeps its name and owner fields.

**Step 6 — Source child**

The receiver must first find the inactive source `appws.cdoc.sys.WorkspaceID` record. It reads the child at `SrcWSID` by `SrcChildWorkspaceID` and checks the index, name, kind and WSID. It sets `sys.IsActive=false` on that child. Then the source parent can use the name again.

For steps 5 and 6, the receiver always examines the saved record ID first. If the original record is already inactive, the step is complete. A new record with the same name stays unchanged, even if the index now identifies it.

**Step 7 — Publication**

Both source records must be inactive. The destination allocation at `appws.cdoc.sys.WorkspaceID.ID` must be active. The child index must select `dstws.cdoc.sys.ChildWorkspace.ID` for this attempt. If the public WSID is zero, the receiver sets it to `Moving WSID`. The field `WSError` stays empty. An active child with the same identifiers, `WSID=Moving WSID` and an empty `WSError` proves that publication succeeded.

**Step 8 — Completion**

The receiver compares the new owner fields with the two active destination records and their indexes. It reads both source records by ID. Both must have `sys.IsActive=false`. With `WSError` empty, one update of `wdoc.sys.WorkspaceOwnerChange` sets `IsDone=true` and `sys.IsActive=false`.

## Recovery

```text
[ap.sys.ApplyWorkspaceOwnerChange]
  -> [(Child workspace)] verify the tuple and write the permanent error to WSError before the switch
  -> [/c.sys.AdvanceWorkspaceOwnerChange/] reconcile each possible destination write
  -> [(Child workspace)] verify cleanup before setting IsDone=true on wdoc.sys.WorkspaceOwnerChange

```

### Temporary error or lost response

The projector returns temporary errors to the [asynchronous actualizer](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/processors/actualizers/async.go). The actualizer sends the same insert event again. Temporary errors and timeouts leave `IsDone`, `ErrorCode` and `WSError` unchanged. If `Register` wrote the record before the timeout, the projector finds the same `dstws.cdoc.sys.ChildWorkspace.ID` and `appws.cdoc.sys.WorkspaceID.ID`.

After `Switch`, the projector completes the owner change with `DstWSID` as the new parent. It does not change the owner back to `SrcWSID`. If the records disagree, it reports `Moving WSID`, `WDocWorkspaceOwnerChangeID`, the operation and the record IDs. The document stays active. After repair, the projector tries again.

### Permanent error before the switch

If a creation command uses the name after the first checks, `Reserve` reports a conflict. The projector must preserve the child and allocation of the other command.

| Operation            | Receiver                   | Result                                                  |
|----------------------|----------------------------|---------------------------------------------------------|
| `BeginAbort`         | `Moving WSID`              | `IsDone=false`, `ErrorCode` and a nonempty `WSError`    |
| `CancelRegistration` | Destination `AppWorkspace` | No active `appws.cdoc.sys.WorkspaceID` for this attempt |
| `CancelReservation`  | `DstWSID`                  | No active reservation for this attempt                  |
| `Fail`               | `Moving WSID`              | `IsDone=true` and `sys.IsActive=false`                  |

The child workspace serializes `BeginAbort` with `Switch`. Only one can change the data. If all four owner fields still match the source, `BeginAbort` writes `ErrorCode` and a nonempty message in `WSError` together. The document stays active with `IsDone=false` throughout cleanup. If the projector does not receive a response, it reads the same document again by `WDocWorkspaceOwnerChangeID`.

After the PLog stores the error, `Reserve`, `Register` and `Switch` reject further work for this attempt. The projector sends `CancelRegistration` to the `AppWorkspace` for `(DstWSID,WSName)`, then `CancelReservation` to `DstWSID`. This rule also applies after a lost insert response. Each receiver requires a nonempty `WSError` on the same owner change document. It examines the indexed record and deactivates only the active allocation or unpublished child for this attempt.

Each cancellation uses the same queue as the insert. An insert that starts first ends before the cancellation examines the record. A subsequent insert reads the error and stops. An empty key also shows that cleanup is complete for that key. A record that the receiver can identify as part of a different attempt also permits cleanup to end.

If the result is unknown, the document stays active. After a timeout, the projector does the cleanup again. Both receivers must report that cleanup is complete. The child workspace must also compare the source links and owner fields with the initial data. Only then can `Fail` set `IsDone=true` and `sys.IsActive=false` together. It preserves `ErrorCode` and `WSError` and releases the unique value for a new attempt.

### Late callback

The receiver reads the document with the previous `WDocWorkspaceOwnerChangeID`. `IsDone=true` prevents the write. A different active ID also prevents the write. This rule applies if the name is free again.

## Access and deactivation

### Access at the switch

After `Switch`, `Authenticate` uses `DstWSID`. A profile with the same WSID as `OwnerWSID` gets `WorkspaceOwner`. Reseller members must have the applicable roles.

| Access                                         | Effect of the switch                      |
|------------------------------------------------|-------------------------------------------|
| `RoleScopeWorkspacesOwnedBy` for `SrcWSID`     | No access from the source parent          |
| `RoleScopeWorkspacesOwnedBy` for `DstWSID`     | Access from the destination parent        |
| `Subject`, global roles, `RoleScopeWorkspace`  | No change to explicit grants              |
| Workspace API tokens and device policy         | No change                                 |
| Invitations, memberships and `JoinedWorkspace` | Same `Moving WSID`                        |
| Descendants                                    | Same immediate parent for each descendant |

The [role checks](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/sys/authnz/impl_enrichprincipaltoken.go) also apply to tokens from before the switch. A claim for workspaces owned by `SrcWSID` stops matching `Moving WSID`. A claim for workspaces owned by `DstWSID` starts matching it. An operation that has authorization can finish. Before the next protected action, the system must refresh cached principals or do the authorization check again.

Tokens keep their usual expiry and revocation rules. API tokens bypass the descriptor check. If the source becomes the owner again, a valid source token can restore access before expiry or revocation. Explicit grants require separate revocation. Pending invitations, accepted memberships and `JoinedWorkspace` links still refer to `Moving WSID`.

The `TestForeignAuthorization` test examines parent access. The `TestAuthenticate`[ and ](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/iauthnzimpl/impl_test.go)`TestIssueAPITokenScopes`[ tests](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/iauthnzimpl/impl_test.go) examine token scope. The `handleApplyJoinWorkspace` function uses `Moving WSID`.

### Deactivation during an owner change

Before `InitiateDeactivateWorkspace` sets `ToBeDeactivated`, it examines the active owner change in the same command. At a parent, it also reads the active children in `CollectionView`. It uses `WSID` for a published child and `MovingWSID` for a reservation. It ignores ordinary incomplete creation if both values are zero.

If an owner change is in progress at the workspace, the command rejects deactivation with HTTP 409. It also rejects deactivation if the active document identifies the parent and child record. For the source, it compares the parent WSID and child record ID with `SrcWSID` and `SrcChildWorkspaceID`. For the destination, it compares the parent, name, `Moving WSID` and `WDocWorkspaceOwnerChangeID`. If the command cannot read the data, deactivation stops.

If deactivation starts first, `CheckSource` or `Reserve` finds the state change and starts cleanup. After `CheckSource`, the source parent cannot deactivate before `ReleaseChild`. After release, it can deactivate independently. The destination parent cannot deactivate between reservation and completion. A subsequent deactivation of the child uses `DstWSID` and its allocation.

| [Callback parameters](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/sys/workspace/impl_deactivate.go) | New optional fields               |
|----------------------------------------------------------------------------------------------------------------------------------|-----------------------------------|
| `OnWorkspaceDeactivatedParams`                                                                                                   | `ExpectedWSID`, `ExpectedOwnerID` |
| `OnChildWorkspaceDeactivatedParams`                                                                                              | `ExpectedWSID`                    |

The current allocation callback supplies only the parent WSID and name. Each receiver must verify the WSID of the workspace under deactivation, the child record ID (`OwnerID`), the descriptor state and the local record. For a callback without IDs, the descriptor of the indexed workspace must identify the same deactivation. Without that proof the receiver ignores the callback. Registry login routing stays the same.

## Compatibility

### Creation and initialization

Each insert starts its synchronous index projector. The command validates the owner change fields before the write. The [creation projectors](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/sys/workspace/impl.go) `invokeCreateWorkspaceIDProjector` and `invokeCreateWorkspaceProjector` ignore only inserts with valid owner change fields. A descriptor update cannot start `InitializeWorkspace`.

Currently, `workspaceIDIdxProjector` skips the record if it cannot build the index key or value. It must return these errors. After recovery, `ap.sys.ApplyWorkspaceOwnerChange` must verify that the index identifies the correct record before it continues.

Missing owner change identifiers on old records have the value zero. Before the projector sends a creation request again, it reads the child record by ID. For `sys.ChildWorkspace` owners only, `CreateWorkspaceID` compares that ID with the current child index. It rejects a different ID, an inactive child, a reservation for an owner change or a published child. This prevents a delayed creation request from allocating another WSID after release and before name reuse.

Ordinary creation and [registry login creation](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/registry/impl_invokecreateworkspaceid.go) keep `ApplyInvokeCreateWorkspaceID`, WSID allocation, templates and initialization. The registry uses `GetPseudoWSID(NullWSID,wsName,profileCluster)`. The command input and `waitForWorkspace` stay the same.

### Name lookup

`QueryChildWorkspaceByName` returns HTTP 404 if the key is absent, the indexed child is inactive or the child is an unpublished reservation for an owner change. During ordinary creation, an active child can still have a zero WSID.

| Time                              | Source name        | Destination name |
|-----------------------------------|--------------------|------------------|
| After reservation                 | `Moving WSID`      | 404              |
| After the switch, before release  | `Moving WSID`      | 404              |
| After release, before publication | 404 or a new child | 404              |
| After publication                 | 404 or a new child | `Moving WSID`    |

`InitChildWorkspace` reads the child identified by `ChildWorkspaceIdx(1,WSName)`. An active child gives HTTP 409. If the key is absent or the child is inactive, the command can insert a new child. The synchronous `childWorkspaceIdxProjector` writes the new `ChildWorkspaceID` at that key. The previous record stays readable by ID. The system rejects reactivation of a child that the index no longer identifies.

Creation and owner changes use the same lookup for old `appws.cdoc.sys.WorkspaceID` records. An inactive allocation from before the upgrade permits name reuse. An active allocation still blocks reuse. A directory entry gives no access.

A generic collection can include previous records and reservations. The [lists and detail queries](https://github.com/untillpro/web-portals/blob/main/resellersportal/src/features/locations/api.ts#L292-L419) must select only active children with a nonzero WSID and no error.

## Evidence from the current implementations

### Air Payments locations

In the [Reseller Portal](https://github.com/untillpro/web-portals/blob/main/resellersportal/src/features/locations/api.ts#L467-L531), `paymentsLocationCreate` sends `c.sys.InitChildWorkspace` to the reseller WSID (`companyId`). It supplies `WSKind=air.UntillPayments`, a generated `WSName` and initialization data that include `AirLocationWSID`. The portal uses `NewIDs["1"]` to find the `ChildWorkspace` record in the reseller workspace.

The [Air schema](https://github.com/untillpro/airs-bp3/blob/89e66aceab40d47f5daa85253b98badac8d20c92/packages/air/reseller.vsql#L4-L6) defines `air.Reseller` as the descriptor of `ResellerWS`. `TestBasicUsage_UPLocationCreation` creates the reseller, calls `InitChildWorkspace(wsp, reseller)` and waits for the child in that reseller. The [Air proposal](https://github.com/untillpro/airs-design/blob/main/resellerportal/change-resellers.md#open-questions) uses the separate `air.ResellersWS` to coordinate the transfer.

Changing the reseller on the account alone leaves these operations linked to the previous parent.

- `locationUPProfileFiller.applySplitCfg` uses `WorkspaceDescriptor.OwnerWSID` to read the reseller's `UPProfile.BalanceAccountID` and build the split rules
- On `CompleteUPProfileCreation`, `linkBackOffice` sends `LocationBoarded` to that reseller
- When the profile is ready, `storePaymentsBeneficiary` stores the reseller WSID in `PaymentsBeneficiary.ResellerID`

### Child creation and lookup

`execCmdInitChildWorkspace` rejects any entry in `ChildWorkspaceIdx(1,WSName)`. It checks the kind with `WorkspaceByDescriptor` and inserts `ChildWorkspace` in the caller's workspace. On insert, `childWorkspaceIdxProjector` stores the record ID in the index. The query handler `qcwbnQryExec` reads that ID without checking whether the record is active.

`TestBasicUsage_ChildWorkspaces` covers missing and duplicate names. `TestCreateChildOfChildWorkspace` covers nested creation.

### Allocation and initialization

The [creation handlers](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/sys/workspace/impl.go) use this sequence.

1. `invokeCreateWorkspaceIDProjector` routes the request by parent WSID and name
2. `execCmdCreateWorkspaceID` checks `WorkspaceIDIdx(OwnerWSID,WSName)`. An inactive allocation permits reuse. The command calls `GetNextWSID` and inserts `WorkspaceID`
3. `workspaceIDIdxProjector` stores the WSID and record ID in the index
4. `invokeCreateWorkspaceProjector` calls `CreateWorkspace`. The handler inserts the descriptor and the kind singleton
5. `initializeWorkspaceProjector` runs `buildWorkspace`, the post-initialization procedures and `updateOwner`

The creation projectors accept HTTP 409 and discard the response body. `TestWorkspaceCreationErrors` checks what happens when retries run out and how the system reports the error. An owner change requires proof that each existing record belongs to the same attempt.

### Current access checks and deactivation callbacks

`Authenticate` checks the profile and scoped roles against the current owner. `cmdInitiateDeactivateWorkspaceExec` sets `ToBeDeactivated`. Then `projectorApplyDeactivateWorkspace` reads the descriptor and updates the joined workspaces. It routes `OnWorkspaceDeactivated` by parent WSID and name, and `OnChildWorkspaceDeactivated` by `OwnerID`. Finally, it sets `Inactive`.

Changing only the descriptor would leave the source records active. A later deactivation could affect the wrong child. `TestDeactivateJoinedWorkspace` covers deactivation of a joined workspace.

### Why the owner change has a separate command

The [Jira comment](https://untill.atlassian.net/browse/AIR-5388?focusedCommentId=34528) and the earlier design proposed changes to three creation commands and a check for completion by name. The [system declarations](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/sys/sys.vsql) and [registered handlers](https://file+.vscode-resource.vscode-cdn.net/c:/workspace/go/voedger/pkg/sys/workspace/provide.go) support creation and deactivation. Extending creation would require different rules for inserts, conflicts and callbacks.

Generic CUD cannot coordinate the writes across workspaces or identify a retry. It also rejects a client update that combines `sys.IsActive` and business fields. `TestIsActiveValidation` checks this restriction. The separate command and projector keep WSID allocation, templates and initialization on the creation path.

## Verification matrix

| Test condition                                                                                                                                                       | Expected result                                                                                                                                                        |
|----------------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Change the owner of a nested Payments location across partitions                                                                                                     | Same WSID, data, log, descendants, invitations and references                                                                                                          |
| Repeat with both keys in one `AppWorkspace` and with separate instances                                                                                              | One active destination child and allocation. Both indexes and all four owner fields agree                                                                              |
| As `WorkspaceOwner` at `Moving WSID`, start an owner change and query its ID before `Switch`                                                                         | HTTP 200 `Accepted`. The query returns the requested `ToOwnerWSID` and `IsDone=false`                                                                                  |
| Read the same ID after `Switch` with `WorkspaceOwner` only through each parent in turn                                                                               | HTTP 403 via `SrcWSID`. The query succeeds via `DstWSID`                                                                                                               |
| As `WorkspaceOwner`, call `c.sys.AdvanceWorkspaceOwnerChange` or write the WDoc directly                                                                             | HTTP 403. No data changes                                                                                                                                              |
| Pause before and at `Switch`, after release and after publication                                                                                                    | Access changes at `Switch`. Lookup follows the [name lookup table](file:///c%3A/workspace/go/voedger/uspecs/specs/prod/apps/change-workspace-owner--td.md#name-lookup) |
| Reuse the name at `SrcWSID` immediately and restart the projector                                                                                                    | `Completed`. The original records stay inactive and their replacements stay active                                                                                     |
| Look up a child after ordinary deactivation or cancellation of a reservation                                                                                         | HTTP 404                                                                                                                                                               |
| Reuse the name after ordinary deactivation or reservation cancellation                                                                                               | The index selects the new child. Lookup returns it after initialization. The old record stays inactive                                                                 |
| Create a child while an active child or reservation holds the name                                                                                                   | HTTP 409. The index stays unchanged                                                                                                                                    |
| Replay cleanup, creation and deactivation callbacks after name reuse                                                                                                 | The new child and allocation stay active. The original records stay inactive                                                                                           |
| Exercise each [HTTP 400 case](file:///c%3A/workspace/go/voedger/uspecs/specs/prod/apps/change-workspace-owner--td.md#http-400-responses), including a missing parent | HTTP 400. `sys.Error.HTTPStatus` is `400`. `sys.Error.Message` explains the failure. No data changes                                                                   |
| Unauthorized command or direct write to protected fields through generic CUD or API v2                                                                               | Rejection without data changes                                                                                                                                         |
| Broken source link, inconsistent ownership or dangling allocation index                                                                                              | HTTP 409 `InconsistentLinks`. No data changes                                                                                                                          |
| `WorkspaceIDIdx` without a record ID                                                                                                                                 | The source check succeeds only for one matching active allocation                                                                                                      |
| Request the child itself or a descendant as the new parent                                                                                                           | HTTP 400 `HierarchyCycle`. The owner and links stay unchanged                                                                                                          |
| Race reciprocal owner changes or an owner change for an ancestor                                                                                                     | No cycle or second switch. The descriptor and both indexes agree after completion                                                                                      |
| Race deactivation at `Moving WSID`, `SrcWSID` or `DstWSID` with an owner change                                                                                      | At most one conflicting operation succeeds                                                                                                                             |
| Deactivate the child after a successful owner change                                                                                                                 | The callbacks deactivate the child link at `DstWSID` and its allocation                                                                                                |
| Race requests for two different destinations                                                                                                                         | One accepted request, one HTTP 409, one document and one projector trigger                                                                                             |
| Repeat `DstWSID` while active before `Switch`, after `Switch` or during cleanup                                                                                      | HTTP 200 `Accepted` with the original document ID. No second projector trigger                                                                                         |
| Request `SrcWSID` or a third parent while active, including after `Switch` and in cleanup                                                                            | HTTP 409 `OwnerChangeInProgress` with `DstWSID` and the active document ID                                                                                             |
| Request the current parent after creation, success or failure                                                                                                        | `Completed` without a write. An ID is present only if an owner change created the links                                                                                |
| Request `DstWSID` again after the owner changes to a third parent or back to `SrcWSID`                                                                               | A new attempt starts. The old ID still gives the original status                                                                                                       |
| Lose the acceptance response or a step response. Restart the projector after each write                                                                              | The same document, child and allocation IDs. No duplicate writes                                                                                                       |
| Replay the original insert after `Completed` or `Failed`                                                                                                             | No further writes                                                                                                                                                      |
| Claim the name after the first checks or cause a conflict after reservation                                                                                          | Cleanup preserves the other child and allocation                                                                                                                       |
| Temporary error during the owner change                                                                                                                              | `InProgress`, empty `WSError`. The projector retries                                                                                                                   |
| Interruption during cleanup                                                                                                                                          | `InProgress`, nonempty `WSError`. Cleanup resumes on retry                                                                                                             |
| Complete an owner change after publication and link verification                                                                                                     | `IsDone=true`, empty `WSError` and `sys.IsActive=false`. The unique value is free                                                                                      |
| Complete cleanup after a permanent failure                                                                                                                           | `IsDone=true`, original `ErrorCode` and `WSError`, `sys.IsActive=false`. A retry can start                                                                             |
| New attempt before cleanup is complete                                                                                                                               | No new document                                                                                                                                                        |
| Send a late reservation, publication or callback after a new attempt starts                                                                                          | No write for the previous attempt                                                                                                                                      |
| Use tokens issued before `Switch` with parent scopes for `SrcWSID` and `DstWSID`                                                                                     | Only the destination scope matches after the switch                                                                                                                    |
| Use a direct owner profile, user and API tokens scoped to `Moving WSID`, and membership                                                                              | Only access from the parent changes. Independent access still works                                                                                                    |
| Accept an invitation issued before `Switch`                                                                                                                          | The membership refers to the same `Moving WSID`                                                                                                                        |
| Ordinary child (`TestBasicUsage_Workspace`)                                                                                                                          | Normal initialization                                                                                                                                                  |
| Registry login (`TestAuthnTechnical_LoginCreation`)                                                                                                                  | Normal profile creation                                                                                                                                                |
| Replay old inserts without owner change fields and change the owner of a templated child                                                                             | Ordinary creation still runs. No new WSID, template, post-init or descriptor insert for the owner change                                                               |

## Voedger implementation procedure

1. Add the two commands and their access checks
2. Add `wdoc.sys.WorkspaceOwnerChange` with `UNIQUE(WSID)`
3. Add the optional fields to the link records and callbacks
4. Use the same name and `appws.cdoc.sys.WorkspaceID` checks for creation and owner changes
5. Send each index write error from `workspaceIDIdxProjector` to the caller
6. Add the asynchronous projector for the owner change
7. Install the index readers, creation filters and lifecycle checks on all writers
8. Use VIT and simulated federation errors for the tests in the verification matrix
9. After the tests, enable the owner change command
