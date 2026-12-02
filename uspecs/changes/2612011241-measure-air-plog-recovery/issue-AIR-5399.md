# Implement a read-only Air PLog probe to measure where partition recovery spends its time

- URL: https://untill.atlassian.net/jira/browse/AIR-5399
- ID: AIR-5399
- State: In Progress⚒️
- Author: Denis Gribanov
- Labels: none
- Assignee: Denis Gribanov
- Linked issue: [AOPS-55: Research partition recovery throughput bottleneck](https://untill.atlassian.net/browse/AOPS-55)

## Question to answer

Where did Air Live partition 22 spend **1.94 ms per PLog event** during recovery on 24 November 2026? Reading about 1.67 million events took 54m08s, with more than 54 minutes elapsed before the final event was reapplied. A synthetic in-memory test processed 4,096 sale events in about 13 ms. Live averaged 7.94 s per logical block, with a different, unmeasured event mix. [AOPS-55](https://untill.atlassian.net/browse/AOPS-55)

Build a one-shot `airs-bp measure-plog` command and run it near **Dev Scylla**. Deliver a table showing how much wall time goes to fetching bytes, constructing events, and running the legacy recovery callback. Determine what the data supports about the cost of CUD creates and updates.

**Manual build only.** Keep all instrumentation and tests in local clones with no Git remote. Never push them to GitHub or open a PR. Build, test, and transfer the executable manually. Keep the executable out of GitHub CI/CD, releases, and artifact stores. Attach measurement results to this issue.

## Implement the probe

1. In `untillpro/airs-bp3`, register `measure-plog` in `airsbp3/cli` beside `baseline_schemas`. Follow `NewAirsBP` → `DeclareAirsBP` → `BuildVVM` with in-memory storage to obtain the release-matched `untill/airs-bp` definition, cluster app ID, workspace count, and token factory. Leave the VVM unlaunched. [CLI dispatch](https://github.com/untillpro/airs-bp3/blob/0f79ae210503f02edf3f279dc369a9a0ff2acf85/airsbp3/cli/main.go#L18-L31) · [Build-only example](https://github.com/untillpro/airs-bp3/blob/0f79ae210503f02edf3f279dc369a9a0ff2acf85/airsbp3/cli/impl_baselineschemas.go#L21-L43)
2. Use the Air module’s pinned `voedger/voedger`. Construct a separate `istructsmem.Provide(...)` with an instrumented `IAppStorageProvider` for the target keyspace. Call `provider.New(...)` so decoding uses its persisted QName and container-ID mappings. Open the existing keyspace with a read-only identity. Fail before measurement if schema preparation attempts a write. [Air dependency pin](https://github.com/untillpro/airs-bp3/blob/0f79ae210503f02edf3f279dc369a9a0ff2acf85/go.mod#L12) · [App structs construction](https://github.com/voedger/voedger/blob/111004cb3aef9330bb3f8ac9cb2707d2df9eea92/pkg/istructsmem/impl.go#L74-L94) · [Dictionary preparation](https://github.com/voedger/voedger/blob/111004cb3aef9330bb3f8ac9cb2707d2df9eea92/pkg/istructsmem/appstruct-types.go#L118-L166)
3. Provide a sample `--config` file with placeholder values and instructions for obtaining read-only Dev credentials. Keep the real file outside the checkout and its contents out of logs, command lines, and artifacts. Run one client at a time in the Scylla datacenter. A one-shot process requires no `air-devops` deployment

All modes must read the same ordered offsets at `QUORUM` and fetch the full stored `value` blob. A logical PLog block spans up to 4,096 offsets and can require several Scylla pages. [PLog range reader](https://github.com/voedger/voedger/blob/111004cb3aef9330bb3f8ac9cb2707d2df9eea92/pkg/istructsmem/impl.go#L437-L455)

| Mode | Work performed on each row |
| --- | --- |
| `raw` | Read through `IAppStorage.Read` with a callback that counts rows and blob bytes. Reuse the production reader’s key and bounds for each requested block. Obtain the bounds before I/O, so discovering them requires no extra database scan |
| `decode` | Call the real multi-event `app.Events().ReadPLog(...)`. It constructs the event, including create and update records, before calling the consumer. The consumer only retains the latest event and releases the previous one |
| `legacy-recovery` | Use the same reader and ownership. Reproduce the historical callback in memory. Look up the workspace, inspect CUDs, update its ID generator for created records and IDs in nested ODoc arguments, then advance the workspace WLog and partition PLog offsets |

A historical event’s updated field values are only needed if the final event is reapplied. `ReadPLog` still constructs its CUD records on the way to the callback. Charge that cost to construction. The legacy callback also scans the CUDs to find creates, which belongs to callback time.

In both decoded modes, release the last retained event exactly once on success, error, or cancellation. Stop before final-event reapplication or checkpoint writes. The historical callback defines the workload for AOPS-55. The newer checkpoint-tail and initial-checkpoint scans do different work. Record the Voedger revision so the ownership change in PR #4687 can be distinguished from evidence about throughput. [Legacy callback](https://github.com/voedger/voedger/blob/ccb5e6a80f780278898d17a81c4c3c5ad4b40e87/pkg/processors/command/impl.go#L368-L428) · [PR #4687](https://github.com/voedger/voedger/pull/4687)

## Measure time, CPU, and allocations

Time the scan after schema and connection setup through the final release. Keep formatting, profile writes, and forced garbage collections outside the timed interval. For each decoded block, time the synchronous calls below in the same pass. [Scylla scanner loop](https://github.com/voedger/voedger/blob/111004cb3aef9330bb3f8ac9cb2707d2df9eea92/pkg/istorage/cas/impl.go#L260-L279)

| Wall time | What the measurement includes |
| --- | --- |
| Storage read − sum of storage row callbacks | Query and page waits, driver/scanner work, copying blobs, and scheduling delays. This bucket alone cannot isolate Scylla server latency |
| Sum of storage row callbacks − sum of event consumer callbacks | Event construction, binary decoding, argument and CUD materialization, and reader bookkeeping |
| Sum of event consumer callbacks | The selected consumer’s work, including release of the previous event |

Emit JSONL to stdout and diagnostics to stderr. Write one `kind: "block"` record per logical block and one final `kind: "summary"` record. Include mode, partition, actual first/last offsets, rows, blob bytes, elapsed time, events/s, MiB/s, applicable stage times, and build revisions. Account for the final release once in the run total. Show any elapsed time outside the three nested stages separately when calculating shares. On cancellation or read failure, mark the summary `complete: false` and exit nonzero. Check the context even if the storage iterator returns successfully.

Implement `--characterize-after` as an untimed reread of the same range after the timed scan. Emit separate records for event-size percentiles and **create and update counts separately**, retaining enough detail to compare similarly sized events with different CUD counts. Keep this traversal out of baseline timings and profiles.

Use `--profile=none` by default. Capture files with Go’s `runtime/pprof` API inside the process. Analyze them later with `go tool pprof`. [Go profiling API](https://pkg.go.dev/runtime/pprof) · [Go memory counters](https://pkg.go.dev/runtime#MemStats)

* **CPU** — `--profile=cpu` starts `pprof.StartCPUProfile` just before the scan and calls `pprof.StopCPUProfile` after final release, including on cancellation. Flush before closing `cpu.pprof`. Report sampled client CPU ms and elapsed wall ms per 1,000 events
* **Heap** — `--profile=heap` writes `heap-before.pprof` and `heap-after.pprof` with `pprof.WriteHeapProfile`, after initialization and after final release respectively. Call `runtime.GC()` before each snapshot and use the default allocation sampling rate. Use `alloc_space` and `alloc_objects` for allocation churn and `inuse_space` for retained heap. Measure RSS separately if reporting peak process memory
* **Allocation totals** — read `runtime.MemStats` immediately around the scan. Report deltas in `TotalAlloc` and `Mallocs` per event actually read. For an empty range, report zero rows and leave per-event rates undefined

## Build and transfer manually

Use one Bash session on Linux or WSL2 matching the Dev host’s CPU architecture, with the Go toolchain declared in `go.mod` and access to private dependencies. Set `AIR_SRC` to an existing local Air checkout and `AIR_REF` to the release tag or commit matching the target schema. Create the isolated clone **before editing**.

```bash
set -euo pipefail
: "${AIR_SRC:?Set AIR_SRC to the path of your existing airs-bp3 checkout}"
: "${AIR_REF:?Set AIR_REF to the Air tag or commit matching the target schema}"
AIR_BASE=$(git -C "$AIR_SRC" rev-parse --verify "${AIR_REF}^{commit}")
WORK=$(mktemp -d "$HOME/air-plog-XXXXXX")
git clone --no-hardlinks --no-checkout "$AIR_SRC" "$WORK/airs-bp3"
cd "$WORK/airs-bp3"
git remote remove origin
git switch --detach "$AIR_BASE"
test -z "$(git remote)"
```

Implement and test in this clone. For CLI-only changes, commit the source and tests locally with `git add -- airsbp3/cli` and `git commit -m "Add local PLog measurement probe"`. If Voedger edits are necessary, repeat the no-remote clone procedure at the pinned revision in `$WORK/voedger`, commit there locally, and run `go mod edit -replace=github.com/voedger/voedger=../voedger` from `$WORK/airs-bp3`. Commit the module change locally as well.

Set `MEASURE_HOST` to the Dev SSH destination and `MEASURE_DIR` to an existing absolute directory there. Build the optimized executable once. Keep the workstation copy for offline analysis.

```bash
test -z "$(git remote)"
test -z "$(git status --porcelain)"
BUILD="$WORK/build"
mkdir -p "$BUILD"
export GOWORK=off
go test -mod=readonly ./airsbp3/cli
go build -mod=readonly -buildvcs=true -o "$BUILD/airs-bp" ./airsbp3/cli
{
  printf 'Air base: %s\nProbe commit: %s\n' "$AIR_BASE" "$(git rev-parse HEAD)"
  go list -m github.com/voedger/voedger
  if [[ -d "$WORK/voedger/.git" ]]; then
    printf 'Local Voedger commit: %s\n' "$(git -C "$WORK/voedger" rev-parse HEAD)"
  fi
  go version -m "$BUILD/airs-bp"
} > "$BUILD/build-info.txt"
(cd "$BUILD" && sha256sum airs-bp > airs-bp.sha256)
scp "$BUILD"/{airs-bp,airs-bp.sha256,build-info.txt} "${MEASURE_HOST:?}:${MEASURE_DIR:?}/"
```

## Run the Dev measurements

On the measurement host, open Bash in the transfer directory. Set `PLOG_CONFIG` to the provisioned read-only file. The example uses partition 22. **0, 204, and 404 are zero-based starting block numbers.** With four blocks per sample they select blocks 0–3, 204–207, and 404–407. For shorter Dev histories, edit `PARTITION` and `starts` to select three populated, nonoverlapping early, middle, and late ranges and record them.

| Series | Invocations | Use |
| --- | --- | --- |
| First observed read | 3 | One `legacy-recovery` scan per range. Keep these separate because initial cache state is unknown |
| Timing comparison | 27 | Three modes × three ranges × three repeats. Rotate mode order. After the last timed `decode` for each range, characterize that range in the same invocation |
| Profiles | 6 | One CPU run and one heap run per mode on the middle range. Use unprofiled repeats for throughput |

**36 bounded invocations in total.** Each writes its own `results.jsonl` and `stderr.log`. The script prints the result directory and stops at the first failed command.

```bash
set -euo pipefail
sha256sum -c airs-bp.sha256
BIN="$PWD/airs-bp"
PLOG_CONFIG="${PLOG_CONFIG:-/run/secrets/measure-plog-dev.yaml}"
PARTITION=22
starts=(0 204 404)
middle=${starts[1]}
mkdir -p "$PWD/artifacts/AOPS-55"
OUT=$(mktemp -d "$PWD/artifacts/AOPS-55/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
cp build-info.txt airs-bp.sha256 "$OUT/"
printf 'Results: %s\n' "$OUT"

run() {
  local group=$1 start=$2 mode=$3 profile=$4
  shift 4
  local dir="$OUT/$group/block-$start/$mode"
  mkdir -p "$dir"
  "$BIN" measure-plog --config "$PLOG_CONFIG" --partition "$PARTITION" \
    --first-block "$start" --blocks 4 --mode "$mode" \
    --profile "$profile" --profile-dir "$dir" "$@" \
    >"$dir/results.jsonl" 2>"$dir/stderr.log"
}

orders=("raw decode legacy-recovery" "decode legacy-recovery raw" "legacy-recovery raw decode")
for start in "${starts[@]}"; do
  run first-read "$start" legacy-recovery none
  for i in "${!orders[@]}"; do
    for mode in ${orders[i]}; do
      extra=()
      if [[ $i == 2 && $mode == decode ]]; then extra+=(--characterize-after); fi
      run "repeat-$((i+1))" "$start" "$mode" none "${extra[@]}"
    done
  done
done
for mode in raw decode legacy-recovery; do
  run profile-cpu "$middle" "$mode" cpu
  run profile-heap "$middle" "$mode" heap
done
```

## Collect and interpret results

Continue in the same shell. Extract the 27 completed timing summaries and archive the result directory, which includes first-read timings, diagnostics, profiles, build details, and the executable checksum.

```bash
jq -c 'select(.kind == "summary" and .complete == true)' \
  "$OUT"/repeat-*/block-*/*/results.jsonl > "$OUT/timing-summaries.jsonl"
test "$(wc -l < "$OUT/timing-summaries.jsonl")" -eq 27
tar -C "$(dirname "$OUT")" -czf "$OUT.tar.gz" "$(basename "$OUT")"
```

Read the profiles on the measurement host or copy the archive to a workstation. On a workstation, extract it, set `OUT` to the extracted directory, `BIN` to the matching executable, and `middle` to the actual middle starting block. The five commands below reuse files already captured. **They read only the saved profiles. All five reports are available after capture without another 54-minute recovery.** Change `mode` to inspect each of the three modes. [pprof profile comparison](https://github.com/google/pprof/blob/main/doc/README.md#comparing-profiles)

```bash
mode=decode
cpu="$OUT/profile-cpu/block-$middle/$mode/cpu.pprof"
heap="$OUT/profile-heap/block-$middle/$mode"
go tool pprof -top "$BIN" "$cpu"
go tool pprof -top -cum "$BIN" "$cpu"
go tool pprof -top -alloc_space -base "$heap/heap-before.pprof" "$BIN" "$heap/heap-after.pprof"
go tool pprof -top -alloc_objects -base "$heap/heap-before.pprof" "$BIN" "$heap/heap-after.pprof"
go tool pprof -top -inuse_space -diff_base "$heap/heap-before.pprof" "$BIN" "$heap/heap-after.pprof"
```

## Acceptance criteria

* Local tests exercise the real multi-event reader on a partial block and across a block boundary. Verify identical ordered offsets, row counts, and bytes across modes, release on all exit paths, read-only behavior, and incomplete results on failure or cancellation
* Attach `$OUT.tar.gz` to this issue. Include the Dev host, Scylla datacenter, partition and ranges, Air and Voedger revisions, and binary checksum. Provide a worked example interpreting one block, and report the three first-read timings separately
* Put a nine-row comparison table in Jira, one row per range and mode. Show actual offsets, rows and bytes, median elapsed time of the three repeats, min–max, events/s, MiB/s, and stage shares. Verify the modes covered identical data. For the profiled range, add CPU and wall ms per 1,000 events, allocated bytes and objects per event, retained-heap change, and top functions. If CPU samples are sparse, repeat the CPU series on a larger documented range
* Identify the largest stage and its share of elapsed time. State how close Dev `legacy-recovery` came to Live’s 1.94 ms/event. If storage dominates, collect physical page counts, rows per page, fetch durations, and retries on the same ranges. Use same-interval server metrics for claims about Scylla CPU. If construction dominates, use CPU/allocation profiles and size-matched create/update data. State what explains the gap and which specific measurement is still needed if the evidence is inconclusive
