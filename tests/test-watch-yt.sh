#!/bin/bash
set -u

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$SCRIPT_DIR/watch-yt.sh"

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

assert_eq() {
    [ "$1" = "$2" ] || fail "expected <$2>, got <$1>"
}

run_parser_tests() {
    # shellcheck source=/dev/null
    WATCH_YT_NO_MAIN=1 source "$SCRIPT" || true
    queue=$(mktemp)
    printf ' first\n\n# ignored\nsecond\n   \nthird\n' > "$queue"
    actual=$(read_queue_file "$queue") || fail 'parser rejected valid queue'
    assert_eq "$actual" $'first\nsecond\nthird'
    rm -f "$queue"

    if read_queue_file /does/not/exist >/dev/null 2>&1; then
        fail 'parser accepted unreadable queue'
    fi
}

run_inline_tests() {
    ids=$(mktemp)
    WATCH_YT_NO_MAIN=1 source "$SCRIPT" || true
    mode=$(parse_inline_arguments "$ids" one two three) || fail 'inline parser rejected IDs'
    assert_eq "$mode" video
    assert_eq "$(cat "$ids")" $'one\ntwo\nthree'

    mode=$(parse_inline_arguments "$ids" one two audio) || fail 'inline audio parser failed'
    assert_eq "$mode" audio
    assert_eq "$(cat "$ids")" $'one\ntwo'

    if parse_inline_arguments "$ids" >/dev/null 2>&1; then
        fail 'inline parser accepted no IDs'
    fi
    rm -f "$ids"
}

run_metadata_tests() {
    fake_bin=$(mktemp -d)
    cat > "$fake_bin/yt-dlp" <<'EOF'
#!/bin/bash
printf '%s\n' "${FAKE_IS_LIVE:-False}"
EOF
    chmod +x "$fake_bin/yt-dlp"
    PATH="$fake_bin:$PATH" FAKE_IS_LIVE=True bash -c \
        'WATCH_YT_NO_MAIN=1 source "$1"; test "$(queue_entry_is_live https://example.test)" = True' _ "$SCRIPT" \
        || fail 'live metadata detection failed'
    rm -rf "$fake_bin"
}

run_prefetch_tests() {
    fake_bin=$(mktemp -d)
    log=$(mktemp)
    cat > "$fake_bin/yt-dlp" <<'EOF'
#!/bin/bash
if printf '%s\n' "$@" | grep -q -- '--print'; then
    case "$*" in
        *live-id*) printf 'True\n' ;;
        *) printf 'False\n' ;;
    esac
    exit 0
fi
printf '%s\n' "$*" >> "$FAKE_LOG"
case "$*" in
    *failed-id*) exit 1 ;;
esac
output=''
previous=''
for argument in "$@"; do
    if [ "$previous" = '-o' ]; then
        output=$argument
        break
    fi
    previous=$argument
done
touch "$output"
EOF
    chmod +x "$fake_bin/yt-dlp"
    workspace=$(mktemp -d)
    queue=$(mktemp)
    printf 'first-id\nlive-id\nfailed-id\nlast-id\n' > "$queue"
    PATH="$fake_bin:$PATH" FAKE_LOG="$log" bash -c \
        'WATCH_YT_NO_MAIN=1 source "$1"; prepare_queue "$2" "$3"' _ "$SCRIPT" "$queue" "$workspace" \
        || fail 'prefetch failed unexpectedly'
    grep -q 'first-id' "$log" || fail 'first video was not downloaded'
    grep -q 'last-id' "$log" || fail 'later video was not downloaded'
    ! grep -q 'live-id' "$log" || fail 'livestream was downloaded'
    rm -rf "$fake_bin" "$workspace" "$queue" "$log"
}

run_playback_tests() {
    fake_bin=$(mktemp -d)
    log=$(mktemp)
    yt_log=$(mktemp)
    cat > "$fake_bin/yt-dlp" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$YT_LOG"
if printf '%s\n' "$@" | grep -q -- '--print'; then
    case "$*" in
        *live-id*) printf 'True\n' ;;
        *) printf 'False\n' ;;
    esac
elif case " $* " in *' -g '*) true ;; *) false ;; esac; then
    printf 'https://stream.example/video\n'
    printf 'https://stream.example/audio\n'
else
    output=''
    previous=''
    for argument in "$@"; do
        if [ "$previous" = '-o' ]; then output=$argument; break; fi
        previous=$argument
    done
    touch "$output"
fi
EOF
    cat > "$fake_bin/mpv" <<'EOF'
#!/bin/bash
printf 'mpv %s\n' "$*" >> "$FAKE_LOG"
EOF
    chmod +x "$fake_bin/yt-dlp" "$fake_bin/mpv"
    workspace=$(mktemp -d)
    queue=$(mktemp)
    printf 'first-id\nlive-id\nlast-id\n' > "$queue"
    PATH="$fake_bin:$PATH" FAKE_LOG="$log" YT_LOG="$yt_log" bash -c \
        'WATCH_YT_NO_MAIN=1 source "$1"; prepare_queue "$2" "$3"; play_queue video' \
        _ "$SCRIPT" "$queue" "$workspace" || fail 'queue playback failed'
    first_line=$(sed -n '1p' "$log")
    second_line=$(sed -n '2p' "$log")
    third_line=$(sed -n '3p' "$log")
    case "$first_line" in *"$workspace/0"*) ;; *) fail 'first item played out of order' ;; esac
    case "$second_line" in *'https://stream.example/video'*) ;; *) fail 'live item did not play at its position' ;; esac
    case "$second_line" in *'--audio-file=https://stream.example/audio'*) ;; *) fail 'live item did not include audio' ;; esac
    case "$third_line" in *"$workspace/2"*) ;; *) fail 'last item played out of order' ;; esac
    grep -- ' -g ' "$yt_log" | grep -q -- 'bestvideo.*bestaudio' \
        || fail 'live stream was not requested with an audio-capable format'
    rm -rf "$fake_bin" "$workspace" "$queue" "$log" "$yt_log"
}

