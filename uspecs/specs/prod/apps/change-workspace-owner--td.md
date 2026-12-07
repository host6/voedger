# Feature technical design: Child workspace owner change

## External actors

- `*Client` calls the command as System in the child workspace. System or a User authorized to read the new owner's profile can look up the child there by name

## Components

### Layers

```text
Caller
    +-- *Client
    |
    v
Workspace operations
    +-- [/c.sys.ChangeWorkspaceOwner/]
    +-- [/q.sys.QueryChildWorkspaceByName/]
    +-- [/q.sys.SqlQuery/]
    +-- [ap.sys.InvokeCreateWorkspaceID]
    |
    v
Workspace records
    +-- [(Child workspace)]
    +-- [(Destination profile)]
    +-- [(Source parent)]
    +-- [(Allocation records)]
```

### Workspace operations

- `[/c.sys.ChangeWorkspaceOwner/]` is a proposed System-only command. The route identifies the workspace being moved. `FromOwnerWSID` identifies the workspace the caller believes currently owns it. `ToOwnerWSID` identifies the destination user profile. Both arguments are required
- `[/q.sys.QueryChildWorkspaceByName/]` remains the destination read for creation and owner changes. A missing child-name entry returns HTTP 404. Keep `WSID` and `WSError` and add the optional result field `MoveWorkspaceWSID` for callers that need to distinguish a move row. [Query implementation](../../../../pkg/sys/workspace/impl_childworkspace.go)
- `[/q.sys.SqlQuery/]` already reads singletons and CDocs by record ID. The System caller uses it in the moved workspace to read the accepted request if the destination cannot yet report the outcome. [Record reads](../../../../pkg/sys/sqlquery/impl_records.go)
- `[ap.sys.InvokeCreateWorkspaceID]` is the existing child-creation projector. Extend its trigger to `AFTER INSERT ON (ChildWorkspace, WorkspaceOwnerChange)`. An ordinary child insert starts provisioning. An inserted `sys.WorkspaceOwnerChange` starts the ordered move steps. A move-marked child insert needs no provisioning, and a duplicate public command inserts no receipt. [Current triggers](../../../../pkg/sys/sys.vsql)

### Workspace records

- `[(Child workspace)]` owns `sys.WorkspaceDescriptor` and one proposed `sys.WorkspaceOwnerChange` record per accepted request. A local `LatestOwnerChange` reference on the descriptor identifies the receipt for command retries and the System caller’s diagnostic reads. The receipt stores the original owner tuple, source allocation location and record ID, destination profile, child name and metadata needed to attach, and outcome. Projector replay loads the **receipt inserted by the original event** using its persisted record ID. The descriptor's tuple `(OwnerApp, OwnerWSID, OwnerQName2, OwnerID)` controls derived ownership. `OwnerID` identifies the child record in the parent. [Authentication](../../../../pkg/iauthnzimpl/impl.go)
- `[(Destination profile)]` owns `sys.ChildWorkspace` and its synchronous `ChildWorkspaceIdx` entry. Add optional `MoveWorkspaceWSID` and `MoveReceiptID` to a child row. A move stores the existing workspace WSID and the record ID of its receipt in that workspace. Store the foreign receipt ID as an integer scoped by the moved WSID on both the child and allocation. Ordinary creation and legacy rows read the move fields as zero. The public `WSID` stays zero until the attachment is ready
- `[(Source parent)]` owns the original child record and name index. A transferred-out child receives a distinct moved marker. Child-by-name lookup returns 404 for that link, and creation may replace its index entry
- `[(Allocation records)]` comprises the old and new `sys.WorkspaceID` records and `WorkspaceIDIdx` entries. Compute each pseudo WSID from its own parent WSID, the same name and the child's cluster. For direct reads, translate each pseudo WSID with `PseudoWSIDToAppWSID` and the app's workspace count, as the router does. Both keys can land in one app workspace or in different ones. [Routing](../../../../pkg/coreutils/appwsid.go) · [Router translation](../../../../pkg/router/impl_validation.go) · [Index schema](../../../../pkg/sys/sys.vsql)

## Scenarios

