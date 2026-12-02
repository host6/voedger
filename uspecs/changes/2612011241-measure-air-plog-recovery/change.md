---
change_id: 2612011241-measure-air-plog-recovery
type: feat
issue_url: https://untill.atlassian.net/jira/browse/AIR-5399
domains: [prod]
scope: [apps, storage, observability]
---

# Change request: Read-only Air partition recovery probe

Refs:

- [AIR-5399: Implement a read-only Air PLog probe to measure where partition recovery spends its time](./issue-AIR-5399.md)

For implementation scope, workspace setup and command-line usage, follow this change request. The linked Jira snapshot supplies the measurement protocol and reporting criteria.

## Why

On 24 November 2026, Air Live partition 22 took 54m08s to read about 1.67 million PLog events before reapplying the final event, averaging 1.94 ms per event. The in-memory benchmark used a different event mix. Measurements on Dev Scylla would show how much time fetching bytes, constructing events and running the historical recovery callback each contribute under the Dev workload.

## What

- The engineer builds the one-shot Air CLI probe manually and runs it on a host with access to Dev Scylla, using the existing Air command-line options and a read-only identity. Probe source stays on local workspace branches. Credentials stay out of source, logs and measurement artifacts
- The `raw`, `decode` and `legacy-recovery` modes read the same ordered offsets and full stored blobs at `QUORUM`, including for partial blocks and ranges that cross a block boundary. The legacy mode reproduces the historical callback in memory and stops before final-event reapplication or checkpoint writes. A setup operation that requires a write fails before the scan
- Per-block and final JSONL records report actual offsets, rows, bytes, throughput and elapsed time. The decoded modes distinguish storage time, event construction, consumer work and elapsed time outside those stages. On success, error or cancellation, each decoded mode releases the final retained event once and includes that time in the run total. A failed or cancelled scan produces an incomplete summary and a nonzero exit
- Optional CPU and heap profiles and per-event allocation totals quantify client cost. An untimed reread reports event-size percentiles and separate CUD create and update counts so the operator can compare events of similar size
- The Jira report compares three modes across early, middle and late ranges in nine rows, using three unprofiled repeats per row and reporting first reads separately. The attached evidence includes profiles, revisions and the binary checksum. The report compares Dev legacy recovery with Live’s 1.94 ms per event and identifies the largest stage, what the evidence supports about creates and updates, and any measurement still needed

## How

Decisions:

- In Voedger, extract the production multi-event reader’s block bounds and offset reconstruction into one shared PLog range implementation. The Air CLI uses it for raw reads. Block 0 covers valid offsets 1 through 4095 and block 1 starts at 4096. Request the whole logical block even when only one event is stored so decoded modes exercise the range reader
- Register Air’s existing application and Scylla options through the same flag definitions used at startup. Scope the new flags to `measure-plog`: `--partition`, `--first-block`, `--blocks`, `--mode`, `--profile`, `--profile-dir` and `--characterize-after`
- Use the parsed Air settings to declare the application and build its schema in memory. Pass the parsed Scylla settings to a separate read-only connection. Resolve the existing keyspace for `untill/airs-bp` from its persisted application storage descriptor. Fail before timing if the descriptor is missing, pending or records an error. Use the same read-only storage wrapper for schema preparation and scanning
- Keep the legacy workspace state, retained event and measurement counters in the Air CLI. Workspace state and event ownership span the full invocation, including block boundaries. For a middle or late sample, initialize workspace state on first sight within the sample so timing covers only the requested history
- Accumulate numeric block results in memory and serialize them after the measured scan and profile capture. During characterization, associate each row’s stored byte length with its decoded create and update counts by PLog offset, so similarly sized events can be compared without retaining event payloads
- Use the local `AIR-5399-measure-air-plog-recovery` branch in each workspace repository. The manual Air build uses the sibling Voedger checkout. Keep the probe branches unpublished and the executable out of CI, releases and artifact stores

Assumptions:

- The Air schema on the build branch matches the target deployment. Record the actual Air and Voedger revisions used for the manual build

References:

- [Production PLog decoding and single-event cache lookup](../../../pkg/istructsmem/impl.go)
- [Log range calculation at storage block boundaries](../../../pkg/istructsmem/log_iterate.go)
- [Application storage provisioning and metadata writes](../../../pkg/istorage/provider/impl.go)
- [Opening an existing Scylla keyspace and scanning its rows](../../../pkg/istorage/cas/impl.go)
- [Air storage selection during VVM construction](../../../../airs-bp3/airsbp3/impl.go)
- [Air’s Voedger dependency pin](../../../../airs-bp3/go.mod)

