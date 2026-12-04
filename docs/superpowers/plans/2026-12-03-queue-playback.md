# Queue Playback Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Extend `watch-yt.sh` with file-based sequential queues that prefetch non-livestream videos, skip failed downloads, and play livestreams at their queue positions.

**Architecture:** Keep the script as the single executable entry point. Add queue parsing and temporary-workspace orchestration around the existing single-item playback functions. Metadata is collected before downloads; successful downloads and livestream descriptors are then consumed in original order by one playback pass.

**Tech Stack:** Bash, `yt-dlp`, `mpv`, `mktemp`, standard POSIX utilities.

## Global Constraints

- Queue files contain one YouTube video ID per line.
- Blank lines and lines beginning with `#` are ignored.
- Non-livestream items are downloaded before playback starts.
- Failed downloads are reported and skipped without retry.
- Livestreams are played only when their original queue position is reached.
- Temporary files are removed on normal completion and interruption.
- Existing single-video and `video`/`audio` behavior remains supported.

---

### Task 1: Add deterministic queue parsing and test seams

**Files:**
- Modify: `watch-yt.sh`
- Create: `tests/test-watch-yt.sh`

**Interfaces:**
- Produces `read_queue_file <path>`, which emits one validated video ID per non-comment, nonblank line and returns nonzero for an unreadable or empty queue.
- Produces `queue_entry_is_live <url>`, which emits `True` or `False` using the existing `yt-dlp` metadata command.
- Existing `watch_video` and `watch_audio` remain usable for one URL at a time.

- [ ] **Step 1: Write failing parser tests**

Create a temporary queue containing IDs, blank lines, whitespace-only lines, and comments. Assert that `read_queue_file` emits only IDs in original order. Add a test asserting an unreadable path fails.

```bash
queue=$(mktemp)
printf ' first\n\n# ignored\nsecond\n   \nthird\n' > "$queue"
actual=$(read_queue_file "$queue")
test "$actual" = $'first\nsecond\nthird'
rm -f "$queue"
```

- [ ] **Step 2: Run the parser test and verify it fails**

Run: `bash tests/test-watch-yt.sh parser`
Expected: FAIL because `read_queue_file` is not defined.

- [ ] **Step 3: Implement queue parsing**

Add a function that checks `-r`, reads with `while IFS= read -r`, trims leading and trailing whitespace, skips empty and `#` lines, validates that at least one ID was found, and prints each ID. Keep parsing independent from network commands so it is deterministic.

- [ ] **Step 4: Add metadata test doubles and live detection**

Have the test prepend a fake `yt-dlp` to `PATH` and assert that `queue_entry_is_live` returns the fake metadata result. Implement the function with the same proxy, `--no-update`, `--no-playlist`, `--print '%(is_live)s'`, and `--skip-download` flags used by the current script.

- [ ] **Step 5: Run focused tests**

Run: `bash tests/test-watch-yt.sh parser && bash tests/test-watch-yt.sh metadata`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add watch-yt.sh tests/test-watch-yt.sh
git commit -m "test: add queue parsing seams"
```

### Task 2: Implement queue prefetch and failure handling

**Files:**
- Modify: `watch-yt.sh`
- Modify: `tests/test-watch-yt.sh`

**Interfaces:**
- Produces `prepare_queue <queue_file> <workspace>`, which records queue entries and prepares downloadable files without starting MPV.
- Produces a queue record format local to the script that preserves item order, URL, livestream state, and successful download path.

- [ ] **Step 1: Write failing prefetch tests**

Use fake `yt-dlp` and `mpv` commands. Assert that two non-live IDs cause two downloads before the first MPV invocation, that a live ID causes no download, and that a failed download prints an error and does not prevent a later ID from being downloaded.

```bash
bash tests/test-watch-yt.sh prefetch
```

- [ ] **Step 2: Run the focused test and verify it fails**

Expected: FAIL because `prepare_queue` is not defined.

- [ ] **Step 3: Implement temporary workspace lifecycle**

Create one workspace with `mktemp -d`, install a `trap` that removes it on `EXIT`, `INT`, and `TERM`, and use deterministic filenames based on the queue position rather than the video ID.

- [ ] **Step 4: Implement metadata and download passes**

For each parsed ID, build `https://www.youtube.com/watch?v=$id`. Record livestream entries without downloading. For non-live entries, call the existing video format selection with `yt-dlp --proxy ... --no-update --no-playlist -f ... -o <workspace>/<index>.mp4`. On nonzero status, print `Failed to download video: <id>` and mark only that entry skipped; do not retry.

- [ ] **Step 5: Run prefetch tests**

Run: `bash tests/test-watch-yt.sh prefetch`
Expected: PASS, including ordering and skip-on-failure assertions.

- [ ] **Step 6: Commit**

```bash
git add watch-yt.sh tests/test-watch-yt.sh
git commit -m "feat: prefetch queued videos"
```

### Task 3: Implement sequential playback and CLI dispatch

**Files:**
- Modify: `watch-yt.sh`
- Modify: `tests/test-watch-yt.sh`
- Modify: `README.md`

**Interfaces:**
- `main` accepts either one video ID or a readable queue-file path, plus optional `video` or `audio` mode.
- Produces sequential MPV invocations in queue-file order, with livestreams resolved and started only at playback time.

- [ ] **Step 1: Write failing playback and CLI tests**

Assert that a queue file dispatches to queue playback, MPV receives downloaded files in order, livestream metadata is resolved when its turn is reached, failed entries are absent, and `watch-yt queue.txt invalid-mode` returns usage status 2. Preserve a single-ID dispatch test.

```bash
bash tests/test-watch-yt.sh playback
bash tests/test-watch-yt.sh cli
```

- [ ] **Step 2: Run focused tests and verify they fail**

Expected: FAIL because queue dispatch and playback functions are not implemented.

- [ ] **Step 3: Implement sequential playback**

Add `play_queue` that iterates queue records in original order. For successful downloads, call `mpv --really-quiet <file>` (or the audio equivalent). For livestream records, fetch the stream URL immediately before playback and invoke MPV with the same behavior as the existing live path. Continue after stream extraction or MPV errors.

- [ ] **Step 4: Extend `main` argument handling**

Recognize a readable first argument as a queue file while retaining the existing video-ID path. Validate the optional mode exactly as before. Start the proxy once before either path. Keep help and usage errors unchanged where possible.

- [ ] **Step 5: Update README usage**

Document the queue-file format, comments and blank lines, sequential behavior, livestream handling, and skip-on-download-failure behavior with a concrete invocation.

- [ ] **Step 6: Run all verification**

Run:

```bash
bash tests/test-watch-yt.sh all
bash -n watch-yt.sh
```

Expected: all tests pass and Bash syntax checking exits 0.

- [ ] **Step 7: Commit**

```bash
git add watch-yt.sh tests/test-watch-yt.sh README.md
git commit -m "feat: play queued YouTube videos"
```
