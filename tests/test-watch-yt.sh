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
        'WATCH_YT_NO_MAIN=1 source "$1"; QUEUE_IDS=(); QUEUE_URLS=(); QUEUE_KINDS=(); QUEUE_PATHS=(); prepare_queue_entry first-id "$2" video 0; prepare_queue_entry live-id "$2" video 1; prepare_queue_entry failed-id "$2" video 2; prepare_queue_entry last-id "$2" video 3' \
        _ "$SCRIPT" "$workspace" \
        || fail 'prefetch failed unexpectedly'
    grep -q 'first-id' "$log" || fail 'first video was not downloaded'
    grep -q 'last-id' "$log" || fail 'later video was not downloaded'
    ! grep -q 'live-id' "$log" || fail 'livestream was downloaded'
    rm -rf "$fake_bin" "$workspace" "$queue" "$log"
}

enqueue_wait_for_file() {
    local path=$1
    local message=$2

    for _ in $(seq 1 100); do
        [ -f "$path" ] && return 0
        sleep 0.05
    done
    fail "$message"
}

enqueue_wait_for_lines() {
    local expected=$1
    local message=$2

    for _ in $(seq 1 100); do
        [ "$(wc -l < "$ENQUEUE_LOG")" -ge "$expected" ] && return 0
        sleep 0.05
    done
    fail "$message"
}

enqueue_setup_fakes() {
    cat > "$ENQUEUE_FAKE_BIN/yt-dlp" <<'EOF'
#!/bin/bash
if printf '%s\n' "$@" | grep -q -- '--print'; then
    case "$*" in
        *failed-id*) printf 'metadata failure\n' >&2; exit 1 ;;
        *) printf 'False\n' ;;
    esac
    exit 0
fi
output=''
previous=''
for argument in "$@"; do
    if [ "$previous" = '-o' ]; then
        output=$argument
        break
    fi
    previous=$argument
done
case "$*" in
    *failed-id*) exit 1 ;;
esac
touch "$output"
EOF
    cat > "$ENQUEUE_FAKE_BIN/mpv" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_LOG"
if [ ! -f "$FAKE_READY" ]; then
    printf '%s\n' "$$" > "$FAKE_READY"
    while [ ! -f "$FAKE_RELEASE" ]; do
        sleep 0.05
    done
fi
EOF
    chmod +x "$ENQUEUE_FAKE_BIN/yt-dlp" "$ENQUEUE_FAKE_BIN/mpv"
}

enqueue_start_watcher() {
    PATH="$ENQUEUE_FAKE_BIN:$PATH" FAKE_LOG="$ENQUEUE_LOG" \
        FAKE_READY="$ENQUEUE_READY" FAKE_RELEASE="$ENQUEUE_RELEASE" \
        bash -c 'WATCH_YT_NO_MAIN=1 source "$1"; watch_queue "$2" video follow' \
        _ "$SCRIPT" "$ENQUEUE_QUEUE" > /dev/null 2>"$ENQUEUE_ERROR_LOG" &
    ENQUEUE_WATCHER_PID=$!
}

enqueue_stop_watcher() {
    kill "$ENQUEUE_WATCHER_PID" 2>/dev/null || true
    wait "$ENQUEUE_WATCHER_PID" 2>/dev/null || true
}

run_active_enqueue_case() {
    : > "$ENQUEUE_LOG"
    rm -f "$ENQUEUE_READY" "$ENQUEUE_RELEASE"
    : > "$ENQUEUE_QUEUE"
    printf 'first-id\nsecond-id\n' > "$ENQUEUE_QUEUE"
    enqueue_start_watcher
    enqueue_wait_for_file "$ENQUEUE_READY" 'first MPV did not become ready'
    first_pid=$(cat "$ENQUEUE_READY")
    kill -0 "$first_pid" || fail 'first MPV exited before enqueue'
    printf 'appended-id\n' >> "$ENQUEUE_QUEUE"
    sleep 0.2
    assert_eq "$(wc -l < "$ENQUEUE_LOG")" 1
    kill -0 "$first_pid" || fail 'enqueue terminated the active MPV'
    touch "$ENQUEUE_RELEASE"
    enqueue_wait_for_lines 3 'appended ID did not play'
    first_line=$(sed -n '1p' "$ENQUEUE_LOG")
    second_line=$(sed -n '2p' "$ENQUEUE_LOG")
    third_line=$(sed -n '3p' "$ENQUEUE_LOG")
    case "$first_line" in */0.mp4*) ;; *) fail 'initial first item changed order' ;; esac
    case "$second_line" in */1.mp4*) ;; *) fail 'initial second item changed order' ;; esac
    case "$third_line" in */2.mp4*) ;; *) fail 'appended item changed order' ;; esac
    enqueue_stop_watcher
}

