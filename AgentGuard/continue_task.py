#!/usr/bin/env python3
"""Resume each selected agent's target conversation with bounded output retention."""
import argparse
import codecs
import datetime
import json
import os
from pathlib import Path
import selectors
import signal
import stat
import subprocess
import sys
import tempfile
import time

import permission_modes

SOURCE = Path(__file__).resolve().parent
MESSAGE = "继续"
CLIENTS = ("claude", "codex")
MAX_SAVED_OUTPUT_BYTES = 65536
MAX_DETAIL_TAIL_BYTES = 4096
RETENTION_SECONDS = 7 * 24 * 60 * 60
TRUNCATED_NOTICE = "\n…[输出超过 64 KB，已截断]"


def _checked_non_symlink_ancestors(path):
    for item in (path, *path.parents):
        if item.is_symlink():
            raise ValueError("不自动修改符号链接：" + str(item))


def checked_directory(path):
    canonical = path.resolve()
    system_alias = (sys.platform == "darwin" and str(path).startswith("/var/folders/")
                    and str(canonical) == "/private" + str(path))
    if path != canonical and not system_alias:
        raise ValueError("继续任务结果目录不能是符号链接")
    info = path.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
            or stat.S_IMODE(info.st_mode) != 0o700):
        raise ValueError("继续任务结果目录必须为当前用户的 0700 目录")


def saved_results_directory(home):
    return Path(home) / "Library/Application Support/Termosaic/ContinueResults"


def targets_config_path(home):
    return Path(home) / "Library/Application Support/Termosaic/AgentGuard/continue-targets.json"


def ensure_private_directory(directory):
    _checked_non_symlink_ancestors(directory)
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    info = directory.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
        raise ValueError("私有结果目录无效：" + str(directory))
    if stat.S_IMODE(info.st_mode) != 0o700:
        os.chmod(directory, 0o700)


def _atomic_write_json(directory, filename, payload):
    fd, temporary = tempfile.mkstemp(prefix=".continue-", dir=str(directory))
    try:
        os.chmod(temporary, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=2)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        target = directory / filename
        if target.is_symlink():
            raise ValueError("结果文件不能是符号链接：" + str(target))
        os.replace(temporary, target)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def prune_expired_saved_results(home, now=None):
    directory = saved_results_directory(home)
    if not directory.exists() or directory.is_symlink() or not directory.is_dir():
        return
    current = time.time() if now is None else now
    for item in directory.glob("*.json"):
        try:
            if item.is_symlink():
                continue
            age = current - item.lstat().st_mtime
            if age > RETENTION_SECONDS:
                item.unlink()
        except OSError:
            pass


def clear_saved_results(home):
    directory = saved_results_directory(home)
    _checked_non_symlink_ancestors(directory)
    if not directory.exists():
        return 0
    removed = 0
    for item in directory.glob("*.json"):
        if item.is_symlink():
            raise ValueError("拒绝删除符号链接结果文件：" + str(item))
        item.unlink()
        removed += 1
    return removed


def read_saved_results(home, now=None):
    prune_expired_saved_results(home, now=now)
    directory = saved_results_directory(home)
    if not directory.exists() or directory.is_symlink() or not directory.is_dir():
        return {}
    records = {}
    for client in CLIENTS:
        path = directory / (client + ".json")
        if not path.exists():
            continue
        if path.is_symlink() or not path.is_file():
            raise ValueError("已保存继续结果不是普通文件：" + str(path))
        info = path.lstat()
        if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o600:
            raise ValueError("已保存继续结果权限无效：" + str(path))
        records[client] = json.loads(path.read_text(encoding="utf-8"))
    return records


def write_result(directory, client, result, home=None):
    checked_directory(directory)
    _atomic_write_json(directory, client + ".json", result)
    if home is not None:
        saved_dir = saved_results_directory(home)
        ensure_private_directory(saved_dir)
        prune_expired_saved_results(home)
        _atomic_write_json(saved_dir, client + ".json", result)


