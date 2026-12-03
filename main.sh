#!/bin/sh

error() {
    echo "Error: $1" >/dev/stderr
    exit 1
}

correct() { [ "$(cut -d' ' -f 2 <"$BENCHMARK.hash" | grep -vc 0)" -eq 0 ]; }

in_container() {
  [ -f /proc/1/cgroup ] && grep -qaE 'docker|kubepods|containerd' /proc/1/cgroup && return 0
  [ -f /proc/1/cgroup ] && grep -w '0::/' /proc/1/cgroup && return 0
  [ -f /.dockerenv ] && return 0
  return 1
}

is_integer() { 
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) [ "$1" -gt 0 ] ;;
    esac
}

usage() {
    echo "Usage: $0 BENCHMARK_NAME [--time|--resources|--bare|args...]"
    echo "  --min            Run the benchmark with minimal inputs (default)"
    echo "  --small          Run the benchmark with small inputs"
    echo "  --full          Run the benchmark with full inputs"
    echo "  --time, -t       Measure wall-clock time"
    echo "  --resources      Measure resource usage"
    echo "  --bare           Run locally without Docker"
    echo "  --runs, -n N     Number of runs (default: 1)"
    echo "  --clean, -c      Run the full cleanup script (both inputs and outputs)"
    echo "  --keep, -k       Keep outputs"
    echo "  --prune          Run the benchmark on a fresh container (will need to re-download everything on each run)"
    echo "  --scripts, -s    Specify which scripts to run (space-separated list)"
    echo "  --quiet, -q      Suppress non-essential output (alias for --verbose 0)"
    echo "  --verbose N      Verbosity level: 0=silent, 1=info (default), 2=debug"
    echo "  --help, -h       Show this help message"
    echo ""
    echo "  source $0 --setup   Set up the macOS GNU-utils PATH shim in your shell"
}


log() {
  lvl=$1; shift
  [ "$verbosity" -ge "$lvl" ] && echo "$@"
}