run_failed_enqueue_case() {
    : > "$ENQUEUE_LOG"
    rm -f "$ENQUEUE_READY" "$ENQUEUE_RELEASE"
    : > "$ENQUEUE_ERROR_LOG"
    : > "$ENQUEUE_QUEUE"
    printf 'first-id\n' > "$ENQUEUE_QUEUE"
    enqueue_start_watcher
    enqueue_wait_for_file "$ENQUEUE_READY" 'failure-path MPV did not become ready'
    first_pid=$(cat "$ENQUEUE_READY")
    printf 'failed-id\nvalid-id\n' >> "$ENQUEUE_QUEUE"
    sleep 0.2
    kill -0 "$first_pid" || fail 'failed enqueue terminated the active MPV'
    touch "$ENQUEUE_RELEASE"
    enqueue_wait_for_lines 2 'valid item after failed enqueue did not play'
    assert_eq "$(wc -l < "$ENQUEUE_LOG")" 2
    valid_line=$(sed -n '2p' "$ENQUEUE_LOG")
    case "$valid_line" in */2.mp4*) ;; *) fail 'valid item after failure changed order' ;; esac
    grep -q 'Failed to inspect video: failed-id' "$ENQUEUE_ERROR_LOG" \
        || fail 'failed appended item was not reported'
    enqueue_stop_watcher
}

run_enqueue_tests() {
    ENQUEUE_FAKE_BIN=$(mktemp -d)
    ENQUEUE_LOG=$(mktemp)
    ENQUEUE_READY=$(mktemp)
    ENQUEUE_RELEASE=$(mktemp)
    ENQUEUE_ERROR_LOG=$(mktemp)
    ENQUEUE_QUEUE=$(mktemp)
    trap enqueue_cleanup EXIT
    rm -f "$ENQUEUE_READY" "$ENQUEUE_RELEASE"
    enqueue_setup_fakes
    run_active_enqueue_case
    run_failed_enqueue_case
    enqueue_cleanup
    trap - EXIT
}

enqueue_cleanup() {
    if [ -n "${ENQUEUE_WATCHER_PID:-}" ] && \
        kill -0 "$ENQUEUE_WATCHER_PID" 2>/dev/null; then
        kill "$ENQUEUE_WATCHER_PID" 2>/dev/null || true
        wait "$ENQUEUE_WATCHER_PID" 2>/dev/null || true
    fi
    rm -rf "${ENQUEUE_FAKE_BIN:-}" "${ENQUEUE_QUEUE:-}" "${ENQUEUE_LOG:-}" \
        "${ENQUEUE_READY:-}" "${ENQUEUE_RELEASE:-}" "${ENQUEUE_ERROR_LOG:-}"
}


enqueue_command_wait_for_file() {
    local path=$1
    local message=$2

    for _ in $(seq 1 100); do
        [ -f "$path" ] && return 0
        sleep 0.05
    done
    fail "$message"
}

enqueue_command_wait_for_lines() {
    local expected=$1
    local message=$2

    for _ in $(seq 1 100); do
        [ "$(wc -l < "$ENQUEUE_COMMAND_LOG")" -ge "$expected" ] && return 0
        sleep 0.05
    done
    fail "$message"
}

enqueue_command_cleanup() {
    if [ -n "${ENQUEUE_COMMAND_WATCHER_PID:-}" ] && \
        kill -0 "$ENQUEUE_COMMAND_WATCHER_PID" 2>/dev/null; then
        kill "$ENQUEUE_COMMAND_WATCHER_PID" 2>/dev/null || true
        wait "$ENQUEUE_COMMAND_WATCHER_PID" 2>/dev/null || true
    fi
    rm -rf "${ENQUEUE_COMMAND_FAKE_BIN:-}" "${ENQUEUE_COMMAND_STATE:-}" \
        "${ENQUEUE_COMMAND_LOG:-}" "${ENQUEUE_COMMAND_READY:-}" \
        "${ENQUEUE_COMMAND_RELEASE:-}" "${ENQUEUE_COMMAND_OUTPUT:-}"
}