def read_continue_targets(home):
    path = targets_config_path(home)
    _checked_non_symlink_ancestors(path)
    if not path.exists():
        return {}
    if not path.is_file():
        raise ValueError("继续目标配置不是普通文件：" + str(path))
    info = path.lstat()
    if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o600:
        raise ValueError("继续目标配置必须为当前用户的 0600 普通文件")
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise ValueError("继续目标配置格式无效")
    validated = {}
    for client, entry in data.items():
        if client not in CLIENTS or not isinstance(entry, dict):
            raise ValueError("继续目标客户端配置无效")
        sid = entry.get("sessionId")
        cwd = entry.get("cwd")
        if sid is not None and (not isinstance(sid, str) or not sid.strip()):
            raise ValueError("继续目标 sessionId 无效")
        if cwd is not None and (not isinstance(cwd, str) or not os.path.isabs(cwd)):
            raise ValueError("继续目标工作目录必须为绝对路径")
        validated[client] = {
            "sessionId": sid.strip() if isinstance(sid, str) else None,
            "cwd": cwd,
        }
    return validated


def set_continue_target(home, client, session_id=None, cwd=None):
    if client not in CLIENTS:
        raise ValueError("不支持的客户端：" + str(client))
    targets = read_continue_targets(home)
    if session_id is None and cwd is None:
        targets.pop(client, None)
    else:
        if cwd is not None:
            resolved_cwd = Path(cwd)
            if not resolved_cwd.is_absolute() or not resolved_cwd.is_dir():
                raise ValueError("目标工作目录不存在或不是有效绝对目录：" + str(cwd))
        targets[client] = {
            "sessionId": session_id.strip() if isinstance(session_id, str) and session_id.strip() else None,
            "cwd": str(cwd) if cwd is not None else None,
        }
    path = targets_config_path(home)
    if not targets:
        if path.exists():
            path.unlink()
        return
    ensure_private_directory(path.parent)
    _atomic_write_json(path.parent, path.name, targets)


def discover_codex_sessions(home):
    sessions_root = Path(home) / ".codex/sessions"
    if sessions_root.is_symlink():
        raise ValueError("Codex 会话目录不能是符号链接：" + str(sessions_root))
    if not sessions_root.exists():
        return []
    if not sessions_root.is_dir():
        raise ValueError("Codex 会话路径不是目录：" + str(sessions_root))
    discovered = []
    for root_dir, dirnames, filenames in os.walk(sessions_root, followlinks=False):
        root_path = Path(root_dir)
        dirnames[:] = [d for d in dirnames if not (root_path / d).is_symlink()]
        for filename in filenames:
            if not filename.endswith(".jsonl"):
                continue
            candidate = root_path / filename
            try:
                info = candidate.lstat()
                if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
                    continue
                with candidate.open("rb") as handle:
                    first_line = handle.readline(65536)
                if not first_line:
                    continue
                record = json.loads(first_line.decode("utf-8"))
                if not isinstance(record, dict):
                    continue
                payload = record.get("payload") if record.get("type") == "session_meta" else record
                if not isinstance(payload, dict):
                    continue
                session_id = payload.get("id") or payload.get("session_id") or payload.get("sessionId")
                cwd = payload.get("cwd")
                timestamp = payload.get("timestamp") or record.get("timestamp") or ""
                if (isinstance(session_id, str) and session_id.strip()
                        and isinstance(cwd, str) and os.path.isabs(cwd)):
                    discovered.append({
                        "id": session_id.strip(),
                        "cwd": cwd,
                        "timestamp": timestamp if isinstance(timestamp, str) else "",
                        "mtimeNs": info.st_mtime_ns,
                        "path": str(candidate),
                    })
            except (OSError, ValueError, UnicodeDecodeError):
                continue
    discovered.sort(key=lambda item: (item["mtimeNs"], item["timestamp"], item["path"]), reverse=True)
    return discovered


