# Kernel Log UTF-8 Resilience Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [x]`) syntax for tracking.

**Goal:** Prevent one non-UTF-8 or oversized kernel log line from discarding all subsequent sing-box log events.

**Architecture:** Extract the existing pipe reader loop into a testable `read_kernel_lines` helper while preserving its current behavior for the red test. Replace strict UTF-8 `BufRead::lines` iteration with bounded byte-oriented `fill_buf`/`consume` line splitting and per-line `String::from_utf8_lossy` decoding. Keep ANSI stripping, error classification, IPC, and UI contracts unchanged.

**Tech Stack:** Rust standard library (`BufRead`, `String::from_utf8_lossy`), existing `chengliu-windows-helper` unit tests, Cargo.

---

### Task 1: Bounded lossy kernel log reader

**Files:**
- Modify: `crates/windows_helper/src/win_job.rs`
- Test: `crates/windows_helper/src/win_job.rs` (`#[cfg(test)] mod tests`)

- [x] **Step 1: Extract the existing reader and write failing regression tests**

Introduce `MAX_KERNEL_LINE_BYTES` and a callback-based `read_kernel_lines` helper that initially retains the old strict `.lines().map_while(Result::ok)` behavior. Call it from the pipe reader thread. Add tests that require three events across a GBK-encoded middle line and require an oversized line to be capped without losing the following line:

```rust
#[test]
fn invalid_utf8_does_not_stop_following_kernel_lines() {
    let bytes = b"ERROR before\nERROR \xB2\xE2\xCA\xD4\nERROR after\n";
    let mut logs = KernelLogs::default();
    read_kernel_lines(BufReader::new(&bytes[..]), |line| logs.record(line)).unwrap();
    assert_eq!(logs.levels, ["ERROR"; 3]);
}

#[test]
fn oversized_line_is_bounded_and_following_line_survives() {
    let mut bytes = b"INFO ".to_vec();
    bytes.extend(vec![b'a'; MAX_KERNEL_LINE_BYTES + 1024]);
    bytes.extend(b"\nERROR after\n");
    let mut lines = Vec::new();
    read_kernel_lines(BufReader::new(&bytes[..]), |line| lines.push(line.len())).unwrap();
    assert_eq!(lines.len(), 2);
    assert!(lines[0] <= MAX_KERNEL_LINE_BYTES);
    assert_eq!(lines[1], "ERROR after".len());
}
```

- [x] **Step 2: Run the focused tests and confirm red**

Run:

```bash
/c/Users/lx182/.cargo/bin/cargo.exe test -p chengliu-windows-helper win_job::tests
```

Expected: the first test fails with three expected events versus one actual event. The second test fails until bounded splitting is implemented.

- [x] **Step 3: Implement bounded per-line lossy decoding**

Change only `read_kernel_lines`. Use `fill_buf` to locate `\n`, copy at most `MAX_KERNEL_LINE_BYTES` into a reusable line buffer, discard additional bytes through the newline with `consume`, strip the trailing LF/optional CR, and decode each completed line using `String::from_utf8_lossy`. Emit a final unterminated line at EOF. Return actual reader I/O errors so the existing thread can finish and signal `reader_eof` as it does today.

```rust
fn read_kernel_lines<R: BufRead>(
    mut reader: R,
    mut on_line: impl FnMut(&str),
) -> std::io::Result<()> {
    let mut line = Vec::with_capacity(1024);
    'lines: loop {
        loop {
            let (chunk_len, has_newline) = {
                let available = reader.fill_buf()?;
                if available.is_empty() {
                    if !line.is_empty() {
                        on_line(String::from_utf8_lossy(&line).as_ref());
                    }
                    return Ok(());
                }
                let newline = available.iter().position(|byte| *byte == b'\n');
                let chunk_len = newline.map_or(available.len(), |index| index + 1);
                let remaining = MAX_KERNEL_LINE_BYTES.saturating_sub(line.len());
                let copy_len = remaining.min(chunk_len);
                line.extend_from_slice(&available[..copy_len]);
                (chunk_len, newline.is_some())
            };
            reader.consume(chunk_len);
            if has_newline {
                if line.last() == Some(&b'\n') {
                    line.pop();
                    if line.last() == Some(&b'\r') {
                        line.pop();
                    }
                }
                on_line(String::from_utf8_lossy(&line).as_ref());
                line.clear();
                continue 'lines;
            }
        }
    }
}
```

The reader thread becomes:

```rust
let file = File::from_raw_handle(raw_read as *mut std::ffi::c_void);
let _ = read_kernel_lines(BufReader::new(file), |line| {
    if let Ok(mut guard) = logs_bg.lock() {
        guard.record(line);
    }
});
let (lock, cvar) = &*reader_eof_bg;
```

- [x] **Step 4: Run focused and package tests**

Run:

```bash
/c/Users/lx182/.cargo/bin/cargo.exe test -p chengliu-windows-helper win_job::tests
/c/Users/lx182/.cargo/bin/cargo.exe test -p chengliu-windows-helper
```

Expected: all tests pass, including ANSI classification, startup warning, error category, invalid UTF-8 continuation, and oversized-line tests.

- [x] **Step 5: Review the final diff and workspace status**

Run:

```bash
git diff --check
git diff -- crates/windows_helper/src/win_job.rs
git status --short
```

Expected: no whitespace errors; production changes are confined to the kernel reader and its tests, apart from this plan file. Do not commit or package automatically.
