# Queue Playback Design

This design covers file-based sequential playback for `watch-yt.sh`.

## Goal

Allow `watch-yt.sh` to accept a file of YouTube video IDs, download all
non-livestream videos before playback, and play the queue sequentially.

## Interface

```text
watch-yt QUEUE_FILE [video|audio]
```

The queue file contains one video ID per line. Blank lines and lines beginning
with `#` are ignored. The existing single-video invocation remains supported.

## Behavior

1. Read and validate queue entries in file order.
2. Determine whether each item is a livestream.
3. Download every non-livestream item to temporary files before starting playback.
4. Keep livestream items as URLs and do not attempt to download them.
5. Report download failures, skip failed items, and continue processing the queue.
6. Play successful downloads and livestreams sequentially in their original order.
7. Start livestream playback only when its queue position is reached.
8. Support both video and audio modes consistently with the existing script.
9. Remove temporary files on normal completion and interruption.

## Approach

Use a temporary queue workspace containing downloaded files indexed by queue
position. A metadata pass identifies livestreams before the download pass. The
download pass processes non-live items in order and records failures. The
playback pass processes the original queue order, invoking MPV for downloaded
files and direct stream playback for livestreams.

## Error handling

- Invalid or unreadable queue files fail with a usage error.
- Individual metadata or download failures are reported and skipped.
- A failed item must not prevent later queue items from downloading or playing.
- Missing stream URLs and MPV failures are reported while playback continues
  to the next item.

## Testing

Add shell-level tests or deterministic helper tests for queue parsing, comment
and blank-line handling, preserving order, skipping failed downloads, and
distinguishing livestream items from downloadable items. Run the repository's
available verification commands before completion.
