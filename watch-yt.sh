#!/bin/bash
# Watch YouTube videos without a browser.

usage() {
    cat <<'EOF'
Usage: watch-yt [--foreground] VIDEO_ID [video|audio]
       watch-yt [--foreground] QUEUE_FILE [video|audio]
       watch-yt enqueue VIDEO_ID... [video|audio]
       watch-yt [--foreground] --inline VIDEO_ID [VIDEO_ID ...] [video|audio]
       watch-yt resume
       watch-yt status
       watch-yt pause|unpause|next|stop
       watch-yt clean [--all]
       watch-yt help

Arguments:
  VIDEO_ID    YouTube video ID.
  QUEUE_FILE  File containing one YouTube video ID per line.
  --inline    Read video IDs from the remaining arguments.
  --foreground Run playback synchronously in the current terminal.
  enqueue    Download IDs and append them to the persistent queue.
  resume     Resume the persistent queue watcher.
  status     Show watcher, playback, and queue status.
  pause      Pause the current MPV process.
  unpause    Resume the current MPV process.
  next       Stop the current item and advance the queue.
  stop       Stop the watcher and current playback.
  clean      Remove completed queue records and media.
  clean --all
              Remove all queue records and downloaded media.
  video       Play video (default).
  audio       Play audio only.

Persistent queues use the per-user state directory and store each ID with its
downloaded path. Playback detaches by default and prints its PID and log path.
Use `--foreground` when the caller must wait for playback. Start one with
`watch-yt VIDEO_ID`; enqueue more IDs from another terminal:
  watch-yt enqueue VIDEO_ID...
Use `status`, `pause`, `unpause`, `next`, `stop`, `resume`, and `clean` to
manage the persistent queue. Failed downloads are reported and skipped. The
watcher follows the persistent queue until Ctrl-C. Explicit queue files still
ignore blank lines and lines beginning with '#'. Inline queues remain one-shot
and exit after their available IDs finish.

Help:
  -h, --help, help  Show this help message.
EOF
}

fail_usage() {
    printf 'Error: %s\n\n' "$1" >&2
    usage >&2
    return 2
}

require_cli() {
    local cli=$1

    if ! command -v "$cli" >/dev/null 2>&1; then
        echo "Required command not found: $cli" >&2
        return 1
    fi
}

require_runtime_clis() {
    local cli

    for cli in yt-dlp mpv ss mktemp flock; do
        require_cli "$cli" || return 1
    done
}

start_proxy() {
    if ! ss -tlnp | grep -q 38888; then
        require_cli systemctl || return 1
        echo 'Starting tinyproxy...'
        systemctl start tinyproxy
        sleep 1
    fi
}

run_mpv() {
    local pid_file=${CURRENT_MPV_PID_FILE:-}
    local mpv_pid

    if [ -n "$pid_file" ]; then
        mpv "$@" 2>/dev/null &
        mpv_pid=$!
        printf '%s\n' "$mpv_pid" > "$pid_file"
        wait "$mpv_pid" || true
        rm -f "$pid_file"
    else
        mpv "$@" 2>/dev/null || true
    fi
}

