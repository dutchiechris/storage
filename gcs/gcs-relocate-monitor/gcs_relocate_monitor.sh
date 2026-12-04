#!/bin/bash

# Monitors a GCS bucket relocation operation by polling both the LRO and bucket
# metadata (data_locations / location / rpo). Displays progress only on changes.
#
# Supports both standard (with write downtime) and no-downtime dual-region
# relocations (where finalizationState=NOT_REQUIRED and byte counters are N/A).
#
# Blog:    https://www.beginswithdata.com/2025/10/14/gcs-buckets-relocate/
# Author:  Chris Madden
#
# Usage: ./gcs_relocate_monitor.sh [OPTIONS] BUCKET_NAME OPERATION_ID

# Check for required dependencies
for dep in jq awk gcloud; do
    if ! command -v "$dep" &> /dev/null; then
        echo "Error: '$dep' is not installed. Please install it to run this script."
        exit 1
    fi
done

usage() {
    cat <<EOF
Usage: $0 [OPTIONS] BUCKET_NAME OPERATION_ID

Options:
  -p, --project PROJECT_ID   GCP project ID to pass to gcloud
  -i, --interval SECONDS     Polling interval in seconds (default: 5)
  -c, --csv FILE             Append change events to a CSV file
  -h, --help                 Show this help message

Example:
  $0 -p my-project -i 30 -c relocate.csv mybucket CiQ3NmViZWJhZC03NDIwLTQyYWUtYmRlMy0wNDM1NmVhZGIwMjkQBQ
EOF
}

PROJECT_FLAG=()
INTERVAL=5
CSV_FILE=""
POSITIONAL=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        -p|--project)
            if [[ -z "${2:-}" ]]; then echo "Error: --project requires a value."; exit 1; fi
            PROJECT_FLAG=("--project=$2")
            shift 2
            ;;
        -i|--interval)
            if [[ -z "${2:-}" ]] || ! [[ "$2" =~ ^[0-9]+$ ]] || (( "$2" < 1 )); then
                echo "Error: --interval requires a positive integer."
                exit 1
            fi
            INTERVAL="$2"
            shift 2
            ;;
        -c|--csv)
            if [[ -z "${2:-}" ]]; then echo "Error: --csv requires a file path."; exit 1; fi
            CSV_FILE="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "Error: Unknown option '$1'"
            usage
            exit 1
            ;;
        *)
            POSITIONAL+=("$1")
            shift
            ;;
    esac
done