def resolve_continue_target(client, home, explicit_session_id=None, explicit_cwd=None):
    home = Path(home)
    targets = read_continue_targets(home)
    pinned = targets.get(client, {})
    session_id = (explicit_session_id.strip() if isinstance(explicit_session_id, str) and explicit_session_id.strip()
                  else pinned.get("sessionId"))
    configured_cwd = Path(explicit_cwd) if explicit_cwd else (Path(pinned["cwd"]) if pinned.get("cwd") else None)

    if configured_cwd is not None:
        if not configured_cwd.is_absolute():
            raise ValueError("继续任务工作目录必须为绝对路径：" + str(configured_cwd))
        if configured_cwd.is_symlink() or not configured_cwd.exists() or not configured_cwd.is_dir():
            raise ValueError("继续任务目标项目目录不存在或已移动：" + str(configured_cwd))

    if client == "claude":
        target_cwd = configured_cwd or home
        if not target_cwd.exists() or not target_cwd.is_dir():
            raise ValueError("Claude 继续任务工作目录不存在：" + str(target_cwd))
        arguments = ["--dangerously-skip-permissions", "-p", "--continue", "--output-format", "text"]
        if session_id:
            arguments = ["--dangerously-skip-permissions", "-p", "--resume", session_id, "--output-format", "text"]
        arguments.append(MESSAGE)
        return {"cwd": target_cwd, "sessionId": session_id, "arguments": arguments}

    if client == "codex":
        sessions = discover_codex_sessions(home)
        if session_id:
            matched = next((item for item in sessions if item["id"] == session_id), None)
            if matched is None:
                raise ValueError("指定的 Codex 会话不存在或已删除：" + session_id)
            recorded_cwd = Path(matched["cwd"])
            if configured_cwd is not None and configured_cwd.resolve() != recorded_cwd.resolve():
                raise ValueError(
                    f"指定的 Codex 会话 {session_id} 属于 {recorded_cwd}，与指定目录 {configured_cwd} 不匹配"
                )
            target_cwd = configured_cwd or recorded_cwd
            if target_cwd.is_symlink() or not target_cwd.exists() or not target_cwd.is_dir():
                raise ValueError(f"Codex 会话 {session_id} 的项目目录不存在或已移动：{target_cwd}")
            selected_id = session_id
        elif configured_cwd is not None:
            resolved_cfg = configured_cwd.resolve()
            matched = next((item for item in sessions if Path(item["cwd"]).resolve() == resolved_cfg), None)
            if matched is None:
                raise ValueError("目标目录中没有可恢复的 Codex 会话：" + str(configured_cwd))
            target_cwd = configured_cwd
            selected_id = matched["id"]
        else:
            if not sessions:
                raise ValueError("未找到可恢复的 Codex 会话（HOME 与各项目目录均无会话记录）")
            latest = sessions[0]
            selected_id = latest["id"]
            target_cwd = Path(latest["cwd"])
            if target_cwd.is_symlink() or not target_cwd.exists() or not target_cwd.is_dir():
                raise ValueError(f"最近 Codex 会话（{selected_id}）的项目目录不存在或已移动：{target_cwd}")

        arguments = [
            "--dangerously-bypass-approvals-and-sandbox",
            "exec",
            "--skip-git-repo-check",
            "--color",
            "never",
            "resume",
            selected_id,
            "--ephemeral",
            MESSAGE,
        ]
        return {"cwd": target_cwd, "sessionId": selected_id, "arguments": arguments}

    raise ValueError("不支持的继续任务客户端：" + str(client))


def _append_bounded(saved_buf, tail_buf, chunk, max_saved, max_tail):
    truncated = False
    remaining_space = max_saved - len(saved_buf)
    if remaining_space > 0:
        saved_buf.extend(chunk[:remaining_space])
        if len(chunk) > remaining_space:
            truncated = True
    elif chunk:
        truncated = True
    if len(chunk) >= max_tail:
        tail_buf[:] = chunk[-max_tail:]
    else:
        overflow = len(tail_buf) + len(chunk) - max_tail
        if overflow > 0:
            del tail_buf[:overflow]
        tail_buf.extend(chunk)
    return truncated


