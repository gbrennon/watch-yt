# youtube-watcher

Watch YouTube videos without a browser using `yt-dlp`, a local tinyproxy, and
MPV.

## Install

```bash
./install.sh
```

## Watch one video

```bash
watch-yt VIDEO_ID
watch-yt VIDEO_ID audio
```

Playback commands detach by default, print the watcher PID and log path, and
return the terminal immediately. Use `--foreground` when the caller must wait:

```bash
watch-yt --foreground VIDEO_ID
watch-yt --foreground --inline VIDEO_ID_1 VIDEO_ID_2
```


## Persistent queue

Start a persistent queue with an initial ID:

```bash
watch-yt VIDEO_ID
watch-yt VIDEO_ID audio
```

While it is playing, enqueue more IDs from another terminal:

```bash
watch-yt enqueue VIDEO_ID_2 VIDEO_ID_3
watch-yt enqueue VIDEO_ID audio
```

Each enqueue command downloads its IDs before appending records containing the
video IDs and downloaded file paths to the per-user store under
`${XDG_STATE_HOME:-$HOME/.local/state}/watch-yt`. Failed downloads are skipped.
The watcher follows the store until Ctrl-C. The enqueue command remains
synchronous and exits after its downloads finish.

Manage the persistent queue:

```bash
watch-yt status
watch-yt pause
watch-yt unpause
watch-yt next
watch-yt stop
watch-yt resume
watch-yt clean
watch-yt clean --all
```

`status` reports the watcher, current MPV process, and pending records. `pause`
and `unpause` control the current item. `next` stops the current item and
advances to the next record. `stop` stops both the watcher and current playback;
`resume` starts the watcher again from its saved cursor. `clean` removes
completed records and their downloaded media while preserving unplayed records.
Use `clean --all` to remove every queue record and downloaded file. Stop the
watcher before cleaning.

## Watch a queue

Create a file with one video ID per line. Blank lines and lines beginning with
`#` are ignored:

```text
VIDEO_ID_1
# livestream
VIDEO_ID_2
VIDEO_ID_3
```

Play the queue sequentially:

```bash
watch-yt queue.txt
watch-yt --foreground queue.txt audio
```

Queue-file playback stays alive at the end of the current file so IDs can be
appended from another terminal:

```bash
printf '%s\n' VIDEO_ID >> queue.txt
```

Append complete, newline-terminated IDs. New entries play after entries already
queued. Failed metadata or downloads are reported and skipped, and later
entries continue. Stop follow mode with Ctrl-C.

The queue watcher itself is detached by default. Use `--foreground` to keep
the queue watcher in the current terminal.


Inline queues require the explicit `--inline` flag:

```bash
watch-yt --inline VIDEO_ID_1 VIDEO_ID_2 VIDEO_ID_3
watch-yt --foreground --inline VIDEO_ID_1 VIDEO_ID_2 audio
```

Inline queues are one-shot: their detached watcher exits after all supplied
IDs finish. Use `--foreground` to wait for that completion.

Both queue forms use the same sequential playback behavior. Non-livestream
videos are downloaded before playback starts. Livestreams are
started directly when their position in the queue is reached. If a download
fails, the error is reported and that item is skipped while the remaining queue
continues. The script checks for required commands before starting:
`yt-dlp`, `mpv`, `ss`, `mktemp`, and `flock`. `systemctl` is checked only when the
proxy needs to be started.
