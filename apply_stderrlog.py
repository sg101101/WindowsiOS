#!/usr/bin/env python3
"""Mirror the VM stderr log (winvm.log) to os_log so it can be followed live from the PC.

On iOS the guest's stderr (QEMU / DXMT / Metal validation messages) goes to
Documents/winvm.log through freopen().  That file can only be read after the fact, and a
Metal assertion that aborts the app (SIGABRT) can take down the process before the last
lines are ever looked at.  This patch replaces the freopen() with a pipe + a reader
queue: every byte is still written to winvm.log exactly as before, and every line is
additionally emitted with os_log(OS_LOG_DEFAULT, "[winvm] ...").  On the PC,

    pymobiledevice3 syslog live --process-name WindowsiOS

then shows the complete boot / DXMT / Metal validation output live.

WINIOS_CONSOLE keeps its old meaning (leave stderr on the console, no capture).

Idempotent.  Usage: python3 apply_stderrlog.py <src-root>
"""
import pathlib
import sys

OLD_BLOCK = '''static int winios_log_to_file;
static void winios_capture_stderr(NSString *docs) {
    static int done;
    if (done) return;
    done = 1;
    if (getenv("WINIOS_CONSOLE")) return; /* a developer reading devicectl --console */
    NSString *log = [docs stringByAppendingPathComponent:@"winvm.log"];
    NSString *prev = [docs stringByAppendingPathComponent:@"winvm.prev.log"];
    rename(log.fileSystemRepresentation, prev.fileSystemRepresentation);
    if (freopen(log.fileSystemRepresentation, "w", stderr)) {
        setvbuf(stderr, NULL, _IOLBF, 0);
        winios_log_to_file = 1;
        fprintf(stderr, "winvm.log: stderr captured\\n");
    }
}
'''

NEW_BLOCK = '''static int winios_log_to_file;
/* Reader for the stderr pipe (ours): copies every byte to winvm.log and mirrors each
   complete line to os_log, so the log can also be followed live with syslog live. */
static void winios_stderr_pump(int logfd, int readfd) {
    static char buf[4096];
    static char line[1000];
    size_t llen = 0;
    for (;;) {
        ssize_t n = read(readfd, buf, sizeof buf);
        if (n <= 0) break;
        if (logfd >= 0) {
            ssize_t off = 0;
            while (off < n) {
                ssize_t w = write(logfd, buf + off, (size_t)(n - off));
                if (w <= 0) break;
                off += w;
            }
        }
        for (ssize_t i = 0; i < n; i++) {
            char c = buf[i];
            if (c == '\\n' || llen >= sizeof line - 1) {
                line[llen] = 0;
                os_log(OS_LOG_DEFAULT, "[winvm] %{public}s", line);
                llen = 0;
            } else if (c != '\\r') {
                line[llen++] = c;
            }
        }
    }
}
static void winios_capture_stderr(NSString *docs) {
    static int done;
    if (done) return;
    done = 1;
    if (getenv("WINIOS_CONSOLE")) return; /* a developer reading devicectl --console */
    NSString *log = [docs stringByAppendingPathComponent:@"winvm.log"];
    NSString *prev = [docs stringByAppendingPathComponent:@"winvm.prev.log"];
    rename(log.fileSystemRepresentation, prev.fileSystemRepresentation);
    int logfd = open(log.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    int p[2];
    if (logfd < 0 || pipe(p) != 0) {
        if (logfd >= 0) close(logfd);
        return;
    }
    if (p[1] != STDERR_FILENO) {
        dup2(p[1], STDERR_FILENO);
        close(p[1]);
    }
    setvbuf(stderr, NULL, _IOLBF, 0);
    winios_log_to_file = 1;
    int rfd = p[0];
    dispatch_queue_t q = dispatch_queue_create("me.ammaar.windowsios.stderr", DISPATCH_QUEUE_SERIAL);
    dispatch_async(q, ^{ winios_stderr_pump(logfd, rfd); });
    fprintf(stderr, "winvm.log: stderr captured (mirrored to os_log)\\n");
}
'''


def patch(root: str) -> int:
    root = pathlib.Path(root)
    bridge = root / "ios/Sources/Native/winios_bridge.m"
    s = bridge.read_text(encoding="utf-8")

    # 1) headers: os_log + open/pipe/read/write/dup2
    if "#include <os/log.h>" not in s:
        anchor = "#include <os/lock.h>\n"
        assert anchor in s, "os/lock.h include anchor not found"
        s = s.replace(anchor, anchor + "#include <os/log.h>\n#include <fcntl.h>\n#include <unistd.h>\n", 1)
        print("patched: includes os/log.h, fcntl.h, unistd.h")
    else:
        print("already patched: includes")

    # 2) stderr capture -> pipe + pump + os_log mirror
    if "winios_stderr_pump" not in s:
        assert OLD_BLOCK in s, "winios_capture_stderr block anchor not found"
        assert s.count(OLD_BLOCK) == 1, "winios_capture_stderr block not unique"
        s = s.replace(OLD_BLOCK, NEW_BLOCK, 1)
        print("patched: winios_capture_stderr -> pipe pump + os_log mirror")
    else:
        print("already patched: winios_stderr_pump")

    bridge.write_text(s, encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(patch(sys.argv[1] if len(sys.argv) > 1 else "."))