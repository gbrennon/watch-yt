#!/bin/bash
# Watch YouTube videos without a browser.

usage() {
    cat <<'EOF'
Usage: watch-yt VIDEO_ID [video|audio]
       watch-yt help

Arguments:
  VIDEO_ID  YouTube video ID.
  video     Play video (default).
  audio     Play audio only.

Help:
  -h, --help, help  Show this help message.
EOF
}

fail_usage() {
    printf 'Error: %s\n\n' "$1" >&2
    usage >&2
    return 2
}

start_proxy() {
    if ! ss -tlnp | grep -q 38888; then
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
    local video_file=''

    is_live=$(yt-dlp --proxy http://127.0.0.1:38888 --no-update --no-playlist \
        --print '%(is_live)s' --skip-download "$url" 2>/dev/null | tail -1)

    if [ "$is_live" = 'True' ]; then
        echo 'Fetching live video stream...'
        stream_url=$(yt-dlp --proxy http://127.0.0.1:38888 --no-update --no-playlist \
            -g "$url" 2>/dev/null | head -1)
        if [ -z "$stream_url" ]; then
            echo 'Failed to extract live stream URL' >&2
            return 1
        fi

        echo 'Starting MPV video...'
        mpv --really-quiet "$stream_url" 2>/dev/null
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

main() {
    local video_id
    local mode
    local url

    if [ "$#" -eq 0 ]; then
        fail_usage 'Missing VIDEO_ID argument'
        return $?
    fi

    case "$1" in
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

    start_proxy
    url="https://www.youtube.com/watch?v=$video_id"

    if [ "$mode" = 'audio' ]; then
        watch_audio "$url"
    else
        watch_video "$url"
    fi
}

main "$@"