if [[ ${#POSITIONAL[@]} -lt 2 ]]; then
    usage
    exit 1
fi

BUCKET_NAME="${POSITIONAL[0]}"
OPERATION_ID="${POSITIONAL[1]}"
OPERATION_PATH="projects/_/buckets/${BUCKET_NAME}/operations/${OPERATION_ID}"
SEVEN_DAYS_SEC=604800

format_elapsed() {
    local total_sec="$1"
    if [[ -z "$total_sec" ]] || ! [[ "$total_sec" =~ ^-?[0-9]+$ ]]; then
        echo "N/A"
        return
    fi
    if (( total_sec < 0 )); then total_sec=0; fi
    local days=$((total_sec / 86400))
    local rem=$((total_sec % 86400))
    local hours=$((rem / 3600))
    local mins=$(( (rem % 3600) / 60 ))
    local secs=$((rem % 60))
    if (( days > 0 )); then
        printf "%dd %02d:%02d:%02d" "$days" "$hours" "$mins" "$secs"
    else
        printf "%02d:%02d:%02d" "$hours" "$mins" "$secs"
    fi
}

print_lro_summary() {
    if [[ -z "$CREATE_TIME_RAW" ]]; then
        return
    fi
    local create_fmt end_label end_raw end_epoch end_fmt total_sec total_fmt
    create_fmt=$(date -u -d "${CREATE_TIME_RAW}" +"%Y-%m-%d %H:%M:%S UTC" 2>/dev/null || echo "$CREATE_TIME_RAW")
    if [[ -n "$END_TIME_RAW" ]]; then
        end_label="Ended        "
        end_raw="$END_TIME_RAW"
    else
        end_label="Last update  "
        end_raw="$UPDATE_TIME_RAW"
    fi
    end_epoch=$(date -d "${end_raw}" +%s 2>/dev/null)
    end_fmt=$(date -u -d "${end_raw}" +"%Y-%m-%d %H:%M:%S UTC" 2>/dev/null || echo "$end_raw")
    if [[ -n "$CREATE_TIME_EPOCH" && -n "$end_epoch" ]]; then
        total_sec=$((end_epoch - CREATE_TIME_EPOCH))
        total_fmt=$(format_elapsed "$total_sec")
    else
        total_sec="N/A"
        total_fmt="N/A"
    fi
    echo "Relocation Summary:"
    echo "  Relocation   : ${SOURCE_PLACEMENT} -> ${DEST_PLACEMENT}"
    echo "  State        : ${RELOCATION_STATE} (finalization: ${FINALIZATION_STATE})"
    echo "  Started      : ${create_fmt}"
    echo "  ${end_label}: ${end_fmt}"
    echo "  Total elapsed: ${total_fmt} (${total_sec}s)"
    if [[ -n "$DISCOVERED_OBJECTS" && "$DISCOVERED_OBJECTS" != "N/A" && "$DISCOVERED_OBJECTS" != "0" ]]; then
        echo "  Objects      : ${DONE_OBJECTS}/${DISCOVERED_OBJECTS}"
    fi
    if [[ "$NO_DOWNTIME" == "false" && -n "${DISCOVERED_FORMATTED:-}" && "${DISCOVERED_FORMATTED:-}" != "0.00" ]]; then
        echo "  Capacity     : ${DONE_FORMATTED}/${DISCOVERED_FORMATTED} GiB"
    fi
}

cleanup() {
    echo ""
    echo "----------------------------------------------------------------------------------------------------------------------------------------"
    print_lro_summary
    echo "To view the raw output of this operation, run:"
    if [[ ${#PROJECT_FLAG[@]} -gt 0 ]]; then
        echo "gcloud storage operations describe ${OPERATION_PATH} ${PROJECT_FLAG[*]}"
    else
        echo "gcloud storage operations describe ${OPERATION_PATH}"
    fi
    exit 1
}

trap cleanup SIGINT

echo "Monitoring GCS operation: ${OPERATION_PATH}"
echo "Polling every ${INTERVAL} seconds (output on LRO or bucket placement changes)"
if [[ -n "$CSV_FILE" ]]; then
    echo "Logging change events to CSV: ${CSV_FILE}"
    if [[ ! -f "$CSV_FILE" ]]; then
        echo "timestamp_utc,lro_update_time,elapsed_sec,mode,relocation_state,finalization_state,job_percent,seven_day_percent,object_percent,done_objects,discovered_objects,wave_obj_per_sec,byte_percent,done_gib,discovered_gib,placement" > "$CSV_FILE"
    fi
fi

COUNTER=0
FIRST_POLL=true
MODE_ANNOUNCED=false
NO_DOWNTIME=false

LAST_UPDATE_TIME=""
MAX_UPDATE_EPOCH=0
LAST_PLACEMENT=""
PLACEMENT_LATCHED=false
LAST_EST_DOWNTIME=""
WRITES_BLOCKED=false
WRITE_BLOCK_START_EPOCH=""

PREV_DONE_OBJECTS=""
PREV_WAVE_EPOCH=""
CREATE_TIME_RAW=""
UPDATE_TIME_RAW=""
END_TIME_RAW=""

while true; do
    NOW_UTC=$(date -u +"%Y-%m-%d %H:%M:%S UTC")
    NOW_EPOCH=$(date -u +%s)

    # Poll LRO status
    STATUS_JSON=$(gcloud storage operations describe "${OPERATION_PATH}" "${PROJECT_FLAG[@]}" --format=json 2>/dev/null)
    if [[ $? -ne 0 || -z "$STATUS_JSON" ]]; then
        if [[ "$FIRST_POLL" == "true" ]]; then
            echo "Error: Failed to get operation status. Check your bucket name, operation ID, and --project."
            exit 1
        fi
        echo "[WARN ${NOW_UTC}] Transient error polling operation status; retrying in ${INTERVAL}s..." >&2
        sleep "$INTERVAL"
        continue
    fi

    # Poll bucket placement
    BUCKET_JSON=$(gcloud storage buckets describe "gs://${BUCKET_NAME}" "${PROJECT_FLAG[@]}" --format=json 2>/dev/null)
    if [[ $? -eq 0 && -n "$BUCKET_JSON" ]]; then
        PLACEMENT=$(echo "$BUCKET_JSON" | jq -r 'if (.data_locations | type == "array") and (.data_locations | length) > 0 then (.data_locations | join(",")) else (.location // "N/A") end')
    else
        PLACEMENT="${LAST_PLACEMENT:-N/A}"
    fi

    FIRST_POLL=false

    # Extract LRO status fields
    DONE=$(echo "$STATUS_JSON" | jq -r '.done // false')
    VALIDATE_ONLY=$(echo "$STATUS_JSON" | jq -r '.metadata.validateOnly // false')
    SOURCE_LOCATION=$(echo "$STATUS_JSON" | jq -r '.metadata.sourceLocation // empty')
    DEST_LOCATION=$(echo "$STATUS_JSON" | jq -r '.metadata.destinationLocation // empty')
    SOURCE_PLACEMENT=$(echo "$STATUS_JSON" | jq -r 'if (.metadata.sourceCustomPlacementConfig.dataLocations | type == "array") and (.metadata.sourceCustomPlacementConfig.dataLocations | length) > 0 then (.metadata.sourceCustomPlacementConfig.dataLocations | join(",")) else (.metadata.sourceLocation // "N/A") end')
    DEST_PLACEMENT=$(echo "$STATUS_JSON" | jq -r 'if (.metadata.destinationCustomPlacementConfig.dataLocations | type == "array") and (.metadata.destinationCustomPlacementConfig.dataLocations | length) > 0 then (.metadata.destinationCustomPlacementConfig.dataLocations | join(",")) else (.metadata.destinationLocation // "N/A") end')
    EST_DOWNTIME=$(echo "$STATUS_JSON" | jq -r '.metadata.estimatedWriteDowntimeDuration // empty')
    WRITE_DOWNTIME_EXPIRE=$(echo "$STATUS_JSON" | jq -r '.metadata.writeDowntimeExpireTime // empty')
    RELOCATION_STATE=$(echo "$STATUS_JSON" | jq -r '.metadata.relocationState // "N/A"')
    FINALIZATION_STATE=$(echo "$STATUS_JSON" | jq -r '.metadata.finalizationState // "N/A"')
    ERROR_MSG=$(echo "$STATUS_JSON" | jq -r '.error.message // empty')

    CREATE_TIME_RAW=$(echo "$STATUS_JSON" | jq -r '.metadata.commonMetadata.createTime // empty')
    UPDATE_TIME_RAW=$(echo "$STATUS_JSON" | jq -r '.metadata.commonMetadata.updateTime // empty')
    END_TIME_RAW=$(echo "$STATUS_JSON" | jq -r '.metadata.commonMetadata.endTime // empty')

    OVERALL_PROGRESS_PERCENT=$(echo "$STATUS_JSON" | jq -r '.metadata.commonMetadata.progressPercent // "N/A"')
    PROGRESS_BYTES_PERCENT=$(echo "$STATUS_JSON" | jq -r '.metadata.progress.byteProgressPercent // "N/A"')
    PROGRESS_OBJECTS_PERCENT=$(echo "$STATUS_JSON" | jq -r '.metadata.progress.objectProgressPercent // "N/A"')
    DISCOVERED_OBJECTS=$(echo "$STATUS_JSON" | jq -r '.metadata.progress.discoveredObjectCount // "N/A"')
    REMAINING_OBJECTS=$(echo "$STATUS_JSON" | jq -r '.metadata.progress.remainingObjectCount // "N/A"')

    # Detect relocation mode once:
    # Same multi-region location code (e.g. EU -> EU) = no-downtime move (even in dry-run).
    if [[ "$MODE_ANNOUNCED" == "false" ]]; then
        if [[ -n "$SOURCE_LOCATION" && "$SOURCE_LOCATION" == "$DEST_LOCATION" ]] || \
           [[ "$VALIDATE_ONLY" != "true" && "$FINALIZATION_STATE" == "NOT_REQUIRED" ]]; then
            NO_DOWNTIME=true
            if [[ "$VALIDATE_ONLY" == "true" ]]; then
                echo "Mode: Dry-run validation — No-downtime relocation (${SOURCE_LOCATION} -> ${DEST_LOCATION}; byte counters N/A)"
            else
                echo "Mode: No-downtime relocation (${SOURCE_LOCATION} -> ${DEST_LOCATION}; finalizationState=${FINALIZATION_STATE}, byte counters N/A, 7-day min)"
            fi
        else
            NO_DOWNTIME=false
            if [[ "$VALIDATE_ONLY" == "true" ]]; then
                echo "Mode: Dry-run validation — With-downtime relocation (${SOURCE_LOCATION} -> ${DEST_LOCATION})"
            else
                echo "Mode: Standard relocation — With write downtime (${SOURCE_LOCATION} -> ${DEST_LOCATION})"
            fi
        fi
        echo "Relocation: ${SOURCE_PLACEMENT} -> ${DEST_PLACEMENT}"
        MODE_ANNOUNCED=true
    fi

    # Parse timestamps early for monotonic LRO filtering (Option 2A)
    CREATE_TIME_EPOCH=$(date -d "${CREATE_TIME_RAW}" +%s 2>/dev/null)
    UPDATE_TIME_EPOCH=$(date -d "${UPDATE_TIME_RAW}" +%s 2>/dev/null)

    # Ignore stale LRO replicas returning an older updateTime than already seen
    if [[ -n "$UPDATE_TIME_EPOCH" && "$MAX_UPDATE_EPOCH" -gt 0 && "$UPDATE_TIME_EPOCH" -lt "$MAX_UPDATE_EPOCH" && "$DONE" != "true" ]]; then
        sleep "$INTERVAL"
        continue
    fi

    # One-way placement latch (Option 2A): suppress stale cache bounces back to source
    # once destination has been observed, unless the operation is cancelled or failed.
    if [[ "$RELOCATION_STATE" == "CANCELLED" || "$RELOCATION_STATE" == "FAILED" ]]; then
        PLACEMENT_LATCHED=false
    fi
    if [[ "$PLACEMENT_LATCHED" == "true" && "$PLACEMENT" != "$DEST_PLACEMENT" ]]; then
        PLACEMENT="$DEST_PLACEMENT"
    fi

    # Detect whether anything meaningful changed
    LRO_CHANGED=false
    PLACEMENT_CHANGED=false

    if [[ "$UPDATE_TIME_RAW" != "$LAST_UPDATE_TIME" ]]; then
        LRO_CHANGED=true
    fi
    if [[ -n "$LAST_PLACEMENT" && "$PLACEMENT" != "$LAST_PLACEMENT" ]]; then
        PLACEMENT_CHANGED=true
    fi
    if [[ "$PLACEMENT" == "$DEST_PLACEMENT" && "$RELOCATION_STATE" != "CANCELLED" && "$RELOCATION_STATE" != "FAILED" ]]; then
        PLACEMENT_LATCHED=true
    fi

    if [[ "$LRO_CHANGED" == "false" && "$PLACEMENT_CHANGED" == "false" && "$DONE" != "true" ]]; then
        sleep "$INTERVAL"
        continue
    fi

    if [[ -n "$UPDATE_TIME_EPOCH" && "$UPDATE_TIME_EPOCH" -gt "$MAX_UPDATE_EPOCH" ]]; then
        MAX_UPDATE_EPOCH="$UPDATE_TIME_EPOCH"
    fi

    if [[ "$LRO_CHANGED" == "true" && -n "$UPDATE_TIME_EPOCH" ]]; then
        REF_EPOCH="$UPDATE_TIME_EPOCH"
        DISPLAY_TS=$(date -u -d "@${UPDATE_TIME_EPOCH}" +"%Y-%m-%d %H:%M:%S UTC" 2>/dev/null || echo "$NOW_UTC")
    else
        REF_EPOCH="$NOW_EPOCH"
        DISPLAY_TS="$NOW_UTC"
    fi

    if [[ -n "$CREATE_TIME_EPOCH" && -n "$REF_EPOCH" ]]; then
        ELAPSED_SECONDS=$((REF_EPOCH - CREATE_TIME_EPOCH))
        if (( ELAPSED_SECONDS < 0 )); then ELAPSED_SECONDS=0; fi
        ELAPSED_FORMATTED=$(format_elapsed "$ELAPSED_SECONDS")
        SEVEN_DAY_PCT=$(awk -v e="$ELAPSED_SECONDS" -v s="$SEVEN_DAYS_SEC" 'BEGIN { p = (e / s) * 100; if (p > 100) p = 100; printf "%d", p }')
    else
        ELAPSED_SECONDS=""
        ELAPSED_FORMATTED="N/A"
        SEVEN_DAY_PCT="N/A"
    fi

    # Emit highlighted banners for write-lock state (Option 1A), placement, or estimated downtime
    if [[ "$NO_DOWNTIME" == "false" && "$VALIDATE_ONLY" != "true" ]]; then
        if [[ "$WRITES_BLOCKED" == "false" ]] && [[ "$FINALIZATION_STATE" == "RUNNING" || "$RELOCATION_STATE" == "FINALIZING" ]]; then
            WRITES_BLOCKED=true
            WRITE_BLOCK_START_EPOCH="$REF_EPOCH"
            EXPIRE_NOTE=""
            if [[ -n "$WRITE_DOWNTIME_EXPIRE" ]]; then
                EXPIRE_FMT=$(date -u -d "${WRITE_DOWNTIME_EXPIRE}" +"%Y-%m-%d %H:%M:%S UTC" 2>/dev/null || echo "$WRITE_DOWNTIME_EXPIRE")
                EXPIRE_NOTE="; lock expires by ${EXPIRE_FMT}"
            fi
            echo "*** WRITES BLOCKED at ${DISPLAY_TS} (elapsed ${ELAPSED_FORMATTED}${EXPIRE_NOTE}) ***"
        elif [[ "$WRITES_BLOCKED" == "true" ]] && [[ "$FINALIZATION_STATE" == "FINALIZED" || "$DONE" == "true" ]]; then
            WRITES_BLOCKED=false
            BLOCK_DUR_NOTE=""
            if [[ -n "$WRITE_BLOCK_START_EPOCH" && -n "$REF_EPOCH" ]]; then
                BLOCK_DUR=$(format_elapsed $((REF_EPOCH - WRITE_BLOCK_START_EPOCH)))
                BLOCK_DUR_NOTE="; blocked duration: ${BLOCK_DUR}"
            fi
            echo "*** WRITES UNBLOCKED at ${DISPLAY_TS} (elapsed ${ELAPSED_FORMATTED}${BLOCK_DUR_NOTE}) ***"
        fi
    fi

    if [[ "$PLACEMENT_CHANGED" == "true" ]]; then
        echo "*** LOCATION CHANGED at ${NOW_UTC} (elapsed ${ELAPSED_FORMATTED}): ${LAST_PLACEMENT} -> ${PLACEMENT} ***"
    fi
    if [[ -n "$EST_DOWNTIME" && "$EST_DOWNTIME" != "$LAST_EST_DOWNTIME" ]]; then
        EST_SEC="${EST_DOWNTIME%s}"
        EST_FMT=$(format_elapsed "$EST_SEC")
        echo "*** ESTIMATED WRITE DOWNTIME: ${EST_FMT} (${EST_DOWNTIME}) ***"
        LAST_EST_DOWNTIME="$EST_DOWNTIME"
    fi

    # Format percentages cleanly (API uses -1 for unknown / N/A)
    format_pct() {
        local val="$1"
        if [[ "$val" == "-1" || "$val" == "N/A" || -z "$val" ]]; then
            echo "N/A"
        else
            echo "${val}%"
        fi
    }
    OBJ_PCT_STR=$(format_pct "$PROGRESS_OBJECTS_PERCENT")
    BYTE_PCT_STR=$(format_pct "$PROGRESS_BYTES_PERCENT")
    JOB_PCT_STR=$(format_pct "$OVERALL_PROGRESS_PERCENT")

    # Compute Objects column and wave rate
    DONE_OBJECTS=""
    WAVE_RATE_RAW=""
    WAVE_RATE_COL="-"

    if [[ "$DISCOVERED_OBJECTS" == "N/A" || "$REMAINING_OBJECTS" == "N/A" ]]; then
        OBJECTS_COLUMN=$(printf "%-5s(N/A/%s)" "${OBJ_PCT_STR}" "${DISCOVERED_OBJECTS}")
    else
        DONE_OBJECTS=$((DISCOVERED_OBJECTS - REMAINING_OBJECTS))
        if (( DONE_OBJECTS < 0 )); then DONE_OBJECTS=0; fi
        OBJECTS_COLUMN=$(printf "%-5s(%s/%s)" "${OBJ_PCT_STR}" "${DONE_OBJECTS}" "${DISCOVERED_OBJECTS}")

        # Wave-to-wave object rate when LRO updated
        if [[ "$LRO_CHANGED" == "true" && -n "$PREV_DONE_OBJECTS" && -n "$PREV_WAVE_EPOCH" && -n "$UPDATE_TIME_EPOCH" ]]; then
            DELTA_OBJ=$((DONE_OBJECTS - PREV_DONE_OBJECTS))
            DELTA_SEC=$((UPDATE_TIME_EPOCH - PREV_WAVE_EPOCH))
            if (( DELTA_SEC > 0 && DELTA_OBJ >= 0 )); then
                WAVE_RATE_RAW=$(awk -v d="$DELTA_OBJ" -v t="$DELTA_SEC" 'BEGIN { printf "%.1f", d / t }')
                WAVE_RATE_COL="${WAVE_RATE_RAW} obj/s"
            fi
        fi

        if [[ "$LRO_CHANGED" == "true" && -n "$UPDATE_TIME_EPOCH" ]]; then
            PREV_DONE_OBJECTS="$DONE_OBJECTS"
            PREV_WAVE_EPOCH="$UPDATE_TIME_EPOCH"
        fi
    fi

    # Compute Capacity column (for standard with-downtime moves)
    DISCOVERED_GIB="N/A"
    DONE_GIB="N/A"
    if [[ "$NO_DOWNTIME" == "false" ]]; then
        DISCOVERED_GIB=$(echo "$STATUS_JSON" | jq -r 'if .metadata.progress.discoveredBytes != null then (.metadata.progress.discoveredBytes | tonumber) / 1073741824 else "N/A" end')
        DONE_GIB=$(echo "$STATUS_JSON" | jq -r 'if .metadata.progress.discoveredBytes != null and .metadata.progress.remainingBytes != null then ((.metadata.progress.discoveredBytes | tonumber) - (.metadata.progress.remainingBytes | tonumber)) / 1073741824 else "N/A" end')
        if [[ "$DONE_GIB" == "N/A" || "$DISCOVERED_GIB" == "N/A" ]]; then
            CAPACITY_COLUMN=$(printf "%-5s(N/A/%s)" "${BYTE_PCT_STR}" "${DISCOVERED_GIB}")
        else
            printf -v DONE_FORMATTED "%.2f" "$DONE_GIB"
            printf -v DISCOVERED_FORMATTED "%.2f" "$DISCOVERED_GIB"
            CAPACITY_COLUMN=$(printf "%-5s(%s/%s)" "${BYTE_PCT_STR}" "$DONE_FORMATTED" "$DISCOVERED_FORMATTED")
        fi
    fi

    # Print header rows every 20 lines
    if (( COUNTER % 20 == 0 )); then
        if [[ "$NO_DOWNTIME" == "true" ]]; then
            printf "________________________________________________________________________________________________________________________________________\n"
            printf "%-37s|%-11s|%-5s|%-5s|%-24s|%-14s|%s\n" \
                "Timestamp (Elapsed)" "State" "Job%" "7d%" "Objects" "Wave Rate" "Placement"
            printf "%-37s|%-11s|%-5s|%-5s|%-24s|%-14s|%s\n" \
                "" "" "" "" "%    (done/total)" "(obj/s)" "(data_locations)"
        else
            printf "________________________________________________________________________________________________________________________________________\n"
            printf "%-37s|%-25s|%-5s|%-24s|%-22s|%s\n" \
                "Timestamp (Elapsed)" "Status" "Job%" "Objects" "Capacity GiB" "Placement"
            printf "%-37s|%-25s|%-5s|%-24s|%-22s|%s\n" \
                "" "" "" "%    (done/total)" "%    (done/total)" "(data_locations)"
        fi
    fi

    JOB_PERCENT_FORMATTED="${JOB_PCT_STR}"
    SEVEN_DAY_FORMATTED="${SEVEN_DAY_PCT}%"
    ELAPSED_DETAIL="${DISPLAY_TS} (${ELAPSED_FORMATTED})"

    if [[ "$NO_DOWNTIME" == "true" ]]; then
        printf "%-37s|%-11s|%-5s|%-5s|%-24s|%-14s|%s\n" \
            "${ELAPSED_DETAIL}" \
            "${RELOCATION_STATE}" \
            "${JOB_PERCENT_FORMATTED}" \
            "${SEVEN_DAY_FORMATTED}" \
            "${OBJECTS_COLUMN}" \
            "${WAVE_RATE_COL}" \
            "${PLACEMENT}"
    else
        STATUS_DETAIL="${FINALIZATION_STATE} (${RELOCATION_STATE})"
        printf "%-37s|%-25s|%-5s|%-24s|%-22s|%s\n" \
            "${ELAPSED_DETAIL}" \
            "${STATUS_DETAIL}" \
            "${JOB_PERCENT_FORMATTED}" \
            "${OBJECTS_COLUMN}" \
            "${CAPACITY_COLUMN}" \
            "${PLACEMENT}"
    fi

    # Append to CSV if requested
    if [[ -n "$CSV_FILE" ]]; then
        MODE_STR=$([[ "$NO_DOWNTIME" == "true" ]] && echo "no_downtime" || echo "with_downtime")
        printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,"%s"\n' \
            "$NOW_UTC" "$UPDATE_TIME_RAW" "$ELAPSED_SECONDS" "$MODE_STR" \
            "$RELOCATION_STATE" "$FINALIZATION_STATE" "$OVERALL_PROGRESS_PERCENT" \
            "$SEVEN_DAY_PCT" "$PROGRESS_OBJECTS_PERCENT" "$DONE_OBJECTS" \
            "$DISCOVERED_OBJECTS" "$WAVE_RATE_RAW" "$PROGRESS_BYTES_PERCENT" \
            "$DONE_GIB" "$DISCOVERED_GIB" "$PLACEMENT" >> "$CSV_FILE"
    fi

    # Update state trackers
    LAST_UPDATE_TIME="$UPDATE_TIME_RAW"
    LAST_PLACEMENT="$PLACEMENT"

    # Break the loop if the operation is complete
    if [[ "$DONE" == "true" ]]; then
        echo "________________________________________________________________________________________________________________________________________"
        if [[ "$RELOCATION_STATE" == "SUCCEEDED" ]]; then
            echo "Operation completed successfully."
        else
            echo "Operation finished with state: ${RELOCATION_STATE}"
            if [[ -n "$ERROR_MSG" ]]; then
                echo "Error: ${ERROR_MSG}"
            fi
        fi
        print_lro_summary
        break
    fi

    sleep "$INTERVAL"
    COUNTER=$((COUNTER + 1))
done

echo "To view the raw output of this operation, run:"
if [[ ${#PROJECT_FLAG[@]} -gt 0 ]]; then
    echo "gcloud storage operations describe ${OPERATION_PATH} ${PROJECT_FLAG[*]}"
else
    echo "gcloud storage operations describe ${OPERATION_PATH}"
fi
