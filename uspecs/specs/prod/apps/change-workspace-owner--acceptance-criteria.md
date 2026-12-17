# Acceptance criteria for a workspace owner change

## 1. Ownership, discovery and completion

The [owner change](./change-workspace-owner--td.md#operations-and-results) keeps the child WSID (`Moving WSID`) and name.

- **Reservation.** The destination `sys.ChildWorkspace` has `WSID=0`. `ChildWorkspaceIdx` identifies the reservation, but lookup gives HTTP 404. The destination `sys.WorkspaceID` and `WorkspaceIDIdx` identify `Moving WSID`
- **Switch.** One event updates `sys.WorkspaceDescriptor`. It sets `OwnerApp` to the application on the route, `OwnerWSID` to `DstWSID`, `OwnerQName2` to `sys.ChildWorkspace` and `OwnerID` to the destination child record ID
- **Publication.** The projector deactivates the source allocation and then the source `sys.ChildWorkspace` by ID. Lookup ignores deactivated records. The destination child record then gets `WSID=Moving WSID`

**Completion** occurs only when the descriptor, destination links and indexes agree and the two source records have `sys.IsActive=false`. The client reads [`wdoc.sys.WorkspaceOwnerChange`](./change-workspace-owner--td.md#procedure-to-read-the-status) by ID through `q.sys.SqlQuery`. Success means `IsDone=true` and an empty `WSError`.

## 2. Validation and authorization

- System and `WorkspaceOwner` at `Moving WSID` can call `c.sys.InitiateWorkspaceOwnerChange` and read status. Only System can advance the attempt
- The client supplies only `ToOwnerWSID`. Voedger reads `SrcWSID` from `OwnerWSID` and validates the source links. At the switch, all four owner fields must agree with the initial values
- The [child and parents](./change-workspace-owner--td.md#workspace-kind-and-state) must be active and initialized in the same application and cluster. Conflicting deactivation gives HTTP 409. Parents must be user profiles or child workspaces of the same registered kind. The destination name and allocation must be free
- Before acceptance and at the switch, Voedger examines the destination parent chain. It rejects chains with `Moving WSID`, repeated WSIDs, broken links or concurrent owner changes
- At the switch, [inherited access](./change-workspace-owner--td.md#access-at-the-switch) ends through the source and starts through the destination, even for earlier tokens. Explicit grants, memberships and workspace API tokens keep their scope. Expiration and revocation rules stay the same

## 3. Idempotency, concurrency and recovery

`UNIQUE(WSID)` permits one active attempt. A [retry for the same destination](./change-workspace-owner--td.md#decision-for-each-request) gets the same `WDocWorkspaceOwnerChangeID`. The projector reads the records again and completes only unfinished steps. A different destination gives HTTP 409 `OwnerChangeInProgress`. After success, the same request gives `Completed` without a write.

**Before the switch**, [`BeginAbort`](./change-workspace-owner--td.md#permanent-error-before-the-switch) records a permanent error and blocks reservation, registration and the switch. Each cancellation uses the same queue as its insert. Earlier inserts finish first. Later inserts see the error and stop.

The two receivers must confirm cleanup. The source links and owner fields must agree with the initial data. Only then can `Fail` release the attempt for replacement. Receivers reject callbacks for completed or superseded attempts.

**After the switch**, the projector retries until publication and verification succeed.