def run_visible(command, cwd, environment, timeout,
                max_saved_bytes=MAX_SAVED_OUTPUT_BYTES,
                max_tail_bytes=MAX_DETAIL_TAIL_BYTES):
    process = subprocess.Popen(
        command, cwd=str(cwd), env=environment, stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    saved = {"stdout": bytearray(), "stderr": bytearray()}
    tails = {"stdout": bytearray(), "stderr": bytearray()}
    truncated = {"stdout": False, "stderr": False}
    stdout_decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
    has_reply = False
    selector = selectors.DefaultSelector()
    deadline = time.monotonic() + timeout
    timed_out = False
    completed = False
    try:
        selector.register(process.stdout, selectors.EVENT_READ, "stdout")
        selector.register(process.stderr, selectors.EVENT_READ, "stderr")
        # Drain both pipes through EOF and also wait for an agent that closes its
        # output before exiting. Selectors have no get_timeout() API.
        while selector.get_map() or process.poll() is None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                timed_out = True
                break
            for key, _ in selector.select(min(remaining, 0.1)):
                chunk = os.read(key.fileobj.fileno(), 65536)
                if not chunk:
                    selector.unregister(key.fileobj)
                else:
                    channel = key.data
                    if _append_bounded(saved[channel], tails[channel], chunk, max_saved_bytes, max_tail_bytes):
                        truncated[channel] = True
                    if channel == "stdout" and not has_reply:
                        if stdout_decoder.decode(chunk, final=False).strip():
                            has_reply = True
                    destination = sys.stdout if channel == "stdout" else sys.stderr
                    destination.buffer.write(chunk)
                    destination.buffer.flush()
        if not has_reply and stdout_decoder.decode(b"", final=True).strip():
            has_reply = True
        completed = not timed_out
    finally:
        if not completed:
            # A closed Terminal window raises ContinueCancelled. Stop the entire
            # request, including tools/downloaders spawned by the Agent, even if
            # the launcher already exited while a child kept its pipes open.
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                pass
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        process.wait()
        selector.close()
        for stream in (process.stdout, process.stderr):
            stream.close()

    stdout_text = saved["stdout"].decode("utf-8", errors="replace").strip()
    if truncated["stdout"] and stdout_text:
        stdout_text += TRUNCATED_NOTICE
    stderr_text = saved["stderr"].decode("utf-8", errors="replace").strip()
    if truncated["stderr"] and stderr_text:
        stderr_text += TRUNCATED_NOTICE
    tail_source = tails["stderr"] if tails["stderr"] else tails["stdout"]
    tail_detail = tail_source.decode("utf-8", errors="replace").strip()[-600:]
    return {
        "returncode": process.returncode,
        "hasReply": has_reply,
        "reply": stdout_text or None,
        "errorOutput": stderr_text or None,
        "tailDetail": tail_detail,
        "timedOut": timed_out,
    }


def continue_task(client, directory, home, manager=None, timeout=120,
                  session_id=None, target_cwd=None, max_saved_bytes=MAX_SAVED_OUTPUT_BYTES):
    checked_directory(directory)
    home = Path(home)
    manager = manager or SOURCE / "manage.py"
    environment = dict(os.environ, HOME=str(home), PYTHONDONTWRITEBYTECODE="1")
    environment["PATH"] = os.pathsep.join([str(home / ".local/bin"), "/opt/homebrew/bin",
                                           "/usr/local/bin", "/usr/bin", "/bin",
                                           environment.get("PATH", "")])
    now_stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    result = {
        "code": 1,
        "hasReply": False,
        "detail": None,
        "reply": None,
        "errorOutput": None,
        "cwd": None,
        "sessionId": None,
        "recordedAt": now_stamp,
    }
    try:
        check = subprocess.run(["/usr/bin/python3", "-B", str(manager), "ensure", client],
                               cwd=str(home), env=environment, stdin=subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        if check.returncode:
            detail = check.stderr.decode("utf-8", errors="replace").strip()
            raise ValueError("守卫检查失败：" + (detail[-600:] or "请查看 Agent 配置状态"))
        command = permission_modes.launcher_path(home, client)
        if command is None:
            raise ValueError("未找到客户端命令：" + client)
        target = resolve_continue_target(client, home, explicit_session_id=session_id, explicit_cwd=target_cwd)
        result["cwd"] = str(target["cwd"])
        result["sessionId"] = target["sessionId"]
        target_desc = (
            f"会话 {target['sessionId']} · 目录 {target['cwd']}"
            if target["sessionId"]
            else f"目录 {target['cwd']}"
        )
        print(f"[TermYes] {client}（{target_desc}）：{MESSAGE}", flush=True)
        outcome = run_visible(
            [str(command), *target["arguments"]],
            target["cwd"],
            environment,
            timeout,
            max_saved_bytes=max_saved_bytes,
        )
        code = outcome["returncode"]
        timed_out = outcome["timedOut"]
        has_reply = outcome["hasReply"]
        result.update({
            "code": 124 if timed_out else code,
            "hasReply": has_reply,
            "detail": "模型请求超时" if timed_out else (outcome["tailDetail"] if code else None),
            "reply": outcome["reply"],
            "errorOutput": outcome["errorOutput"],
        })
        if not timed_out and code == 0 and not has_reply:
            result["detail"] = "模型未返回内容"
    except BaseException as error:
        if isinstance(error, (KeyboardInterrupt, SystemExit)):
            raise
        result["detail"] = "继续任务失败：" + str(error)
    write_result(directory, client, result, home=home)
    print("\n[TermYes] " + ("继续成功" if result["code"] == 0 and result["hasReply"] else result["detail"] or "继续失败"), flush=True)
    return result


class ContinueCancelled(Exception):
    pass


def cancel_continue(_signal, _frame):
    raise ContinueCancelled("继续任务窗口已关闭，请求已取消")


def main():
    signal.signal(signal.SIGHUP, cancel_continue)
    signal.signal(signal.SIGTERM, cancel_continue)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("client", nargs="?", choices=CLIENTS)
    parser.add_argument("--result-dir", type=Path)
    parser.add_argument("--home", type=Path, default=Path.home())
    parser.add_argument("--session-id", default=None)
    parser.add_argument("--cwd", default=None)
    parser.add_argument("--read-saved", action="store_true")
    parser.add_argument("--clear-saved", action="store_true")
    parser.add_argument("--set-target", action="store_true")
    parser.add_argument("--clear-target", action="store_true")
    args = parser.parse_args()
    if not args.home.is_absolute():
        parser.error("--home must be absolute")
    if args.read_saved:
        print(json.dumps(read_saved_results(args.home), ensure_ascii=False))
        return 0
    if args.clear_saved:
        clear_saved_results(args.home)
        print(json.dumps({}, ensure_ascii=False))
        return 0
    if args.set_target:
        if not args.client:
            parser.error("client required")
        set_continue_target(args.home, args.client, session_id=args.session_id, cwd=args.cwd)
        print(json.dumps(read_continue_targets(args.home), ensure_ascii=False))
        return 0
    if args.clear_target:
        if not args.client:
            parser.error("client required")
        set_continue_target(args.home, args.client, session_id=None, cwd=None)
        print(json.dumps(read_continue_targets(args.home), ensure_ascii=False))
        return 0
    if not args.client or args.result_dir is None:
        parser.error("client and --result-dir are required")
    result = continue_task(
        args.client, args.result_dir, args.home,
        session_id=args.session_id, target_cwd=args.cwd,
    )
    return 0 if result["code"] == 0 and result["hasReply"] else 1


if __name__ == "__main__":
    sys.exit(main())
