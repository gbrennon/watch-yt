# Inline Queue Design

This design adds explicit inline queue input to `watch-yt.sh`.

## Interface

```text
watch-yt --inline VIDEO_ID [VIDEO_ID ...] [video|audio]
watch-yt QUEUE_FILE [video|audio]
watch-yt VIDEO_ID [video|audio]
```

`--inline` requires at least one video ID. When the final argument is `video` or
`audio`, it selects playback mode rather than becoming a video ID.

## Behavior

- Inline IDs and file entries use the same queue prefetch and playback pipeline.
- IDs play in the order supplied on the command line.
- Non-livestream videos are downloaded before playback.
- Livestreams start at their queue position.
- Failed downloads are reported and skipped.
- Existing single-video and file-queue forms remain supported.
- `--inline` without IDs, or with an invalid mode, returns a usage error.
- Required CLIs are verified before use; `systemctl` is checked only when the
  proxy needs to start.

## Implementation

Normalize inline arguments into a temporary queue representation, then reuse the
existing queue preparation and sequential playback functions. Keep parsing
separate from network operations so it can be tested deterministically.

## Testing

Add tests for inline ordering, optional mode parsing, missing-ID validation, and
shared playback behavior. Preserve existing file-queue, single-video, and
failure-handling tests. Run the full shell test suite and Bash syntax checks.