main() {
    if [ $# -lt 1 ]; then
        usage
        exit 1
    fi


    measure_time=false
    measure_resources=false
    run_locally=false
    run_cleanup=false
    keep_outputs=false
    prune=false
    runs=1
    size="min"
    verbosity=1
    selected_scripts=""

    args=""
    main_args=""
    while [ $# -gt 0 ]; do
        case "$1" in
        --help | -h) 
            usage
            exit 0
            ;;
        --time | -t)
            measure_time=true
            main_args="$main_args $1"
            shift
            ;;
        --resources)
            measure_resources=true
            main_args="$main_args $1"
            shift
            ;;
        --bare)
            run_locally=true
            shift
            ;;
        --runs | -n)
            shift
            [ $# -eq 0 ] && error "Missing value for -n/--runs"
            is_integer "$1" || error "Value for -n/--runs must be a positive integer"
            runs="$1"
            main_args="$main_args -n $runs"
            shift
            ;;
        --clean | -c)
            run_cleanup=true
            main_args="$main_args $1"
            shift
            ;;
        --keep | -k)
            keep_outputs=true
            main_args="$main_args $1"
            shift
            ;;
        --prune)
            prune=true
            main_args="$main_args $1"
            shift
            ;;
        --scripts | -s)
            shift
            scripts_arg="--scripts"
            while [ $# -gt 0 ] && [ "$(echo "$1" | cut -c1)" != "-" ]; do
                if [ -z "$selected_scripts" ]; then
                    selected_scripts="$1"
                else
                    selected_scripts="$selected_scripts $1"
                fi
                scripts_arg="$scripts_arg $1"
                shift
            done
            args="$args $scripts_arg"
            ;;
        --quiet | -q)
            verbosity=0
            main_args="$main_args $1"
            shift
            ;;
        --verbose)
            shift
            case "$1" in
                0|1|2) ;;
                *) error "Value for --verbose must be 0, 1 or 2" ;;
            esac
            verbosity="$1"
            main_args="$main_args --verbose $verbosity"
            shift
            ;;
        --min)
            size="min"
            main_args="$main_args $1"
            shift
            ;;
        --small)
            size="small"
            main_args="$main_args $1"
            shift
            ;;
        --full)
            size="full"
            main_args="$main_args $1"
            shift
            ;;
        *)
            case "$1" in
                -*) args="$args $1" ;;
                *) BENCHMARK="$(basename "$1")" ;;
            esac
            shift
            ;;
        esac
    done

    case "$size" in
        min) args="$args --min" ;;
        small) args="$args --small" ;;
        full) args="$args " ;;
    esac

    [ -z "$BENCHMARK" ] && usage && exit 1
    [ ! -d "$BENCHMARK" ] && error "Benchmark folder $BENCHMARK does not exist"
    export BENCHMARK

    export LC_ALL=C
    export TZ=UTC
    export DOCKER_DEFAULT_PLATFORM=linux/amd64
    KOALA_SHELL=${KOALA_SHELL:-bash}
    KOALA_CONTAINER_CMD=${KOALA_CONTAINER_CMD:-docker}
    export KOALA_SHELL
    export KOALA_INFO="time:mem:io:cpu"

    if in_container; then
        run_locally=true
    fi

    shell_word=${KOALA_SHELL%% *}
    shell_word=${shell_word##*/}
    shell_safe=$(printf '%s\n' "$shell_word" | sed 's/[^A-Za-z0-9_.-]/_/g')
    log 1 echo "Using shell: $KOALA_SHELL"
    stats_prefix="${BENCHMARK}_${shell_safe}_stats"
    time_values=""
    stats_files=""

    TOP=$(git rev-parse --show-toplevel)
    [ -z "$TOP" ] && error "Failed to determine repository top"

    VENV_DIR="$TOP/venv"
    if [ ! -d "$VENV_DIR" ]; then
        . "$TOP/.tools/ensure-uv.sh"
        uv python install 3.11
        log 2 "Creating virtual environment at $VENV_DIR with uv (python 3.11)"
        uv venv --python 3.11 "$VENV_DIR"
    fi
    log 2 "Activating virtual environment at $VENV_DIR"
    . "$VENV_DIR/bin/activate"

    log 2 "All args: $args"
    log 2 "Main args: $main_args"
    
    if [ "$run_locally" = "false" ]; then
        set | grep '^KOALA_' | while IFS='=' read -r var val; do
            log 2 "Env $var: $val"
        done

        DOCKER_IMAGE=${KOALA_DOCKER_IMAGE:-ghcr.io/binpash/benchmarks:latest}
        container_workdir=${KOALA_CONTAINER_WORKDIR:-/benchmarks}
        log 1 "Launching KOALA in $KOALA_CONTAINER_CMD container ($DOCKER_IMAGE)"
        log 2 "Pulling image: $DOCKER_IMAGE"
        $KOALA_CONTAINER_CMD pull "$DOCKER_IMAGE"

        HOST_UID=$(id -u)
        HOST_GID=$(id -g)

        # Forward any extra run options, such as a bind mount, before the image.
        start_container() {
            log 2 "Container startup: image='$DOCKER_IMAGE' workdir='$container_workdir' shell='$KOALA_SHELL' mount options='${*:-none}'" >&2
            $KOALA_CONTAINER_CMD run --rm -d \
                -e HOME="$container_workdir" \
                -u 0:0 \
                -e HOST_UID="$HOST_UID" \
                -e HOST_GID="$HOST_GID" \
                -w "$container_workdir" \
                -e KOALA_SHELL="$KOALA_SHELL" \
                "$@" \
                "$DOCKER_IMAGE" sleep infinity
        }

        if [ "$prune" = "true" ]; then
            log 1 "Running with prune mode: starting clean container"
            CONTAINER_ID=$(start_container)
        else
            log 1 "Mounting $TOP to $container_workdir in the container"
            CONTAINER_ID=$(start_container -v "$TOP:$container_workdir")
        fi

        trap '$KOALA_CONTAINER_CMD rm -f "$CONTAINER_ID" >/dev/null' EXIT

        container_exec() {
            log 2 "$KOALA_CONTAINER_CMD exec $*" >&2
            $KOALA_CONTAINER_CMD exec "$@"
        }

        run_as_root() {
            container_exec -u 0:0 "$CONTAINER_ID" "$@"
        }

        run_as_user() {
            container_exec -u "$HOST_UID:$HOST_GID" "$CONTAINER_ID" "$@"
        }

        if ! run_as_root getent passwd "$HOST_UID" >/dev/null; then
            run_as_root useradd -m -U \
                -s /bin/bash \
                -u "$HOST_UID" \
                developer || return 1
        fi

        run_as_root sh -c 'echo "#${HOST_UID} ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/developer' || return 1
        run_as_root chmod 0440 /etc/sudoers.d/developer || return 1

        run_as_root git config --system --add safe.directory "$container_workdir" &&
            run_as_root rm -f /tmp/sudo &&
            run_as_user ./setup.sh &&
            run_as_user ./main.sh "$BENCHMARK" $args $main_args --bare

        exit $?
    fi

    if ! . "$TOP/.tools/macos-path.sh"; then
        error "Failed to set up the macOS GNU-utils PATH shim (.tools/setup-gnubin.sh failed)"
    fi

    cd "$(dirname "$0")/$BENCHMARK" || error "Could not cd into benchmark folder"

    i=1
    while [ "$i" -le "$runs" ]; do
        # Download dependencies
        if [ "$i" -eq 1 ]; then
            ./install.sh $args ||
                error "Failed to download dependencies for $BENCHMARK"
        fi
        # Fetch inputs
        if [ "$i" -eq 1 ] || [ "$BENCHMARK" = "ci-cd" ]; then
            ./fetch.sh $args ||
                error "Failed to fetch inputs for $BENCHMARK"
            if [ "$measure_resources" = "true" ]; then
                python3 $TOP/.tools/create_size_inputs_json.py ||
                    error "Failed to calculate input sizes"
            fi
        fi

        # Delete outputs before each run
        if [ "$BENCHMARK" != "ci-cd" ]; then
            ./clean.sh $args
        fi

        log 1 "Executing $BENCHMARK $(date) ($i/$runs)"
        if [ "$measure_resources" = "true" ]; then
            log 1 "[*] Running dynamic resource analysis for $BENCHMARK"
            # check if deps are installed
            if ! command -v cloc >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
                echo "Please run setup.sh first to install dependencies."
                exit 1
            fi
            log 2 "Backing up process logs from previous runs in $TOP/.tools/target/backup-process-logs"
            mkdir -p "$TOP/.tools/target/process-logs"
            mkdir -p "$TOP/.tools/target/backup-process-logs"
            find "$TOP/.tools/target/process-logs" -type f \
                -exec mv {} "$TOP/.tools/target/backup-process-logs/" \; || true
            rm -f "$TOP"/.tools/target/process-logs/*
            rm -f "$TOP"/.tools/target/dynamic_analysis.jsonl

            cd "$TOP" || exit 1
            log 2 "Running: python3 $TOP/.tools/run_dynamic.py $BENCHMARK $args"
            python3 "$TOP/.tools/run_dynamic.py" "$BENCHMARK" $args || error "Failed to run $BENCHMARK"

            cd "$TOP/.tools" || exit 1
            make target/dynamic_analysis.jsonl
            python3 viz/dynamic.py "$TOP/$BENCHMARK" >/dev/null
            if [ -f "$TOP/$BENCHMARK/benchmark_stats.txt" ]; then
                log 1 "Benchmark stats generated for $BENCHMARK"
                log 1 "Stats saved to $TOP/$BENCHMARK/${stats_prefix}.txt"
                cat "$TOP/$BENCHMARK/benchmark_stats.txt"
                mv -f "$TOP/$BENCHMARK/benchmark_stats.txt" \
                "$TOP/$BENCHMARK/${stats_prefix}.txt" || error "Failed to move benchmark stats"
            else
                error "Failed to generate benchmark stats"
            fi

            log 2 "Moving backup-process logs back to $TOP/.tools/target/process-logs"
            find "$TOP/.tools/target/backup-process-logs" -type f \
                -exec mv {} "$TOP/.tools/target/process-logs/" \; || true
            cd "$TOP/$BENCHMARK" || exit 1

        elif [ "$measure_time" = "true" ]; then

            time_bin="/usr/bin/time"
            if [ "$OS" = "macos" ]; then
                time_bin="gtime"
            fi

            if [ "$run_locally" = "true" ]; then
                if ! command -v "$time_bin" >/dev/null 2>&1 || ! command -v gawk >/dev/null 2>&1; then
                    echo "Please run setup.sh first to install dependencies."
                    exit 1
                fi
            fi

            log 1 "Timing benchmark: $BENCHMARK  (run #$i)"
            log 2 "Time-cmd: $time_bin -f %e ./execute.sh $args"
            time_val_file="${BENCHMARK}_${shell_safe}_time_run${i}.txt"
            rm -f "$time_val_file"

            "$time_bin" -f "%e" -o "$time_val_file" \
                ./execute.sh $args \
                1>"${BENCHMARK}.out" \
                2>"${BENCHMARK}.err"
            CMD_STATUS=$?

            if [ -s "$time_val_file" ]; then
                runtime=$(cat "$time_val_file")
            else
                echo "Warning: could not capture runtime for run #$i" >&2
                runtime=0
            fi

            time_values="$time_values $runtime"
            [ $CMD_STATUS -ne 0 ] && error "Failed to run $BENCHMARK"

        else
            log 2 "Running benchmark: $BENCHMARK  (run #$i)"
            ./execute.sh $args 2>"$BENCHMARK.err" | tee "$BENCHMARK.out" || error "Failed to run $BENCHMARK"
        fi

        log 2 "Run #$i completed for $BENCHMARK"
        # Verify output
        log 2 "Verifying output for $BENCHMARK"
        ./validate.sh $args >"$BENCHMARK.hash" || error "Failed to verify output for $BENCHMARK"

        # Cleanup outputs
        if [ "$keep_outputs" = "false" ] && [ "$i" -eq "$runs" ]; then
            log 2 "Cleaning up outputs for $BENCHMARK"
            if [ "$run_cleanup" = "true" ]; then
                ./clean.sh -f $args
            else
                ./clean.sh $args
            fi
        fi

        if correct; then
            echo "$BENCHMARK [pass]"
        else
            echo "$BENCHMARK [fail]"
        fi

        if [ "$measure_resources" = "true" ]; then
            src_stats="$TOP/$BENCHMARK/${stats_prefix}.txt"

            if [ -f "$src_stats" ]; then
                dst_stats="$TOP/$BENCHMARK/${stats_prefix}_run${i}.txt"
                log 2 "Copying stats from $src_stats to $dst_stats"
                cp -f -- "$src_stats" "$dst_stats"
                stats_files="$stats_files $dst_stats"
            else
                echo "Warning: $src_stats not found for run #$i" >&2
            fi
        fi
        
        i=$((i + 1))
    done

    if [ "$measure_resources" = "true" ] && [ -n "$stats_files" ]; then
        # Count stats files
        stats_count=0
        for sf in $stats_files; do
            stats_count=$((stats_count + 1))
        done
        
        if [ "$stats_count" -gt 1 ]; then
            agg_script="$TOP/.tools/aggregate_stats.py"
            if [ -f "$agg_script" ]; then
                log 2 "Aggregating stats files: $stats_files"
                python3 "$agg_script" $stats_files \
                    >"$TOP/$BENCHMARK/${stats_prefix}_aggregated.txt" ||
                    echo "Aggregation failed" >&2
                log 1 "Wrote aggregated stats to $TOP/$BENCHMARK/${stats_prefix}_aggregated.txt" 
            else
                echo "Aggregation script $agg_script missing" >&2
            fi
        fi
    fi

    if [ "$measure_time" = "true" ] && [ -n "$time_values" ]; then
        # Count time values
        time_count=0
        for tv in $time_values; do
            time_count=$((time_count + 1))
        done
        
        if [ "$time_count" -gt 1 ]; then
            times_file="$TOP/$BENCHMARK/${BENCHMARK}_times_aggregated.txt"
            log 2 "Runtimes collected: $time_values"
            {
                log 1 "Aggregated Wall-Clock Runtimes"
                log 1 "========================================"
                [ "$verbosity" -gt 0 ] && printf "Runs analysed: %s\n\n" "$time_count"

                printf "%s\n" $time_values |
                    awk '
                    { sum += $1; arr[NR] = $1 }
                    END {
                        asort(arr);                       # gawk ≥ 4
                        mean = sum / NR
                        printf "Mean  : %.3f sec\n", mean
                        printf "Min   : %.3f sec\n", arr[1]
                        printf "Max   : %.3f sec\n", arr[NR]
                    }
                '

                echo
                log 1 "Per-run raw values:"
                if [ "$verbosity" -gt 0 ]; then
                    # Create temp files for process substitution replacement
                    tmpseq=$(mktemp)
                    tmpvals=$(mktemp)
                    seq 1 "$time_count" > "$tmpseq"
                    printf "%s\n" $time_values > "$tmpvals"
                    paste "$tmpseq" "$tmpvals" | awk '{printf "  run %-3s : %.3f sec\n", $1, $2}'
                    rm -f "$tmpseq" "$tmpvals"
                fi
            } >"$times_file"
            log 1 "Runtime statistics:"
            cat "$times_file"
            log 1 "Wrote aggregated runtimes to $times_file"
        fi
    fi

    if [ "$run_cleanup" = "true" ]; then
        log 1 "Cleaning up all files"

        if [ "$measure_time" = "true" ]; then
            log 2 "Removing time files"
            i=1
            while [ "$i" -le "$runs" ]; do
                rm -f "${BENCHMARK}_${shell_safe}_time_run${i}.txt"
                i=$((i + 1))
            done
            rm -f "$times_file" || true
        fi

        if [ "$measure_resources" = "true" ]; then
            log 2 "Removing resource stats files"
            for stats_file in $stats_files; do
                rm -f "$stats_file" || true
            done
            rm -f "$TOP/$BENCHMARK/${stats_prefix}.txt" || true
            rm -f "$TOP/$BENCHMARK/${stats_prefix}_aggregated.txt" || true
            rm -f "$TOP/$BENCHMARK/koala-dyn-trellis.pdf" || true
        fi

        log 2 "Removing $BENCHMARK.out, $BENCHMARK.err and $BENCHMARK.hash"
        rm -f "$BENCHMARK.out" "$BENCHMARK.err" "$BENCHMARK.hash" || true
    fi

    log 2 "Returning to original directory"
    cd - >/dev/null || exit 1

}

if [ "$1" = "--setup" ]; then
    TOP=$(git rev-parse --show-toplevel 2>/dev/null)
    if [ -z "$TOP" ]; then
        echo "Error: not inside the koala git repository" >&2
        return 1 2>/dev/null || exit 1
    fi
    if ! . "$TOP/.tools/macos-path.sh"; then
        echo "Error: .tools/setup-gnubin.sh failed; PATH was not changed." >&2
        return 1 2>/dev/null || exit 1
    fi
    if [ "$OS" = "macos" ]; then
        echo "GNU utilities on PATH: $TOP/.tools/gnubin (only persists if this was sourced, not executed)."
    else
        echo "No PATH setup needed on $OS."
    fi
    return 0 2>/dev/null || exit 0
fi

cd "$(dirname "$0")" || error "Could not cd into script folder"

main "$@"
