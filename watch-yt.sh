#!/bin/bash
# Watch YouTube videos without a browser.

usage() {
    cat <<'EOF'
Usage: watch-yt [--foreground] VIDEO_ID [video|audio]
       watch-yt [--foreground] QUEUE_FILE [video|audio]
       watch-yt enqueue VIDEO_ID... [video|audio]
       watch-yt [--foreground] --inline VIDEO_ID [VIDEO_ID ...] [video|audio]
       watch-yt help

Arguments:
  VIDEO_ID    YouTube video ID.
  QUEUE_FILE  File containing one YouTube video ID per line.
  --inline    Read video IDs from the remaining arguments.
  --foreground Run playback synchronously in the current terminal.
  enqueue    Download IDs, append them, and start the watcher if needed.
  video       Play video (default).
  audio       Play audio only.

Persistent queues use the per-user state directory and store each ID with its
downloaded path. Playback detaches by default and prints its PID and log path.
Use `--foreground` when the caller must wait for playback. Start one with
`watch-yt VIDEO_ID`; enqueue more IDs from another terminal:
  watch-yt enqueue VIDEO_ID...
Each ID is downloaded before it is added. Failed downloads are reported and
skipped. The watcher follows the persistent queue until Ctrl-C. Explicit queue
files still ignore blank lines and lines beginning with '#'. Inline queues
remain one-shot and exit after their available IDs finish.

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

    for cli in yt-dlp mpv ss mktemp; do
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
    mpv --really-quiet --no-video "$stream_url" --audio-channels=2 2>/dev/null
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
            mpv --really-quiet --audio-file="${stream_urls[1]}" \
                "${stream_urls[0]}" 2>/dev/null
        else
            mpv --really-quiet "${stream_urls[0]}" 2>/dev/null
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
    mpv --really-quiet "$video_file" 2>/dev/null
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
    while IFS= read -r id; do
        if ! persistent_queue_record "$id" "$store_dir" "$mode"; then
            status=1
        fi
    done < "$ids_file"
    if ! start_persistent_watcher "$store_dir" "$mode"; then
        status=1
    fi
    rm -f "$ids_file"
    return "$status"
}

persistent_watcher_pid_file() {
    local store_dir=$1

    printf '%s/watcher.pid\n' "$store_dir"
}

persistent_watcher_is_running() {
    local store_dir=$1
    local pid_file
    local pid

    pid_file=$(persistent_watcher_pid_file "$store_dir")
    if [ ! -r "$pid_file" ]; then
        return 1
    fi
    IFS= read -r pid < "$pid_file" || true
    case "$pid" in
        ''|*[!0-9]*) rm -f "$pid_file"; return 1 ;;
    esac
    if kill -0 "$pid" 2>/dev/null; then
        return 0
    fi
    rm -f "$pid_file"
    return 1
}

persistent_watcher_register() {
    local store_dir=$1
    local pid_file
    local existing_pid=''

    pid_file=$(persistent_watcher_pid_file "$store_dir")
    if [ -r "$pid_file" ]; then
        IFS= read -r existing_pid < "$pid_file" || true
    fi
    if [ -z "$existing_pid" ] || [ "$existing_pid" = "$$" ] || \
        ! kill -0 "$existing_pid" 2>/dev/null; then
        printf '%s\n' "$$" > "$pid_file"
    fi
}

persistent_watcher_cleanup() {
    local store_dir=$1
    local pid_file
    local pid=''

    pid_file=$(persistent_watcher_pid_file "$store_dir")
    if [ -r "$pid_file" ]; then
        IFS= read -r pid < "$pid_file" || true
        if [ "$pid" = "$$" ]; then
            rm -f "$pid_file"
        fi
    fi
}

start_persistent_watcher() {
    local store_dir=$1
    local mode=$2
    local log_dir
    local log_file
    local pid_file
    local pid
    local lock_dir="$store_dir/watcher.lock"
    local lock_owner=''
    local script=${WATCH_YT_SCRIPT:-${BASH_SOURCE[0]}}

    persistent_watcher_is_running "$store_dir" && return 0
    if ! mkdir "$lock_dir" 2>/dev/null; then
        if [ -r "$lock_dir/pid" ]; then
            IFS= read -r lock_owner < "$lock_dir/pid" || true
        fi
        if [ -n "$lock_owner" ] && kill -0 "$lock_owner" 2>/dev/null; then
            for _ in $(seq 1 20); do
                persistent_watcher_is_running "$store_dir" && return 0
                sleep 0.05
            done
            return 1
        fi
        rm -rf "$lock_dir"
        mkdir "$lock_dir" || return 1
    fi
    printf '%s\n' "$$" > "$lock_dir/pid"
    log_dir="$store_dir/logs"
    if ! mkdir -p "$log_dir"; then
        rm -rf "$lock_dir"
        return 1
    fi
    if ! log_file=$(mktemp "$log_dir/watcher-XXXXXX.log"); then
        rm -rf "$lock_dir"
        return 1
    fi
    pid_file=$(persistent_watcher_pid_file "$store_dir")
    nohup bash "$script" --persistent-watch "$store_dir" "$mode" \
        > "$log_file" 2>&1 < /dev/null &
    pid=$!
    printf '%s\n' "$pid" > "$pid_file"
    rm -rf "$lock_dir"
    printf 'Started persistent watcher PID %s\nLog: %s\n' "$pid" "$log_file"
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
    local index=0

    while :; do
        if [ "$index" -lt "${#QUEUE_IDS[@]}" ]; then
            play_queue_item "$index" "${QUEUE_MODES[$index]}"
            persistent_write_cursor "$cursor_file" \
                "${QUEUE_CURSOR_OFFSETS[$index]}"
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
    local queue_fd
    local cursor
    local queue_size

    persistent_store_init "$store_dir" || return 1
    persistent_watcher_register "$store_dir"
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
    }
    cleanup_persistent_watcher_queue() {
        cleanup_persistent_queue
        persistent_watcher_cleanup "$store_dir"
    }
    trap 'cleanup_persistent_watcher_queue; exit 130' INT TERM
    trap cleanup_persistent_watcher_queue EXIT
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
    persistent_play_queue "$mode" "$queue_fd" "$cursor_file" "$follow_mode"
    trap - INT TERM EXIT
    cleanup_persistent_watcher_queue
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
        mpv --really-quiet --no-video "$path" --audio-channels=2 2>/dev/null || true
    else
        echo 'Starting MPV video...'
        mpv --really-quiet "$path" 2>/dev/null || true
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
        --persistent-watch)
            shift
            if [ "$#" -ne 2 ]; then
                fail_usage 'Invalid persistent watcher arguments'
                return $?
            fi
            persistent_watch_queue "$1" "$2" follow
            return $?
            ;;
        enqueue)
            shift
            run_enqueue_command "$@"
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
    if ! persistent_queue_record "$video_id" "$store_dir" "$mode"; then
        return 1
    fi
    persistent_watch_queue "$store_dir" "$mode" follow
}

if [ "${WATCH_YT_NO_MAIN:-0}" -ne 1 ]; then
    main "$@"
fi