run_enqueue_command_tests() {
    ENQUEUE_COMMAND_FAKE_BIN=$(mktemp -d)
    ENQUEUE_COMMAND_STATE=$(mktemp -d)
    ENQUEUE_COMMAND_LOG=$(mktemp)
    ENQUEUE_COMMAND_READY=$(mktemp)
    ENQUEUE_COMMAND_RELEASE=$(mktemp)
    ENQUEUE_COMMAND_OUTPUT=$(mktemp)
    trap enqueue_command_cleanup EXIT
    rm -f "$ENQUEUE_COMMAND_READY" "$ENQUEUE_COMMAND_RELEASE"
    cat > "$ENQUEUE_COMMAND_FAKE_BIN/ss" <<'EOF'
#!/bin/bash
printf 'LISTEN 0 0 127.0.0.1:38888\n'
EOF
    cat > "$ENQUEUE_COMMAND_FAKE_BIN/yt-dlp" <<'EOF'
#!/bin/bash
if printf '%s\n' "$@" | grep -q -- '--print'; then
    printf 'False\n'
    exit 0
fi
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
    cat > "$ENQUEUE_COMMAND_FAKE_BIN/mpv" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_LOG"
if [ ! -f "$FAKE_READY" ]; then
    printf '%s\n' "$$" > "$FAKE_READY"
    while [ ! -f "$FAKE_RELEASE" ]; do
        sleep 0.05
    done
fi
EOF
    chmod +x "$ENQUEUE_COMMAND_FAKE_BIN/ss" \
        "$ENQUEUE_COMMAND_FAKE_BIN/yt-dlp" "$ENQUEUE_COMMAND_FAKE_BIN/mpv"

    PATH="$ENQUEUE_COMMAND_FAKE_BIN:$PATH" \
        XDG_STATE_HOME="$ENQUEUE_COMMAND_STATE" \
        FAKE_LOG="$ENQUEUE_COMMAND_LOG" FAKE_READY="$ENQUEUE_COMMAND_READY" \
        FAKE_RELEASE="$ENQUEUE_COMMAND_RELEASE" \
        bash "$SCRIPT" --foreground first-id > "$ENQUEUE_COMMAND_OUTPUT" 2>&1 &
    ENQUEUE_COMMAND_WATCHER_PID=$!
    enqueue_command_wait_for_file "$ENQUEUE_COMMAND_READY" \
        'persistent watcher did not start playback'
    first_pid=$(cat "$ENQUEUE_COMMAND_READY")
    PATH="$ENQUEUE_COMMAND_FAKE_BIN:$PATH" \
        XDG_STATE_HOME="$ENQUEUE_COMMAND_STATE" \
        bash "$SCRIPT" enqueue appended-id > "$ENQUEUE_COMMAND_OUTPUT" 2>&1 \
        || fail 'enqueue subcommand failed'
    kill -0 "$first_pid" || fail 'enqueue subcommand terminated active MPV'
    assert_eq "$(wc -l < "$ENQUEUE_COMMAND_LOG")" 1
    touch "$ENQUEUE_COMMAND_RELEASE"
    enqueue_command_wait_for_lines 2 \
        'enqueued ID did not play after the active item'
    kill "$ENQUEUE_COMMAND_WATCHER_PID" 2>/dev/null || true
    wait "$ENQUEUE_COMMAND_WATCHER_PID" 2>/dev/null || true

    queue_file="$ENQUEUE_COMMAND_STATE/watch-yt/queue.tsv"
    [ -f "$queue_file" ] || fail 'persistent queue file was not created'
    assert_eq "$(wc -l < "$queue_file")" 2
    first_record=$(sed -n '1p' "$queue_file")
    second_record=$(sed -n '2p' "$queue_file")
    case "$first_record" in first-id$'\t'*) ;; *) fail 'first queue record is invalid' ;; esac
    case "$second_record" in appended-id$'\t'*) ;; *) fail 'appended queue record is invalid' ;; esac
    [ -f "$(printf '%s\n' "$first_record" | cut -f2)" ] \
        || fail 'first downloaded path was not persisted'
    [ -f "$(printf '%s\n' "$second_record" | cut -f2)" ] \
        || fail 'appended downloaded path was not persisted'
    enqueue_command_cleanup
    trap - EXIT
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
    queue=$(mktemp)
    printf 'first-id\nlive-id\nlast-id\n' > "$queue"
    PATH="$fake_bin:$PATH" FAKE_LOG="$log" YT_LOG="$yt_log" bash -c \
        'WATCH_YT_NO_MAIN=1 source "$1"; watch_queue "$2" video once' \
        _ "$SCRIPT" "$queue" || fail 'queue playback failed'
    first_line=$(sed -n '1p' "$log")
    second_line=$(sed -n '2p' "$log")
    third_line=$(sed -n '3p' "$log")
    case "$first_line" in */0*) ;; *) fail 'first item played out of order' ;; esac
    case "$second_line" in *'https://stream.example/video'*) ;; *) fail 'live item did not play at its position' ;; esac
    case "$second_line" in *'--audio-file=https://stream.example/audio'*) ;; *) fail 'live item did not include audio' ;; esac
    case "$third_line" in */2*) ;; *) fail 'last item played out of order' ;; esac
    grep -- ' -g ' "$yt_log" | grep -q -- 'bestvideo.*bestaudio' \
        || fail 'live stream was not requested with an audio-capable format'
    rm -rf "$fake_bin" "$queue" "$log" "$yt_log"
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

    PATH="$fake_bin:$PATH" FAKE_LOG="$log" bash "$SCRIPT" --foreground --inline first-id second-id \
        || fail 'inline CLI dispatch failed'
    [ "$(wc -l < "$log")" -eq 2 ] || fail 'inline queue did not play all items'
    first_line=$(sed -n '1p' "$log")
    second_line=$(sed -n '2p' "$log")
    case "$first_line" in *'/0.mp4'*) ;; *) fail 'first inline ID played out of order' ;; esac
    case "$second_line" in *'/1.mp4'*) ;; *) fail 'second inline ID played out of order' ;; esac

    : > "$log"
    PATH="$fake_bin:$PATH" FAKE_LOG="$log" bash "$SCRIPT" --foreground --inline first-id second-id audio \
        || fail 'inline audio dispatch failed'
    grep -q -- '--no-video' "$log" || fail 'inline audio mode was not used'

    set +e
    PATH="$fake_bin:$PATH" bash "$SCRIPT" --foreground --inline >/dev/null 2>&1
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
    PATH="$fake_bin:$PATH" FAKE_LOG="$log" bash "$SCRIPT" --foreground "$queue" &
    watcher_pid=$!
    for _ in $(seq 1 100); do
        [ "$(wc -l < "$log")" -eq 2 ] && break
        sleep 0.05
    done
    [ "$(wc -l < "$log")" -eq 2 ] || fail 'queue CLI did not play all items'
    kill "$watcher_pid" 2>/dev/null || true
    wait "$watcher_pid" 2>/dev/null || true
    rm -rf "$fake_bin" "$queue" "$log"

    set +e
    bash "$SCRIPT" --foreground video invalid-mode >/dev/null 2>&1
    status=$?
    set -u
    [ "$status" -ne 0 ] || fail 'invalid mode was accepted'
    [ "$status" -eq 2 ] || fail 'invalid mode returned the wrong status'

    missing_bin=$(mktemp -d)
    ln -s "$(command -v yt-dlp)" "$missing_bin/yt-dlp"
    ln -s "$(command -v ss)" "$missing_bin/ss"
    ln -s "$(command -v mktemp)" "$missing_bin/mktemp"
    set +e
    PATH="$missing_bin" /bin/bash "$SCRIPT" --foreground test-id >/tmp/watch-yt-missing-cli.log 2>&1
    status=$?
    set -u
    grep -q 'Required command not found: mpv' /tmp/watch-yt-missing-cli.log \
        || fail 'missing CLI was not reported'
    [ "$status" -eq 1 ] || fail 'missing CLI returned wrong status'
    rm -rf "$missing_bin" /tmp/watch-yt-missing-cli.log
}

