# Inline Queue Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add explicit `--inline` queue input while preserving single-video and file-queue behavior.

**Architecture:** Normalize inline IDs into a temporary queue file and reuse the existing queue preparation and playback pipeline. Keep argument parsing separate from network operations so it can be tested with local stubs.

**Tech Stack:** Bash, `yt-dlp`, `mpv`, `mktemp`, standard POSIX utilities.

## Global Constraints

- Inline syntax is `watch-yt --inline VIDEO_ID [VIDEO_ID ...] [video|audio]`.
- `--inline` requires at least one ID.
- The final `video` or `audio` argument selects mode.
- Inline IDs preserve command-line order.
- File queues, single IDs, livestreams, prefetching, and skip-on-failure behavior remain unchanged.
- Temporary inline and downloaded files are removed on exit.
- `yt-dlp`, `mpv`, `ss`, and `mktemp` are verified before use.
- `systemctl` is verified only when the proxy needs to start.

---

### Task 1: Add failing inline parsing tests

**Files:**
- Modify: `tests/test-watch-yt.sh`
- Modify: `watch-yt.sh`

**Interfaces:**
- Produces `parse_inline_arguments <output-file> <args...>`, which writes IDs in order and sets the selected mode through a documented global or return contract.
- `main` recognizes `--inline` and rejects missing IDs.

- [ ] **Step 1: Add test doubles for inline parsing**

Extend the test harness with an `inline` group. Source the script with `WATCH_YT_NO_MAIN=1`, invoke the parser with three IDs, and assert the output file contains exactly those IDs in order. Add tests for trailing `audio` and missing IDs.

```bash
ids=$(mktemp)
mode=$(parse_inline_arguments "$ids" one two three)
test "$mode" = video
test "$(cat "$ids")" = $'one\ntwo\nthree'
mode=$(parse_inline_arguments "$ids" one two audio)
test "$mode" = audio
```

- [ ] **Step 2: Run the focused tests and verify failure**

Run: `bash tests/test-watch-yt.sh inline`
Expected: FAIL because `parse_inline_arguments` is not defined.

- [ ] **Step 3: Implement deterministic inline parsing**

Add `parse_inline_arguments` with an output path followed by IDs. Reject zero IDs, treat only the final `video` or `audio` token as mode, write all preceding tokens in order, and return the selected mode. Do not invoke `yt-dlp` or `mpv` from this function.

- [ ] **Step 4: Run focused parser tests**

Run: `bash tests/test-watch-yt.sh inline`
Expected: PASS for ordering, mode selection, and missing-ID rejection.

- [ ] **Step 5: Commit**

```bash
git add watch-yt.sh tests/test-watch-yt.sh
git commit -m "test: cover inline queue parsing"
```

### Task 2: Route inline queues through existing playback

**Files:**
- Modify: `watch-yt.sh`
- Modify: `tests/test-watch-yt.sh`
- Modify: `README.md`

**Interfaces:**
- `main --inline ...` creates a temporary queue file, calls `watch_queue`, and cleans the file on exit.
- Existing `main QUEUE_FILE ...` and `main VIDEO_ID ...` paths remain unchanged.

- [ ] **Step 1: Add failing inline integration tests**

Use the existing fake `yt-dlp`, `mpv`, and `ss` commands. Execute the script with `--inline first-id second-id`, assert two downloads and two MPV calls in order, then execute `--inline first-id second-id audio` and assert audio mode is passed. Assert `--inline` with no IDs returns status 2.

```bash
PATH="$fake_bin:$PATH" FAKE_LOG="$log" bash "$SCRIPT" --inline first-id second-id
```

- [ ] **Step 2: Run the focused integration test and verify failure**

Run: `bash tests/test-watch-yt.sh inline-cli`
Expected: FAIL because `main` does not recognize `--inline`.

- [ ] **Step 3: Implement CLI routing**

Update usage text with the `--inline` form. In `main`, handle `--inline` before normal positional validation, create a temporary queue file, write the IDs with one ID per line, call `start_proxy` once, and route to `watch_queue`. Preserve mode validation and return usage status 2 for missing IDs or invalid modes. Remove the temporary queue with a trap.

- [ ] **Step 4: Update README**

Document both queue forms:

```bash
watch-yt queue.txt
watch-yt --inline ID_1 ID_2 ID_3
watch-yt --inline ID_1 ID_2 audio
```

Explain that both forms prefetch non-livestreams, stream livestreams at their position, and skip failed downloads.

- [ ] **Step 5: Run all verification**

Run:

```bash
bash tests/test-watch-yt.sh all
bash -n watch-yt.sh
bash -n tests/test-watch-yt.sh
git diff --check
```

Expected: all tests pass, syntax checks exit 0, and no whitespace errors are reported.

- [ ] **Step 6: Commit**

```bash
git add watch-yt.sh tests/test-watch-yt.sh README.md
git commit -m "feat: support inline video queues"
```
