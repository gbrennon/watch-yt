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
watch-yt queue.txt audio
```

Inline queues require the explicit `--inline` flag:

```bash
watch-yt --inline VIDEO_ID_1 VIDEO_ID_2 VIDEO_ID_3
watch-yt --inline VIDEO_ID_1 VIDEO_ID_2 audio
```

Both queue forms use the same sequential playback behavior. Non-livestream
videos are downloaded before playback starts. Livestreams are
started directly when their position in the queue is reached. If a download
fails, the error is reported and that item is skipped while the remaining queue
continues. The script checks for required commands before starting:
`yt-dlp`, `mpv`, `ss`, and `mktemp`. `systemctl` is checked only when the
proxy needs to be started.