run_detach_tests() {
    fake_bin=$(mktemp -d)
    state=$(mktemp -d)
    log=$(mktemp)
    ready=$(mktemp)
    release=$(mktemp)
    launch_log=$(mktemp)
    cleanup_detach_test() {
        if [ -n "${watcher_pid:-}" ] && kill -0 "$watcher_pid" 2>/dev/null; then
            kill "$watcher_pid" 2>/dev/null || true
        fi
        rm -rf "$fake_bin" "$state" "$log" "$ready" "$release" "$launch_log"
    }
    trap cleanup_detach_test EXIT
    rm -f "$ready" "$release"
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
    if [ "$previous" = '-o' ]; then
        output=$argument
        break
    fi
    previous=$argument
done
touch "$output"
EOF
    cat > "$fake_bin/mpv" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_LOG"
if [ ! -f "$FAKE_READY" ]; then
    printf '%s\n' "$$" > "$FAKE_READY"
    while [ ! -f "$FAKE_RELEASE" ]; do
        sleep 0.05
    done
fi
EOF
    chmod +x "$fake_bin/ss" "$fake_bin/yt-dlp" "$fake_bin/mpv"

    set +e
    PATH="$fake_bin:$PATH" XDG_STATE_HOME="$state" \
        FAKE_LOG="$log" FAKE_READY="$ready" FAKE_RELEASE="$release" \
        timeout 2 bash "$SCRIPT" --inline first-id > "$launch_log" 2>&1
    status=$?
    set -u
    [ "$status" -eq 0 ] || fail 'default playback did not detach'
    grep -q 'Started watcher PID' "$launch_log" \
        || fail 'detached playback did not report its PID'
    watcher_pid=$(sed -n 's/.*Started watcher PID \([0-9][0-9]*\).*/\1/p' "$launch_log")
    for _ in $(seq 1 100); do
        [ -f "$ready" ] && break
        sleep 0.05
    done
    [ -f "$ready" ] || fail 'detached MPV did not start'
    mpv_pid=$(cat "$ready")
    kill -0 "$mpv_pid" || fail 'detached MPV exited unexpectedly'
    touch "$release"
    for _ in $(seq 1 100); do
        [ "$(wc -l < "$log")" -ge 1 ] && break
        sleep 0.05
    done
    [ "$(wc -l < "$log")" -eq 1 ] || fail 'detached playback did not finish'

    : > "$log"
    rm -f "$ready"
    touch "$release"
    PATH="$fake_bin:$PATH" XDG_STATE_HOME="$state" \
        FAKE_LOG="$log" FAKE_READY="$ready" FAKE_RELEASE="$release" \
        timeout 2 bash "$SCRIPT" --foreground --inline second-id \
        > "$launch_log" 2>&1
    [ "$?" -eq 0 ] || fail 'foreground override failed'
    [ "$(wc -l < "$log")" -eq 1 ] || fail 'foreground playback did not run'
    rm -rf "$fake_bin" "$state" "$log" "$ready" "$release" "$launch_log"
}