## Provisioning and configuration

### Workspace branches and Go module

- [x] Check out `AIR-5399-measure-air-plog-recovery` in both workspace repositories
- [x] Point Air’s Voedger dependency at `../voedger` and verify the resolved directory from Air with `GOWORK=off go list -m -json github.com/voedger/voedger`. See [Air’s module configuration](../../../../airs-bp3/go.mod)

### Running on the measurement host

Use the manually built executable on the host that can reach Scylla. For each run in the [measurement series](./issue-AIR-5399.md#run-the-dev-measurements), pass the host’s usual Air arguments after `measure-plog`. These include `--use-cas`, `--cas-hosts`, `--cas-port`, `--dc` and the existing authentication options. Use an identity with read access to the application storage descriptor and the Air keyspace.

For example, with the existing Air arguments in the Bash array `air_args`, the planned invocation for the first four blocks is

```bash
./airs-bp measure-plog "${air_args[@]}" --partition 22 --first-block 0 --blocks 4 --mode legacy-recovery
```

## Construction

### Voedger storage reads

- [x] Update [istructsmem/log_iterate.go](../../../pkg/istructsmem/log_iterate.go) and [istructsmem/impl.go](../../../pkg/istructsmem/impl.go)
  - Expose the PLog block range calculation and offset reconstruction to Air. Reuse them in the multi-event reader, including its half-open clustering bounds and open upper bound at the end of a block. Keep single-event cache lookup and WLog behavior intact
- [x] Update [provider/impl.go](../../../pkg/istorage/provider/impl.go) and [provider/provide.go](../../../pkg/istorage/provider/provide.go)
  - Add a lookup for existing application storage that reuses the provider’s metadata keyspace naming and descriptor decoding. Open the recorded safe name only for a completed, error-free descriptor. Propagate lookup failures without invoking the normal provisioning path

### Air command and measurements

- [x] Update [airsbp3/impl.go](../../../../airs-bp3/airsbp3/impl.go), [cli/const.go](../../../../airs-bp3/airsbp3/cli/const.go) and [cli/main.go](../../../../airs-bp3/airsbp3/cli/main.go)
  - Share Air’s existing flag registration and validation between startup and the new subcommand. Register the probe-only flags from the How section on the subcommand. Reject invalid or overflowing block ranges and unknown modes before connecting. Dispatch the command with a signal-aware context and propagate errors to the existing nonzero exit path
- [x] Create [cli/measure_plog.go](../../../../airs-bp3/airsbp3/cli/measure_plog.go)
  - Build the Air schema in memory with the VVM unlaunched. Use the existing Scylla options to open the target through Voedger’s lookup. Supply the read-only, instrumented storage to a fresh app structs provider so its dictionaries come from the target keyspace
  - Drive a bounded scan per logical block. Raw mode counts complete blobs using Voedger’s range calculation. Both decoded modes use the multi-event reader and share event ownership for the whole run. In legacy mode, apply the historical callback’s workspace lookup, ID updates and offset advances in memory
  - Reject mutations at the storage boundary. Measure storage reads, row callbacks and event consumers in the same pass. Check cancellation after every read and release the last retained event before stopping the run timer, including on failure
- [x] Create [cli/measure_plog_results.go](../../../../airs-bp3/airsbp3/cli/measure_plog_results.go)
  - Emit the block records and one final summary using the [timing and output contract](./issue-AIR-5399.md#measure-time-cpu-and-allocations). Send diagnostics to stderr. Identify the Air revision from Go build information and the locally replaced Voedger revision from the manual build’s accompanying `build-info.txt`. Mark unavailable revisions explicitly
  - Read allocation counters immediately around the scan through final release. Start optional CPU sampling just before the scan, then stop and flush it after timing ends and before closing the file, including on cancellation. In heap mode, force GC and write each snapshot outside the timed interval. Format JSON after capture
  - After a successful timed scan and profile capture, reread the requested offsets for `--characterize-after`. Emit size percentiles and per-offset blob length, create count and update count as separate characterization records

### Measurement results

- [ ] After the engineer builds and runs the binary on the Scylla-accessible host, report the three first reads separately. Verify equal offsets, rows and bytes across modes, then use the 27 unprofiled summaries for the nine-row comparison and the six profiling runs for CPU and allocation analysis. Include the results archive, one worked block and the comparison with Live in the issue as specified by the [measurement acceptance criteria](./issue-AIR-5399.md#acceptance-criteria)
