#!/usr/bin/env bash
# =============================================================================
# SCX Scheduler Benchmark Suite
# Tests each scheduler with multiple iterations to reduce variance.
# =============================================================================

set -euo pipefail

SCHEDULERS=(
    "default"
    # Locality and scalability
    # Keep tasks on same CPU
    scx_beerland
    # Interactive workloads
    # Has some power saving
    scx_bpfland
    # Power save (favor less performant cores)
    scx_bpfland -s 20000 -m powersave -I 100 -t 100
    # Uses gaming profile by default
    scx_cake
    # Batery saving
    scx_cake --profile legacy
    scx_central
    # Task-to-CPU locality
    scx_cosmos
    # Power efficiency (favor less performant cores)
    scx_cosmos -m powersave
    # Fairness
    scx_flash
    # Power efficiency (favor less performant cores) (also forces idle cycle every 10ms)
    scx_flash -m powersave -I 10000 -t 10000 -s 10000 -S 1000
    scx_flatcg
    # No latency spikes
    scx_flow
    # Minimize latency spikes and keep good throughput
    # Idle cores stay sleeping longer
    scx_lavd
    # Sync with system power mode
    scx_lavd --autopower
    # Power save (prioritize efficient cores and threads)
    scx_lavd --powersave
    scx_layered
    scx_mitosis
    scx_nest
    # High cache locality and work conservation
    scx_p2dq
    scx_p2dq --sched-mod efficiency
    scx_pair
    # Latency
    scx_pandemonium
    scx_prev
    scx_qmap
    scx_rlfifo
    # Latency
    scx_rustland
    # Tunable (how?)
    scx_rusty
    scx_simple
)

NPROC=$(nproc)
ITERATIONS=4
RESULTS_DIR="./scx_results_$(date +%Y%m%d_%H%M%S)"
SUMMARY_FILE="$RESULTS_DIR/summary.csv"
LOG_FILE="$RESULTS_DIR/full.log"

# How long to let the scheduler settle before benchmarking
SETTLE_TIME=3
# How long to wait after pkill before starting next scheduler
STOP_WAIT=2

# How long to let the CPU settle before benchmarking idle power draw
IDLE_SETTLE_TIME=15
# How long to measure idle power draw
IDLE_DURATION=30

# =============================================================================
# Helpers
# =============================================================================

log() { echo "[$(date '+%H:%M:%S')] $*" | tee -a "$LOG_FILE"; }

die() {
    echo "ERROR: $*" >&2
    exit 1
}