### The initiating command validates the request

```http
POST /api/test1/app1/140737488555328/c.sys.ChangeWorkspaceOwner
Content-Type: application/json

{"args":{"FromOwnerWSID":140737488555310,"ToOwnerWSID":140737488555320}}
```

This moves workspace `140737488555328` from parent `140737488555310` to profile `140737488555320`. The caller can keep using the same workspace URL after the owner changes.

```text
*Client
  -> [/c.sys.ChangeWorkspaceOwner/]: in the child workspace, FromOwnerWSID and ToOwnerWSID
      -> [(Child workspace)]: read descriptor and latest receipt
      -> [(Destination profile)]: check profile eligibility
      -> out: if the descriptor already names ToOwnerWSID, HTTP 200 with WSName and outcome
      -> [(Source parent)]: verify the original child and name mapping
      -> [(Destination profile)]: check name availability for a fresh move
      -> [(Allocation records)]: verify both owner/name mappings
      -> [(Child workspace)]: record an accepted request and its original links
      -> out: immediate validation error or WSName and outcome
```

The route is `POST /api/{appOwner}/{app}/{workspaceWSID}/c.sys.ChangeWorkspaceOwner`. Obtain `WSName` from the local descriptor. Built-in commands can read same-app records and views from another workspace by supplying its WSID on the storage key. Resolve each relevant index entry to its referenced record. All initiating writes belong to the child workspace. [Record storage](../../../../pkg/sys/storages/impl_records_storage.go) · [View storage](../../../../pkg/sys/storages/impl_view_records_storage.go)

| Check | Immediate caller result |
|---|---|
| Authorization and input | Apply normal authentication and require System. Return 403 for an authenticated unauthorized caller. For an authorized caller, return 400 if `FromOwnerWSID` or `ToOwnerWSID` is missing or invalid, even if the destination already owns the workspace |
| Workspace and profile | Require an active, successfully initialized child at the route and an active, initialized user profile at `ToOwnerWSID` in the same app. Missing workspaces return 404, unsupported kinds return 400, and incompatible lifecycle states return 409. App workspaces and login-owned profiles are ineligible targets |
| Requested owner already set | If the local descriptor's `OwnerWSID == ToOwnerWSID`, return HTTP 200 with `WSName`. Return `Outcome=Accepted` if a pending receipt targets this owner, otherwise `Outcome=Completed`. This check precedes the expected-owner, name and allocation checks. It succeeds with a stale `FromOwnerWSID` and also when there is no receipt. Produce no write intents or new projector work |
| Pending request while the owner still differs | If the latest receipt is pending and its expected and new owners match the request, return HTTP 200 with `Outcome=Accepted` and reuse that receipt. A different pending request returns 409 |
| Source owner for a fresh move | Require the descriptor's `OwnerWSID` to equal `FromOwnerWSID`. Return 409 on mismatch |
| Source ownership | Verify the descriptor, original parent child record, name index and active allocation all identify this app, name and workspace. Check the original child's initialization result. Read the deprecated owner QName when the newer field is absent. For a legacy allocation index missing its record ID, resolve the unique matching active allocation through the workspace's collection and verify the underlying record. Return 409 for inconsistent or ambiguous links |
| Destination name | Apply the same name-availability rule as ordinary child creation. An active child or a pending attachment or creation occupies the name and returns 409. A moved-out child releases its name. Reuse after ordinary deactivation follows the separately scoped child-creation change |
| Destination allocation | Check the destination owner/name allocation independently. A conflicting active registration or dangling index reference returns 409. A verified inactive registration is reusable under the existing allocation policy |

For a fresh, authorized, well-formed request, return all independently detectable validation problems with the relevant WSID or name. Skip checks whose input could not be resolved. Surface an unavailable validation read immediately as a retryable service error. A rejected request creates no receipt, child or projector work.

On first acceptance, write the receipt with outcome `Accepted` and set `LatestOwnerChange` in the same local event. Save the original IDs before changing ownership. Every `Accepted` response, including a retry, returns HTTP 200 with `WSName` and the receipt's `FromOwnerWSID` so the waiter can follow the existing move. The new owner's first child-by-name lookup may return 404 because the projector creates the destination entry asynchronously.

