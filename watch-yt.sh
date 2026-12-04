#!/bin/bash
# Watch YouTube videos without a browser.

usage() {
    cat <<'EOF'
Usage: watch-yt VIDEO_ID [video|audio]
       watch-yt QUEUE_FILE [video|audio]
       watch-yt --inline VIDEO_ID [VIDEO_ID ...] [video|audio]
       watch-yt help

Arguments:
  VIDEO_ID    YouTube video ID.
  QUEUE_FILE  File containing one YouTube video ID per line.
  --inline    Read video IDs from the remaining arguments.
  video       Play video (default).
  audio       Play audio only.

Queue files ignore blank lines and lines beginning with '#'. Non-livestream
videos are downloaded before playback. Failed downloads are skipped.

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

prepare_queue() {
    local queue_file=$1
    local workspace=$2
    local mode=${3:-video}
    local ids_output
    local id
    local index=0
    local url
    local is_live
    local output

    if ! ids_output=$(read_queue_file "$queue_file"); then
        return 1
    fi

    QUEUE_IDS=()
    QUEUE_URLS=()
    QUEUE_KINDS=()
    QUEUE_PATHS=()

    while IFS= read -r id; do
        url="https://www.youtube.com/watch?v=$id"
        is_live=$(queue_entry_is_live "$url")
        if [ -z "$is_live" ]; then
            echo "Failed to inspect video: $id" >&2
            index=$((index + 1))
            continue
        fi
        if [ "$is_live" = 'True' ]; then
            QUEUE_IDS+=("$id")
            QUEUE_URLS+=("$url")
            QUEUE_KINDS+=(live)
            QUEUE_PATHS+=('')
            index=$((index + 1))
            continue
        fi

        output="$workspace/$index.mp4"
        echo "Downloading video $id through proxy..."
        if ! queue_download "$url" "$output" "$mode"; then
            echo "Failed to download video: $id" >&2
            index=$((index + 1))
            continue
        fi

        QUEUE_IDS+=("$id")
        QUEUE_URLS+=("$url")
        QUEUE_KINDS+=(file)
        QUEUE_PATHS+=("$output")
        index=$((index + 1))
    done <<< "$ids_output"
}

play_queue() {
    local index
    local path
    local url
    local mode=$1

    for index in "${!QUEUE_IDS[@]}"; do
        path=${QUEUE_PATHS[$index]}
        url=${QUEUE_URLS[$index]}
        if [ "${QUEUE_KINDS[$index]}" = live ]; then
            if [ "$mode" = audio ]; then
                watch_audio "$url" || true
            else
                watch_video "$url" || true
            fi
            continue
        fi

        if [ "$mode" = audio ]; then
            echo "Starting MPV audio..."
            mpv --really-quiet --no-video "$path" --audio-channels=2 2>/dev/null || true
        else
            echo 'Starting MPV video...'
            mpv --really-quiet "$path" 2>/dev/null || true
        fi
    done
}

watch_queue() {
    local queue_file=$1
    local mode=$2
    local workspace

    workspace=$(mktemp -d)
    cleanup_queue() {
        rm -rf "$workspace"
    }
    trap cleanup_queue INT TERM EXIT

    if ! prepare_queue "$queue_file" "$workspace" "$mode"; then
        return 1
    fi
    play_queue "$mode"
}

main() {
    local video_id
    local mode
    local url
    local inline_queue
    local status

    if [ "$#" -eq 0 ]; then
        fail_usage 'Missing VIDEO_ID argument'
        return $?
    fi

    case "$1" in
        --inline)
            shift
            require_cli mktemp || return 1
            inline_queue=$(mktemp) || return 1
            if ! mode=$(parse_inline_arguments "$inline_queue" "$@"); then
                rm -f "$inline_queue"
                fail_usage 'Invalid inline queue'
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
            watch_queue "$inline_queue" "$mode"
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

    if ! require_runtime_clis; then
        return 1
    fi
    start_proxy || return 1
    if [ -f "$video_id" ]; then
        watch_queue "$video_id" "$mode"
        return $?
    fi

    url="https://www.youtube.com/watch?v=$video_id"
    if [ "$mode" = 'audio' ]; then
        watch_audio "$url"
    else
        watch_video "$url"
    fi
}

if [ "${WATCH_YT_NO_MAIN:-0}" -ne 1 ]; then
    main "$@"
fi