watch_audio() {
    local url=$1
    local stream_url

    echo 'Fetching audio stream...'
    stream_url=$(yt-dlp --proxy http://127.0.0.1:38888 --no-update -f 234 -g "$url" 2>/dev/null | head -1)
    if [ -z "$stream_url" ]; then
        stream_url=$(yt-dlp --proxy http://127.0.0.1:38888 --no-update -f 233 -g "$url" 2>/dev/null | head -1)
    fi
    if [ -z "$stream_url" ]; then
        echo 'Failed to extract audio stream URL' >&2
        return 1
    fi

    echo 'Starting MPV audio...'
    run_mpv --really-quiet --no-video "$stream_url" --audio-channels=2
}

watch_video() {
    local url=$1
    local is_live
    local stream_url
    local -a stream_urls
    local video_file=''

    is_live=$(yt-dlp --proxy http://127.0.0.1:38888 --no-update --no-playlist \
        --print '%(is_live)s' --skip-download "$url" 2>/dev/null | tail -1)

    if [ "$is_live" = 'True' ]; then
        echo 'Fetching live video stream...'
        mapfile -t stream_urls < <(yt-dlp --proxy http://127.0.0.1:38888 \
            --no-update --no-playlist \
            -f 'bestvideo[height<=720]+bestaudio/best' -g "$url" 2>/dev/null)
        if [ "${#stream_urls[@]}" -eq 0 ] || [ -z "${stream_urls[0]}" ]; then
            echo 'Failed to extract live stream URL' >&2
            return 1
        fi

        echo 'Starting MPV video...'
        if [ "${#stream_urls[@]}" -gt 1 ]; then
            run_mpv --really-quiet --audio-file="${stream_urls[1]}" \
                "${stream_urls[0]}"
        else
            run_mpv --really-quiet "${stream_urls[0]}"
        fi
        return
    fi

    video_file=$(mktemp --suffix=.mp4)
    rm -f "$video_file"
    trap 'rm -f "$video_file"' RETURN
    echo 'Downloading video through proxy...'
    if ! yt-dlp --proxy http://127.0.0.1:38888 --no-update --no-playlist \
        -f 'best[height<=720][vcodec!=none][acodec!=none]/best[vcodec!=none][acodec!=none]' \
        -o "$video_file" "$url"; then
        echo 'Failed to download video' >&2
        return 1
    fi

    echo 'Starting MPV video...'
    run_mpv --really-quiet "$video_file"
}

parse_inline_arguments() {
    local output_file=$1
    local mode=video
    local argument
    local last_argument
    shift

    if [ "$#" -eq 0 ]; then
        echo 'Inline queue requires at least one video ID' >&2
        return 1
    fi

    last_argument=${!#}
    if [ "$last_argument" = video ] || [ "$last_argument" = audio ]; then
        mode=$last_argument
        set -- "${@:1:$(($# - 1))}"
    fi

    if [ "$#" -eq 0 ]; then
        echo 'Inline queue requires at least one video ID' >&2
        return 1
    fi

    : > "$output_file"
    for argument in "$@"; do
        printf '%s\n' "$argument" >> "$output_file"
    done
    printf '%s\n' "$mode"
}

read_queue_file() {
    local queue_file=$1
    local line
    local found=0

    if [ ! -r "$queue_file" ]; then
        echo "Unable to read queue file: $queue_file" >&2
        return 1
    fi

    while IFS= read -r line || [ -n "$line" ]; do
        line=${line#"${line%%[![:space:]]*}"}
        line=${line%"${line##*[![:space:]]}"}
        if [ -z "$line" ] || [ "${line:0:1}" = '#' ]; then
            continue
        fi
        printf '%s\n' "$line"
        found=1
    done < "$queue_file"

    if [ "$found" -eq 0 ]; then
        echo "Queue file has no video IDs: $queue_file" >&2
        return 1
    fi
}

queue_entry_is_live() {
    local url=$1
    yt-dlp --proxy http://127.0.0.1:38888 --no-update --no-playlist \
        --print '%(is_live)s' --skip-download "$url" 2>/dev/null | tail -1
}

queue_download() {
    local url=$1
    local output=$2
    local mode=$3

    if [ "$mode" = 'audio' ]; then
        yt-dlp --proxy http://127.0.0.1:38888 --no-update --no-playlist \
            -f 'bestaudio/best' -o "$output" "$url"
    else
        yt-dlp --proxy http://127.0.0.1:38888 --no-update --no-playlist \
            -f 'best[height<=720][vcodec!=none][acodec!=none]/best[vcodec!=none][acodec!=none]' \
            -o "$output" "$url"
    fi
}

persistent_store_dir() {
    local state_home=${XDG_STATE_HOME:-$HOME/.local/state}
    printf '%s/watch-yt\n' "$state_home"
}

persistent_store_init() {
    local store_dir=$1

    if ! mkdir -p "$store_dir/downloads"; then
        echo "Unable to create queue store: $store_dir" >&2
        return 1
    fi
    if ! touch "$store_dir/queue.tsv"; then
        echo "Unable to create queue file: $store_dir/queue.tsv" >&2
        return 1
    fi
}

persistent_acquire_lock() {
    local store_dir=$1
    local lock_fd

    exec {lock_fd}>"$store_dir/queue.lock" || return 1
    if ! flock -n "$lock_fd"; then
        exec {lock_fd}>&-
        echo 'Queue is busy; try again later.' >&2
        return 1
    fi
    QUEUE_LOCK_FD=$lock_fd
}

persistent_release_lock() {
    if [ -n "${QUEUE_LOCK_FD:-}" ]; then
        flock -u "$QUEUE_LOCK_FD" || true
        exec {QUEUE_LOCK_FD}>&-
        QUEUE_LOCK_FD=
    fi
}

persistent_read_pid() {
    local pid_file=$1
    local pid

    [ -r "$pid_file" ] || return 1
    read -r pid < "$pid_file" || return 1
    case "$pid" in
        ''|*[!0-9]*) return 1 ;;
    esac
    kill -0 "$pid" 2>/dev/null || return 1
    printf '%s\n' "$pid"
}

persistent_watcher_is_running() {
    persistent_read_pid "$(persistent_store_dir)/watcher.pid" >/dev/null
}

persistent_queue_record() {
    local id=$1
    local store_dir=$2
    local mode=$3
    local url="https://www.youtube.com/watch?v=$id"
    local is_live
    local output

    is_live=$(queue_entry_is_live "$url")
    if [ -z "$is_live" ]; then
        echo "Failed to inspect video: $id" >&2
        return 1
    fi
    if [ "$is_live" = 'True' ]; then
        printf '%s\t\tlive\t%s\n' "$id" "$mode" >> "$store_dir/queue.tsv"
        return 0
    fi

    output=$(mktemp "$store_dir/downloads/video-XXXXXX.mp4") || return 1
    rm -f "$output"
    echo "Downloading video $id through proxy..."
    if ! queue_download "$url" "$output" "$mode"; then
        echo "Failed to download video: $id" >&2
        rm -f "$output"
        return 1
    fi
    printf '%s\t%s\tfile\t%s\n' "$id" "$output" "$mode" >> "$store_dir/queue.tsv"
}

run_enqueue_command() {
    local ids_file
    local mode
    local store_dir
    local id
    local status=0

    ids_file=$(mktemp) || return 1
    if ! mode=$(parse_inline_arguments "$ids_file" "$@"); then
        rm -f "$ids_file"
        fail_usage 'Invalid enqueue command'
        return $?
    fi
    if ! require_runtime_clis; then
        rm -f "$ids_file"
        return 1
    fi
    start_proxy || {
        rm -f "$ids_file"
        return 1
    }
    store_dir=$(persistent_store_dir)
    if ! persistent_store_init "$store_dir"; then
        rm -f "$ids_file"
        return 1
    fi
    if ! persistent_acquire_lock "$store_dir"; then
        rm -f "$ids_file"
        return 1
    fi
    while IFS= read -r id; do
        if ! persistent_queue_record "$id" "$store_dir" "$mode"; then
            status=1
        fi
    done < "$ids_file"
    persistent_release_lock
    rm -f "$ids_file"
    return "$status"
}

persistent_read_cursor() {
    local cursor_file=$1
    local cursor=0

    if [ -r "$cursor_file" ]; then
        IFS= read -r cursor < "$cursor_file" || true
    fi
    case "$cursor" in
        ''|*[!0-9]*) cursor=0 ;;
    esac
    printf '%s\n' "$cursor"
}

persistent_write_cursor() {
    local cursor_file=$1
    local cursor=$2
    local temporary

    temporary=$(mktemp "${cursor_file}.XXXXXX") || return 1
    printf '%s\n' "$cursor" > "$temporary"
    mv -f "$temporary" "$cursor_file"
}

persistent_drain_queue() {
    local queue_fd=$1
    local cursor_file=$2
    local line
    local record
    local id
    local path
    local kind
    local item_mode
    local line_bytes

    while :; do
        line=
        if IFS= read -r line <&"$queue_fd"; then
            record=$line
            line_bytes=$(printf '%s\n' "$line" | wc -c)
            if [ -n "${QUEUE_PENDING:-}" ]; then
                record=$QUEUE_PENDING$line
                line_bytes=$((QUEUE_PENDING_BYTES + line_bytes))
            fi
            QUEUE_PENDING=
            QUEUE_PENDING_BYTES=0
            PERSISTENT_NEXT_OFFSET=$((PERSISTENT_NEXT_OFFSET + line_bytes))
            if [ -z "$record" ]; then
                persistent_write_cursor "$cursor_file" "$PERSISTENT_NEXT_OFFSET"
                continue
            fi
            id=${record%%$'\t'*}
            if [ "$id" = "$record" ]; then
                echo "Skipping malformed queue record" >&2
                persistent_write_cursor "$cursor_file" "$PERSISTENT_NEXT_OFFSET"
                continue
            fi
            record=${record#*$'\t'}
            path=${record%%$'\t'*}
            record=${record#*$'\t'}
            kind=${record%%$'\t'*}
            if [ "$kind" = "$record" ]; then
                item_mode=video
            else
                item_mode=${record#*$'\t'}
            fi
            if [ "$kind" != file ] && [ "$kind" != live ]; then
                echo "Skipping malformed queue record: $id" >&2
                persistent_write_cursor "$cursor_file" "$PERSISTENT_NEXT_OFFSET"
                continue
            fi
            if [ "$kind" = file ] && [ ! -f "$path" ]; then
                echo "Skipping unavailable queue record: $id" >&2
                persistent_write_cursor "$cursor_file" "$PERSISTENT_NEXT_OFFSET"
                continue
            fi
            QUEUE_IDS+=("$id")
            QUEUE_URLS+=("https://www.youtube.com/watch?v=$id")
            QUEUE_KINDS+=("$kind")
            QUEUE_PATHS+=("$path")
            QUEUE_MODES+=("$item_mode")
            QUEUE_CURSOR_OFFSETS+=("$PERSISTENT_NEXT_OFFSET")
        else
            if [ -n "$line" ]; then
                QUEUE_PENDING=${QUEUE_PENDING:-}$line
                line_bytes=$(printf '%s' "$line" | wc -c)
                QUEUE_PENDING_BYTES=$((QUEUE_PENDING_BYTES + line_bytes))
            fi
            break
        fi
    done
}
persistent_play_queue() {
    local mode=$1
    local queue_fd=$2
    local cursor_file=$3
    local follow_mode=$4
    local current_file=$5
    local index=0

    while :; do
        if [ "$index" -lt "${#QUEUE_IDS[@]}" ]; then
            printf '%s\t%s\n' "${QUEUE_IDS[$index]}" \
                "${QUEUE_PATHS[$index]}" > "$current_file"
            play_queue_item "$index" "${QUEUE_MODES[$index]}"
            persistent_write_cursor "$cursor_file" \
                "${QUEUE_CURSOR_OFFSETS[$index]}"
            rm -f "$current_file"
            index=$((index + 1))
            persistent_drain_queue "$queue_fd" "$cursor_file"
            continue
        fi
        if [ "$follow_mode" != follow ]; then
            break
        fi
        sleep 1
        persistent_drain_queue "$queue_fd" "$cursor_file"
    done
}

persistent_watch_queue() {
    local store_dir=$1
    local mode=$2
    local follow_mode=$3
    local queue_file="$store_dir/queue.tsv"
    local cursor_file="$store_dir/cursor"
    local watcher_pid_file="$store_dir/watcher.pid"
    local mpv_pid_file="$store_dir/mpv.pid"
    local current_file="$store_dir/current"
    local queue_fd
    local cursor
    local queue_size

    persistent_store_init "$store_dir" || return 1
    printf '%s\n' "$$" > "$watcher_pid_file"
    CURRENT_MPV_PID_FILE=$mpv_pid_file
    cursor=$(persistent_read_cursor "$cursor_file")
    queue_size=$(wc -c < "$queue_file")
    if [ "$cursor" -gt "$queue_size" ]; then
        cursor=0
    fi
    exec {queue_fd}<"$queue_file" || return 1
    if [ "$cursor" -gt 0 ]; then
        dd bs=1 count="$cursor" <&"$queue_fd" >/dev/null 2>&1 || true
    fi

    cleanup_persistent_queue() {
        exec {queue_fd}<&- 2>/dev/null || true
        rm -f "$watcher_pid_file" "$mpv_pid_file" "$current_file"
        CURRENT_MPV_PID_FILE=
    }
    trap 'cleanup_persistent_queue; exit 130' INT TERM
    trap cleanup_persistent_queue EXIT
    QUEUE_IDS=()
    QUEUE_URLS=()
    QUEUE_KINDS=()
    QUEUE_PATHS=()
    QUEUE_MODES=()
    QUEUE_CURSOR_OFFSETS=()
    QUEUE_PENDING=
    QUEUE_PENDING_BYTES=0
    PERSISTENT_NEXT_OFFSET=$cursor
    persistent_drain_queue "$queue_fd" "$cursor_file"
    persistent_play_queue "$mode" "$queue_fd" "$cursor_file" "$follow_mode" \
        "$current_file"
    trap - INT TERM EXIT
    cleanup_persistent_queue
}

prepare_queue_entry() {
    local id=$1
    local workspace=$2
    local mode=$3
    local index=$4
    local url="https://www.youtube.com/watch?v=$id"
    local is_live
    local output

    is_live=$(queue_entry_is_live "$url")
    if [ -z "$is_live" ]; then
        echo "Failed to inspect video: $id" >&2
        return 0
    fi
    if [ "$is_live" = 'True' ]; then
        QUEUE_IDS+=("$id")
        QUEUE_URLS+=("$url")
        QUEUE_KINDS+=(live)
        QUEUE_PATHS+=('')
        return 0
    fi

    output="$workspace/$index.mp4"
    echo "Downloading video $id through proxy..."
    if ! queue_download "$url" "$output" "$mode"; then
        echo "Failed to download video: $id" >&2
        return 0
    fi

    QUEUE_IDS+=("$id")
    QUEUE_URLS+=("$url")
    QUEUE_KINDS+=(file)
    QUEUE_PATHS+=("$output")
}

drain_queue_file() {
    local queue_fd=$1
    local workspace=$2
    local mode=$3
    local line
    local id

    while :; do
        line=
        if IFS= read -r line <&"$queue_fd"; then
            id=$QUEUE_PENDING$line
            QUEUE_PENDING=
            id=${id#"${id%%[![:space:]]*}"}
            id=${id%"${id##*[![:space:]]}"}
            if [ -n "$id" ] && [ "${id:0:1}" != '#' ]; then
                prepare_queue_entry "$id" "$workspace" "$mode" "$QUEUE_NEXT_INDEX"
                QUEUE_NEXT_INDEX=$((QUEUE_NEXT_INDEX + 1))
            fi
        else
            QUEUE_PENDING=$QUEUE_PENDING$line
            break
        fi
    done
}

play_queue_item() {
    local index=$1
    local mode=$2
    local path=${QUEUE_PATHS[$index]}
    local url=${QUEUE_URLS[$index]}

    if [ "${QUEUE_KINDS[$index]}" = live ]; then
        if [ "$mode" = audio ]; then
            watch_audio "$url" || true
        else
            watch_video "$url" || true
        fi
        return
    fi

    if [ "$mode" = audio ]; then
        echo "Starting MPV audio..."
        run_mpv --really-quiet --no-video "$path" --audio-channels=2
    else
        echo 'Starting MPV video...'
        run_mpv --really-quiet "$path"
    fi
}

play_queue() {
    local mode=$1
    local queue_fd=$2
    local workspace=$3
    local follow_mode=$4
    local index=0

    while :; do
        if [ "$index" -lt "${#QUEUE_IDS[@]}" ]; then
            play_queue_item "$index" "$mode"
            index=$((index + 1))
            drain_queue_file "$queue_fd" "$workspace" "$mode"
            continue
        fi
        if [ "$follow_mode" != follow ]; then
            break
        fi
        sleep 1
        drain_queue_file "$queue_fd" "$workspace" "$mode"
    done
}

watch_queue() {
    local queue_file=$1
    local mode=${2:-video}
    local follow_mode=${3:-once}
    local workspace
    local queue_fd

    workspace=$(mktemp -d)
    cleanup_queue() {
        rm -rf "$workspace"
    }
    trap cleanup_queue EXIT
    trap 'cleanup_queue; exit 130' INT TERM

    if [ ! -r "$queue_file" ]; then
        echo "Unable to read queue file: $queue_file" >&2
        trap - INT TERM EXIT
        cleanup_queue
        return 1
    fi
    if ! exec {queue_fd}<"$queue_file"; then
        echo "Unable to read queue file: $queue_file" >&2
        trap - INT TERM EXIT
        cleanup_queue
        return 1
    fi

    QUEUE_IDS=()
    QUEUE_URLS=()
    QUEUE_KINDS=()
    QUEUE_PATHS=()
    QUEUE_NEXT_INDEX=0
    QUEUE_PENDING=
    drain_queue_file "$queue_fd" "$workspace" "$mode"
    play_queue "$mode" "$queue_fd" "$workspace" "$follow_mode"

    exec {queue_fd}<&-
    trap - INT TERM EXIT
    cleanup_queue
}

persistent_current_mpv_pid() {
    persistent_read_pid "$(persistent_store_dir)/mpv.pid"
}

persistent_control_signal() {
    local signal=$1
    local action=$2
    local pid

    pid=$(persistent_current_mpv_pid) || {
        echo "No active MPV process to $action." >&2
        return 1
    }
    kill "-$signal" "$pid" || {
        echo "Unable to $action MPV process $pid." >&2
        return 1
    }
}

persistent_next() {
    persistent_control_signal CONT advance || return 1
    persistent_control_signal TERM advance
}

persistent_stop() {
    local store_dir
    local watcher_pid=''
    local mpv_pid=''

    store_dir=$(persistent_store_dir)
    watcher_pid=$(persistent_read_pid "$store_dir/watcher.pid") || true
    mpv_pid=$(persistent_read_pid "$store_dir/mpv.pid") || true
    if [ -z "$watcher_pid" ] && [ -z "$mpv_pid" ]; then
        echo 'Watcher is already stopped.'
        return 0
    fi
    [ -n "$watcher_pid" ] && kill -TERM "$watcher_pid" 2>/dev/null || true
    [ -n "$mpv_pid" ] && kill -CONT "$mpv_pid" 2>/dev/null || true
    [ -n "$mpv_pid" ] && kill -TERM "$mpv_pid" 2>/dev/null || true
}

persistent_resume() {
    local store_dir=$1

    if persistent_watcher_is_running; then
        echo 'Watcher is already running.' >&2
        return 1
    fi
    if ! require_runtime_clis; then
        return 1
    fi
    start_proxy || return 1
    persistent_watch_queue "$store_dir" video follow
}

persistent_clean() {
    local store_dir
    local queue_file
    local cursor_file
    local cursor
    local temporary
    local clean_all=${1:-}

    store_dir=$(persistent_store_dir)
    if persistent_watcher_is_running || persistent_current_mpv_pid >/dev/null; then
        echo 'Stop the watcher before cleaning the queue.' >&2
        return 1
    fi
    persistent_store_init "$store_dir" || return 1
    persistent_acquire_lock "$store_dir" || return 1
    queue_file="$store_dir/queue.tsv"
    cursor_file="$store_dir/cursor"
    if [ "$clean_all" = --all ]; then
        find "$store_dir/downloads" -type f -delete
        : > "$queue_file"
    else
        cursor=$(persistent_read_cursor "$cursor_file")
        if [ "$cursor" -gt 0 ]; then
            head -c "$cursor" "$queue_file" |
                while IFS=$'\t' read -r _ path _ _; do
                    [ -n "$path" ] && rm -f "$path"
                done
        fi
        temporary=$(mktemp "${queue_file}.XXXXXX") || {
            persistent_release_lock
            return 1
        }
        tail -c +"$((cursor + 1))" "$queue_file" > "$temporary"
        mv -f "$temporary" "$queue_file"
    fi
    persistent_write_cursor "$cursor_file" 0
    persistent_release_lock
}

persistent_status() {
    local store_dir
    local watcher_pid=''
    local mpv_pid=''
    local current=''
    local total=0
    local cursor=0
    local queue_size=0
    local pending=0
    local playback_state=idle

    store_dir=$(persistent_store_dir)
    persistent_store_init "$store_dir" || return 1
    watcher_pid=$(persistent_read_pid "$store_dir/watcher.pid") || true
    mpv_pid=$(persistent_read_pid "$store_dir/mpv.pid") || true
    if [ -n "$watcher_pid" ]; then
        printf 'Watcher: running (PID %s)\n' "$watcher_pid"
    else
        echo 'Watcher: stopped'
    fi
    if [ -n "$mpv_pid" ]; then
        case "$(ps -o stat= -p "$mpv_pid" 2>/dev/null)" in
            *T*) playback_state=paused ;;
            *) playback_state=playing ;;
        esac
        printf 'MPV: %s (PID %s)\n' "$playback_state" "$mpv_pid"
    else
        echo 'MPV: idle'
    fi
    if [ -r "$store_dir/current" ]; then
        IFS=$'\t' read -r current _ < "$store_dir/current" || true
        [ -n "$current" ] && printf 'Current: %s\n' "$current"
    fi
    total=$(wc -l < "$store_dir/queue.tsv")
    cursor=$(persistent_read_cursor "$store_dir/cursor")
    queue_size=$(wc -c < "$store_dir/queue.tsv")
    if [ "$cursor" -lt "$queue_size" ]; then
        pending=$(tail -c +"$((cursor + 1))" "$store_dir/queue.tsv" | wc -l)
    fi
    printf 'Queue: %s records, %s pending\n' "$total" "$pending"
}

persistent_resume_detached() {
    local store_dir
    local resume_lock
    local child_pid
    local attempt

    store_dir=$(persistent_store_dir)
    resume_lock="$store_dir/resume.lock"
    mkdir -p "$store_dir" || return 1
    exec {resume_lock_fd}>"$resume_lock" || return 1
    if ! flock -n "$resume_lock_fd"; then
        exec {resume_lock_fd}>&-
        echo 'Watcher startup is already in progress.' >&2
        return 1
    fi
    if persistent_watcher_is_running; then
        flock -u "$resume_lock_fd"
        exec {resume_lock_fd}>&-
        echo 'Watcher is already running.' >&2
        return 1
    fi
    detach_playback resume || {
        flock -u "$resume_lock_fd"
        exec {resume_lock_fd}>&-
        return 1
    }
    child_pid=$DETACHED_PID
    for attempt in $(seq 1 100); do
        persistent_watcher_is_running && break
        kill -0 "$child_pid" 2>/dev/null || break
        sleep 0.01
    done
    flock -u "$resume_lock_fd"
    exec {resume_lock_fd}>&-
}

DETACHED_PID=

detach_playback() {
    local log_dir
    local log_file
    local pid

    log_dir="$(persistent_store_dir)/logs"
    if ! mkdir -p "$log_dir"; then
        echo "Unable to create watcher log directory: $log_dir" >&2
        return 1
    fi
    log_file=$(mktemp "$log_dir/watcher-XXXXXX.log") || return 1
    nohup "$0" --foreground "$@" > "$log_file" 2>&1 < /dev/null &
    pid=$!
    DETACHED_PID=$pid
    printf 'Started watcher PID %s\nLog: %s\n' "$pid" "$log_file"
}


main() {
    local video_id
    local mode
    local store_dir
    local inline_queue
    local status
    local foreground=0

    if [ "${1:-}" = '--foreground' ]; then
        foreground=1
        shift
    fi
    if [ "$#" -eq 0 ]; then
        fail_usage 'Missing VIDEO_ID argument'
        return $?
    fi

    case "$1" in
        enqueue)
            shift
            run_enqueue_command "$@"
            return $?
            ;;
        resume)
            if [ "$#" -ne 1 ]; then
                fail_usage 'resume does not accept arguments'
                return $?
            fi
            if [ "$foreground" -eq 0 ]; then
                persistent_resume_detached
                return $?
            fi
            persistent_resume "$(persistent_store_dir)"
            return $?
            ;;
        status)
            if [ "$#" -ne 1 ]; then
                fail_usage 'status does not accept arguments'
                return $?
            fi
            persistent_status
            return $?
            ;;
        pause|unpause)
            if [ "$#" -ne 1 ]; then
                fail_usage "$1 does not accept arguments"
                return $?
            fi
            if [ "$1" = pause ]; then
                persistent_control_signal STOP pause
            else
                persistent_control_signal CONT unpause
            fi
            return $?
            ;;
        next)
            if [ "$#" -ne 1 ]; then
                fail_usage 'next does not accept arguments'
                return $?
            fi
            persistent_next
            return $?
            ;;
        stop)
            if [ "$#" -ne 1 ]; then
                fail_usage 'stop does not accept arguments'
                return $?
            fi
            persistent_stop
            return $?
            ;;
        clean)
            if [ "$#" -gt 2 ] || { [ "$#" -eq 2 ] && [ "$2" != --all ]; }; then
                fail_usage 'clean accepts only --all'
                return $?
            fi
            persistent_clean "${2:-}"
            return $?
            ;;
        --inline)
            shift
            require_cli mktemp || return 1
            inline_queue=$(mktemp) || return 1
            if ! mode=$(parse_inline_arguments "$inline_queue" "$@"); then
                rm -f "$inline_queue"
                fail_usage 'Invalid inline queue'
                return $?
            fi
            if [ "$foreground" -eq 0 ]; then
                rm -f "$inline_queue"
                detach_playback --inline "$@"
                return $?
            fi
            if ! require_runtime_clis; then
                rm -f "$inline_queue"
                return 1
            fi
            start_proxy || {
                rm -f "$inline_queue"
                return 1
            }
            watch_queue "$inline_queue" "$mode" once
            status=$?
            rm -f "$inline_queue"
            return "$status"
            ;;
        help|-h|--help)
            if [ "$#" -ne 1 ]; then
                fail_usage "Unexpected argument: $2"
                return $?
            fi
            usage
            return 0
            ;;
    esac

    if [ "$#" -gt 2 ]; then
        fail_usage 'Too many arguments'
        return $?
    fi

    video_id=$1
    mode=${2:-video}
    case "$mode" in
        video|audio)
            ;;
        help|-h|--help)
            usage
            return 0
            ;;
        *)
            fail_usage "Unknown mode: $mode"
            return $?
            ;;
    esac
    if [ "$foreground" -eq 0 ]; then
        require_cli mktemp || return 1
        detach_playback "$@"
        return $?
    fi

    if ! require_runtime_clis; then
        return 1
    fi
    start_proxy || return 1
    if [ -f "$video_id" ]; then
        watch_queue "$video_id" "$mode" follow
        return $?
    fi

    store_dir=$(persistent_store_dir)
    if ! persistent_store_init "$store_dir"; then
        return 1
    fi
    if ! persistent_acquire_lock "$store_dir"; then
        return 1
    fi
    if ! persistent_queue_record "$video_id" "$store_dir" "$mode"; then
        persistent_release_lock
        return 1
    fi
    persistent_release_lock
    persistent_watch_queue "$store_dir" "$mode" follow
}

if [ "${WATCH_YT_NO_MAIN:-0}" -ne 1 ]; then
    main "$@"
fi