A `Completed` no-op reports the owner observed by this call. For example, if B currently owns the workspace and a previously accepted B-to-C move has yet to switch the descriptor, requesting B returns HTTP 200 with `Completed`. The B-to-C move continues.

### The projector changes ownership and publishes completion

```text
[ap.sys.InvokeCreateWorkspaceID]
  -> [(Child workspace)]: load receipt by the record ID from the triggering event
  -> [(Destination profile)]: attach pending child and obtain its local record ID
  -> [(Allocation records)]: register the existing WSID under the new owner
  -> [(Child workspace)]: set the complete owner tuple
  -> [(Allocation records)]: retire the original allocation by saved ID
  -> [(Source parent)]: detach the original child by saved ID
  -> [(Destination profile)]: publish the moved WSID
  -> [(Child workspace)]: acknowledge completion on the receipt
```

The existing projector handles a receipt by issuing commands in order as System. Commands within each partition execute serially. Each step reads its durable records and skips an identical write. A terminal receipt skips the entire event.

| Order | Existing command and destination | Move behavior and replay check |
|---|---|---|
| 1 | `c.sys.InitChildWorkspace` in the new owner's profile | Extend its arguments with `MoveWorkspaceWSID` and `MoveReceiptID`. Check the name locally. Reuse a row with the same origin pair, reject an occupied name, or insert the pending row with the saved creation metadata and origin pair. Return its actual child ID for both insertion and replay. Once step 3 saves that ID, verify the same row on replay. The synchronous name index serves both paths |
| 2 | `c.sys.CreateWorkspaceID` in the destination allocation workspace | Accept the same move fields. Reuse an active allocation matching the new owner tuple, existing workspace WSID and receipt. A different live registration returns a conflict. Under an available key, insert `sys.WorkspaceID` with `WSID=MoveWorkspaceWSID` and the receipt ID. Only ordinary creation calls `GetNextWSID`. Both paths use the synchronous `WorkspaceIDIdx` projector |
| 3 | `c.sys.CreateWorkspace` in the moved workspace | Extend the command with optional `MoveReceiptID`. In move mode require the existing initialized descriptor and verify the receipt, original owner tuple and destination child ID. Update the descriptor’s `OwnerApp`, `OwnerWSID`, `OwnerQName2` and `OwnerID` and save the destination child ID on the receipt in one event. An already matching tuple and receipt succeed. This branch only updates existing records. Ownership becomes effective here |
| 4 | `c.sys.CUD` in the source allocation workspace | Read the saved original allocation by ID and verify its owner and target. Set `sys.IsActive=false` only if still active. A replacement under the same name has a different ID |
| 5 | `c.sys.CUD` in the original parent | Mark its saved matching child row moved and inactive if still attached. Name lookup and creation consult the row referenced by the current index. This releases the old name after step 4 |
| 6 | `c.sys.CUD` in the new owner’s profile | Verify the destination child ID and origin pair, then reuse creation’s `updateOwner` helper to set public `WSID` to the existing workspace WSID and `WSError=""`. Skip an identical publication. This is the waiter’s success signal |
| 7 | `c.sys.CUD` in the moved workspace | Mark the triggering receipt `Completed` after publication succeeds. Replay checks the destination row and updates the saved receipt by ID only while pending |

The insert projectors dispatch on the stored data. `InvokeCreateWorkspaceID` skips provisioning for a `ChildWorkspace` with a move receipt. `InvokeCreateWorkspace` skips provisioning for a `WorkspaceID` with a move receipt because the receipt handler already calls step 3. Missing or zero move fields select the existing creation path, including login profile creation. `InitializeWorkspace` still runs on descriptor insertion. A move reuses the WSID, documents and workspace log. [Creation projectors and updateOwner](../../../../pkg/sys/workspace/impl.go) · [Projector declarations](../../../../pkg/sys/sys.vsql)

