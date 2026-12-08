#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Terminate an interactive CLI cleanly when its controlling TTY hangs up.

Some CLIs (such as agy via InitGoogle) ignore SIGHUP by default and remain
orphaned in the background (PPID=1, TTY=??) after Terminal.app closes a window.
The managed wrapper invokes ``tty_hangup_guard.py --daemon $$`` with fd 0 bound
to the controlling TTY right before ``exec``ing into the CLI with the same PID.
We immediately dup fd 0, fork into a separate session/process group, redirect
stdio to /dev/null, never read from or mutate the TTY, and watch only for
POLLHUP on the dup'd TTY fd and kqueue EVFILT_PROC for normal CLI exit.
"""

import os
import select
import signal
import sys
import threading
import time

TTY_FD = 0
POLL_INTERVAL_MS = 500
GRACE_SECONDS = 5.0


def _ignore_tty_signals():
    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGQUIT, signal.SIGTSTP):
        try:
            signal.signal(sig, signal.SIG_IGN)
        except (OSError, ValueError):
            pass


def _prepare_exit_kqueue(target_pid):
    try:
        kq = select.kqueue()
    except OSError:
        return None, True
    event = select.kevent(
        target_pid,
        filter=select.KQ_FILTER_PROC,
        flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
        fflags=select.KQ_NOTE_EXIT,
    )
    try:
        kq.control([event], 0, 0)
        return kq, True
    except ProcessLookupError:
        try:
            kq.close()
        except OSError:
            pass
        return None, False
    except OSError:
        try:
            kq.close()
        except OSError:
            pass
        return None, True


def _watch_process_exit(target_pid, kq=None):
    if kq is not None:
        try:
            while True:
                try:
                    events = kq.control(None, 1, None)
                except InterruptedError:
                    continue
                if events:
                    os._exit(0)
        except ProcessLookupError:
            os._exit(0)
        except Exception:
            pass

    while True:
        try:
            os.kill(target_pid, 0)
        except ProcessLookupError:
            os._exit(0)
        except PermissionError:
            return
        time.sleep(0.5)


def _terminate_gracefully(target_pid, grace_seconds=GRACE_SECONDS):
    try:
        os.kill(target_pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError):
        return

    deadline = time.monotonic() + grace_seconds
    while time.monotonic() < deadline:
        try:
            os.kill(target_pid, 0)
        except (ProcessLookupError, PermissionError):
            return
        time.sleep(0.05)

    try:
        os.kill(target_pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    daemonize = False
    if argv and argv[0] == "--daemon":
        daemonize = True
        argv = argv[1:]
    if len(argv) < 1:
        return 64
    try:
        target_pid = int(argv[0])
    except ValueError:
        return 64
    if target_pid <= 1:
        return 64

    try:
        raw_fd = int(argv[1]) if len(argv) > 1 else TTY_FD
    except ValueError:
        return 64

    try:
        if not os.isatty(raw_fd):
            return 0
        tty_fd = os.dup(raw_fd)
    except OSError:
        return 0

    write_pipe = None
    if daemonize:
        try:
            read_pipe, write_pipe = os.pipe()
            pid = os.fork()
        except OSError:
            try:
                os.close(tty_fd)
            except OSError:
                pass
            return 0
        if pid > 0:
            os.close(tty_fd)
            os.close(write_pipe)
            try:
                while os.read(read_pipe, 1):
                    pass
            except OSError:
                pass
            finally:
                os.close(read_pipe)
            return 0
        os.close(read_pipe)

    try:
        os.setsid()
    except OSError:
        pass
    _ignore_tty_signals()

    if daemonize or raw_fd == 0:
        try:
            devnull = os.open(os.devnull, os.O_RDWR)
            try:
                os.dup2(devnull, 0)
                if daemonize:
                    os.dup2(devnull, 1)
                    os.dup2(devnull, 2)
            finally:
                if devnull > 2:
                    os.close(devnull)
        except OSError:
            pass

    kq, alive = _prepare_exit_kqueue(target_pid)
    if write_pipe is not None:
        try:
            os.close(write_pipe)
        except OSError:
            pass
    if not alive:
        try:
            os.close(tty_fd)
        except OSError:
            pass
        return 0

    watcher = threading.Thread(target=_watch_process_exit, args=(target_pid, kq), daemon=True)
    watcher.start()

    poller = select.poll()
    mask = select.POLLHUP | select.POLLERR | select.POLLNVAL
    poller.register(tty_fd, mask)

    while True:
        try:
            # Bounded timeout works around macOS XNU ttselect/pollscan skipping
            # selrecord(&tp->t_rsel) when concurrent raw-mode TUI input is queued
            # (ttnread(tp) > 0) while events omits POLLIN.
            events = poller.poll(POLL_INTERVAL_MS)
        except InterruptedError:
            continue
        except Exception:
            return 0
        if any(revents & mask for _, revents in events):
            break

    try:
        os.close(tty_fd)
    except OSError:
        pass

    _terminate_gracefully(target_pid)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