control_wait_for_file() {
    local path=$1
    local message=$2

    for _ in $(seq 1 100); do
        [ -f "$path" ] && return 0
        sleep 0.05
    done
    fail "$message"
}

control_wait_for_lines() {
    local log=$1
    local expected=$2
    local message=$3

    for _ in $(seq 1 100); do
        [ "$(wc -l < "$log")" -ge "$expected" ] && return 0
        sleep 0.05
    done
    fail "$message"
}

control_wait_for_stopped() {
    local pid=$1

    for _ in $(seq 1 100); do
        ps -o stat= -p "$pid" | grep -q 'T' && return 0
        sleep 0.05
    done
    fail 'pause did not stop MPV'
}

control_wait_for_running() {
    local pid=$1

    for _ in $(seq 1 100); do
        if ! ps -o stat= -p "$pid" | grep -q 'T'; then
            return 0
        fi
        sleep 0.05
    done
    fail 'unpause did not resume MPV'
}

run_control_tests() {
    fake_bin=$(mktemp -d)
    state=$(mktemp -d)
    log=$(mktemp)
    release=$(mktemp)
    mpv_pid_file=$(mktemp)
    store="$state/watch-yt"
    first="$store/downloads/first.mp4"
    second="$store/downloads/second.mp4"
    watcher_pid=''
    cleanup_control_test() {
        if [ -n "$watcher_pid" ] && kill -0 "$watcher_pid" 2>/dev/null; then
            kill "$watcher_pid" 2>/dev/null || true
        fi
        if [ -f "$mpv_pid_file" ]; then
            kill "$(cat "$mpv_pid_file")" 2>/dev/null || true
        fi
        rm -rf "$fake_bin" "$state" "$log" "$release" "$mpv_pid_file"
    }
    trap cleanup_control_test EXIT
    mkdir -p "$store/downloads"
    touch "$first" "$second"
    printf 'first-id\t%s\tfile\tvideo\nsecond-id\t%s\tfile\tvideo\n' \
        "$first" "$second" > "$store/queue.tsv"
    first_offset=$(sed -n '1p' "$store/queue.tsv" | wc -c)
    printf '%s\n' "$first_offset" > "$store/cursor"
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
    if [ "$previous" = '-o' ]; then
        output=$argument
        break
    fi
    previous=$argument
done
touch "$output"
EOF
    cat > "$fake_bin/mpv" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_LOG"
printf '%s\n' "$$" > "$FAKE_MPV_PID"
while [ ! -f "$FAKE_RELEASE" ]; do
    sleep 0.05
done
EOF
    chmod +x "$fake_bin/ss" "$fake_bin/yt-dlp" "$fake_bin/mpv"

    touch "$release"
    PATH="$fake_bin:$PATH" XDG_STATE_HOME="$state" \
        FAKE_LOG="$log" FAKE_RELEASE="$release" FAKE_MPV_PID="$mpv_pid_file" \
        timeout 2 bash "$SCRIPT" --foreground clean || fail 'clean command failed'
    [ ! -f "$first" ] || fail 'clean retained completed media'
    [ -f "$second" ] || fail 'clean removed unplayed media'
    assert_eq "$(wc -l < "$store/queue.tsv")" 1
    assert_eq "$(cat "$store/cursor")" 0

    mkdir -p "$store/downloads"
    touch "$first"
    printf 'first-id\t%s\tfile\tvideo\nsecond-id\t%s\tfile\tvideo\n' \
        "$first" "$second" > "$store/queue.tsv"
    : > "$log"
    rm -f "$release"
    printf '0\n' > "$store/cursor"
    PATH="$fake_bin:$PATH" XDG_STATE_HOME="$state" \
        FAKE_LOG="$log" FAKE_RELEASE="$release" FAKE_MPV_PID="$mpv_pid_file" \
        bash "$SCRIPT" --foreground resume > /dev/null 2>&1 &
    watcher_pid=$!
    control_wait_for_file "$mpv_pid_file" 'resume did not start MPV'
    control_wait_for_lines "$log" 1 'resume did not play first item'
    status_output=$(PATH="$fake_bin:$PATH" XDG_STATE_HOME="$state" \
        bash "$SCRIPT" status) || fail 'status command failed'
    printf '%s\n' "$status_output" | grep -q 'Watcher: running' \
        || fail 'status did not report running watcher'
    set +e
    PATH="$fake_bin:$PATH" XDG_STATE_HOME="$state" \
        bash "$SCRIPT" resume > /tmp/watch-yt-resume-error.log 2>&1
    status=$?
    set -u
    [ "$status" -ne 0 ] || fail 'duplicate resume was accepted'
    grep -q 'already running' /tmp/watch-yt-resume-error.log \
        || fail 'duplicate resume error was unclear'
    rm -f /tmp/watch-yt-resume-error.log

    PATH="$fake_bin:$PATH" XDG_STATE_HOME="$state" \
        bash "$SCRIPT" next || fail 'next command failed'
    control_wait_for_lines "$log" 2 'next did not advance to second item'
    current_mpv=$(cat "$mpv_pid_file")
    PATH="$fake_bin:$PATH" XDG_STATE_HOME="$state" \
        bash "$SCRIPT" pause || fail 'pause command failed'
    control_wait_for_stopped "$current_mpv"
    PATH="$fake_bin:$PATH" XDG_STATE_HOME="$state" \
        bash "$SCRIPT" unpause || fail 'unpause command failed'
    control_wait_for_running "$current_mpv"
    PATH="$fake_bin:$PATH" XDG_STATE_HOME="$state" \
        bash "$SCRIPT" stop || fail 'stop command failed'
    for _ in $(seq 1 100); do
        ! kill -0 "$watcher_pid" 2>/dev/null && break
        sleep 0.05
    done
    ! kill -0 "$watcher_pid" 2>/dev/null || fail 'stop left watcher running'
    rm -f /tmp/watch-yt-resume-error.log
    cleanup_control_test
    trap - EXIT
}

case "${1:-all}" in
    enqueue) run_enqueue_tests ;;
    inline) run_inline_tests ;;
    metadata) run_metadata_tests ;;
    prefetch) run_prefetch_tests ;;
    inline-cli) run_inline_cli_tests ;;
    playback|cli) "run_${1}_tests" ;;
    enqueue-cli) run_enqueue_command_tests ;;
    detach) run_detach_tests ;;
    control) run_control_tests ;;
    all)
        run_parser_tests
        run_inline_tests
        run_metadata_tests
        run_enqueue_tests
        run_enqueue_command_tests
        run_detach_tests
        run_control_tests
        run_inline_cli_tests
        run_prefetch_tests
        run_playback_tests
        run_cli_tests
        ;;
    *) printf 'unknown test group: %s\n' "$1" >&2; exit 2 ;;
esac

printf 'PASS: %s\n' "${1:-all}"