Move fields are internal to System writes. Validate paired fields where both are required. A populated marker must refer to an accepted receipt for this target and destination. Apply the same restrictions to generic CUD writes of move metadata and the receipt. Ordinary callers retain their existing creation permissions. The receipt ID is a local record reference. The caller supplies only `FromOwnerWSID` and `ToOwnerWSID` to `ChangeWorkspaceOwner`.

### A caller waits through a restart or a lost response

```text
*Client
  -> [/q.sys.QueryChildWorkspaceByName/]: in the new owner's profile, returned WSName
      -> [(Destination profile)]: look up the indexed child row
      -> out: 404 before attachment, zero WSID while pending, moved WSID after publication
  -> [/q.sys.SqlQuery/]: in the moved workspace, when the destination lookup is unresolved
      -> [(Child workspace)]: select LatestOwnerChange from the descriptor, then select that receipt by ID
      -> out: accepted, completed or failed, with WSError on failure
```

After acceptance, poll `q.sys.QueryChildWorkspaceByName` in `ToOwnerWSID` with the returned `WSName`. The System caller uses these rules:

| Destination lookup | Waiter action |
|---|---|
| HTTP 404 indicating the child name is absent | Treat the first and subsequent misses before attachment as pending. Check the receipt in the moved workspace, then retry after the polling delay |
| HTTP 200, `WSID=0` and empty `WSError` | Attachment may be visible before publication. Check the receipt, then retry |
| HTTP 200, `MoveWorkspaceWSID` and public `WSID` both equal the routed workspace, with empty `WSError` | Return success, including on the first poll. Publication follows retirement and detachment at the old owner |
| HTTP 200 for an ordinary creation, a different moved workspace, or a row with an error | A reused name can expose another child’s result. Check the receipt before attributing an outcome to this move |
| Authorization, invalid route or another unexpected error | Surface the error. Only a child-name miss counts as a pending 404 |

Start the waiter only for an `Accepted` response. For an unresolved lookup, use the existing `q.sys.SqlQuery` in the moved workspace as System. Read `SELECT LatestOwnerChange FROM sys.WorkspaceDescriptor`, then `SELECT FromOwnerWSID, ToOwnerWSID, WSName, Outcome, WSError FROM sys.WorkspaceOwnerChange WHERE ID = <local record ID>` with the ID from the first read. The query already supports both record shapes. Keep the receipt’s read and write privileges restricted to System. [SQL record selection](../../../../pkg/sys/sqlquery/impl_records.go)

Match `ToOwnerWSID` from the request and `FromOwnerWSID` and `WSName` from the command response. A matching `Failed` returns its recorded error immediately, even when the name is absent or belongs to another workspace. While `Accepted`, retry with a delay until the deadline. After `Completed`, repeat the directory lookup once and report if the published link has since disappeared or changed. A different latest request means this move has been superseded.

Extend VIT’s shared `waitForWorkspace` loop with an optional expected moved WSID and the accepted request context. In move mode, permit the child-name 404 at the HTTP layer before calling `SectionRow()`, request the additional result field, compare the exact WSID, and use the receipt fallback above. In the query result, dispatch `AsInt64` by field name so a pending row can return its nonzero `MoveWorkspaceWSID` alongside a zero `WSID`. Creation callers keep their existing field selection, deadline and error handling. [Creation waiter](../../../../pkg/vit/utils.go) · [Query result accessor](../../../../pkg/sys/workspace/impl_childworkspace.go)

If the command response was lost, resend the same `FromOwnerWSID` and `ToOwnerWSID` **to the same moved workspace**. For example, Alice transfers Shop to Bob, but the caller times out waiting for the response. A retry while Bob owns Shop returns HTTP 200 with `Accepted` until the move is acknowledged and `Completed` afterwards.

Now suppose Bob transfers Shop to Carol before the retry arrives. A command accepting only `ToOwnerWSID=Bob` could treat the retry as a fresh transfer from Carol to Bob. With `FromOwnerWSID=Alice`, the retry returns HTTP 409 and Carol keeps Shop. Sending only `ToOwnerWSID=Bob` to the proposed command returns HTTP 400 for the missing `FromOwnerWSID`. If Shop eventually returns to Alice, the same pair can describe a fresh move.