run_inline_cli_tests() {
    fake_bin=$(mktemp -d)
    log=$(mktemp)
    cat > "$fake_bin/ss" <<'EOF'
#!/bin/bash
printf 'LISTEN 0 0 127.0.0.1:38888\n'
EOF
    cat > "$fake_bin/yt-dlp" <<'EOF'
#!/bin/bash
if printf '%s\n' "$@" | grep -q -- '--print'; then
    printf 'False\n'
    exit 0
fi
output=''
previous=''
for argument in "$@"; do
    if [ "$previous" = '-o' ]; then output=$argument; break; fi
    previous=$argument
done
touch "$output"
EOF
    cat > "$fake_bin/mpv" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_LOG"
EOF
    chmod +x "$fake_bin/ss" "$fake_bin/yt-dlp" "$fake_bin/mpv"

    PATH="$fake_bin:$PATH" FAKE_LOG="$log" bash "$SCRIPT" --inline first-id second-id \
        || fail 'inline CLI dispatch failed'
    [ "$(wc -l < "$log")" -eq 2 ] || fail 'inline queue did not play all items'
    first_line=$(sed -n '1p' "$log")
    second_line=$(sed -n '2p' "$log")
    case "$first_line" in *'/0.mp4'*) ;; *) fail 'first inline ID played out of order' ;; esac
    case "$second_line" in *'/1.mp4'*) ;; *) fail 'second inline ID played out of order' ;; esac

    : > "$log"
    PATH="$fake_bin:$PATH" FAKE_LOG="$log" bash "$SCRIPT" --inline first-id second-id audio \
        || fail 'inline audio dispatch failed'
    grep -q -- '--no-video' "$log" || fail 'inline audio mode was not used'

    set +e
    PATH="$fake_bin:$PATH" bash "$SCRIPT" --inline >/dev/null 2>&1
    status=$?
    set -u
    [ "$status" -eq 2 ] || fail 'empty inline queue returned wrong status'
    rm -rf "$fake_bin" "$log"
}

run_cli_tests() {
    fake_bin=$(mktemp -d)
    log=$(mktemp)
    queue=$(mktemp)
    cat > "$fake_bin/ss" <<'EOF'
#!/bin/bash
printf 'LISTEN 0 0 127.0.0.1:38888\n'
EOF
    cat > "$fake_bin/yt-dlp" <<'EOF'
#!/bin/bash
if printf '%s\n' "$@" | grep -q -- '--print'; then
    printf 'False\n'
    exit 0
fi
output=''
previous=''
for argument in "$@"; do
    if [ "$previous" = '-o' ]; then output=$argument; break; fi
    previous=$argument
done
touch "$output"
EOF
    cat > "$fake_bin/mpv" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_LOG"
EOF
    chmod +x "$fake_bin/ss" "$fake_bin/yt-dlp" "$fake_bin/mpv"
    printf 'first-id\nsecond-id\n' > "$queue"
    PATH="$fake_bin:$PATH" FAKE_LOG="$log" bash "$SCRIPT" "$queue" || fail 'queue CLI dispatch failed'
    [ "$(wc -l < "$log")" -eq 2 ] || fail 'queue CLI did not play all items'
    rm -rf "$fake_bin" "$queue" "$log"

    set +e
    bash "$SCRIPT" video invalid-mode >/dev/null 2>&1
    status=$?
    set -u
    [ "$status" -ne 0 ] || fail 'invalid mode was accepted'
    [ "$status" -eq 2 ] || fail 'invalid mode returned the wrong status'

    missing_bin=$(mktemp -d)
    ln -s "$(command -v yt-dlp)" "$missing_bin/yt-dlp"
    ln -s "$(command -v ss)" "$missing_bin/ss"
    ln -s "$(command -v mktemp)" "$missing_bin/mktemp"
    set +e
    PATH="$missing_bin" /bin/bash "$SCRIPT" test-id >/tmp/watch-yt-missing-cli.log 2>&1
    status=$?
    set -u
    grep -q 'Required command not found: mpv' /tmp/watch-yt-missing-cli.log \
        || fail 'missing CLI was not reported'
    [ "$status" -eq 1 ] || fail 'missing CLI returned wrong status'
    rm -rf "$missing_bin" /tmp/watch-yt-missing-cli.log
}

case "${1:-all}" in
    parser) run_parser_tests ;;
    inline) run_inline_tests ;;
    metadata) run_metadata_tests ;;
    prefetch) run_prefetch_tests ;;
    inline-cli) run_inline_cli_tests ;;
    playback|cli) "run_${1}_tests" ;;
    all)
        run_parser_tests
        run_inline_tests
        run_metadata_tests
        run_inline_cli_tests
        run_prefetch_tests
        run_playback_tests
        run_cli_tests
        ;;
    *) printf 'unknown test group: %s\n' "$1" >&2; exit 2 ;;
esac

printf 'PASS: %s\n' "${1:-all}"