check_deps() {
    local missing=()
    for cmd in sysbench pkill bc; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    [[ ${#missing[@]} -eq 0 ]] || die "Missing required tools: ${missing[*]}"
}

drop_caches() {
    log "  Dropping system caches..."
    sudo sync && echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
}

stop_all_schedulers() {
    log "Stopping any running scx_ schedulers..."
    # Match by process name, not full command line (-f), so this works under
    # nix-shell where the real path is /nix/store/…/bin/scx_cake rather than
    # a bare "scx_cake" on $PATH.
    sudo pkill -9 'scx_' 2>/dev/null || true
    sleep "$STOP_WAIT"
}

# Disable the scx manager service so it cannot respawn a scheduler while we
# benchmark.  We record whether it was active so we can restore it afterwards.
SCX_SERVICE_WAS_ACTIVE=false
suspend_scx_service() {
    if sudo systemctl is-active --quiet scx.service 2>/dev/null; then
        log "Suspending scx.service (will restore on exit)..."
        sudo systemctl stop scx.service
        SCX_SERVICE_WAS_ACTIVE=true
    else
        log "scx.service is not active — nothing to suspend."
    fi
}

restore_scx_service() {
    if [[ "$SCX_SERVICE_WAS_ACTIVE" == true ]]; then
        log "Restoring scx.service..."
        sudo systemctl start scx.service || log "WARNING: failed to restart scx.service"
    fi
}

# =============================================================================
# RAPL power sampling (via powercap sysfs)
# =============================================================================
#
# RAPL exposes cumulative microjoule counters that wrap at max_energy_range_uj.
# We snapshot them before and after the full benchmark run for a scheduler,
# then compute:  avg_watts = delta_uj / elapsed_s
#
# Only top-level package domains (e.g. intel-rapl:0, intel-rapl:1) are summed.
# Sub-domains like intel-rapl:0:0 (cores) and intel-rapl:0:1 (uncore) are
# subsets of their parent package counter — including them would double-count.
#
# Reads are done with sudo cat since the files are root-only by default.
# On AMD the same paths appear via amd_energy since kernel 5.18.

RAPL_BASE="/sys/class/powercap"
RAPL_AVAILABLE=false
RAPL_DOMAINS=() # paths to top-level energy_uj files

rapl_probe() {
    # Match only top-level packages: intel-rapl:N (no second colon segment)
    local f
    for f in "$RAPL_BASE"/intel-rapl:*/energy_uj; do
        # Skip sub-domains (intel-rapl:0:0, intel-rapl:0:1, …)
        [[ "$f" =~ intel-rapl:[0-9]+:[0-9]+ ]] && continue
        # Verify readable via sudo
        if sudo cat "$f" &>/dev/null; then
            RAPL_DOMAINS+=("$f")
            RAPL_AVAILABLE=true
        fi
    done
    if [[ "$RAPL_AVAILABLE" == true ]]; then
        log "RAPL domains found: ${RAPL_DOMAINS[*]}"
    else
        log "RAPL not available — power draw will be reported as N/A."
    fi
}

# Read the sum of all top-level domain energy counters in microjoules.
rapl_read_uj() {
    local total=0
    local f v
    for f in "${RAPL_DOMAINS[@]}"; do
        v=$(sudo cat "$f")
        total=$((total + v))
    done
    echo "$total"
}

# Read the max_energy_range_uj for the first domain (used for wrap detection).
rapl_max_uj() {
    local f="${RAPL_DOMAINS[0]%energy_uj}max_energy_range_uj"
    sudo cat "$f" 2>/dev/null || echo "0"
}

# Usage:
#   power_start <sched_log>  → snapshots time+energy, logs POWER_START block
#   power_end   <sched_log>  → snapshots time+energy, logs POWER_END block,
#                              echoes average watts (or "N/A")
_POWER_T0=0
_POWER_E0=0

power_start() {
    local sched_log="$1"
    if [[ "$RAPL_AVAILABLE" == false ]]; then
        echo "=== POWER_START ===" >>"$sched_log"
        echo "rapl_available: false" >>"$sched_log"
        return
    fi
    _POWER_T0=$(date +%s%N) # nanoseconds
    _POWER_E0=$(rapl_read_uj)
    {
        echo "=== POWER_START ==="
        echo "time_ns: $_POWER_T0"
        echo "energy_uj: $_POWER_E0"
    } >>"$sched_log"
}

power_end() {
    local sched_log="$1"
    if [[ "$RAPL_AVAILABLE" == false ]]; then
        {
            echo "=== POWER_END ==="
            echo "rapl_available: false"
            echo "avg_watts: N/A"
        } >>"$sched_log"
        echo "N/A"
        return
    fi

    local t1 e1 dt_ns dt_s de_uj max_uj watts
    t1=$(date +%s%N)
    e1=$(rapl_read_uj)
    max_uj=$(rapl_max_uj)

    dt_ns=$((t1 - _POWER_T0))
    de_uj=$((e1 - _POWER_E0))

    # Handle counter wrap (counters reset to 0 after max_energy_range_uj)
    if ((max_uj > 0 && de_uj < 0)); then
        de_uj=$((de_uj + max_uj))
    fi

    if ((dt_ns <= 0 || de_uj <= 0)); then
        watts="N/A"
    else
        # watts = microjoules / seconds
        dt_s=$(echo "scale=6; $dt_ns / 1000000000" | bc -l)
        watts=$(echo "scale=2; ($de_uj / 1000000) / $dt_s" | bc -l)
    fi

    {
        echo "=== POWER_END ==="
        echo "time_ns: $t1"
        echo "energy_uj: $e1"
        echo "delta_uj: $de_uj"
        echo "elapsed_s: $(echo "scale=6; $dt_ns / 1000000000" | bc -l)"
        echo "avg_watts: $watts"
    } >>"$sched_log"

    echo "$watts"
}

scheduler_exists() {
    command -v "$1" &>/dev/null
}

start_scheduler() {
    local sched="$1"
    log "Starting $sched..."

    # Resolve the full path now (using the user's PATH, e.g. nix-shell's).
    # sudo runs with a stripped PATH and won't find nix-store binaries by name.
    local sched_bin
    sched_bin=$(command -v "$sched") || {
        log "WARNING: $sched not found in PATH — skipping."
        return 1
    }

    # Run in a subshell and disown to prevent "Killed" messages in the main shell
    (sudo "$sched_bin" &>/dev/null &)
    sleep "$SETTLE_TIME"

    # pgrep without -f matches against the process name, not the full path,
    # which is required under nix-shell for the same reason as pkill above.
    if ! pgrep "$sched" >/dev/null; then
        log "WARNING: $sched is not running — skipping."
        return 1
    fi
    log "$sched started."
    return 0
}

# Run sysbench ITERATIONS times and return the average metric.
# A single warmup pass is performed by the caller before this is invoked.
# Usage: run_bench_avg <label> <sched_log> <sysbench_args...>
run_bench_avg() {
    local label="$1"
    local sched_log="$2"
    shift 2
    local args=("$@")
    local total=0
    local count=0

    for ((i = 1; i <= ITERATIONS; i++)); do
        log "    [$label] Iteration $i/$ITERATIONS..."
        drop_caches

        local out
        out=$(sysbench "${args[@]}" 2>&1)

        echo "=== $label (Run $i) ===" >>"$sched_log"
        echo "$out" >>"$sched_log"

        local val=""
        case "$label" in
        cpu*)
            # Line: "    events per second:   154.82"
            val=$(awk '/events per second:/ { gsub(/,/, "", $NF); print $NF; exit }' <<<"$out")
            ;;
        mem*)
            # Line: "65536.00 MiB transferred (6923.53 MiB/sec)"
            # Uses portable awk (no gawk array capture needed).
            val=$(awk 'match($0, /[0-9]+\.[0-9]+ MiB\/sec/) {
                    s = substr($0, RSTART, RLENGTH)
                    sub(/ MiB.*/, "", s)
                    print s; exit
                }' <<<"$out")
            ;;
        thr*)
            # Thread bench has no "events per second" line.
            # Compute it from "total number of events" / "total time".
            # Lines look like:
            #   "    total time:                          10.0053s"
            #   "    total number of events:              16197"
            val=$(awk '
                    /total time:/               { gsub(/s/, "", $NF); t = $NF }
                    /total number of events:/   { e = $NF }
                    END {
                        if (t > 0 && e > 0) printf "%.2f\n", e / t
                    }
                ' <<<"$out")
            ;;
        esac

        if [[ "$val" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            total=$(echo "$total + $val" | bc -l)
            ((count++))
        else
            log "    WARNING: Could not parse metric from sysbench output."
        fi
    done

    if [ "$count" -gt 0 ]; then
        echo "scale=2; $total / $count" | bc -l
    else
        echo "N/A"
    fi
}

# Add this function near your other helpers:

idle_power_benchmark() {
    local idle_log="$1"
    drop_caches
    sleep "$IDLE_SETTLE_TIME"

    local IDLE_T0 IDLE_E0 IDLE_T1 IDLE_E1 IDLE_DT_NS IDLE_DT_S IDLE_DE_UJ IDLE_MAX_UJ IDLE_WATTS
    IDLE_T0=$(date +%s%N)
    IDLE_E0=$(rapl_read_uj)
    {
        echo "=== idle power ==="
        echo "time_ns: $IDLE_T0"
        echo "energy_uj: $IDLE_E0"
    } >>"$idle_log"

    sleep "$IDLE_DURATION"

    IDLE_T1=$(date +%s%N)
    IDLE_E1=$(rapl_read_uj)
    IDLE_MAX_UJ=$(rapl_max_uj)
    IDLE_DT_NS=$((IDLE_T1 - IDLE_T0))
    IDLE_DE_UJ=$((IDLE_E1 - IDLE_E0))

    if ((IDLE_MAX_UJ > 0 && IDLE_DE_UJ < 0)); then
        IDLE_DE_UJ=$((IDLE_DE_UJ + IDLE_MAX_UJ))
    fi

    if ((IDLE_DT_NS <= 0 || IDLE_DE_UJ <= 0)); then
        IDLE_WATTS="N/A"
    else
        IDLE_DT_S=$(echo "scale=6; $IDLE_DT_NS / 1000000000" | bc -l)
        IDLE_WATTS=$(echo "scale=2; ($IDLE_DE_UJ / 1000000) / $IDLE_DT_S" | bc -l)
    fi

    {
        echo "idle_time_ns: $IDLE_T1"
        echo "idle_energy_uj: $IDLE_E1"
        echo "idle_delta_uj: $IDLE_DE_UJ"
        echo "idle_elapsed_s: $(echo "scale=6; $IDLE_DT_NS / 1000000000" | bc -l)"
        echo "idle_watts: $IDLE_WATTS"
    } >>"$idle_log"

    log "  Idle avg power draw : ${IDLE_WATTS} W"
    echo "$IDLE_WATTS"
}

# Run a single scheduler-level warmup covering all benchmark types.
# This primes CPU caches, memory allocators, and the thread scheduler
# once before any timed iterations begin.
run_warmup() {
    local sched_log="$1"
    log "  [warmup] Single warmup pass across all benchmark types..."
    echo "=== WARMUP ===" >>"$sched_log"
    sysbench cpu run --threads="$NPROC" --cpu-max-prime=20000 --time=5 >>"$sched_log" 2>&1
    sysbench memory run --threads="$NPROC" --memory-block-size=4K --memory-total-size=4G >>"$sched_log" 2>&1
    sysbench threads run --threads="$NPROC" --thread-locks=1 --time=5 >>"$sched_log" 2>&1
    log "  [warmup] Done."
}

# =============================================================================
# Main
# =============================================================================

main() {
    [[ $EUID -ne 0 ]] || die "Run this script as a normal user (it uses sudo internally)."
    check_deps

    mkdir -p "$RESULTS_DIR"
    touch "$LOG_FILE"

    log "SCX Benchmark Suite"
    log "Logical CPUs : $NPROC"
    log "Iterations   : $ITERATIONS"
    log "Results dir  : $RESULTS_DIR"
    log ""

    rapl_probe

    # CSV header
    echo "scheduler,cpu_1t_events_s,cpu_nt_events_s,mem_1t_MiB_s,mem_nt_MiB_s,thr_1t_events_s,thr_nt_events_s,idle_watts,avg_watts,status" \
        >"$SUMMARY_FILE"

    # Suspend the scx manager service for the duration of the run so it cannot
    # respawn a scheduler between (or during) benchmarks.  The trap ensures we
    # restore it even if the script is killed or exits early.
    trap 'restore_scx_service' EXIT INT TERM
    suspend_scx_service

    # Stop any stale scheduler once before the loop begins
    stop_all_schedulers

    for SCHED in "${SCHEDULERS[@]}"; do
        log "============================================================"
        log "Scheduler: $SCHED"
        log "============================================================"

        if [[ "$SCHED" == "default" ]]; then
            log "  Running baseline (no scx scheduler)..."
            # No scheduler to start; already stopped above (or after previous iteration)
        else
            if ! scheduler_exists "$SCHED"; then
                log "  Not found in PATH — skipping."
                echo "$SCHED,,,,,,,NOT_FOUND" >>"$SUMMARY_FILE"
                continue
            fi

            if ! start_scheduler "$SCHED"; then
                echo "$SCHED,,,,,,,FAILED_TO_START" >>"$SUMMARY_FILE"
                continue
            fi
        fi

        SCHED_LOG="$RESULTS_DIR/$SCHED.log"

        log "  --- Idle power draw for ${IDLE_SETTLE_TIME}+${IDLE_DURATION}s ---"
        IDLE_WATTS=$(idle_power_benchmark "$SCHED_LOG")

        # ── Single warmup pass (covers all benchmark types) ──────────────────
        run_warmup "$SCHED_LOG"

        # ── Begin power measurement ───────────────────────────────────────────
        power_start "$SCHED_LOG"

        # ── CPU ──────────────────────────────────────────────────────────────
        log "  --- CPU benchmarks ---"
        CPU_1T=$(run_bench_avg "cpu 1t" "$SCHED_LOG" cpu run \
            --threads=1 --cpu-max-prime=20000 --time=10)
        CPU_NT=$(run_bench_avg "cpu ${NPROC}t" "$SCHED_LOG" cpu run \
            --threads="$NPROC" --cpu-max-prime=20000 --time=10)

        # ── Memory ───────────────────────────────────────────────────────────
        log "  --- Memory benchmarks ---"
        MEM_1T=$(run_bench_avg "mem 1t" "$SCHED_LOG" memory run \
            --threads=1 --memory-block-size=4K --memory-total-size=32G)
        MEM_NT=$(run_bench_avg "mem ${NPROC}t" "$SCHED_LOG" memory run \
            --threads="$NPROC" --memory-block-size=4K --memory-total-size=32G)

        # ── Threads ──────────────────────────────────────────────────────────
        log "  --- Thread benchmarks ---"
        THR_1T=$(run_bench_avg "thr 1t" "$SCHED_LOG" threads run \
            --threads=1 --thread-locks=1)
        THR_NT=$(run_bench_avg "thr ${NPROC}t" "$SCHED_LOG" threads run \
            --threads="$NPROC" --thread-locks=1)

        # ── End power measurement ─────────────────────────────────────────────
        AVG_WATTS=$(power_end "$SCHED_LOG")
        {
            echo "=== avg power ==="
            echo "avg_watts: $AVG_WATTS"
        } >>"$SCHED_LOG"
        log "  Avg power draw : ${AVG_WATTS} W"

        # ── Stop scheduler and prepare for next iteration ────────────────────
        # Only kill if we actually started one; "default" runs on the kernel scheduler.
        if [[ "$SCHED" != "default" ]]; then
            stop_all_schedulers
        fi

        # Append row to CSV
        echo "$SCHED,$CPU_1T,$CPU_NT,$MEM_1T,$MEM_NT,$THR_1T,$THR_NT,$IDLE_WATTS,$AVG_WATTS,OK" \
            >>"$SUMMARY_FILE"

        log "  Done with $SCHED."
        log ""
    done

    log "============================================================"
    log "All schedulers tested. Results in: $RESULTS_DIR"
    log "Summary CSV : $SUMMARY_FILE"
    log ""
    log "Summary:"
    column -t -s',' "$SUMMARY_FILE"
}

main "$@"