### The projector encounters an execution failure

```text
[ap.sys.InvokeCreateWorkspaceID]
  -> [(Child workspace)]: read the original receipt and actual owner tuple
  -> [(Destination profile)]: check whether this receipt ever attached a child
  -> [(Allocation records)]: retire this attachment's registration if necessary
  -> [(Destination profile)]: release this attachment's failed row if present
  -> [(Child workspace)]: record the failure visible to the System caller
```

On transient storage or federation errors, replay the commands from durable state. An unanswered write may have succeeded. Re-read the descriptor before choosing recovery. If the original tuple is still in effect and a permanent error prevents attachment, record `Failed` and `WSError` on the local receipt. For example, another command may take the destination name between synchronous validation and async attachment. Its row and allocation belong to that other child.

If this request already attached a child and encounters a permanent failure before the descriptor switches, persist the failure reason on the receipt so replay resumes cleanup. Retire only a registration matching the failed attachment's full owner tuple and target WSID. Mark only its own child row failed and inactive, record its `WSError`, and release the name for reuse. After these idempotent writes finish, mark the receipt `Failed`. The operator can then submit a fresh request after correcting the cause. After the descriptor switches, retry the remaining steps towards publication. Record a persistent inconsistency and affected IDs on the receipt for operator repair. The waiter remains pending until replay succeeds or its deadline expires.

## Sequence diagrams

### Validation and acceptance in the moved workspace

```mermaid
sequenceDiagram
    participant C as *Client
    participant A as [/c.sys.ChangeWorkspaceOwner/]
    participant W as [(Child workspace)]
    participant O as [(Source parent)]
    participant D as [(Destination profile)]
    participant R as [(Allocation records)]
    C->>A: ChangeWorkspaceOwner(FromOwnerWSID, ToOwnerWSID) at moved WSID
    A->>W: Read descriptor, name and latest receipt
    A->>D: Check profile eligibility
    alt Current owner equals ToOwnerWSID
        alt Move to this owner is still pending
            A-->>C: 200 Accepted with WSName and FromOwnerWSID from receipt
        else Requested ownership is already in effect
            A-->>C: 200 Completed with WSName
        end
    else Matching move pending before the switch
        A-->>C: 200 Accepted with WSName and FromOwnerWSID from receipt
    else Different move pending
        A-->>C: 409 Conflict
    else Fresh request
        A->>O: Verify expected owner and child record
        A->>D: Check name availability
        A->>R: Check both owner and name allocation mappings
        alt Invalid owner, occupied name or other validation problem
            A-->>C: Immediate error with validation details
        else Valid move
            A->>W: Insert receipt and set latest receipt reference
            A-->>C: 200 Accepted with WSName and FromOwnerWSID from receipt
        end
    end
```

### The new owner sees the child appear and then become ready

```mermaid
sequenceDiagram
    participant C as *Client
    participant Q as [/q.sys.QueryChildWorkspaceByName/]
    participant P as [ap.sys.InvokeCreateWorkspaceID]
    participant W as [(Child workspace)]
    participant D as [(Destination profile)]
    participant R as [(Allocation records)]
    participant O as [(Source parent)]
    C->>Q: Look up WSName at new owner before attachment
    Q->>D: Read child-name index
    Q-->>C: 404 child not found
    Note over P,W: AFTER INSERT ON WorkspaceOwnerChange
    P->>W: Load receipt inserted by this event
    P->>D: InitChildWorkspace with moved WSID and receipt ID
    D-->>P: Destination child record ID
    C->>Q: Poll the same name at new owner
    Q-->>C: 200 with WSID 0 and empty WSError
    P->>R: CreateWorkspaceID for the existing WSID
    P->>W: CreateWorkspace updates descriptor and receipt
    P->>R: CUD retires original allocation by ID
    P->>O: CUD marks original child moved and inactive
    P->>D: CUD publishes existing WSID and empty WSError
    C->>Q: Poll the same name at new owner
    Q-->>C: 200 with exact moved WSID and empty WSError
    P->>W: CUD marks receipt Completed
```

### Failure before attachment and replay after a lost reply

