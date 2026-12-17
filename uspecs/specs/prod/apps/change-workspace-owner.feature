Feature: Child workspace owner change

  System or a WorkspaceOwner moves an existing child workspace to another parent
  workspace. The child workspace keeps its WSID, name and data. Access inherited
  from the parent moves to the new parent.

  Glossary:
    Owner change: One accepted request to move a child workspace to a new parent.
      It runs asynchronously after the request is accepted.

    Owner change document: The sys.WorkspaceOwnerChange document in the child
      workspace that stores the status of one owner change. Its ID identifies
      the owner change:
      - In progress: IsDone is false, with or without WSError
      - Completed: IsDone is true and WSError is empty
      - Failed: IsDone is true and WSError is not empty

    Switch: The moment when the child workspace gets its new parent.

    Release: The moment after the switch when the source parent stops holding
      the name of the child workspace.

    Publication: The moment after release when the destination parent starts to
      return the child workspace by name.

  Background:
    Given Workspaces "Reseller A", "Reseller B" and "Reseller C" are active and have the same workspace kind
    And Workspace "Location" is an active child of "Reseller A" with name "loc1"

  Rule: Basic flow

    Scenario: A child workspace moves to another parent and keeps its identity and data
      Given "Location" contains a record and a child workspace "Terminal"
      When System requests "Reseller B" as the new parent of "Location" and the owner change completes
      Then the parent of "Location" is "Reseller B"
      And "Location" has the same WSID, name, record and WLog history as before the request
      And "Terminal" is still a child of "Location"
      And lookup of "loc1" in "Reseller B" returns the WSID of "Location"
      # 404, not 410 Gone: the name is not permanently gone, because "Reseller A" can use it again.
      # Voedger already returns 410 when the called workspace itself is inactive.
      And lookup of "loc1" in "Reseller A" returns "404 Not Found"

    Scenario: An accepted request returns the ID of an owner change in progress
      Given the owner change cannot proceed to the switch yet
      When WorkspaceOwner of "Location" requests "Reseller B" as the new parent
      Then the response status is "200 OK" with Status "Accepted"
      And the response contains the ID of a new owner change document
      And the document with this ID has ToOwnerWSID of "Reseller B", IsDone false and an empty WSError

  Rule: Rejected requests

    Scenario Outline: A request for an owner change that is not allowed is rejected
      When System requests <new parent> as the new parent of <workspace>
      Then the response status is "400 Bad Request"
      And the error message is "<message>"
      And <workspace> has no owner change document

      Examples:
        | workspace      | new parent                                                    | message                                                                    |
        | "Location"     | a pseudo-WSID                                                 | pseudo-WSID is not allowed in ToOwnerWSID                                  |
        | "Location"     | a device profile                                              | a device profile cannot be a parent workspace                              |
        | "Location"     | a user profile                                                | the source and destination parents must have the same workspace kind       |
        | "Location"     | a workspace in another cluster                                | the child and both parents must belong to the same application and cluster |
        | "Location"     | a descendant of "Location" with the same kind as "Reseller A" | a workspace cannot have itself or one of its descendants as its parent     |
        | a user profile | "Reseller B"                                                  | only a child workspace can change its parent                               |

    Scenario Outline: A valid request is rejected when the state of a workspace blocks the owner change
      Given <state>
      When System requests "Reseller B" as the new parent of "Location"
      Then the response status is "409 Conflict"
      And the error message is "<message>"
      And the parent of "Location" is still "Reseller A"
      And "Location" has no owner change document

      Examples:
        | state                                                               | message                                                                  |
        | "Reseller B" has an active child workspace named "loc1"             | the destination parent already has a child workspace named loc1          |
        | deactivation of "Reseller B" has started                            | the destination parent is being deactivated                              |
        | deactivation of "Location" has started                              | the child workspace is being deactivated                                 |
        | the child record of "Location" in "Reseller A" has a different WSID | the child record in the source parent does not match the child workspace |

  Rule: Repeated and competing requests

    Scenario Outline: Requests during an owner change depend on the requested parent
      Given an owner change of "Location" from "Reseller A" to "Reseller B" is in progress <progress>
      When System sends these requests for "Location" in order:
        | request | new parent |
        | 1       | Reseller B |
        | 2       | Reseller A |
        | 3       | Reseller C |
      Then the responses are:
        | request | status       | Status or error message                               |
        | 1       | 200 OK       | Accepted                                              |
        | 2       | 409 Conflict | another owner change of this workspace is in progress |
        | 3       | 409 Conflict | another owner change of this workspace is in progress |
      And each response contains the ID of the owner change in progress
      And "Location" has exactly one owner change document

      Examples:
        | progress                      |
        | before the switch             |
        | after the switch              |
        | while a failure is cleaned up |

    Scenario Outline: A request for the current parent changes nothing
      Given <history>
      When System requests "<current parent>" as the new parent of "Location"
      Then the response status is "200 OK" with Status "Completed" and <owner change ID>
      And the last WLog offset of "Location" does not change

      Examples:
        | history                                                    | current parent | owner change ID                      |
        | "Location" has had no owner change                         | Reseller A     | no owner change document ID          |
        | an owner change of "Location" to "Reseller B" is completed | Reseller B     | the ID of the completed owner change |

    # Not a duplicate of the scenario about requests during an owner change. That one shows that no second owner change starts.
    # This one shows that a failed owner change can be tried again, that a workspace can return to its previous parent,
    # and that the status of the previous owner change stays readable.
    Scenario Outline: A new owner change can start after the previous one ends
      Given <previous owner change>
      When System requests "<new parent>" as the new parent of "Location" and the owner change completes
      Then the parent of "Location" is "<new parent>"
      And "Location" has two owner change documents with different IDs
      And the document of the previous owner change still has IsDone true and <WSError>

      Examples:
        | previous owner change                                                                                   | new parent | WSError           |
        | an owner change of "Location" to "Reseller B" is completed                                              | Reseller A | an empty WSError  |
        | an owner change of "Location" to "Reseller B" failed because "loc1" was taken, and "loc1" is free again | Reseller B | its saved WSError |

    Scenario: Simultaneous owner changes do not create a cycle
      Given Workspaces "East" and "West" are children of "Region"
      And "Region", "East" and "West" have the same workspace kind
      When System requests "West" as the new parent of "East" and "East" as the new parent of "West" at the same time
      Then at most one of the owner changes completes
      And following the parents from "East" and from "West" reaches "Region"

  Rule: Access before and after the switch

    Scenario Outline: Access through a parent follows the switch
      Given Client has a token, issued before the request, that gives WorkspaceOwner in all workspaces owned by "<parent>"
      And an owner change of "Location" from "Reseller A" to "Reseller B" is in progress <progress>
      When Client reads the owner change document by ID
      Then the response status is "<status>"

      Examples:
        | parent     | progress          | status        |
        | Reseller A | before the switch | 200 OK        |
        | Reseller B | before the switch | 403 Forbidden |
        | Reseller A | after the switch  | 403 Forbidden |
        | Reseller B | after the switch  | 200 OK        |

    Scenario: A user gets ownership of a child workspace moved to their profile
      Given User Profile of "alice@example.com" owns child Workspace "Shop"
      When System requests User Profile of "bob@example.com" as the new parent of "Shop" and the owner change completes
      Then "bob@example.com" has role WorkspaceOwner in "Shop"
      And "alice@example.com" gets "403 Forbidden" when reading data in "Shop"

    Scenario: Access granted in the workspace itself does not change
      Given "alice@example.com" is a member of "Location"
      And "bob@example.com" has a pending invitation to "Location"
      And Client has an API token issued for "Location"
      When System requests "Reseller B" as the new parent of "Location" and the owner change completes
      Then "alice@example.com" and Client with the API token can still read data in "Location"
      And "bob@example.com" becomes a member of "Location" after accepting the invitation

  Rule: Failure and recovery

    Scenario Outline: The source parent keeps the workspace when the destination changes after acceptance
      Given an owner change of "Location" to "Reseller B" is accepted but has not reserved the name "loc1"
      When <event> and the owner change ends
      Then the owner change document has IsDone true and WSError "<WSError>"
      And the parent of "Location" is still "Reseller A"
      And lookup of "loc1" in "Reseller A" returns the WSID of "Location"
      And <event result>

      Examples:
        | event                                                           | WSError                                                         | event result                                                       |
        | another child workspace named "loc1" is created in "Reseller B" | the destination parent already has a child workspace named loc1 | lookup of "loc1" in "Reseller B" returns the other child workspace |
        | WorkspaceOwner of "Reseller B" requests its deactivation        | the destination parent is being deactivated                     | "Reseller B" becomes inactive                                      |

    Scenario Outline: An interrupted owner change finishes after a restart
      Given an owner change of "Location" to "Reseller B" is interrupted <interruption>
      When VAOperator restarts the VVM and the owner change ends
      Then the same owner change document has IsDone true and <WSError>
      And the parent of "Location" is "<parent>"
      And exactly one active child record and one active name allocation exist for "Location"

      Examples:
        | interruption                                    | WSError           | parent     |
        | after the name is reserved in "Reseller B"      | an empty WSError  | Reseller B |
        | after the switch                                | an empty WSError  | Reseller B |
        | while a failure before the switch is cleaned up | the saved WSError | Reseller A |

    Scenario: A temporary error delays the owner change but does not fail it
      Given an owner change of "Location" to "Reseller B" is accepted
      When requests to "Reseller B" fail with "503 Service Unavailable" for a time and then succeed
      Then the owner change document has IsDone false and an empty WSError while the requests fail
      And an ERROR log at stage "ap.error" identifies "Location", the owner change document ID and the failed operation
      And the owner change completes with "Reseller B" as the parent of "Location"

  Rule: Name lookup and reuse

    Scenario Outline: Lookup by name follows the progress of the owner change
      Given an owner change of "Location" from "Reseller A" to "Reseller B" is in progress <progress>
      When Client looks up "loc1" in "Reseller A" and in "Reseller B"
      Then the lookup in "Reseller A" returns <source result>
      And the lookup in "Reseller B" returns <destination result>

      Examples:
        | progress                             | source result          | destination result |
        | after the switch and before release  | the WSID of "Location" | "404 Not Found"    |
        | after release and before publication | "404 Not Found"        | "404 Not Found"    |

    Scenario Outline: A name becomes available when no active child workspace holds it
      Given <history>
      When WorkspaceOwner creates a child workspace named "loc1" in "<parent>"
      Then lookup of "loc1" in "<parent>" returns the WSID of the new child workspace after its initialization

      Examples:
        | history                                                                                | parent     |
        | "Location" is deactivated                                                              | Reseller A |
        | an owner change of "Location" to "Reseller B" has passed release                       | Reseller A |
        | an owner change of "Location" to "Reseller B" failed after it reserved the name "loc1" | Reseller B |

    Scenario: A child workspace cannot be created with a name reserved by an owner change
      Given an owner change of "Location" to "Reseller B" has reserved the name "loc1"
      When WorkspaceOwner creates a child workspace named "loc1" in "Reseller B"
      Then the response status is "409 Conflict"
      And the error message is "the name loc1 is reserved by an owner change in progress"

  Rule: Workspace deactivation

    Scenario Outline: A workspace that takes part in an owner change cannot be deactivated
      Given an owner change of "Location" from "Reseller A" to "Reseller B" is in progress <progress>
      When WorkspaceOwner of "<workspace>" requests its deactivation
      Then the response status is "409 Conflict"
      And the error message is "the workspace takes part in an owner change in progress"
      And "<workspace>" is still active

      Examples:
        | workspace  | progress                                         |
        | Location   | before the switch                                |
        | Reseller A | before the switch                                |
        | Reseller B | after the name is reserved and before the switch |
        | Reseller B | after release and before publication             |

    Scenario: The source parent can be deactivated after it releases the child workspace
      Given an owner change of "Location" from "Reseller A" to "Reseller B" has passed release
      When WorkspaceOwner of "Reseller A" requests its deactivation
      Then "Reseller A" becomes inactive
      And the owner change completes with "Reseller B" as the parent of "Location"

    Scenario: Deactivation after an owner change affects only the current parent
      Given an owner change of "Location" from "Reseller A" to "Reseller B" is completed
      And a new child workspace named "loc1" exists in "Reseller A"
      When WorkspaceOwner of "Location" requests its deactivation
      Then "Location" becomes inactive
      And lookup of "loc1" in "Reseller B" returns "404 Not Found"
      And lookup of "loc1" in "Reseller A" returns the WSID of the new child workspace

  Rule: Protected owner data

    Scenario Outline: Owner data cannot be changed directly even by System
      Given an owner change of "Location" from "Reseller A" to "Reseller B" is completed
      When System <operation> through c.sys.CUD
      Then the response status is "403 Forbidden"
      And the error message is "<message>"
      And the parent of "Location", its child records in both parents and the owner change document do not change

      Examples:
        | operation                                             | message                                                                               |
        | updates OwnerWSID in the descriptor of "Location"     | the owner of a workspace can be changed only by c.sys.InitiateWorkspaceOwnerChange    |
        | updates IsDone in the owner change document           | the owner change document cannot be changed directly                                  |
        | reactivates the released child record in "Reseller A" | the child record cannot be reactivated because the child workspace has another parent |
