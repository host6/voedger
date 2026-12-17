# Feature technical design: Owner change for a child workspace

[AIR-5388](https://untill.atlassian.net/browse/AIR-5388) · [Air reseller transfer](https://github.com/untillpro/airs-design/blob/main/resellerportal/change-resellers.md#open-questions) · [ASD-STE100 Issue 9](https://www.asd-ste100.org/assets/files/ASD-STE100_ISSUE9.pdf)

An owner change gives a child workspace a different parent. The child keeps its workspace identifier (WSID).

Air must change the parent of an `air.UntillPayments` location from one `air.Reseller` workspace to a different `air.Reseller` workspace. The available Voedger commands cannot do this operation. The initial design specified `sys.UserProfile` as the only permitted kind for the new parent.

The new command `c.sys.InitiateWorkspaceOwnerChange` starts an asynchronous owner change. Its only argument is `ToOwnerWSID`, the WSID of the new parent.

The child keeps its name, descriptor ID, kind singleton, initialization data and initialization state. The data, log, descendants and references of the child stay the same.

**Access through the parent changes at the switch.** At this step, Voedger changes the four owner fields in `sys.WorkspaceDescriptor` together.

**The switch does not complete the owner change.** The projector must deactivate the source links, publish the destination link and examine the result.

The client reads `IsDone` and `WSError` in `wdoc.sys.WorkspaceOwnerChange`. These fields give the state of the owner change (`InProgress`, `Completed` or `Failed`).

## External actors

- `*Client` is the Air backend. It uses the System principal in the application on the route. For each location, it starts only one owner change at a time. It uses the document ID to get the status of each attempt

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

- `[/c.sys.InitiateWorkspaceOwnerChange/]` examines the request in the child workspace. If the request is correct, the command accepts it
- `[ap.sys.ApplyWorkspaceOwnerChange]` reads the document and the records each time it receives the event. It continues the owner change or the cleanup
- `[/c.sys.AdvanceWorkspaceOwnerChange/]` examines the records and does one operation in the workspace that contains them
- `[/q.sys.SqlQuery/]` uses the document ID to read the status in the child workspace

### Workspace records

- `[(Child workspace)]` contains the descriptor and one document for each accepted owner change
- `[(Parents and ancestors of Moving WSID)]` supply the parent chain for the cycle check. Only the source parent and the destination parent change their `sys.ChildWorkspace` records
- `[(AppWorkspace)]` contains the allocation and its index for each pair of parent WSID and workspace name

The projector uses the [Voedger functions](#voedger-and-air-before-the-new-command) that find records, write indexes and route requests. On each retry, the projector reads the records again. Thus, it can continue without a progress record for each step.

## Sequence of the owner change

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

The **source parent** is the parent before the switch. The **destination parent** is the parent that the client specifies in the request.

The **child record** is the entry for the child in the directory of its parent. The **allocation** gives the WSID for the combination of parent WSID and child name. These two records are the **links** for that parent.

| Term                               | Meaning                                                      |
|------------------------------------|--------------------------------------------------------------|
| `Moving WSID`                      | WSID of the child workspace                                  |
| `SrcWSID`                          | WSID of the source parent from `OwnerWSID` before the switch |
| `DstWSID`                          | WSID of the destination parent from `ToOwnerWSID`            |
| `WSName`                           | Name from the descriptor of the child workspace              |
| `WDocWorkspaceOwnerChangeID`       | Record ID of `wdoc.sys.WorkspaceOwnerChange`                 |
| `dstws.cdoc.sys.ChildWorkspace.ID` | ID of the child record at `DstWSID`                          |
| `appws.cdoc.sys.WorkspaceID.ID`    | Record ID for the destination key `(DstWSID,WSName)`         |

| Record                          | Index                              | Location                                           |
|---------------------------------|------------------------------------|----------------------------------------------------|
| `sys.WorkspaceDescriptor`       | No change                          | Child workspace                                    |
| `wdoc.sys.WorkspaceOwnerChange` | `UNIQUE(WSID)`                     | Child workspace                                    |
| `sys.ChildWorkspace`            | `ChildWorkspaceIdx(1,WSName)`      | Source and destination parents                     |
| `appws.cdoc.sys.WorkspaceID`    | `WorkspaceIDIdx(OwnerWSID,WSName)` | [`sys.AppWorkspace`](../../../../pkg/sys/sys.vsql) |

In this design, `appws.cdoc.sys.WorkspaceID` identifies the `sys.WorkspaceID` CDoc in an `AppWorkspace`. This record gives `Moving WSID` for a parent WSID and a workspace name.

### New document

`wdoc.sys.WorkspaceOwnerChange` is the only new document type. The command creates one WDoc for each accepted owner change. A singleton can keep the data for only one attempt.

The pair `(Moving WSID, WDocWorkspaceOwnerChangeID)` identifies an attempt. Status queries and retries use this pair.

When the command accepts an owner change, it sets the fields in the table. These values stay the same for the full life of the document.

| Field                       | Source of the value                                                                 |
|-----------------------------|-------------------------------------------------------------------------------------|
| `WSID int64 NOT NULL`       | `Moving WSID` from the route                                                        |
| `ToOwnerWSID`               | `DstWSID` from the request                                                          |
| `WSName` and workspace kind | Name and kind from the child descriptor                                             |
| `SrcWSID`                   | `OwnerWSID` in the child descriptor                                                 |
| `SrcChildWorkspaceID`       | `OwnerID` in the child descriptor. This ID identifies the child record at `SrcWSID` |
| `SrcWorkspaceIDRecordID`    | ID of the source allocation for `(SrcWSID,WSName)`                                  |

After the switch, the descriptor identifies the destination parent. If the source parent uses the name again, the two source indexes can identify new records. On a retry, the projector uses the IDs in the document to find the initial records.

Only `IsDone bool`, `ErrorCode`, `WSError` and `sys.IsActive` can change. `ErrorCode` identifies the cause of a permanent error. Only `IsDone` and `WSError` give the [state of the owner change](#procedure-to-read-the-status).

The document stays active while `IsDone=false`. [`ApplyUniques`](../../../../pkg/sys/uniques/impl.go) keeps one active document for the WSID. The command uses [`uniques.GetRecordIDByUniqueCombination`](../../../../pkg/sys/uniques/utils.go) to find that document.

After the projector examines the result of the owner change or cleanup, one internal update sets `IsDone=true` and `sys.IsActive=false` together. This update releases the unique value. Voedger rejects requests to activate the document again.

The query `q.sys.SqlQuery` uses [`readRecords`](../../../../pkg/sys/sqlquery/impl_records.go) to read the document by ID after deactivation. [`TestUniquesUpdate`](../../../../pkg/sys/it/impl_uniques_test.go) examines the change to the index.

### New fields in the child record and allocation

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

The allocation uses its `WSID` field to identify the child workspace. The two destination records keep `WDocWorkspaceOwnerChangeID` after publication.

Only an active child record reserves a name. The name becomes free after deactivation of the child, release of the source link or cancellation of the reservation.

### Access to the commands and the owner change document

At `Moving WSID`, System and `WorkspaceOwner` can start an owner change and read its status. The [access grants](../../../../pkg/sys/sys.vsql) for `WorkspaceOwner` are as follows.

- The tag `WorkspaceOwnerFuncTag` on `c.sys.InitiateWorkspaceOwnerChange` gives `EXECUTE` access
- The statement `GRANT SELECT ON TABLE WorkspaceOwnerChange TO WorkspaceOwner` gives read access. The table must not have `WorkspaceOwnerTableTag` because this tag also gives write access

Only System can call `c.sys.AdvanceWorkspaceOwnerChange`. The handler uses `iauthnz.IsSystemPrincipal` for the WSID on the route.

For each request, `q.sys.SqlQuery` examines the permissions for the table and the fields. The CRecord collection does not include WDocs.

The [command processor](../../../../pkg/processors/command/provide.go) must validate each event. This includes events from generic CUD and API v2 requests. The processor examines the document, the link fields, the owner fields and the lifecycle state.

The creation and deactivation commands can change a record only in the permitted state. A callback from a previous operation cannot change a deactivated child record, a reservation or a replacement record.

## Command and status

```text
*Client
  -> [/c.sys.InitiateWorkspaceOwnerChange/] at Moving WSID with ToOwnerWSID = DstWSID
      -> [(Child workspace)] Find the active wdoc.sys.WorkspaceOwnerChange before the comparison of owner IDs
      -> out Accepted, Completed or a validation error
  -> [/q.sys.SqlQuery/] at Moving WSID for an accepted owner change
      -> [(Child workspace)] Read wdoc.sys.WorkspaceOwnerChange by ID, also after subsequent owner changes
```

### Request

```http
POST /api/untill/airs-bp/140737488555328/c.sys.InitiateWorkspaceOwnerChange
Content-Type: application/json

{"args":{"ToOwnerWSID":140737488555320}}
```

The route gives the application and `Moving WSID`. The only argument is `ToOwnerWSID int64`. This argument must contain a positive WSID. The command rejects a pseudo-WSID.

The [command processor](../../../../pkg/processors/command/impl.go) can reject the request if the child workspace is missing or initialization is incomplete. For System, the processor does not do the usual activity check. Thus, the handler must examine the lifecycle state.

### Decision for each request

At `Moving WSID`, the command queue lets only one command operate at a time. The command reads the unique index for the active document before it compares `OwnerWSID` with `ToOwnerWSID`. The descriptor can contain `DstWSID` while the source links are active.

| State at `Moving WSID`             | Parent in the request             | HTTP result                                         |
|------------------------------------|-----------------------------------|-----------------------------------------------------|
| `SrcWSID → DstWSID` is in progress | `DstWSID`                         | 200 `Accepted`, same document ID                    |
| `SrcWSID → DstWSID` is in progress | A different WSID (also `SrcWSID`) | 409 `OwnerChangeInProgress`, `DstWSID`, document ID |
| No owner change in progress        | Parent in the descriptor          | 200 `Completed` after the link checks               |
| No owner change in progress        | Different parent                  | 200 `Accepted` after all checks, new document ID    |

The active document controls the result until the projector completes publication and the link checks or completes cleanup. Before the switch, a request for `SrcWSID` also gives HTTP 409.

If no attempt is active, the command compares the parent in the request with the parent in the descriptor. If the parents are the same, the command examines the lifecycle state and the four owner fields. It uses the indexes to find the published child record and the active allocation.

For this parent, the name and the allocation can stay in use. The command writes no data.

If an owner change created the links, the two links must identify the same pair `(Moving WSID, WDocWorkspaceOwnerChangeID)`. The document must have `IsDone=true` and an empty `WSError`. The command gives the client that document ID. If the creation procedure made the links, the result has no `WDocWorkspaceOwnerChangeID`.

If a link record is missing or the owner fields do not agree, the command gives HTTP 409 `InconsistentLinks`. If the data are temporarily not available, the command gives HTTP 503 `ReadUnavailable`. The client can then send the request again.

For a different parent, the command reads `SrcWSID` from the descriptor. If all checks give satisfactory results, the command inserts one active document with the [initial values](#new-document). The document has `IsDone=false`. The fields `ErrorCode` and `WSError` are empty. The synchronous index identifies the same document if a retry occurs at the same time.

After cleanup for a permanent error, the source parent stays the owner. A request for the same destination can start a new attempt. The descriptor identifies the owner.

### Errors

If the command rejects the request, it writes no data.

| HTTP | Condition or error code                                                                           |
|------|---------------------------------------------------------------------------------------------------|
| 400  | Incorrect input, `ParentNotFound`, `UnsupportedWorkspace` or `HierarchyCycle`                     |
| 401  | Incorrect credentials                                                                             |
| 403  | No access, missing child workspace or incomplete initialization                                   |
| 409  | `OwnerChangeInProgress`, `LifecycleConflict`, `InconsistentLinks`, `NameTaken`, `AllocationTaken` |
| 503  | `ReadUnavailable` (temporary error)                                                               |

#### HTTP 400 responses

Each HTTP 400 response must contain [`sys.Error`](../../../../pkg/coreutils/syserror.go). The field `HTTPStatus` must have the value `400`. The field `Message` must give the cause of the error. Where applicable, the message must identify the field, the workspace ID or the workspace kind.

For incorrect input, the [command processor](../../../../pkg/processors/command/impl.go) supplies the error message.

| Condition                                              | Example `sys.Error.Message`                                                    |
|--------------------------------------------------------|--------------------------------------------------------------------------------|
| Incorrect request body                                 | `failed to unmarshal request body: unexpected EOF`                             |
| Missing `ToOwnerWSID`                                  | `ToOwnerWSID is required`                                                      |
| Incorrect type or value                                | `ToOwnerWSID must be a positive 64-bit integer`                                |
| Pseudo-WSID                                            | `ToOwnerWSID must identify a workspace directly. A pseudo-WSID is not allowed` |
| `ParentNotFound`                                       | `Parent workspace 140737488555320 does not exist`                              |
| `UnsupportedWorkspace` for the child workspace         | `Only a child workspace can change its parent`                                 |
| `UnsupportedWorkspace` for a parent                    | `A device profile cannot be a parent workspace`                                |
| `UnsupportedWorkspace` for different parent kinds      | `The source and destination parents must have the same workspace kind`         |
| `UnsupportedWorkspace` across applications or clusters | `The child and both parents must belong to the same application and cluster`   |
| `HierarchyCycle` for the child or a descendant         | `A workspace cannot have itself or one of its descendants as its parent`       |
| `HierarchyCycle` for a WSID that occurs again          | `The destination parent chain contains a cycle at workspace 140737488555320`   |

If a parent is missing, the message gives the WSID of that parent.

```json
{"sys.Error":{"HTTPStatus":400,"Message":"Parent workspace 140737488555320 does not exist"}}
```

### Result

The result contains `Status`, `WSName`, `ToOwnerWSID` and an optional `WDocWorkspaceOwnerChangeID`. The [command processor](../../../../pkg/processors/command/provide.go) prepares the result before it gives IDs to new records.

| Document                         | Location of the document ID in the response                                               |
|----------------------------------|-------------------------------------------------------------------------------------------|
| New document                     | [`sendResponse`](../../../../pkg/processors/command/impl.go) puts the ID in `NewIDs["1"]` |
| Document from a previous request | `Result.WDocWorkspaceOwnerChangeID`                                                       |
| No document                      | The response has no document ID                                                           |

The value of `Result.Status` gives the result of the command.

- `Completed` shows that the parent in the request is the owner. The command examined the links
- `Accepted` shows that the owner change is new or in progress. This includes cleanup

For `Accepted`, the client keeps `Moving WSID` and the document ID together. The client uses these IDs to read the status.

### Procedure to read the status

```http
POST /api/untill/airs-bp/140737488555328/q.sys.SqlQuery
Content-Type: application/json

{"args":{"Query":"SELECT ToOwnerWSID, WSName, IsDone, ErrorCode, WSError FROM sys.WorkspaceOwnerChange WHERE ID = 202501"},"elements":[{"fields":["Result"]}]}
```

1. Replace `202501` with `WDocWorkspaceOwnerChangeID`
2. Send [`q.sys.SqlQuery`](../../../../pkg/sys/sqlquery/impl.go) to `Moving WSID` as System or `WorkspaceOwner`
3. Read the JSON in `Result`
4. Compare `ToOwnerWSID` with the destination WSID in the request
5. If `IsDone=true`, use the table to find the result
6. If `IsDone=false`, wait until the next query or the time limit
7. If `IsDone=false` and time is available, do steps 2 through 6 again

The interval between queries increases after each retry (backoff). An error in `WSError` does not stop the queries while `IsDone=false`.

| Owner change state | Condition                     | Meaning                                                            |
|--------------------|-------------------------------|--------------------------------------------------------------------|
| `InProgress`       | `!IsDone`                     | The owner change or cleanup is in progress                         |
| `Completed`        | `IsDone && len(WSError) == 0` | The owner fields and links agree                                   |
| `Failed`           | `IsDone && len(WSError) > 0`  | The projector completed cleanup. The source parent stays the owner |

If a client has `WorkspaceOwner` access only through the source parent, its access stops at `Switch`. The next status query gives HTTP 403. System or a client with `WorkspaceOwner` access after the switch can read the same document by ID.

After a timeout, the status is unknown. A client with read access can read the same document after a subsequent owner change. The document gives the status of that attempt. Only the descriptor identifies the parent at the time of the query.

### Lost response

If the client does not receive the response, it reads the document by ID. If the ID is unknown, the client can examine the [workspace event log (WLog)](../../../../pkg/sys/sqlquery/impl.go) for the time interval of the request.

The [`CUDs` entries](../../../../pkg/sys/it/impl_sqlquery_test.go) identify the insert for the command and destination. If the client finds only one applicable insert, it reads the document with that record ID. If the client cannot identify the insert, the request stays open.

Before a retry, the client must make sure that it controls the transfer and that the destination is correct. A retry can give the ID of the active attempt or show that the destination parent is the owner. After `Failed`, a retry can start a new attempt.

| Sequence of parents                | Parent in the new request | Effect               |
|------------------------------------|---------------------------|----------------------|
| `SrcWSID → DstWSID`                | `DstWSID`                 | No change            |
| `SrcWSID → DstWSID → SrcWSID`      | Initial `DstWSID`         | `SrcWSID → DstWSID`  |
| `SrcWSID → DstWSID`, then parent C | Initial `DstWSID`         | Parent C → `DstWSID` |

A retry and a new request for the same parent have the same input. Clients must send only one request at a time for each workspace. The client must prevent retries of a previous request after a subsequent owner change.

Internal retries always use the same pair `(Moving WSID, WDocWorkspaceOwnerChangeID)`.

## Checks before the owner change

```text
[/c.sys.InitiateWorkspaceOwnerChange/]
  -> [(Child workspace)] Find the active document before the comparison of owner IDs
  -> [(Child workspace)] Get SrcWSID from the descriptor for a new attempt
  -> [(Parents and ancestors of Moving WSID)] Examine SrcWSID and DstWSID
  -> [(Parents and ancestors of Moving WSID)] Follow the parent chain from DstWSID
  -> [(AppWorkspace)] Find the records for (SrcWSID,WSName) and (DstWSID,WSName)
  -> [(Child workspace)] After validation, insert wdoc.sys.WorkspaceOwnerChange
```

### Workspace kind and state

The child workspace and the two parents must be in the same application and in the supported cluster. Each descriptor must identify its workspace. Each workspace must have its kind singleton.

| Item                                 | Necessary condition                               |
|--------------------------------------|---------------------------------------------------|
| Child workspace                      | A child with a correct `OwnerID`                  |
| `OwnerApp`                           | Application on the route                          |
| `OwnerQName2`                        | `sys.ChildWorkspace`                              |
| Source parent and destination parent | Same registered kind                              |
| Each descriptor                      | Active, `Status=Active` and `InitCompletedAtMs>0` |
| `CreateError` and `InitError`        | Empty                                             |

The handler uses `OwnerQName` only if `OwnerQName2` is missing. If the two fields have values, the values must agree. The handler rejects the states `ToBeDeactivated` and `Inactive`.

The command cannot change the owner of a root, an application workspace, a user profile or a device profile. It also rejects a workspace if a registry login is the owner.

The two parents can be user profiles or child workspaces of the same application kind. For example, the parents can be two `air.Reseller` workspaces. No special check for Air is necessary. A device profile or a `sys.AppWorkspace` cannot be a parent.

### Prevention of cycles

The command follows the owner fields from `DstWSID` to the application root or a profile with a registry login. It rejects a broken link, a different application or an unknown root.

If the chain contains `Moving WSID` or the same WSID more than once, the command rejects the request. This check prevents a cycle in the parent chain.

At each workspace, the command examines the active owner change before it reads the parent. At `Switch`, the command examines the full chain again with the new document active.

For example, two requests can occur at the same time. One specifies A as the parent of B. The other specifies B as the parent of A. The subsequent check finds the other active owner change or the new parent link.

If the command finds an active owner change in the chain, it gives HTTP 409. If the projector finds this conflict after the command accepts the request, the projector starts cleanup before the switch. If the projector cannot identify the full chain, it reads the data again.

### Child name and `appws.cdoc.sys.WorkspaceID`

The source index `ChildWorkspaceIdx(1,WSName)` must identify the initial `OwnerID`. The child record must be active and have no error. Its name, kind and cluster must agree with the child workspace. Its public `WSID` must be the same as `Moving WSID`.

| Destination key                  | Permitted state                                                     |
|----------------------------------|---------------------------------------------------------------------|
| `ChildWorkspaceIdx(1,WSName)`    | No entry or a `sys.ChildWorkspace` record with `sys.IsActive=false` |
| `WorkspaceIDIdx(DstWSID,WSName)` | No entry or an allocation with `sys.IsActive=false`                 |

An active child record keeps the name during creation and during a reservation for an owner change. The command examines the two keys. This operation does not reserve the name.

### Procedure to find `appws.cdoc.sys.WorkspaceID`

The two keys can use the same `AppWorkspace` or different instances. [Deployment validation](../../../../pkg/cluster/impl_deployapp.go) prevents changes to `NumAppWorkspaces`. Thus, the document does not contain the WSIDs of the `AppWorkspace` instances.

For each attempt and each retry, do this procedure for each parent `P` (`SrcWSID` and `DstWSID`).

1. Get `clusterID` from `Moving WSID`
2. Calculate `pseudo` with [`GetPseudoWSID(P,WSName,clusterID)`](../../../../pkg/coreutils/appwsid.go)
3. For federation, use the [pseudo route](../../../../pkg/router/impl_validation.go)
4. For a direct read, use `PseudoWSIDToAppWSID(pseudo, numAppWorkspaces)`
5. Read [`WorkspaceIDIdx(P,WSName)`](../../../../pkg/sys/storages/impl_view_records_storage.go) in that `AppWorkspace`
6. If the index has `IDOfCDocWorkspaceID`, read the [`appws.cdoc.sys.WorkspaceID` record](../../../../pkg/sys/storages/impl_records_storage.go) by that ID

If the index entry has no record ID, the handler reads `CollectionView(PartKey=1,DocQName=sys.WorkspaceID)` in the same workspace. It compares the owner fields, the name and the WSID in the index. It reads each applicable record again by ID.

The index for `(SrcWSID,WSName)` must identify only one active allocation. The record ID, WSID, owner fields and index must agree. No active allocation can have the key `(DstWSID,WSName)`.

If the data are missing or do not agree, the handler rejects the request. If the command accepts the request, it saves the ID of the source allocation in `SrcWorkspaceIDRecordID`.

## Owner change across partitions

```text
[ap.sys.ApplyWorkspaceOwnerChange]
  -> [(Child workspace)] Read the document and the descriptor
  -> [/c.sys.AdvanceWorkspaceOwnerChange/] Compare the records with the data for this attempt
      -> Result of the previous operation, new operation or conflict
  -> [(Child workspace)] After the link checks, set IsDone=true on wdoc.sys.WorkspaceOwnerChange
```

The only new asynchronous projector is `ap.sys.ApplyWorkspaceOwnerChange`. Its trigger is `AFTER INSERT ON (WorkspaceOwnerChange)`. The event gives `Moving WSID` from `event.Workspace()` and `WDocWorkspaceOwnerChangeID` from `rec.ID()`.

Each time the projector receives the event, it reads the document by ID. If `IsDone=true`, the projector stops immediately. If `IsDone=false`, it reads the descriptor and the links again. The owner fields and `WSError` give the next operation.

| Owner fields and `WSError`                                          | Projector operation                                                         |
|---------------------------------------------------------------------|-----------------------------------------------------------------------------|
| Source, empty `WSError`                                             | Steps 1 to 8                                                                |
| Source values, error in `WSError`                                   | Cleanup of the destination links                                            |
| Destination values, correct child and document IDs, empty `WSError` | Steps 5 to 8 after the destination checks                                   |
| Other data or a conflict                                            | The document stays active. The projector sends an error report with the IDs |

### Conditions for each write

The projector uses federation to send `c.sys.AdvanceWorkspaceOwnerChange` as System. The **receiver** is the workspace that controls the step. The child workspace is the receiver for some steps.

The input contains `Moving WSID`, `WDocWorkspaceOwnerChangeID`, the operation and the record IDs for that operation.

The receiver accepts only the operations in this design. It processes one command at a time. In that command, it reads the document by ID at `Moving WSID`.

The document and the application on the route give the permitted workspace, key and field values. Before the receiver writes data, it compares these values with the request, the descriptor and the local records.

The receiver does the checks that follow.

- The document must have `IsDone=false` and `sys.IsActive=true`
- The unique index at `Moving WSID` must give the same document ID
- Before an insert at the destination, the four owner fields must agree with the source values in step 4. The field `WSError` must be empty
- Before removal of the source links, publication or completion, `WSError` must be empty. The new owner fields and the two destination records must agree with this owner change

For a previous attempt or a record conflict, the receiver gives HTTP 409. The same command must examine the records and write the data. A subsequent generic CUD is not permitted.

Each write gives one local [command event](../../../../pkg/processors/command/provide.go). The write becomes permanent when the partition event log (PLog) stores the event.

Before the next step, the projector reads the record and its synchronous index again. If the data are not available or the index does not show the write, the projector tries again. An HTTP 409 response is not sufficient to show that the receiver completed the operation.

### Operations and results

| Step                  | Receiver                              | Result on a retry                                                 |
|-----------------------|---------------------------------------|-------------------------------------------------------------------|
| 1. `CheckSource`      | `SrcWSID`                             | Source links agree                                                |
| 2. `Reserve`          | `DstWSID`                             | Same reservation and same ID of the owner change document         |
| 3. `Register`         | `AppWorkspace` for `(DstWSID,WSName)` | Same `appws.cdoc.sys.WorkspaceID` record and index                |
| 4. `Switch`           | `Moving WSID`                         | New owner fields and correct child ID                             |
| 5. `RetireAllocation` | `AppWorkspace` for `(SrcWSID,WSName)` | `sys.IsActive=false` on the source allocation                     |
| 6. `ReleaseChild`     | `SrcWSID`                             | `sys.IsActive=false` on the child record at `SrcChildWorkspaceID` |
| 7. `Publish`          | `DstWSID`                             | `WSID=Moving WSID` on the destination child record                |
| 8. `Complete`         | `Moving WSID`                         | `IsDone=true` and empty `WSError`                                 |

#### Step 1. Source links

At `SrcWSID`, the command queue processes `CheckSource` and deactivation one at a time. The command makes sure that the source parent is active. The index `ChildWorkspaceIdx(1,WSName)` must identify `SrcChildWorkspaceID`.

The command reads the source allocation by `SrcWorkspaceIDRecordID`. The allocation must be active. Its values must agree with the [source index and owner fields](#procedure-to-find-appwscdocsysworkspaceid).

#### Step 2. Reservation

The receiver examines the destination state and the child record in the index again. If an active reservation identifies this attempt, the receiver uses that reservation. A different active child record causes a conflict.

If the key is missing or the child record has `sys.IsActive=false`, the receiver inserts a new `sys.ChildWorkspace` record. The record contains the initial metadata and `WDocWorkspaceOwnerChangeID`. The receiver sets `MovingWSID` to `Moving WSID`, `WSID` to `0` and `WSError` to an empty string. The index gives `dstws.cdoc.sys.ChildWorkspace.ID`.

#### Step 3. Registration

The receiver examines the reservation by `dstws.cdoc.sys.ChildWorkspace.ID`. It reads `WorkspaceIDIdx(DstWSID,WSName)`. If the key is free, the receiver inserts an allocation.

The allocation contains the initial metadata, `WSID=Moving WSID` and the same `WDocWorkspaceOwnerChangeID`. It has the four destination values in step 4. The index gives `Moving WSID` and `appws.cdoc.sys.WorkspaceID.ID`.

For `Reserve` and `Register`, the projector gets each new record ID from `NewIDs["1"]`. On a retry, the record must be active and agree with the index and the owner change document. Only then can the receiver give the ID in `Result.RecordID`.

For recovery, the two destination indexes and the source IDs in the document are sufficient.

#### Step 4. Switch

The receiver examines the lifecycle state, the parent chain, the source links and the destination records again. It compares the four descriptor fields with the source values in the table. If `OwnerQName2` is missing, it [examines `OwnerQName`](#workspace-kind-and-state).

If all checks give satisfactory results and `WSError` is empty, one event sets the four fields together.

| Descriptor field | Before `Switch`          | After `Switch`                     |
|------------------|--------------------------|------------------------------------|
| `OwnerApp`       | Application on the route | Application on the route           |
| `OwnerWSID`      | `SrcWSID`                | `DstWSID`                          |
| `OwnerQName2`    | `sys.ChildWorkspace`     | `sys.ChildWorkspace`               |
| `OwnerID`        | `SrcChildWorkspaceID`    | `dstws.cdoc.sys.ChildWorkspace.ID` |

Only these four descriptor fields change. On a retry, the receiver compares the destination values with the records for this attempt. If they agree, the receiver knows that `Switch` occurred.

#### Step 5. Deactivation of the source allocation

The receiver reads the source allocation by `SrcWorkspaceIDRecordID`. It compares the owner fields, `WSName` and `Moving WSID` with the data for this attempt. The index must identify this allocation. The receiver sets `sys.IsActive=false`. The record keeps its name and owner fields.

#### Step 6. Release of the source name

First, the receiver makes sure that the source allocation has `sys.IsActive=false`. It reads the child record at `SrcWSID` by `SrcChildWorkspaceID`. It examines the index, name, kind and WSID. Then it sets `sys.IsActive=false` on that record. The source parent can then use the name again.

On a retry of step 5 or 6, the receiver first reads the record by the ID in the document. If this record has `sys.IsActive=false`, no more work is necessary for that step. The receiver does not change a replacement record with the same name.

#### Step 7. Publication

The two source records must have `sys.IsActive=false`. The destination allocation at `appws.cdoc.sys.WorkspaceID.ID` must be active. The child index must identify `dstws.cdoc.sys.ChildWorkspace.ID` for this attempt.

If the public WSID is `0`, the receiver sets it to `Moving WSID`. The field `WSError` stays empty. On a retry, the receiver examines the active child record. The same IDs, `WSID=Moving WSID` and an empty `WSError` show that publication occurred.

#### Step 8. Completion

The receiver compares the new owner fields with the two active destination records and their indexes. It reads the two source records by ID. Each must have `sys.IsActive=false`.

If these values agree and `WSError` is empty, the receiver updates `wdoc.sys.WorkspaceOwnerChange`. One update sets `IsDone=true` and `sys.IsActive=false` together.

## Recovery

```text
[ap.sys.ApplyWorkspaceOwnerChange]
  -> [(Child workspace)] Examine the source fields before the switch
  -> [(Child workspace)] Write ErrorCode and WSError for a permanent error
  -> [/c.sys.AdvanceWorkspaceOwnerChange/] Examine each possible write at the destination
  -> [(Child workspace)] After the cleanup checks, set IsDone=true on wdoc.sys.WorkspaceOwnerChange
```

### Temporary error or lost response

The projector sends temporary errors to the [asynchronous actualizer](../../../../pkg/processors/actualizers/async.go). The actualizer sends the same insert event again. Temporary errors and timeouts do not change `IsDone`, `ErrorCode` or `WSError`.

For example, `Register` can write the allocation before a timeout. On a retry, the projector finds the same `dstws.cdoc.sys.ChildWorkspace.ID` and `appws.cdoc.sys.WorkspaceID.ID`.

After `Switch`, the projector completes the owner change with `DstWSID` as the new parent. It does not change the owner back to `SrcWSID`.

If the records do not agree, the projector gives an error report. The report includes `Moving WSID`, `WDocWorkspaceOwnerChangeID`, the operation and the record IDs. The document stays active. After repair, the projector tries again.

### Permanent error before the switch

If a creation command uses the name after the initial checks, `Reserve` gives a conflict. The projector must keep the child record and allocation of the other command.

| Operation            | Receiver                   | Result                                                                   |
|----------------------|----------------------------|--------------------------------------------------------------------------|
| `BeginAbort`         | `Moving WSID`              | `IsDone=false`, error code in `ErrorCode` and error message in `WSError` |
| `CancelRegistration` | Destination `AppWorkspace` | No active `appws.cdoc.sys.WorkspaceID` for this attempt                  |
| `CancelReservation`  | `DstWSID`                  | No active reservation for this attempt                                   |
| `Fail`               | `Moving WSID`              | `IsDone=true` and `sys.IsActive=false`                                   |

The child workspace processes `BeginAbort` and `Switch` one at a time. Only one of these operations can change the data. If the four owner fields agree with the initial values, `BeginAbort` writes `ErrorCode` and the message in `WSError` together.

The document stays active with `IsDone=false` during cleanup. If the projector does not receive a response, it reads the same document again by `WDocWorkspaceOwnerChangeID`.

After the PLog stores the error, `Reserve`, `Register` and `Switch` reject subsequent requests for this attempt. The projector sends the two cancellation commands in this sequence. The same sequence is necessary if the projector did not receive a response to an insert.

- First, the projector sends `CancelRegistration` to the `AppWorkspace` for `(DstWSID,WSName)`
- Then, it sends `CancelReservation` to `DstWSID`

Each receiver must find an error message in `WSError` on the same document. It examines the record that the index identifies. It deactivates only the active allocation or the child record with `WSID=0` for this attempt.

Each cancellation uses the same queue as the insert. If an insert starts first, it ends before the receiver examines the record for cancellation. A subsequent insert reads the error and stops.

If the key is free, no more cleanup is necessary for that key. The same condition applies if the receiver can identify the record as part of a different attempt.

If the result is unknown, the document stays active. After a timeout, the projector does the cleanup again.

The two receivers must show that they completed cleanup. The child workspace must also compare the source links and owner fields with the initial data. Only then can `Fail` set `IsDone=true` and `sys.IsActive=false` together. This operation keeps `ErrorCode` and `WSError` and releases the unique value for a new attempt.

### Callback from a previous attempt

The receiver reads the document with the previous `WDocWorkspaceOwnerChangeID`. If `IsDone=true` or the active ID is different, the receiver writes no data. This protection continues after the name becomes free again.

## Access and deactivation

### Access at the switch

After `Switch`, [`Authenticate`](../../../../pkg/iauthnzimpl/impl.go) uses `DstWSID`. If the profile WSID is the same as `OwnerWSID`, the profile gets `WorkspaceOwner`. Reseller members must have the applicable roles.

| Access                                         | Effect of the switch                  |
|------------------------------------------------|---------------------------------------|
| `RoleScopeWorkspacesOwnedBy` for `SrcWSID`     | No access from the source parent      |
| `RoleScopeWorkspacesOwnedBy` for `DstWSID`     | Access from the destination parent    |
| `Subject`, global roles, `RoleScopeWorkspace`  | No change to explicit grants          |
| Workspace API tokens and device policy         | No change                             |
| Invitations, memberships and `JoinedWorkspace` | Same `Moving WSID`                    |
| Descendants                                    | Each descendant keeps the same parent |

The [role checks](../../../../pkg/sys/authnz/impl_enrichprincipaltoken.go) also apply to tokens from before the switch. After the switch, a claim for `SrcWSID` does not give access to `Moving WSID`. A claim for `DstWSID` gives access through the new parent.

An operation that has authorization can continue to completion. Before the next protected operation, the system must refresh the principals in the cache or do the authorization check again.

Tokens keep their usual expiration and revocation conditions. API tokens bypass the descriptor check. If the source parent becomes the owner again, a source token can give access again. This is possible only before expiration or revocation.

An owner change does not revoke explicit grants. Pending invitations, accepted memberships and `JoinedWorkspace` links continue to refer to `Moving WSID`.

The [`TestForeignAuthorization`](../../../../pkg/sys/it/impl_childworkspace_test.go) test examines parent access. The [`TestAuthenticate` and `TestIssueAPITokenScopes` tests](../../../../pkg/iauthnzimpl/impl_test.go) examine token scope. The [`handleApplyJoinWorkspace`](../../../../pkg/sys/invite/impl_applyinviteevents.go) function uses `Moving WSID`.

### Deactivation during an owner change

Before `InitiateDeactivateWorkspace` sets `ToBeDeactivated`, it examines the active owner change in the same command. At a parent, it also reads the active child records in [`CollectionView`](../../../../pkg/sys/collection/collection.go).

The command uses `WSID` for a published child record and `MovingWSID` for a reservation. If the two values are `0`, the command ignores the child record for a workspace in the creation procedure.

If an owner change is in progress at the workspace, the command rejects deactivation with HTTP 409. It also gives HTTP 409 if the active document identifies the parent and the child record.

- For the source, the command compares the parent WSID and the child record ID with `SrcWSID` and `SrcChildWorkspaceID`
- For the destination, the command compares the parent, the name, `Moving WSID` and `WDocWorkspaceOwnerChangeID`

If the command cannot read the data, deactivation stops.

If deactivation starts first, `CheckSource` or `Reserve` finds the change of state and starts cleanup.

- From `CheckSource` until `ReleaseChild`, the system prevents deactivation of the source parent
- After `ReleaseChild`, the source parent can deactivate independently
- From the reservation until completion, the system prevents deactivation of the destination parent

After the owner change, deactivation of the child workspace uses `DstWSID` and its allocation.

| [Callback parameters](../../../../pkg/sys/workspace/impl_deactivate.go) | New optional fields               |
|-------------------------------------------------------------------------|-----------------------------------|
| `OnWorkspaceDeactivatedParams`                                          | `ExpectedWSID`, `ExpectedOwnerID` |
| `OnChildWorkspaceDeactivatedParams`                                     | `ExpectedWSID`                    |

The initial allocation callback supplies only the parent WSID and name. With the new fields, each receiver compares the WSID and the child record ID (`OwnerID`) with the local record. It also examines the state in the descriptor.

If the callback has no IDs, the descriptor for the workspace in the index must identify the same deactivation. If the receiver cannot identify the deactivation, it ignores the callback. The routing for a registry login stays the same.

## Compatibility

### Creation and initialization

Each insert starts its synchronous index projector. The command validates the owner change fields before the write.

The [creation projectors](../../../../pkg/sys/workspace/impl.go) are `invokeCreateWorkspaceIDProjector` and `invokeCreateWorkspaceProjector`. They ignore only the inserts that have correct owner change fields. An update of the descriptor cannot start `InitializeWorkspace`.

Before this change, `workspaceIDIdxProjector` ignores the record if it cannot prepare the index key or value. The projector must give the caller these errors. After recovery, `ap.sys.ApplyWorkspaceOwnerChange` must make sure that the index identifies the correct record before it continues.

For records from before the change, missing owner change IDs have the value `0`. Before the projector sends a creation request again, it reads the child record by ID.

If the owner type is `sys.ChildWorkspace`, `CreateWorkspaceID` compares that ID with the ID in the child index. The command rejects the request in these conditions.

- The IDs are different
- The child record has `sys.IsActive=false`
- The child record is a reservation for an owner change
- The child record has a published WSID

The receiver can get a previous creation request after release and before the next use of the name. These checks prevent a second WSID allocation.

The usual creation procedure and [registry login creation](../../../../pkg/registry/impl_invokecreateworkspaceid.go) keep `ApplyInvokeCreateWorkspaceID`, WSID allocation, templates and initialization. The registry uses `GetPseudoWSID(NullWSID,wsName,profileCluster)`. The command input and [`waitForWorkspace`](../../../../pkg/vit/utils.go) stay the same.

### Name lookup

[`QueryChildWorkspaceByName`](../../../../pkg/sys/workspace/impl_childworkspace.go) gives HTTP 404 in these conditions.

- The key is missing
- The child record in the index has `sys.IsActive=false`
- The child record is a reservation for an owner change before publication

During the usual creation procedure, an active child record can have `WSID=0`. The query can give the client the data for this child.

| Time                              | Source name        | Destination name |
|-----------------------------------|--------------------|------------------|
| After reservation                 | `Moving WSID`      | 404              |
| After the switch, before release  | `Moving WSID`      | 404              |
| After release, before publication | 404 or a new child | 404              |
| After publication                 | 404 or a new child | `Moving WSID`    |

[`InitChildWorkspace`](../../../../pkg/sys/workspace/impl_childworkspace.go) reads the child record that `ChildWorkspaceIdx(1,WSName)` identifies. An active child record gives HTTP 409. If the key is missing or the child record has `sys.IsActive=false`, the command can insert a new child record.

The synchronous projector `childWorkspaceIdxProjector` writes the new `ChildWorkspaceID` at that key. The client can read the previous record by ID. If the index identifies a different record, the system rejects a request to activate the previous record again.

Creation and owner changes use the same lookup for allocation records from before the upgrade. If the allocation has `sys.IsActive=false`, the name is available again. An active allocation prevents use of the name for a new allocation. A directory entry gives no access.

A generic collection can include previous records and reservations. The [lists and detail queries](https://github.com/untillpro/web-portals/blob/main/resellersportal/src/features/locations/api.ts#L292-L419) must select only active child records with a WSID different from `0` and no error.

## Voedger before the new command

### Child creation and lookup

If [`execCmdInitChildWorkspace`](../../../../pkg/sys/workspace/impl_childworkspace.go) finds an entry in `ChildWorkspaceIdx(1,WSName)`, it rejects the request. The handler uses `WorkspaceByDescriptor` to examine the kind. It inserts `ChildWorkspace` in the workspace of the caller.

On insert, `childWorkspaceIdxProjector` stores the record ID in the index. The query handler `qcwbnQryExec` reads that ID. It does not examine the activity state of the record.

[`TestBasicUsage_ChildWorkspaces`](../../../../pkg/sys/it/impl_childworkspace_test.go) examines the results for missing and duplicate names. [`TestCreateChildOfChildWorkspace`](../../../../pkg/sys/it/impl_workspace_test.go) examines the creation of a child in a child workspace.

### Allocation and initialization

The [creation handlers](../../../../pkg/sys/workspace/impl.go) use this sequence.

| Step | Component                          | Operation                                                                                                                            |
|------|------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------|
| 1    | `invokeCreateWorkspaceIDProjector` | The projector routes the request by parent WSID and name                                                                             |
| 2    | `execCmdCreateWorkspaceID`         | The command examines `WorkspaceIDIdx(OwnerWSID,WSName)`. An allocation with `sys.IsActive=false` lets the command use the name again |
| 3    | `execCmdCreateWorkspaceID`         | The command calls [`GetNextWSID`](../../../../pkg/sys/workspace/utils.go) and inserts `WorkspaceID`                                  |
| 4    | `workspaceIDIdxProjector`          | The projector stores the WSID and record ID in the index                                                                             |
| 5    | `invokeCreateWorkspaceProjector`   | The projector calls `CreateWorkspace`. The handler inserts the descriptor and the kind singleton                                     |
| 6    | `initializeWorkspaceProjector`     | The projector starts `buildWorkspace`, the post-initialization procedures and `updateOwner` in sequence                              |

The creation projectors accept HTTP 409 and ignore the response body. [`TestWorkspaceCreationErrors`](../../../../pkg/sys/workspace/impl_test.go) examines the error report after the last retry.

For an owner change, the receiver must make sure that each record identifies the same attempt.

### Access checks and deactivation callbacks

[`Authenticate`](../../../../pkg/iauthnzimpl/impl.go) compares the profile and the role scopes with the owner in the descriptor.

[`cmdInitiateDeactivateWorkspaceExec`](../../../../pkg/sys/workspace/impl_deactivate.go) sets `ToBeDeactivated`. Then `projectorApplyDeactivateWorkspace` reads the descriptor and updates the joined workspaces. It routes `OnWorkspaceDeactivated` by parent WSID and name. It routes `OnChildWorkspaceDeactivated` by `OwnerID`. Then it sets `Inactive`.

If only the descriptor changes, the source records stay active. A subsequent deactivation can change the incorrect child record. [`TestDeactivateJoinedWorkspace`](../../../../pkg/sys/it/impl_deactivateworkspace_test.go) examines deactivation of a joined workspace.

### Function of the new command

The [Jira comment](https://untill.atlassian.net/browse/AIR-5388?focusedCommentId=34528) and the initial design included changes to three creation commands and a name check for completion. The [system declarations](../../../../pkg/sys/sys.vsql) and [registered handlers](../../../../pkg/sys/workspace/provide.go) include creation and deactivation. An owner change in the creation commands makes different procedures necessary for inserts, conflicts and callbacks.

Generic CUD cannot control the sequence of writes across workspaces or identify a retry. It also rejects a client update that includes `sys.IsActive` and business fields together. [`TestIsActiveValidation`](../../../../pkg/sys/it/impl_test.go) examines this condition.

With the new command and projector, only the creation procedure allocates a WSID, uses templates and initializes the workspace.

## Verification matrix

### Workspace identity and access

| Test condition                                                                                            | Expected result                                                                                                |
|-----------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------------------------|
| The parent of a nested Payments location changes across partitions                                        | The WSID, data, log, descendants, invitations and references stay the same                                     |
| The two keys use one `AppWorkspace` or different instances                                                | One child record and one allocation are active at the destination. The indexes and the four owner fields agree |
| A `WorkspaceOwner` at `Moving WSID` starts an owner change and reads the document before `Switch`         | HTTP 200 `Accepted`. The query gives the specified `ToOwnerWSID` and `IsDone=false`                            |
| After `Switch`, two clients read the same ID. Each has `WorkspaceOwner` access through only one parent    | The source client gets HTTP 403. The destination client gets the document                                      |
| A `WorkspaceOwner` calls `c.sys.AdvanceWorkspaceOwnerChange` or writes directly to the WDoc               | HTTP 403. No data changes                                                                                      |
| The clients have tokens for `SrcWSID` and `DstWSID` from before `Switch`                                  | After the switch, only the destination scope gives access through a parent                                     |
| A profile has direct owner access. Other clients have membership or user and API tokens for `Moving WSID` | Only access through the parent changes. The other access stays the same                                        |
| A user accepts an invitation from before `Switch`                                                         | The membership refers to the same `Moving WSID`                                                                |

### Names and links

| Test condition                                                                                | Expected result                                                                                                                      |
|-----------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------------|
| The projector stops before and at `Switch`, after release and after publication               | Access changes at `Switch`. The results agree with the [name lookup table](#name-lookup)                                             |
| The source parent uses the name again immediately. Then the projector starts again            | `Completed`. The initial records have `sys.IsActive=false`. The new records stay active                                              |
| A client sends a name query after deactivation or cancellation of a reservation               | The query gives HTTP 404                                                                                                             |
| A new child gets the same name after deactivation or cancellation                             | The index identifies the new child. The query gives the new child after initialization. The previous record has `sys.IsActive=false` |
| A client tries to create a child while an active child record or reservation has the name     | HTTP 409. The index stays the same                                                                                                   |
| Cleanup, creation and deactivation callbacks occur again after a new child gets the same name | The new child record and allocation stay active. The initial records have `sys.IsActive=false`                                       |

### Incorrect requests and conflicts

| Test condition                                                                                           | Expected result                                                                                                   |
|----------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------|
| Each [HTTP 400 condition](#http-400-responses), for example, a missing parent                            | HTTP 400. `sys.Error.HTTPStatus` is `400`. `sys.Error.Message` gives the cause. No data changes                   |
| A client without access sends a command or writes to protected fields through generic CUD or API v2      | The system rejects the request. No data changes                                                                   |
| A source link is broken, owner fields do not agree or an allocation index identifies a missing record    | HTTP 409 `InconsistentLinks`. No data changes                                                                     |
| `WorkspaceIDIdx` has no record ID                                                                        | One active allocation must agree with the source data. More than one is an error                                  |
| The destination is the child workspace or a descendant                                                   | HTTP 400 `HierarchyCycle`. The owner and links stay the same                                                      |
| Two workspaces try to become the parent of each other, or an ancestor changes its owner at the same time | No cycle or second switch occurs. The descriptor and the two indexes agree after completion                       |
| Deactivation at `Moving WSID`, `SrcWSID` or `DstWSID` starts at the same time as an owner change         | The system completes a maximum of one of the two operations                                                       |
| The child workspace deactivates after an owner change                                                    | The callbacks deactivate the child record at `DstWSID` and its allocation                                         |
| Two requests specify different destinations at the same time                                             | The command accepts one request and gives HTTP 409 for the other. There is one document and one projector trigger |

### Retries and recovery

| Test condition                                                                                                     | Expected result                                                                                     |
|--------------------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------|
| The client sends `DstWSID` again during an active attempt, before or after `Switch` or during cleanup              | HTTP 200 `Accepted` with the initial document ID. No second projector trigger                       |
| During an active attempt, the client specifies `SrcWSID` or a parent other than `DstWSID`                          | HTTP 409 `OwnerChangeInProgress` with `DstWSID` and the active document ID                          |
| The request specifies the parent in the descriptor after creation, `Completed` or `Failed`                         | `Completed` without a write. The result includes an ID only if an owner change created the links    |
| After the change to `DstWSID`, a different parent or `SrcWSID` becomes the owner. The client sends `DstWSID` again | A new attempt starts. The previous ID gives the status of the previous attempt                      |
| The client or projector does not receive a response. The projector starts again after each write                   | The document, child record and allocation keep their IDs. No duplicate writes                       |
| The projector receives the initial insert again after `Completed` or `Failed`                                      | The projector writes no data                                                                        |
| A creation command uses the name after the initial checks, or a conflict occurs after reservation                  | Cleanup keeps the other child record and allocation                                                 |
| A temporary error occurs during an owner change                                                                    | `InProgress` with an empty `WSError`. The projector tries again                                     |
| The projector stops during cleanup                                                                                 | `InProgress` with an error in `WSError`. Cleanup continues on the next retry                        |
| The projector completes publication and the link checks                                                            | `IsDone=true`, empty `WSError` and `sys.IsActive=false`. The unique value is free                   |
| The projector completes cleanup after a permanent error                                                            | `IsDone=true`, initial `ErrorCode` and `WSError`, and `sys.IsActive=false`. A new attempt can start |
| A client tries to start a new attempt during cleanup                                                               | The command creates no new document                                                                 |
| A reservation, publication or callback for a previous attempt occurs after a new attempt starts                    | The receiver writes no data for the previous attempt                                                |

### Compatibility with creation

| Test condition                                                                               | Expected result                                                                       |
|----------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------|
| Child creation ([`TestBasicUsage_Workspace`](../../../../pkg/sys/it/impl_workspace_test.go)) | The system initializes the workspace as usual                                         |
| Registry login ([`TestAuthnTechnical_LoginCreation`](../../../../pkg/sys/it/authn_test.go))  | The system creates the profile as usual                                               |
| The projector receives previous inserts without owner change fields                          | The usual creation procedure continues                                                |
| The owner of a child workspace with a template changes                                       | No new WSID, template application, post-initialization procedure or descriptor insert |

## Voedger implementation procedure

1. Add the two commands
2. Add the [access checks](#access-to-the-commands-and-the-owner-change-document) for the commands
3. Add `wdoc.sys.WorkspaceOwnerChange` with `UNIQUE(WSID)`
4. Add the optional fields to the link records and callbacks
5. Use the same name and allocation checks for creation and owner changes
6. Send each index write error from `workspaceIDIdxProjector` to the caller
7. Add the asynchronous projector for the owner change
8. Install the index readers, creation filters and lifecycle checks on all writers
9. Use Voedger Integration Test (VIT) to do the tests in the [verification matrix](#verification-matrix)
10. During the recovery tests, simulate federation errors
11. After the tests, enable the owner change command
