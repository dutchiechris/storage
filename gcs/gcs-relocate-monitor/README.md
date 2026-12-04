# gcs-relocate-monitor

## Purpose
Script for watching the status of a long-running GCS bucket relocate operation. Created while investigating the GCS Bucket Relocate feature and authoring [Moving GCS Buckets with Bucket Relocation](https://www.beginswithdata.com/2025/10/14/gcs-buckets-relocate/) blog post.

Supports both **standard relocations (with write downtime)** and **no-downtime dual-region relocations** (where `finalizationState` is `NOT_REQUIRED`, byte counters are `-1`/`0`, and overall `progressPercent` is throttled by the 7-day minimum window).

## Usage instructions

1. Start a bucket relocate:
```bash
# Standard relocation (with write downtime)
gcloud storage buckets relocate gs://$BUCKET --location=europe-west1

# No-downtime custom dual-region relocation (shared multi-region code)
gcloud storage buckets relocate gs://$BUCKET --location=eu --placement=europe-west3,europe-west4
```
Copy the operation ID from the `selfLink` / `name` output (e.g., `CiQxOTI1OWYyOS00ZjBmLTRjNzEtYjAzMC0wMjZlMGI5ZWI1MDUQBQ`).

2. Run the monitor script:
```bash
./gcs_relocate_monitor.sh [OPTIONS] BUCKET_NAME OPERATION_ID
```

### Options
- `-p, --project PROJECT_ID`: Pass `--project` explicitly to `gcloud` commands.
- `-i, --interval SECONDS`: Polling interval in seconds (default: `5`; consider `30` or `60` for 7-day no-downtime moves).
- `-c, --csv FILE`: Append every LRO/placement change event to a CSV file for later analysis.

### Examples

#### No-Downtime Dual-Region
```text
$ ./gcs_relocate_monitor.sh my-dr-bucket CiQxOTI1...
Monitoring GCS operation: projects/_/buckets/my-dr-bucket/operations/CiQxOTI1...
Polling every 5 seconds (output on LRO or bucket placement changes)
Mode: No-downtime relocation (EU -> EU; finalizationState=NOT_REQUIRED, byte counters N/A, 7-day min)
Relocation: EUROPE-WEST3,EUROPE-WEST8 -> EUROPE-WEST3,EUROPE-WEST4
________________________________________________________________________________________________________________________________________
Timestamp (Elapsed)                  |State      |Job% |7d%  |Objects                 |Wave Rate     |Placement
                                     |           |     |     |%    (done/total)       |(obj/s)       |(data_locations)
2026-12-04 13:23:21 UTC (00:05:18)   |SYNCING    |0%   |0%   |0%   (0/0)              |-             |EUROPE-WEST3,EUROPE-WEST4
2026-12-04 13:25:21 UTC (00:07:18)   |SYNCING    |0%   |0%   |0%   (0/0)              |0.0 obj/s     |EUROPE-WEST3,EUROPE-WEST4
2026-12-04 13:29:22 UTC (00:11:19)   |SYNCING    |0%   |0%   |0%   (0/104810)         |0.0 obj/s     |EUROPE-WEST3,EUROPE-WEST4
2026-12-04 13:44:27 UTC (00:26:24)   |SYNCING    |0%   |0%   |0%   (0/104810)         |0.0 obj/s     |EUROPE-WEST3,EUROPE-WEST4
2026-12-04 14:00:56 UTC (00:42:53)   |SYNCING    |0%   |0%   |0%   (0/104810)         |0.0 obj/s     |EUROPE-WEST3,EUROPE-WEST4
2026-12-04 15:28:31 UTC (02:10:28)   |SYNCING    |0%   |1%   |0%   (0/104810)         |0.0 obj/s     |EUROPE-WEST3,EUROPE-WEST4
2026-12-04 16:31:09 UTC (03:13:06)   |SYNCING    |0%   |1%   |0%   (0/104810)         |0.0 obj/s     |EUROPE-WEST3,EUROPE-WEST4
2026-12-04 16:33:25 UTC (03:15:22)   |SYNCING    |0%   |1%   |0%   (0/104810)         |0.0 obj/s     |EUROPE-WEST3,EUROPE-WEST4
2026-12-04 16:35:25 UTC (03:17:22)   |SYNCING    |0%   |1%   |0%   (0/104810)         |0.0 obj/s     |EUROPE-WEST3,EUROPE-WEST4
```

#### Downtime Region to Region
```text
$ ./gcs_relocate_monitor.sh my-regional-bucket CiQxZDkw...
Monitoring GCS operation: projects/_/buckets/my-regional-bucket/operations/CiQxZDkw...
Polling every 5 seconds (output on LRO or bucket placement changes)
Mode: Standard relocation — With write downtime (EUROPE-WEST3 -> EUROPE-WEST4)
Relocation: EUROPE-WEST3 -> EUROPE-WEST4
________________________________________________________________________________________________________________________________________
Timestamp (Elapsed)                  |Status                   |Job% |Objects                 |Capacity GiB          |Placement
                                     |                         |     |%    (done/total)       |%    (done/total)     |(data_locations)
2026-12-04 15:29:17 UTC (00:00:05)   |WAITING_ON_SYNC (SYNCING)|0%   |0%   (0/0)              |0%   (0.00/0.00)      |EUROPE-WEST3
2026-12-04 15:36:29 UTC (00:07:17)   |WAITING_ON_SYNC (SYNCING)|0%   |0%   (0/0)              |0%   (0.00/0.00)      |EUROPE-WEST3
*** ESTIMATED WRITE DOWNTIME: 02:00:26 (7226s) ***
2026-12-04 15:41:01 UTC (00:11:49)   |READY (SYNCING)          |0%   |0%   (0/104800)         |0%   (0.00/102.34)    |EUROPE-WEST3
*** ESTIMATED WRITE DOWNTIME: 02:00:12 (7212s) ***
2026-12-04 15:43:01 UTC (00:13:49)   |READY (SYNCING)          |53%  |53%  (55822/104800)     |53%  (54.51/102.34)   |EUROPE-WEST3
*** ESTIMATED WRITE DOWNTIME: 02:00:00 (7200s) ***
2026-12-04 15:47:16 UTC (00:18:04)   |READY (SYNCING)          |99%  |100% (104800/104800)    |100% (102.34/102.34)  |EUROPE-WEST3
*** WRITES BLOCKED at 2026-12-04 15:50:00 UTC (elapsed 00:20:48; lock expires by 2026-12-05 03:49:59 UTC) ***
2026-12-04 15:50:00 UTC (00:20:48)   |RUNNING (FINALIZING)     |99%  |100% (104800/104800)    |100% (102.34/102.34)  |EUROPE-WEST3
2026-12-04 16:11:30 UTC (00:42:18)   |RUNNING (FINALIZING)     |99%  |100% (104800/104800)    |100% (102.34/102.34)  |EUROPE-WEST3
*** LOCATION CHANGED at 2026-12-04 16:12:00 UTC (elapsed 00:42:48): EUROPE-WEST3 -> EUROPE-WEST4 ***
2026-12-04 16:12:00 UTC (00:42:48)   |RUNNING (FINALIZING)     |99%  |100% (104800/104800)    |100% (102.34/102.34)  |EUROPE-WEST4
2026-12-04 16:20:02 UTC (00:50:50)   |RUNNING (FINALIZING)     |99%  |100% (104800/104800)    |100% (102.34/102.34)  |EUROPE-WEST4
*** WRITES UNBLOCKED at 2026-12-04 16:27:04 UTC (elapsed 00:57:52; blocked duration: 00:37:04) ***
2026-12-04 16:27:04 UTC (00:57:52)   |FINALIZED (SUCCEEDED)    |100% |100% (104800/104800)    |100% (102.34/102.34)  |EUROPE-WEST4
2026-12-04 16:32:05 UTC (01:02:53)   |FINALIZED (SUCCEEDED)    |100% |100% (104800/104800)    |100% (102.34/102.34)  |EUROPE-WEST4
________________________________________________________________________________________________________________________________________
Operation completed successfully.
Relocation Summary:
  Relocation   : EUROPE-WEST3 -> EUROPE-WEST4
  State        : SUCCEEDED (finalization: FINALIZED)
  Started      : 2026-12-04 15:29:12 UTC
  Ended        : 2026-12-04 16:32:05 UTC
  Total elapsed: 01:02:53 (3773s)
  Objects      : 104800/104800
  Capacity     : 102.34/102.34 GiB
To view the raw output of this operation, run:
gcloud storage operations describe projects/_/buckets/my-regional-bucket/operations/CiQxZDkw...
```