```mermaid
sequenceDiagram
    participant C as *Client
    participant T as [/q.sys.SqlQuery/]
    participant P as [ap.sys.InvokeCreateWorkspaceID]
    participant W as [(Child workspace)]
    participant D as [(Destination profile)]
    participant R as [(Allocation records)]
    participant O as [(Source parent)]
    P->>W: Load receipt by original event record ID
    alt Another child took the destination name after acceptance
        P->>D: InitChildWorkspace with moved WSID and receipt ID
        D-->>P: Name conflict
        P->>W: Verify original tuple and record Failed with reason
        C->>T: Select LatestOwnerChange at moved WSID
        T->>W: Read descriptor singleton
        T-->>C: Local receipt record ID
        C->>T: Select receipt by ID in the same workspace
        T->>W: Read workspace owner change record
        T-->>C: Matching owners, WSName, Failed and WSError
    else Descriptor update succeeded and its reply was lost
        P->>D: Recover existing attachment ID
        P->>R: Verify existing destination registration
        P->>W: Observe new owner tuple and skip descriptor write
        P->>R: Retire original allocation if active
        P->>O: Detach original child if still attached
        P->>D: Publish exact WSID if still pending
        P->>W: Mark receipt Completed
    end
```

## Cross-cutting concerns

### Membership

- Ownership writes affect the directory, allocation, descriptor and change receipt. Invitations are addressed to the child WSID. Pending invitations can be accepted during the move, and an existing member who becomes owner retains their independent membership. Future deactivation follows the new owner tuple. [Invite processing](../../../../pkg/sys/invite/impl_applyinviteevents.go) · [Deactivation routing](../../../../pkg/sys/workspace/impl_deactivate.go)

### Directory visibility

- Every active-child listing excludes moved-out records. The generic collection remains available for reading historical child records. Polling one destination name uses the synchronous child index and its referenced CDoc

### Verification

- Send a request with only `ToOwnerWSID` and verify HTTP 400 with no receipt or projector work, including when the destination already owns the workspace
- For a fresh move to a different owner, call the public command at the moved WSID with a stale expected parent, an occupied name, an allocation-only conflict, inconsistent source links and a failed cross-workspace read. Assert immediate errors for all resolvable failed checks and the absence of an accepted receipt and destination attachment
- Pause the projector before attachment and poll the destination twice. Expect two child-name 404s and a matching `Accepted` receipt at the moved WSID. Resume, observe zero WSID after attachment, then the exact moved WSID with empty `WSError` only after old-link cleanup. Cover completion before the first poll, the wait deadline and an authorization error
- Occupy the destination name after acceptance and before attachment. Verify the System waiter reports the source receipt's failure and the occupying child and allocation are untouched. Exercise a failure after attachment and before the descriptor switches as well
- For a workspace created under B with no receipt, request B twice with a stale expected owner A. Expect HTTP 200, `Completed` and the workspace name both times. Verify that neither call writes a receipt, changes a directory or allocation record, or schedules projector work
- Retry an A-to-B move before attachment, after the descriptor switches, after publication and after acknowledgement. Expect HTTP 200 each time, `Accepted` until acknowledgement and `Completed` afterwards, with one receipt and destination child. During cleanup, also request B with a different valid expected owner and verify the waiter follows the original A-to-B receipt
- While a B-to-C move is pending and B is current, request B and expect HTTP 200 with `Completed`. Let the move finish, then request B with expected owner A and verify HTTP 409
- Replay each move step after a lost reply. Verify the original event still addresses its receipt after name reuse, replacement rows survive cleanup, and the destination has one live allocation. Exercise both allocation-routing cases
- Exercise ordinary child creation, registry login profile creation and old rows without move fields. Verify normal provisioning and the creation waiter. For a move, assert the WSID allocator, template application and workspace initialization never run
- Verify that ordinary callers cannot set move metadata through creation commands or direct CUD, and that only System can read or mutate the receipt. Cover a destination row from an unrelated creation during a move wait
- After publication, check the old parent's 404, reuse of its released name, later deactivation through the new owner tuple and continued invitation acceptance
