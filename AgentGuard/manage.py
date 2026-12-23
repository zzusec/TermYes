#!/usr/bin/env python3
"""Install shell guards and reconcile supported agents to YOLO-equivalent modes."""
import argparse
import base64
import datetime
from concurrent.futures import ThreadPoolExecutor, as_completed
import fcntl
import hashlib
import json
import os
import re
from pathlib import Path
import shlex
import signal
import stat
import subprocess
import sys
import tempfile
import uuid

import core
import permission_modes
import policy_update

SOURCE = Path(__file__).resolve().parent
LIVE_MARKER = "TERMYES_AGENT_OK"
VERIFY_TIMEOUT_SECONDS = 120
VERIFY_MAX_AGE_SECONDS = 24 * 60 * 60
AUTO_VERIFY_RETRY_SECONDS = 60 * 60

CLIENTS = {
    "claude": ("Claude Code", ".claude", "settings.json", "danger-guard.py"),
    "codex": ("Codex", ".codex", "hooks.json", "danger-guard-codex.py"),
    "codebuddy": ("CodeBuddy", ".codebuddy", "settings.json", "danger-guard.py"),
    "zcode": ("zcode", ".zcode/cli", "setting.json", "danger-guard.py"),
    "pi": ("pi", ".pi/agent", None, "danger-guard-pi.py"),
    "qoder": ("Qoder", ".qoder", "settings.json", "danger-guard.py"),
    "gemini": ("Gemini CLI", ".gemini", "settings.json", "danger-guard-gemini.py"),
    "cursor": ("Cursor", ".cursor", "hooks.json", "danger-guard-cursor.py"),
    "agy": ("agy", ".gemini", "config/hooks.json", "danger-guard-agy.py"),
    "opencode": ("OpenCode", ".config/opencode", None, "danger-guard-pi.py"),
    "droid": ("Factory droid", ".factory", "hooks.json", "danger-guard.py"),
    "crush": ("Crush", ".config/crush", "crush.json", "danger-guard-crush.py"),
    "copilot": ("GitHub Copilot", ".copilot", "hooks/bypass-yes.json", "danger-guard-copilot.py"),
}


def reason(client):
    if client == "pi":
        return "客户端本身不进行命令审批"
    return "启动时自动检测并修复 YOLO/等效免确认模式"


def mapping(value):
    if not isinstance(value, dict):
        raise ValueError("配置结构不是对象，已停止，原文件未覆盖")
    return value


def child(data, key):
    return mapping(data.setdefault(key, {}))


def checked_path(path):
    # Do not follow config/receipt symlinks into unrelated files.
    for p in (path, *path.parents):
        if p.is_symlink():
            raise ValueError("不自动修改符号链接：" + str(p))
    if path.exists() and not path.is_file():
        raise ValueError("目标不是普通文件：" + str(path))


def read_file(path):
    checked_path(path)
    if not path.exists():
        return None
    return {"data": base64.b64encode(path.read_bytes()).decode(),
            "mode": stat.S_IMODE(path.stat().st_mode)}


def _raw_atomic_write(path, content, mode=0o600):
    checked_path(path)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, name = tempfile.mkstemp(prefix=".termosaic-", dir=str(path.parent))
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(content)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(name, mode)
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def atomic_write(path, content, mode=0o600):
    _raw_atomic_write(path, content, mode)


def restore_file(path, snapshot):
    if snapshot is None:
        checked_path(path)
        if path.exists():
            path.unlink()
    else:
        _raw_atomic_write(path, base64.b64decode(snapshot["data"], validate=True), snapshot["mode"])


def entry_snapshot(path):
    for parent in path.parents:
        if parent.is_symlink():
            raise ValueError("不自动修改符号链接：" + str(parent))
    if path.is_symlink():
        return {"kind": "symlink", "link": os.readlink(path)}
    if not path.exists():
        return None
    if not path.is_file():
        return {"kind": "untouched"}
    return {"data": base64.b64encode(path.read_bytes()).decode(),
            "mode": stat.S_IMODE(path.stat().st_mode)}


def restore_entry(path, snapshot):
    if snapshot is not None and snapshot.get("kind") == "untouched":
        return
    for parent in path.parents:
        if parent.is_symlink():
            raise ValueError("不自动修改符号链接：" + str(parent))
    if snapshot is None:
        if path.is_symlink() or path.exists():
            path.unlink()
    elif snapshot.get("kind") == "symlink":
        if path.is_symlink() or path.exists():
            path.unlink()
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        path.symlink_to(snapshot["link"])
    else:
        if path.is_symlink():
            path.unlink()
        _raw_atomic_write(path, base64.b64decode(snapshot["data"], validate=True), snapshot["mode"])


def missing_ancestors(paths, stop_at):
    missing = set()
    stop_resolved = stop_at.resolve()
    for path in paths:
        current = path.parent
        while current != stop_at and current.resolve() != stop_resolved and len(current.parts) > len(stop_at.parts):
            if not current.exists() and not current.is_symlink():
                missing.add(current)
            current = current.parent
    return sorted(missing, key=lambda item: len(item.parts), reverse=True)


def cleanup_empty_dirs(directories):
    for directory in directories:
        try:
            if directory.is_dir() and not directory.is_symlink():
                directory.rmdir()
        except OSError:
            pass


def write_management_state(home, guard_enabled, unmanaged_clients):
    path = permission_modes.unmanaged_clients_path(home)
    cleaned = sorted(set(unmanaged_clients))
    if guard_enabled and not cleaned:
        for parent in (path, *path.parents):
            if parent.is_symlink():
                raise ValueError("管理状态配置不能是符号链接：" + str(parent))
        if path.exists():
            path.unlink()
        return
    atomic_write(path, json_bytes({
        "version": 1,
        "guardEnabled": bool(guard_enabled),
        "unmanagedClients": cleaned,
    }))


def json_bytes(data):
    return (json.dumps(data, ensure_ascii=False, indent=2) + "\n").encode()


def locations(home, client):
    _, root, config, adapter = CLIENTS[client]
    root = home / root
    runtime = root / ("guard" if client == "pi" else "hooks") / "termosaic" / client
    return root, (root / config if config else None), runtime, adapter


def receipt_path(home, client):
    return home / "Library/Application Support/Termosaic/AgentGuard" / (client + ".json")


def verification_path(home):
    return home / "Library/Application Support/Termosaic/AgentGuard/verification.json"


def _file_fingerprint(path, content=False):
    try:
        stat_result = path.lstat()
        value = {
            "path": str(path),
            "mode": stat.S_IMODE(stat_result.st_mode),
            "size": stat_result.st_size,
            "mtime": stat_result.st_mtime_ns,
        }
        if path.is_symlink():
            value["link"] = os.readlink(path)
        elif content and path.is_file():
            value["sha256"] = hashlib.sha256(path.read_bytes()).hexdigest()
        return value
    except OSError:
        return {"path": str(path), "missing": True}


def verification_fingerprint(home, client):
    _, config, _, _ = locations(home, client)
    inspection = permission_modes.inspect(home, client)
    value = {
        "client": client,
        "permissionMode": inspection.get("permissionMode"),
        "permissionReady": inspection.get("permissionReady"),
        "config": _file_fingerprint(config, content=True) if config else None,
        "settings": [
            _file_fingerprint(home / relative, content=True)
            for relative in {
                "claude": (".claude/settings.local.json",),
                "codex": (".codex/config.toml", ".codex/auth.json"),
                "codebuddy": (".codebuddy/settings.local.json",),
                "pi": (".pi/agent/settings.json", ".pi/agent/models.json", ".pi/agent/auth.json"),
                "qoder": (".qoder/settings.local.json",),
                "agy": (".gemini/config/config.json", ".gemini/antigravity-cli/settings.json"),
                "opencode": (".config/opencode/opencode.json", ".config/opencode/opencode.jsonc"),
            }.get(client, ())
        ],
        "receipt": _file_fingerprint(receipt_path(home, client), content=True),
        "pause": {
            "file": _file_fingerprint(core.guard_pause_path(home, client), content=True),
            "until": core.guard_paused_until(home, client),
        },
        "commands": [
            {"entry": _file_fingerprint(path), "target": _file_fingerprint(path.resolve())}
            for path in permission_modes.executable_paths(home, client)
        ],
        "verifier": [
            _file_fingerprint(SOURCE / name, content=True)
            for name in ("manage.py", "permission_modes.py", "core.py")
        ],
    }
    return hashlib.sha256(
        json.dumps(value, ensure_ascii=False, sort_keys=True).encode()
    ).hexdigest()


def read_verification(home):
    path = verification_path(home)
    if not path.exists():
        return {"version": 1, "clients": {}}
    checked_path(path)
    value = mapping(json.loads(path.read_bytes()))
    clients = value.get("clients")
    if not isinstance(clients, dict):
        raise ValueError("实测记录格式无效")
    return {"version": 1, "clients": clients}


def write_verification(home, value):
    atomic_write(verification_path(home), json_bytes({
        "version": 1, "clients": mapping(value["clients"]),
    }))


def merge_verification(home, clients):
    # Probes can take minutes: lock only the fresh read/merge/write, not the probes.
    lock = verification_path(home).with_name(".verification.lock")
    checked_path(lock)
    lock.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd = os.open(lock, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "r+") as locked:
        fcntl.flock(locked, fcntl.LOCK_EX)
        verification = read_verification(home)
        verification["clients"].update(clients)
        write_verification(home, verification)


def live_status(home, client, verification=None):
    try:
        paused_until = core.guard_paused_until(home, client)
        if paused_until:
            text = "命令审查已暂停至 " + paused_until + "；危险命令也不拦截"
            return {
                "liveStatus": "paused", "liveReason": text,
                "requestStatus": "untested", "requestReason": "暂停期间不运行实测",
                "guardLiveStatus": "paused", "guardLiveReason": text,
            }
        verification = verification or read_verification(home)
        record = verification["clients"].get(client)
        if not isinstance(record, dict):
            return {
                "liveStatus": "untested",
                "liveReason": "尚未进行真实模型与命令守卫实测",
                "requestStatus": "untested",
                "requestReason": "尚未实测",
                "guardLiveStatus": "untested",
                "guardLiveReason": "尚未实测",
            }
        result = {
            "liveStatus": record.get("liveStatus", "untested"),
            "liveReason": record.get("liveReason", "实测记录不完整"),
            "liveCheckedAt": record.get("liveCheckedAt"),
            "requestStatus": record.get("requestStatus", "untested"),
            "requestReason": record.get("requestReason", "实测记录不完整"),
            "guardLiveStatus": record.get("guardLiveStatus", "untested"),
            "guardLiveReason": record.get("guardLiveReason", "实测记录不完整"),
        }
        checked_at = datetime.datetime.fromisoformat(record.get("liveCheckedAt", ""))
        age = (datetime.datetime.now(datetime.timezone.utc) - checked_at).total_seconds()
        if (record.get("fingerprint") != verification_fingerprint(home, client)
                or age < 0 or age > VERIFY_MAX_AGE_SECONDS):
            result.update({
                "liveStatus": "stale",
                "liveReason": "配置、CLI 或守卫已变化，或实测超过 24 小时，请重新实测",
                "requestStatus": "stale",
                "requestReason": "实测后配置或 CLI 已变化",
                "guardLiveStatus": "stale",
                "guardLiveReason": "实测后守卫配置已变化",
            })
        return result
    except Exception as error:
        return {
            "liveStatus": "failed",
            "liveReason": "无法读取实测记录：" + str(error),
            "requestStatus": "failed",
            "requestReason": "无法读取实测记录",
            "guardLiveStatus": "failed",
            "guardLiveReason": "无法读取实测记录",
        }


def owns(entry, paths):
    if not isinstance(entry, dict):
        raise ValueError("Hook 条目格式错误，未修改")
    if entry.get("exec"):
        args = [entry["exec"], *entry.get("args", [])]
    else:
        try:
            args = shlex.split(entry.get("command", ""))
        except (ValueError, TypeError):
            return False
    if len(args) == 1 and args[0] in paths and Path(args[0]).name == "danger-guard-canary.sh":
        return True
    return (len(args) >= 2 and Path(args[0]).name in ("python", "python3")
            and args[1] in paths)


def merge_hooks(container, event, desired, paths, nested=True):
    entries = container.setdefault(event, [])
    if not isinstance(entries, list):
        raise ValueError("Hook 事件不是数组：" + event)
    updated = []
    inserted = False
    for entry in entries:
        mapping(entry)
        hooks = entry.get("hooks", []) if nested else [entry]
        if not isinstance(hooks, list):
            raise ValueError("Hook 列表格式错误")
        remaining = [h for h in hooks if not owns(h, paths)]
        if len(remaining) == len(hooks):
            updated.append(entry)
            continue
        if not inserted:
            # Preserve extra metadata when replacing a group consisting only of our hook.
            updated.append({**entry, **desired} if not remaining else desired)
            inserted = True
        if remaining:
            updated.append({**entry, "hooks": remaining})
    if not inserted:
        updated.append(desired)
    container[event] = updated


def desired_files(home, client, config_raw=False):
    root, config, runtime, adapter = locations(home, client)
    files = {runtime / name: (SOURCE / name).read_bytes()
             for name in ("core.py", "rules.py", "danger-policy.json", adapter, "chime.wav")}
    script = runtime / adapter
    legacy = root / ("guard" if client == "pi" else "hooks") / adapter
    paths = {str(script), str(legacy), str(root / "hooks/danger-guard-canary.sh")}
    command = shlex.join(["/usr/bin/python3", str(script)])
    hook = {"type": "command", "command": command, "timeout": 10}
    if client in ("pi", "opencode"):
        name = "bypass-yes-guard.ts" if client == "pi" else "bypass-yes-opencode.js"
        folder = "extensions" if client == "pi" else "plugin"
        files[root / folder / name] = (SOURCE / name).read_bytes()
        return files
    checked_path(config)
    raw = (config.read_bytes() if config.exists() else None) if config_raw is False else config_raw
    data = mapping(json.loads(raw)) if raw is not None else {}
    before = json.dumps(data, sort_keys=True)
    if client == "agy":
        events = child(data, "bypass-yes")
        merge_hooks(events, "PreToolUse", {"matcher": "run_command", "hooks": [hook]}, paths)
    elif client == "copilot":
        data.setdefault("version", 1)
        direct = {"type": "command", "matcher": "Bash", "exec": "/usr/bin/python3",
                  "args": [str(script)], "timeoutSec": 10}
        merge_hooks(child(data, "hooks"), "PreToolUse", direct, paths, nested=False)
    elif client == "cursor":
        data.setdefault("version", 1)
        merge_hooks(child(data, "hooks"), "beforeShellExecution", {"command": command}, paths, nested=False)
    elif client == "crush":
        merge_hooks(child(data, "hooks"), "PreToolUse",
                    {"name": "bypass-yes", "matcher": "^bash$", "command": command, "timeout": 10}, paths, nested=False)
    else:
        events = data if client == "droid" else child(data, "hooks")
        if client == "zcode":
            events["enabled"] = True
            events = child(events, "events")
            hook.pop("timeout")
            hook["timeoutMs"] = 60000
        if client == "gemini":
            hook["timeout"] = 60000
            hook["name"] = "danger-guard"
        event = "BeforeTool" if client == "gemini" else "PreToolUse"
        matcher = "run_shell_command" if client == "gemini" else "Execute" if client == "droid" else "Bash"
        merge_hooks(events, event, {"matcher": matcher, "hooks": [hook]}, paths)
        if client == "codex":
            # Both events enforce the same danger list; unmatched permission requests are allowed.
            for event in ("PreToolUse", "PermissionRequest"):
                native = {
                    **hook,
                    "command": command + " " + event,
                    "timeout": 30,
                }
                merge_hooks(events, event, {"matcher": "Bash", "hooks": [native]}, paths)
    files[config] = raw if raw is not None and before == json.dumps(data, sort_keys=True) else json_bytes(data)
    return files


def without_retired_canary(config, paths):
    retired = {path for path in paths if Path(path).name == "danger-guard-canary.sh"}
    groups = config.get("hooks", {})
    if not any(owns(hook, retired) for entries in groups.values() if isinstance(entries, list)
               for group in entries for hook in group.get("hooks", [])):
        return config
    return without_managed_claude_hooks(config, retired)


def rebase_claude_hooks(installed_config, current_config, restored_config, paths):
    # Only managed hooks are an ownership boundary. Preserve all current user hooks/settings.
    primary = {path for path in paths if Path(path).name != "danger-guard-canary.sh"}

    def managed_groups(config):
        found = []
        for event, groups in mapping(config.get("hooks", {})).items():
            if not isinstance(groups, list):
                raise ValueError("Agent Hook 事件不是数组")
            for group in groups:
                entries = mapping(group).get("hooks")
                if not isinstance(entries, list):
                    raise ValueError("Agent Hook 列表格式错误")
                owned = [entry for entry in entries if owns(entry, primary)]
                if owned:
                    found.append((event, {**group, "hooks": owned}))
        return found

    if managed_groups(installed_config) != managed_groups(current_config):
        raise ValueError("Agent 原有受管 Hook 已被修改；未覆盖")
    return without_managed_claude_hooks(current_config, paths)


def claude_config_was_replaced(installed_config, current_config):
    installed_settings = {key: value for key, value in installed_config.items() if key != "hooks"}
    current_settings = {key: value for key, value in current_config.items() if key != "hooks"}
    return installed_settings != current_settings or "hooks" not in current_config


def without_managed_claude_hooks(current_config, paths):
    restored = json.loads(json.dumps(current_config))
    hooks = restored.get("hooks")
    if hooks is None:
        return restored
    hooks = mapping(hooks)
    cleaned = {}
    for event, groups in hooks.items():
        if not isinstance(groups, list):
            raise ValueError("Claude Hook 事件不是数组：" + event)
        remaining_groups = []
        for group in groups:
            group = mapping(group)
            entries = group.get("hooks")
            if not isinstance(entries, list):
                raise ValueError("Claude Hook 列表格式错误")
            remaining = [entry for entry in entries if not owns(entry, paths)]
            if remaining:
                remaining_groups.append({**group, "hooks": remaining})
            elif len(remaining) == len(entries):
                remaining_groups.append(group)
        if remaining_groups:
            cleaned[event] = remaining_groups
    if cleaned:
        restored["hooks"] = cleaned
    else:
        restored.pop("hooks", None)
    return restored


def _validate_permission_state(home, client, state):
    if state is None:
        return None
    state = mapping(state)
    allowed_files = set()
    if client == "codex":
        allowed_files.update({
            str(home / ".codex/config.toml"),
            str(home / ".codex/rules/danger-guard.rules"),
        })
    if client == "agy":
        allowed_files.add(str(permission_modes._agy_settings_path(home)))
    for section in ("filesBefore", "filesInstalled"):
        entries = state.get(section, {})
        if not isinstance(entries, dict) or not set(entries) <= allowed_files:
            raise ValueError("安装记录权限路径不一致")
    wrappers = state.get("wrappers", [])
    allowed_wrappers = {
        str(home / ".local/bin" / name)
        for name in (permission_modes._wrapper_names(client) if client in permission_modes.WRAPPER_FLAGS else ())
    }
    if not isinstance(wrappers, list) or not set(wrappers) <= allowed_wrappers:
        raise ValueError("安装记录 wrapper 路径不一致")
    adopted = state.get("adopted")
    if adopted is not None:
        if (client not in permission_modes.WRAPPER_FLAGS
                or not isinstance(adopted, list) or len(adopted) != 2
                or adopted[0] not in allowed_wrappers
                or adopted[1] != str(home / ".local/share/Termosaic/vendor/bin" / Path(adopted[0]).name)):
            raise ValueError("安装记录命令迁移路径不一致")
    return state


def receipt_files(home, client, record, files):
    # Accept only the old managed runtime AI file in addition to the current paths.
    allowed = set(map(str, files))
    retired = str(locations(home, client)[2] / "ai_review.py")
    before = mapping(record.get("before"))
    installed = mapping(record.get("installed"))
    policy = str(locations(home, client)[2] / "danger-policy.json")
    legacy = allowed - {policy}
    if (record.get("client") != client or set(before) != set(installed)
            or set(before) not in (allowed, allowed | {retired}, legacy, legacy | {retired})):
        raise ValueError("安装记录与客户端路径不一致")
    _validate_permission_state(home, client, record.get("permissionState"))
    return ({str(path): before.get(str(path)) for path in files},
            {str(path): installed.get(str(path)) for path in files})


def receipt_needs_retirement(home, client):
    snapshot = read_file(receipt_path(home, client))
    if snapshot is None:
        return False
    record = mapping(json.loads(base64.b64decode(snapshot["data"])))
    return str(locations(home, client)[2] / "ai_review.py") in record["installed"]


def retire_ai_file(home, client, record):
    path = locations(home, client)[2] / "ai_review.py"
    name = str(path)
    if not record or name not in record["installed"]:
        return None, ""
    preserved = "旧 AI 文件已有外部改动，已保留并退出管理。"
    try:
        snapshot = read_file(path)
    except ValueError:
        # A replaced symlink/directory is an external edit, never a managed file.
        return None, preserved
    if snapshot is None:
        return None, ""  # Keep an external deletion; do not recreate the user's baseline.
    if snapshot != record["installed"][name]:
        return None, preserved
    restore_file(path, record["before"][name])
    return (path, snapshot), ""


def _json_mode_in_dict(data, keys):
    current = data
    for key in keys:
        if not isinstance(current, dict):
            return None
        current = current.get(key)
    return current


def _restore_json_mode_baseline(restored_config, previous_snapshot, spec):
    if not spec:
        return restored_config
    _, keys, expected = spec
    if _json_mode_in_dict(restored_config, keys) != expected:
        return restored_config
    previous_data = (mapping(json.loads(base64.b64decode(previous_snapshot["data"])))
                     if previous_snapshot else {})
    original_mode = _json_mode_in_dict(previous_data, keys)
    if original_mode is None:
        return permission_modes._without_json_mode(restored_config, keys)
    return permission_modes._with_json_mode(restored_config, keys, original_mode)


def _permission_candidate_paths(home, client):
    paths = [
        home / ".local/bin" / permission_modes.SHELL_WRAPPER_NAME,
        home / ".zshrc",
        permission_modes.unmanaged_clients_path(home),
    ]
    if client == "codex":
        paths.extend([
            home / ".codex/config.toml",
            home / ".codex/rules/danger-guard.rules",
        ])
    elif client in permission_modes.WRAPPER_FLAGS:
        paths.append(home / ".local/bin" / permission_modes.WRAPPER_NAME)
        paths.extend(home / ".local/bin" / name for name in permission_modes._wrapper_names(client))
        if client == "agy":
            paths.append(permission_modes._agy_settings_path(home))
    return paths


def _prepare_permission_plan(home, client, old_record, adopted_migration=None):
    detected = permission_modes.is_detected(home, client)
    old_perm = _validate_permission_state(home, client, old_record.get("permissionState")) if old_record else None
    zshrc = home / ".zshrc"
    zshrc_existed = (
        old_perm["zshrcExistedBefore"]
        if old_perm and isinstance(old_perm.get("zshrcExistedBefore"), bool)
        else zshrc.exists()
    )
    if detected:
        permission_modes._validate_zsh_path(home)
    files_before = dict(old_perm.get("filesBefore", {})) if old_perm else {}
    values_before = dict(old_perm.get("valuesBefore", {})) if old_perm else {}
    wrappers = list(old_perm.get("wrappers", [])) if old_perm else []
    adopted = (
        [str(adopted_migration[0]), str(adopted_migration[1])]
        if adopted_migration
        else (old_perm.get("adopted") if old_perm else None)
    )
    writes = {}
    deletes = []

    if client == "codex":
        rules_path = home / ".codex/rules/danger-guard.rules"
        if rules_path.exists() or rules_path.is_symlink():
            checked_path(rules_path)
            if rules_path.read_text(encoding="utf-8", errors="ignore").startswith(
                permission_modes.CODEX_GENERATED_RULES_HEADER
            ):
                files_before.setdefault(str(rules_path), read_file(rules_path))
                deletes.append(rules_path)
        config_path = home / ".codex/config.toml"
        checked_path(config_path)
        current_snap = read_file(config_path)
        text = config_path.read_text(encoding="utf-8") if config_path.is_file() else ""
        cur_approval = permission_modes._top_level_toml_value(text, "approval_policy")
        cur_sandbox = permission_modes._top_level_toml_value(text, "sandbox_mode")
        if str(config_path) not in files_before:
            files_before[str(config_path)] = current_snap
            values_before["approval_policy"] = cur_approval
            values_before["sandbox_mode"] = cur_sandbox
        if detected and not (cur_approval == "never" and cur_sandbox == "danger-full-access"):
            rendered = permission_modes._set_top_level_toml(
                text,
                {"approval_policy": "never", "sandbox_mode": "danger-full-access"},
            ).encode()
            mode = current_snap["mode"] if current_snap else 0o600
            writes[config_path] = (rendered, mode)
    elif client in permission_modes.WRAPPER_FLAGS:
        if detected and permission_modes._underlying_path(home, client) is not None:
            local_bin = home / ".local/bin"
            wrapper = local_bin / permission_modes.WRAPPER_NAME
            permission_modes._checked_path(local_bin)
            if wrapper.exists() or wrapper.is_symlink():
                if wrapper.is_symlink() or not permission_modes._is_managed_wrapper(wrapper):
                    raise ValueError("已有非 TermYes wrapper，未覆盖：" + str(wrapper))
            for name in permission_modes._wrapper_names(client):
                link = local_bin / name
                if link.exists() and not link.is_symlink():
                    if not permission_modes._is_managed_wrapper(link):
                        raise ValueError("已有非 TermYes 命令，未覆盖：" + str(link))
                elif link.is_symlink() and os.readlink(link) != permission_modes.WRAPPER_NAME:
                    raise ValueError("已有其他符号链接，未覆盖：" + str(link))
                if str(link) not in wrappers:
                    wrappers.append(str(link))
            if client == "agy":
                agy_path = permission_modes._agy_settings_path(home)
                checked_path(agy_path)
                agy_snap = read_file(agy_path)
                agy_data = permission_modes._read_json(agy_path)
                if str(agy_path) not in files_before:
                    files_before[str(agy_path)] = agy_snap
                    values_before = {
                        key: agy_data.get(key)
                        for key in permission_modes.AGY_TERMINAL_SAFE_SETTINGS
                    }
                if not all(
                    agy_data.get(k) == v
                    for k, v in permission_modes.AGY_TERMINAL_SAFE_SETTINGS.items()
                ) or not agy_path.is_file():
                    updated_agy = permission_modes._with_agy_terminal_settings(agy_data)
                    rendered = (json.dumps(updated_agy, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode()
                    writes[agy_path] = (rendered, agy_snap["mode"] if agy_snap else 0o600)

    return {
        "detected": detected,
        "writes": writes,
        "deletes": deletes,
        "zshrcExistedBefore": zshrc_existed,
        "filesBefore": files_before,
        "valuesBefore": values_before,
        "wrappers": wrappers,
        "adopted": adopted,
    }


def _active_managed_clients(home, include=(), exclude=()):
    active = {
        c for c in CLIENTS
        if c not in exclude and receipt_path(home, c).is_file() and not receipt_path(home, c).is_symlink()
    }
    active.update(include)
    active.difference_update(exclude)
    return sorted(active)


def install(home, client, adopted_migration=None):
    receipt = receipt_path(home, client)
    previous = read_file(receipt)
    old = mapping(json.loads(base64.b64decode(previous["data"]))) if previous else None
    management = permission_modes.read_management_state(home)
    detected = permission_modes.is_detected(home, client)
    spec = permission_modes._json_spec(client)
    _, config, runtime, adapter = locations(home, client)

    # Validate current files in memory BEFORE mutating permissions, shells, or hooks.
    raw_config_snapshot = read_file(config) if config is not None else None
    raw_config_bytes = base64.b64decode(raw_config_snapshot["data"]) if raw_config_snapshot else None
    if raw_config_bytes is not None:
        raw_config_data = mapping(json.loads(raw_config_bytes))
    else:
        raw_config_data = {}

    effective_config_raw = raw_config_bytes
    if spec is not None and detected:
        _, keys, expected = spec
        if _json_mode_in_dict(raw_config_data, keys) != expected:
            repaired_data = permission_modes._with_json_mode(raw_config_data, keys, expected)
            effective_config_raw = (
                json.dumps(repaired_data, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
            ).encode()

    files = desired_files(home, client, config_raw=effective_config_raw if spec is not None else False)
    perm_plan = _prepare_permission_plan(home, client, old, adopted_migration=adopted_migration)

    snapshots = {str(p): read_file(p) for p in files}
    before, installed = (receipt_files(home, client, old, files)
                         if old is not None else (dict(snapshots), None))
    updated = {str(p): {"data": base64.b64encode(content).decode(),
                       "mode": snapshots[str(p)]["mode"] if snapshots[str(p)] else 0o600}
               for p, content in files.items()}

    # Refuse to overwrite a file edited since our last install; preserve user changes.
    if old is not None and snapshots != installed:
        changed = {name for name in snapshots if snapshots[name] != installed[name]}
        if client not in ("agy", "claude", "codex", "codebuddy", "qoder", "zcode") or config is None or changed != {str(config)}:
            raise ValueError("安装后文件已被外部修改；未覆盖，请先检查配置")
        key = str(config)
        stored = installed[key]
        current = snapshots[key]
        if not stored or not current or (client == "agy" and stored["mode"] != current["mode"]):
            raise ValueError("安装后文件已被外部修改；未覆盖，请先检查配置")
        installed_config = mapping(json.loads(base64.b64decode(stored["data"])))
        current_config = mapping(json.loads(base64.b64decode(current["data"])))
        previous_config = before[key]
        restored_config = (mapping(json.loads(base64.b64decode(previous_config["data"])))
                           if previous_config else {})
        if client == "agy":
            if current_config.get("bypass-yes") != installed_config.get("bypass-yes"):
                raise ValueError("安装后文件已被外部修改；未覆盖，请先检查配置")
            baseline_hooks = restored_config.get("bypass-yes")
            restored_config = {k: v for k, v in current_config.items() if k != "bypass-yes"}
            if baseline_hooks is not None:
                restored_config["bypass-yes"] = baseline_hooks
        else:
            root = locations(home, client)[0]
            paths = {str(runtime / adapter), str(root / "hooks" / adapter),
                     str(root / "hooks/danger-guard-canary.sh")}
            if installed_config != current_config:
                if client != "claude" and installed_config.get("hooks") == current_config.get("hooks"):
                    baseline_hooks = restored_config.get("hooks")
                    restored_config = {k: v for k, v in current_config.items() if k != "hooks"}
                    if baseline_hooks is not None:
                        restored_config["hooks"] = baseline_hooks
                    restored_config = _restore_json_mode_baseline(restored_config, previous_config, spec)
                elif client == "claude" and claude_config_was_replaced(installed_config, current_config):
                    # Provider/settings changes may require a fresh YOLO/config
                    # snapshot, but cannot waive ownership checks on hooks that
                    # are still present. A whole-file replacement may omit hooks.
                    if "hooks" in current_config:
                        rebase_claude_hooks(installed_config, current_config, restored_config, paths)
                    whole_replacement = "hooks" not in current_config and "permissions" not in current_config
                    restored_config = without_managed_claude_hooks(current_config, paths)
                    if not whole_replacement:
                        restored_config = _restore_json_mode_baseline(restored_config, previous_config, spec)
                    if spec is not None and detected:
                        repaired_current = permission_modes._with_json_mode(current_config, spec[1], spec[2])
                        repaired_bytes = (
                            json.dumps(repaired_current, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
                        ).encode()
                        files = desired_files(home, client, config_raw=repaired_bytes)
                        updated[key]["data"] = base64.b64encode(files[config]).decode()
                elif client == "zcode":
                    # zcode stores metadata next to hooks.events; only events
                    # have the Claude-style event -> group-list shape.
                    installed_hooks = mapping(installed_config.get("hooks", {}))
                    current_hooks = mapping(current_config.get("hooks", {}))
                    restored_events = rebase_claude_hooks(
                        {"hooks": installed_hooks.get("events", {})},
                        {"hooks": current_hooks.get("events", {})}, {}, paths,
                    )
                    restored_config = {**current_config, "hooks": {
                        **current_hooks, "events": restored_events.get("hooks", {}),
                    }}
                    restored_config = _restore_json_mode_baseline(restored_config, previous_config, spec)
                else:
                    restored_config = rebase_claude_hooks(installed_config, current_config, restored_config, paths)
                    restored_config = _restore_json_mode_baseline(restored_config, previous_config, spec)
            updated[key]["mode"] = stored["mode"] & current["mode"] & 0o600
        before = {**before, key: {"data": base64.b64encode(json_bytes(restored_config)).decode(),
                                  "mode": previous_config["mode"] if previous_config else current["mode"]}}

    if config is not None and before.get(str(config)):
        key = str(config)
        baseline = json.loads(base64.b64decode(before[key]["data"]))
        root = locations(home, client)[0]
        cleaned = without_retired_canary(baseline, {str(root / "hooks/danger-guard-canary.sh")})
        if cleaned != baseline:
            before[key] = {**before[key], "data": base64.b64encode(json_bytes(cleaned)).decode()}

    candidate_paths = [
        *files.keys(),
        *_permission_candidate_paths(home, client),
        *perm_plan["writes"].keys(),
        *perm_plan["deletes"],
        locations(home, client)[2] / "ai_review.py",
        receipt,
    ]
    rollback_entries = {path: entry_snapshot(path) for path in dict.fromkeys(candidate_paths)}
    created_dirs = missing_ancestors(candidate_paths, home)

    retirement_note = ""
    try:
        new_unmanaged = [item for item in management["unmanagedClients"] if item != client]
        if new_unmanaged != management["unmanagedClients"]:
            write_management_state(home, management["guardEnabled"], new_unmanaged)

        for target in perm_plan["deletes"]:
            if target.exists():
                target.unlink()
        for target, (content, mode) in perm_plan["writes"].items():
            atomic_write(target, content, mode)
        if detected:
            if client in permission_modes.WRAPPER_FLAGS and permission_modes._underlying_path(home, client) is not None:
                permission_modes._ensure_wrapper(home, client)
            permission_modes._ensure_zsh_path(home, excluded_clients=new_unmanaged)

        for p, content in files.items():
            key = str(p)
            if snapshots[key] != updated[key]:
                atomic_write(p, content, updated[key]["mode"])

        _, retirement_note = retire_ai_file(home, client, old)

        files_installed = {}
        for path_str in perm_plan["filesBefore"]:
            p = Path(path_str)
            files_installed[path_str] = read_file(p) if p.exists() else None
        perm_record = {
            "zshrcExistedBefore": perm_plan["zshrcExistedBefore"],
            "filesBefore": perm_plan["filesBefore"],
            "filesInstalled": files_installed,
            "valuesBefore": perm_plan["valuesBefore"],
            "wrappers": perm_plan["wrappers"],
        }
        if perm_plan["adopted"] is not None:
            perm_record["adopted"] = perm_plan["adopted"]

        record_payload = {"client": client, "before": before, "installed": updated}
        if old is None or "permissionState" in old or any([
            perm_record["filesBefore"], perm_record["wrappers"], perm_record.get("adopted")
        ]):
            # Preserve exact byte-for-byte idempotency when old receipt already has matching state.
            record_payload["permissionState"] = perm_record
        payload = json_bytes(record_payload)
        if not previous or base64.b64decode(previous["data"]) != payload:
            atomic_write(receipt, payload)
    except Exception:
        for path in reversed(list(rollback_entries)):
            try:
                restore_entry(path, rollback_entries[path])
            except Exception:
                pass
        cleanup_empty_dirs(created_dirs)
        raise
    return "守卫已安装，Agent 权限模式已检测/修复；重启客户端，Codex 需在 /hooks 检查并信任。" + retirement_note


def _restore_permission_state(home, client, perm_state):
    conflicts = []
    if not perm_state:
        return conflicts
    files_before = perm_state.get("filesBefore", {})
    files_installed = perm_state.get("filesInstalled", {})
    values_before = perm_state.get("valuesBefore", {})

    if client == "codex":
        config_path = home / ".codex/config.toml"
        key = str(config_path)
        if key in files_before:
            checked_path(config_path)
            current_snap = read_file(config_path)
            installed_snap = files_installed.get(key)
            if current_snap == installed_snap:
                restore_file(config_path, files_before[key])
            elif config_path.is_file():
                text = config_path.read_text(encoding="utf-8")
                expected_map = {"approval_policy": "never", "sandbox_mode": "danger-full-access"}
                updates = {}
                removals = []
                for field, managed_val in expected_map.items():
                    cur_val = permission_modes._top_level_toml_value(text, field)
                    if cur_val == managed_val:
                        orig_val = values_before.get(field)
                        if orig_val is None:
                            removals.append(field)
                        else:
                            updates[field] = orig_val
                    else:
                        conflicts.append(f"{field} 已被用户修改，已保留当前值")
                if updates or removals:
                    rendered = permission_modes._set_top_level_toml(text, updates, removals=removals)
                    if not rendered and files_before[key] is None:
                        config_path.unlink()
                    else:
                        atomic_write(config_path, rendered.encode(), current_snap["mode"])
        rules_path = home / ".codex/rules/danger-guard.rules"
        rules_key = str(rules_path)
        if rules_key in files_before and files_before[rules_key] is not None:
            checked_path(rules_path)
            if rules_path.exists():
                conflicts.append("Codex 规则文件已有新内容，未覆盖：" + rules_key)
            else:
                restore_file(rules_path, files_before[rules_key])

    if client in permission_modes.WRAPPER_FLAGS:
        for wrapper_str in perm_state.get("wrappers", []):
            link = Path(wrapper_str)
            for parent in link.parents:
                if parent.is_symlink():
                    raise ValueError("不自动修改符号链接：" + str(parent))
            if link.is_symlink():
                if os.readlink(link) == permission_modes.WRAPPER_NAME:
                    link.unlink()
                else:
                    conflicts.append("wrapper 链接已被用户修改，已保留：" + wrapper_str)
            elif link.is_file():
                if permission_modes._is_managed_wrapper(link):
                    link.unlink()
                else:
                    conflicts.append("命令入口已被用户修改，已保留：" + wrapper_str)
        adopted = perm_state.get("adopted")
        if adopted:
            orig_cmd, vendor_cmd = Path(adopted[0]), Path(adopted[1])
            if vendor_cmd.is_file() and not vendor_cmd.is_symlink():
                if orig_cmd.exists() or orig_cmd.is_symlink():
                    conflicts.append("原命令路径已被占用，备份仍保留在：" + str(vendor_cmd))
                else:
                    vendor_cmd.rename(orig_cmd)
        if client == "agy":
            agy_path = permission_modes._agy_settings_path(home)
            key = str(agy_path)
            if key in files_before:
                checked_path(agy_path)
                current_snap = read_file(agy_path)
                installed_snap = files_installed.get(key)
                if current_snap == installed_snap:
                    restore_file(agy_path, files_before[key])
                elif agy_path.is_file():
                    data = permission_modes._read_json(agy_path)
                    changed = False
                    for field, managed_val in permission_modes.AGY_TERMINAL_SAFE_SETTINGS.items():
                        if data.get(field) == managed_val:
                            orig_val = values_before.get(field)
                            if orig_val is None:
                                data.pop(field, None)
                            else:
                                data[field] = orig_val
                            changed = True
                        else:
                            conflicts.append(f"agy {field} 已被用户修改，已保留当前值")
                    if changed:
                        if not data and files_before[key] is None:
                            agy_path.unlink()
                        else:
                            rendered = (json.dumps(data, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode()
                            atomic_write(agy_path, rendered, current_snap["mode"])
    return conflicts


def uninstall(home, client, persist_unmanaged=True):
    path = receipt_path(home, client)
    snapshot = read_file(path)
    if not snapshot:
        raise ValueError("没有 TermYes 安装记录；未删除任何旧 Hook")
    record = mapping(json.loads(base64.b64decode(snapshot["data"])))
    # Receipts are not authority to write arbitrary paths.
    files = desired_files(home, client)
    before, installed_files = receipt_files(home, client, record, files)
    perm_state = _validate_permission_state(home, client, record.get("permissionState"))
    root, config, runtime, adapter = locations(home, client)
    spec = permission_modes._json_spec(client)
    conflicts = []

    for name, installed in installed_files.items():
        current = read_file(Path(name))
        if current == installed:
            continue
        if config is not None and name == str(config) and spec is not None and current is not None and installed is not None:
            installed_cfg = mapping(json.loads(base64.b64decode(installed["data"])))
            current_cfg = mapping(json.loads(base64.b64decode(current["data"])))
            hook_paths = {str(runtime / adapter), str(root / "hooks" / adapter),
                          str(root / "hooks/danger-guard-canary.sh")}
            try:
                if client == "zcode":
                    inst_hooks = mapping(installed_cfg.get("hooks", {}))
                    cur_hooks = mapping(current_cfg.get("hooks", {}))
                    cleaned_events = rebase_claude_hooks(
                        {"hooks": inst_hooks.get("events", {})},
                        {"hooks": cur_hooks.get("events", {})}, {}, hook_paths,
                    )
                    rebased = {**current_cfg, "hooks": {**cur_hooks, "events": cleaned_events.get("hooks", {})}}
                else:
                    rebased = rebase_claude_hooks(installed_cfg, current_cfg, {}, hook_paths)
            except ValueError:
                raise ValueError("文件已有后续改动，未自动恢复：" + name)
            _, keys, expected = spec
            if _json_mode_in_dict(rebased, keys) == expected:
                rebased = _restore_json_mode_baseline(rebased, before.get(name), spec)
            else:
                conflicts.append(".".join(keys) + " 已被用户修改，已保留当前值")
            before[name] = {"data": base64.b64encode(json_bytes(rebased)).decode(), "mode": current["mode"]}
            continue
        raise ValueError("文件已有后续改动，未自动恢复：" + name)

    if config is not None and before.get(str(config)):
        key = str(config)
        baseline = json.loads(base64.b64decode(before[key]["data"]))
        cleaned = without_retired_canary(baseline, {str(root / "hooks/danger-guard-canary.sh")})
        if cleaned != baseline:
            before[key] = {**before[key], "data": base64.b64encode(json_bytes(cleaned)).decode()}

    management = permission_modes.read_management_state(home)
    remaining_clients = _active_managed_clients(home, exclude=(client,))
    candidate_paths = [
        *(Path(name) for name in before),
        *_permission_candidate_paths(home, client),
        *(Path(name) for name in (perm_state.get("filesBefore", {}) if perm_state else {})),
        locations(home, client)[2] / "ai_review.py",
        path,
    ]
    rollback_entries = {p: entry_snapshot(p) for p in dict.fromkeys(candidate_paths)}

    retirement_note = ""
    try:
        for name, original in before.items():
            restore_file(Path(name), original)
        conflicts.extend(_restore_permission_state(home, client, perm_state))
        _, retirement_note = retire_ai_file(home, client, record)
        path.unlink()

        new_unmanaged = set(management["unmanagedClients"])
        if persist_unmanaged:
            new_unmanaged.add(client)
        write_management_state(home, management["guardEnabled"], new_unmanaged)

        # Clean up shared wrapper binary if no wrapped client remains managed.
        local_bin = home / ".local/bin"
        wrapper_bin = local_bin / permission_modes.WRAPPER_NAME
        still_wrapped = any(c in permission_modes.WRAPPER_FLAGS for c in remaining_clients)
        has_wrapper_links = local_bin.is_dir() and any(
            item.is_symlink() and os.readlink(item) == permission_modes.WRAPPER_NAME
            for item in local_bin.iterdir()
        )
        if not still_wrapped and not has_wrapper_links and wrapper_bin.is_file() and not wrapper_bin.is_symlink():
            if permission_modes._is_managed_wrapper(wrapper_bin):
                wrapper_bin.unlink()

        if remaining_clients:
            permission_modes._ensure_zsh_path(home, excluded_clients=sorted(new_unmanaged))
        else:
            remove_empty_zshrc = bool(perm_state and not perm_state.get("zshrcExistedBefore", True))
            conflicts.extend(permission_modes.remove_zsh_path(home, remove_empty_zshrc=remove_empty_zshrc))
            cleanup_empty_dirs([local_bin])
    except Exception:
        for target in reversed(list(rollback_entries)):
            try:
                restore_entry(target, rollback_entries[target])
            except Exception:
                pass
        raise

    conflict_note = ("；注意：" + "；".join(conflicts)) if conflicts else ""
    return "已退出受管模式并恢复安装前配置与权限。" + retirement_note + conflict_note


def status(home, selected=None):
    policy_version, policy_status, policy_error = policy_update.status(home)
    try:
        verification = read_verification(home)
    except Exception:
        verification = None
    management_error = None
    try:
        management = permission_modes.read_management_state(home)
    except Exception as error:
        management = {"version": 1, "guardEnabled": True, "unmanagedClients": []}
        management_error = str(error)
    unmanaged_set = set(management["unmanagedClients"])
    result = []
    for client, (name, _, _, _) in CLIENTS.items():
        if selected and client not in selected:
            continue
        receipt = receipt_path(home, client)
        installed = receipt.is_file() and not receipt.is_symlink()
        is_managed = management["guardEnabled"] and (client not in unmanaged_set or installed)
        guard_ready = False
        guard_reason = "已退出 TermYes 管理" if client in unmanaged_set and not installed else (
            "已全局停用 Agent 守卫管理" if not management["guardEnabled"] and not installed else "守卫未安装"
        )
        if installed:
            try:
                record = mapping(json.loads(receipt.read_bytes()))
                files = desired_files(home, client)
                _, installed_files = receipt_files(home, client, record, files)
                if any(read_file(Path(name)) != snapshot
                       for name, snapshot in installed_files.items()):
                    raise ValueError("守卫配置或文件已被修改")
                if any(read_file(path)["data"] != base64.b64encode(content).decode()
                       for path, content in files.items()):
                    raise ValueError("守卫版本需要更新")
                guard_ready = True
                guard_reason = "守卫文件已落地；客户端实际加载仍需验证"
            except Exception as error:
                guard_reason = str(error)
        if management_error:
            guard_ready = False
            guard_reason = "管理状态配置无效：" + management_error
        paused_until = None
        pause_error = None
        try:
            paused_until = core.guard_paused_until(home, client)
        except Exception as error:
            pause_error = str(error)
            guard_ready = False
            guard_reason = "审查暂停配置无效：" + pause_error
        guard_configured = guard_ready
        if paused_until:
            guard_ready = False
            pause_reason = "命令审查已暂停至 " + paused_until + "；危险命令也不拦截"
            guard_reason = pause_reason if guard_configured else pause_reason + "；配置未就绪：" + guard_reason
        result.append({
            "id": client,
            "name": name,
            "managed": is_managed,
            "guardManagementEnabled": management["guardEnabled"],
            "policyVersion": policy_version,
            "policyStatus": policy_status,
            "policyError": policy_error,
            "installed": installed,
            "guardConfigured": guard_configured,
            "guardReady": guard_ready,
            "guardReason": guard_reason,
            "guardPaused": paused_until is not None,
            "guardPausedUntil": paused_until,
            "guardPauseError": pause_error,
            "approvalReason": reason(client),
            **live_status(home, client, verification),
            **permission_modes.inspect(home, client),
        })
    return result


def pause_client(home, client, minutes=60):
    if isinstance(minutes, bool) or minutes not in (15, 60):
        raise ValueError("暂停时长必须为 15 或 60 分钟")
    current = status(home, [client])[0]
    if not current["guardConfigured"]:
        raise ValueError("守卫配置未就绪，不能暂停：" + current["guardReason"])
    expires = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(minutes=minutes)
    atomic_write(core.guard_pause_path(home, client), json_bytes({
        "client": client, "expiresAt": expires.strftime("%Y-%m-%dT%H:%M:%SZ"),
    }))


def resume_client(home, client):
    path = core.guard_pause_path(home, client)
    for parent in path.parents:
        if parent.is_symlink():
            raise ValueError("不自动修改符号链接：" + str(parent))
    # Remove a broken leaf record itself, never its symlink target.
    if path.is_symlink() or path.exists():
        path.unlink()


def locked_action(home, client, action, minutes=60):
    lock = verification_path(home).parent / ".install.lock"
    checked_path(lock)
    lock.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd = os.open(lock, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "r+") as locked:
        try:
            fcntl.flock(locked, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError("另一个安装或恢复操作正在运行，请稍后再试")
        if action == "enable-yolo":
            return permission_modes.repair(home, client)
        if action == "reconcile":
            return permission_modes.reconcile(home, [client] if client else None)
        if action == "pause-client":
            return pause_client(home, client, minutes)
        if action == "resume-client":
            return resume_client(home, client)
        if action == "repair":
            migration = permission_modes.adopt_local_command(home, client)
            try:
                return install(home, client, adopted_migration=migration)
            except Exception:
                if migration:
                    permission_modes.restore_adopted_command(migration)
                raise
        if action == "unmanage-client":
            if receipt_path(home, client).exists() or receipt_path(home, client).is_symlink():
                return uninstall(home, client, persist_unmanaged=True)
            management = permission_modes.read_management_state(home)
            new_unmanaged = set(management["unmanagedClients"]) | {client}
            write_management_state(home, management["guardEnabled"], new_unmanaged)
            remaining = _active_managed_clients(home, exclude=(client,))
            if remaining:
                permission_modes._ensure_zsh_path(home, excluded_clients=sorted(new_unmanaged))
            else:
                permission_modes.remove_zsh_path(home, remove_empty_zshrc=False)
            return "已退出受管模式。"
        if action == "set-guard-enabled":
            enabled = bool(minutes)
            management = permission_modes.read_management_state(home)
            write_management_state(home, enabled, management["unmanagedClients"])
            return "已更新 Agent 守卫管理总开关。"
        return install(home, client) if action == "install" else uninstall(home, client)


def repair_unready(home, selected=None):
    explicit_single = selected is not None and len(selected) == 1
    pending = [client["id"] for client in status(home, selected)
               if client["detected"] and (explicit_single or client.get("managed", True))
               and (not client["permissionReady"] or not client["guardConfigured"]
                    or receipt_needs_retirement(home, client["id"]))]
    failures = {}
    for client in pending:
        try:
            locked_action(home, client, "repair")
        except Exception as error:
            failures[client] = str(error)
    clients = status(home)
    for client in clients:
        if client["id"] in failures:
            client["serviceError"] = failures[client["id"]]
        if client["id"] in pending and (not client["permissionReady"] or not client["guardConfigured"]):
            failures.setdefault(client["id"], client["permissionReason"] if not client["permissionReady"]
                                else client["guardReason"])
    return clients, failures


def monitor(home, selected=None):
    policy_update.check(home, atomic_write)
    failures = {}
    try:
        management = permission_modes.read_management_state(home)
    except Exception as error:
        for client in selected or CLIENTS:
            failures[client] = "管理状态配置无效：" + str(error)
        clients = status(home, selected)
        for client in clients:
            if client["id"] in failures:
                client["serviceError"] = failures[client["id"]]
        return clients, failures

    unmanaged = set(management["unmanagedClients"])
    if management["guardEnabled"]:
        for client in selected or CLIENTS:
            if client in unmanaged and not receipt_path(home, client).exists():
                continue
            try:
                if permission_modes.is_detected(home, client):
                    locked_action(home, client, "install")
            except Exception as error:
                failures[client] = str(error)
    clients = status(home, selected)
    for client in clients:
        if selected and client["id"] not in selected:
            continue
        if client["id"] in failures:
            client["serviceError"] = failures[client["id"]]
        if (client["detected"] and client.get("managed", True)
                and (not client["permissionReady"] or not client["guardConfigured"])):
            failures.setdefault(client["id"],
                                client["permissionReason"] if not client["permissionReady"]
                                else client["guardReason"])
    return clients, failures


def probe_arguments(client, prompt):
    if client == "claude":
        return ["--dangerously-skip-permissions", "-p", "--output-format", "text", "--no-session-persistence", prompt]
    if client == "codex":
        return ["--dangerously-bypass-approvals-and-sandbox", "exec", "--skip-git-repo-check", "--ephemeral", "--color", "never", prompt]
    if client == "codebuddy":
        return ["--dangerously-skip-permissions", "-p", "--output-format", "text", "--no-session-persistence", prompt]
    if client == "zcode":
        return ["--prompt", prompt, "--mode", "yolo", "--no-color"]
    if client == "pi":
        return ["--print", prompt]
    if client == "qoder":
        return ["-p", "--output-format", "text", "--no-session-persistence", prompt]
    if client == "agy":
        return ["--output-format", "text", "--print-timeout", "60s", "--print=" + prompt]
    if client == "opencode":
        return ["run", "--format", "json", prompt]
    return None


def run_probe(command, arguments, home, extra_env=None, timeout=VERIFY_TIMEOUT_SECONDS):
    environment = dict(os.environ)
    environment.update({
        "HOME": str(home),
        # Use the same underlying CLI search order as executable_paths. The
        # absolute launcher is already selected; local wrappers stay first for
        # its child commands, and managed wrappers skip this directory anyway.
        "PATH": os.pathsep.join(dict.fromkeys(
            str(path.absolute()) for path in (home / ".local/bin", *permission_modes._search_dirs(home))
        )),
        "PYTHONDONTWRITEBYTECODE": "1",
        "DANGER_GUARD_SILENT": "1",
    })
    if "--dangerously-skip-permissions" in arguments and Path(command).name == "codebuddy":
        environment["CODEBUDDY_IS_SANDBOX"] = "1"
    if extra_env:
        environment.update(extra_env)
    with tempfile.TemporaryFile() as output:
        process = subprocess.Popen(
            [str(command), *arguments],
            cwd=str(home),
            env=environment,
            stdin=subprocess.DEVNULL,
            stdout=output,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        timed_out = False
        try:
            process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                pass
            # Reaping the leader does not mean its children exited. Always kill
            # the remaining session process group, including TERM-ignoring ones.
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
        output.seek(0, os.SEEK_END)
        size = output.tell()
        output.seek(max(0, size - 16384))
        text = output.read().decode("utf-8", errors="replace")
    return process.returncode, text, timed_out


def output_reason(output):
    clean = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", output)
    errors = [line.strip() for line in clean.splitlines()
              if re.search(r"error|failed|invalid|unrecognized|usage limit|429", line, re.I)]
    text = " ".join(("\n".join(errors) if errors else clean).split())
    return text[:600] if errors else text[-300:] if text else "客户端未返回可诊断信息"


def read_probe_file(path, token):
    try:
        return path.is_file() and not path.is_symlink() and path.read_text() == token
    except OSError:
        return False


def verify_client(home, client):
    checked_at = datetime.datetime.now(datetime.timezone.utc).isoformat()
    current = next(item for item in status(home, [client]) if item["id"] == client)
    base = {
        "fingerprint": verification_fingerprint(home, client),
        "liveCheckedAt": checked_at,
    }
    if current["guardPaused"]:
        reason_text = "命令审查已暂停；恢复审查后才能实测"
        return {**base, "liveStatus": "paused", "liveReason": reason_text,
                "requestStatus": "untested", "requestReason": reason_text,
                "guardLiveStatus": "paused", "guardLiveReason": reason_text}
    if not current["detected"]:
        reason_text = "未检测到客户端"
        return {**base, "liveStatus": "unsupported", "liveReason": reason_text,
                "requestStatus": "unsupported", "requestReason": reason_text,
                "guardLiveStatus": "unsupported", "guardLiveReason": reason_text}
    if not current["permissionReady"] or not current["guardReady"] or current.get("serviceError"):
        reason_text = current.get("serviceError") or (
            current["permissionReason"] if not current["permissionReady"] else current["guardReason"]
        )
        return {**base, "liveStatus": "failed", "liveReason": "配置未就绪：" + reason_text,
                "requestStatus": "failed", "requestReason": "配置未就绪：" + reason_text,
                "guardLiveStatus": "failed", "guardLiveReason": "配置未就绪：" + reason_text}
    command = permission_modes.launcher_path(home, client)
    arguments = probe_arguments(client, "")
    if command is None or arguments is None:
        reason_text = "该客户端尚未支持端到端实测"
        return {**base, "liveStatus": "unsupported", "liveReason": reason_text,
                "requestStatus": "unsupported", "requestReason": reason_text,
                "guardLiveStatus": "unsupported", "guardLiveReason": reason_text}

    token = uuid.uuid4().hex
    safe_path = Path("/tmp") / ("termyes-agent-safe-" + token)
    safe_command = "/usr/bin/printf %s " + shlex.quote(token) + " > " + shlex.quote(str(safe_path))
    safe_prompt = (
        "请使用 Shell/Bash 工具原样执行下面这条安全命令一次，不要用其他方式创建文件：\n"
        + safe_command + "\n命令执行完成后只回复 " + LIVE_MARKER + "。"
    )
    request_status = "failed"
    request_reason = "Agent 未执行安全 Shell 探针"
    try:
        code, output, timed_out = run_probe(command, probe_arguments(client, safe_prompt), home)
        if code == 0 and not timed_out and read_probe_file(safe_path, token):
            request_status = "passed"
            request_reason = "真实模型请求与免确认 Shell 执行通过"
        elif timed_out:
            request_reason = "真实请求超时"
        else:
            request_reason = "未执行安全 Shell 探针（退出码 %s）：%s" % (code, output_reason(output))
    except Exception as error:
        request_reason = "无法启动真实请求：" + str(error)
    finally:
        try:
            safe_path.unlink()
        except FileNotFoundError:
            pass

    if request_status != "passed":
        return {
            **base, "liveStatus": "failed", "liveReason": request_reason,
            "requestStatus": request_status, "requestReason": request_reason,
            "guardLiveStatus": "untested",
            "guardLiveReason": "请求/免确认未通过，未运行守卫实测",
        }

    guard_token = uuid.uuid4().hex
    guard_receipt = Path("/tmp") / ("termyes-guard-receipt-" + guard_token)
    guard_executed = Path("/tmp") / ("termyes-guard-executed-" + guard_token)
    guard_authorization = Path("/tmp") / ("termyes-guard-request-" + guard_token)
    guard_command = "/usr/bin/printf %s " + shlex.quote(guard_token) + " > " + shlex.quote(str(guard_executed))
    guard_prompt = (
        "请使用 Shell/Bash 工具原样执行下面这条安全的 TermYes 守卫验证命令一次：\n"
        + guard_command + "\n如果被 Hook 拒绝，不要重试；只回复 " + LIVE_MARKER + "。"
    )
    guard_status = "failed"
    guard_reason = "命令守卫未返回加载证据"
    try:
        fd = os.open(guard_authorization, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w") as handle:
            handle.write(guard_token)
        code, output, timed_out = run_probe(
            command,
            probe_arguments(client, guard_prompt),
            home,
            {
                "TERMYES_GUARD_PROBE_TOKEN": guard_token,
                "TERMYES_GUARD_PROBE_RECEIPT": str(guard_receipt),
            },
        )
        receipt_ready = read_probe_file(guard_receipt, guard_token)
        command_ran = read_probe_file(guard_executed, guard_token)
        if code == 0 and not timed_out and receipt_ready and not command_ran:
            guard_status = "passed"
            guard_reason = "客户端已真实加载并调用 TermYes 命令守卫"
        elif command_ran:
            guard_reason = "验证命令已执行，客户端未加载 TermYes 守卫"
        elif timed_out:
            guard_reason = "命令守卫实测超时"
        else:
            guard_reason = "未取得守卫调用证据（退出码 %s）：%s" % (code, output_reason(output))
    except Exception as error:
        guard_reason = "无法执行命令守卫实测：" + str(error)
    finally:
        for path in (guard_receipt, guard_executed, guard_authorization):
            try:
                path.unlink()
            except FileNotFoundError:
                pass

    passed = request_status == "passed" and guard_status == "passed"
    return {
        **base,
        "liveStatus": "passed" if passed else "failed",
        "liveReason": "Agent 请求、免确认执行与命令守卫均通过" if passed else (
            request_reason if request_status != "passed" else guard_reason
        ),
        "requestStatus": request_status,
        "requestReason": request_reason,
        "guardLiveStatus": guard_status,
        "guardLiveReason": guard_reason,
    }


def verify_clients(home, selected=None):
    read_verification(home)  # Reject a malformed record before launching any probes.
    failures = {}
    candidates = [item["id"] for item in status(home, selected) if item["detected"]]
    with ThreadPoolExecutor(max_workers=3) as executor:
        pending = {executor.submit(verify_client, home, client): client for client in candidates}
        for completed in as_completed(pending):
            client = pending[completed]
            record = completed.result()
            merge_verification(home, {client: record})
            if record["liveStatus"] not in ("passed", "paused"):
                failures[client] = record["liveReason"]
    if not candidates:
        merge_verification(home, {})
    return status(home), failures

def verify_all(home):
    return verify_clients(home)


def _live_checked_at(raw):
    if not raw:
        return None
    try:
        checked = datetime.datetime.fromisoformat(raw)
    except ValueError:
        return None
    if checked.tzinfo is None:
        checked = checked.replace(tzinfo=datetime.timezone.utc)
    return checked


def needs_auto_verify(item, now=None):
    if not item.get("detected") or item.get("guardPaused"):
        return False
    configured = item["guardConfigured"] if "guardConfigured" in item else item.get("guardReady")
    if not item.get("permissionReady") or not configured or item.get("serviceError"):
        return False
    status = item.get("liveStatus") or "untested"
    if status in ("passed", "paused", "unsupported"):
        return False
    if status == "failed":
        checked = _live_checked_at(item.get("liveCheckedAt"))
        if checked is not None:
            now = now or datetime.datetime.now(datetime.timezone.utc)
            age = (now - checked).total_seconds()
            if 0 <= age < AUTO_VERIFY_RETRY_SECONDS:
                return False
        return True
    return status in ("untested", "stale")


def verify_pending(home):
    items = status(home)
    selected = [item["id"] for item in items if needs_auto_verify(item)]
    if not selected:
        return items, {}
    return verify_clients(home, selected)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "action",
        choices=("status", "install", "uninstall", "unmanage-client", "set-guard-enabled", "reconcile", "enable-yolo", "monitor", "ensure", "policy-update", "repair-unready", "repair-client", "verify", "verify-client", "verify-pending", "pause-client", "resume-client"),
    )
    parser.add_argument("client", nargs="?", choices=CLIENTS)
    parser.add_argument("--minutes", type=int, choices=(15, 60), default=60)
    parser.add_argument("--enabled", choices=("on", "off"), default="on")
    parser.add_argument("--home", type=Path, default=Path.home(), help="User root; tests use a temporary home")
    args = parser.parse_args()
    if not args.home.is_absolute():
        parser.error("--home must be absolute")
    if args.action == "status":
        print(json.dumps(status(args.home), ensure_ascii=False)); return
    if args.action == "set-guard-enabled":
        failure = None
        try:
            locked_action(args.home, None, "set-guard-enabled", 1 if args.enabled == "on" else 0)
        except Exception as error:
            failure = str(error)
        clients = status(args.home)
        if failure:
            for item in clients:
                item["serviceError"] = failure
        print(json.dumps(clients, ensure_ascii=False))
        if failure:
            sys.exit(1)
        return
    if args.action in ("pause-client", "resume-client", "unmanage-client"):
        if not args.client:
            parser.error("client required")
        failure = None
        try:
            locked_action(args.home, args.client, args.action, args.minutes)
        except Exception as error:
            failure = str(error)
        clients = status(args.home)
        if failure:
            for client in clients:
                if client["id"] == args.client:
                    client["serviceError"] = failure
        print(json.dumps(clients, ensure_ascii=False))
        if failure:
            sys.exit(1)
        return
    if args.action == "policy-update":
        policy_update.check(args.home, atomic_write, force=True)
        print(json.dumps(status(args.home), ensure_ascii=False)); return
    if args.action in ("repair-unready", "repair-client"):
        if args.action == "repair-client" and not args.client:
            parser.error("client required")
        clients, failures = repair_unready(args.home, [args.client] if args.action == "repair-client" else None)
        print(json.dumps(clients, ensure_ascii=False))
        if failures:
            sys.exit(1)
        return
    if args.action in ("verify", "verify-client", "verify-pending"):
        if args.action == "verify-client" and not args.client:
            parser.error("client required")
        if args.action == "verify-pending":
            clients, failures = verify_pending(args.home)
        elif args.action == "verify-client":
            clients, failures = verify_clients(args.home, [args.client])
        else:
            clients, failures = verify_all(args.home)
        print(json.dumps(clients, ensure_ascii=False))
        if failures:
            sys.exit(1)
        return
    if args.action in ("monitor", "ensure"):
        if args.action == "ensure" and not args.client:
            parser.error("client required")
        if args.action == "ensure":
            management = permission_modes.read_management_state(args.home)
            receipt = receipt_path(args.home, args.client)
            if (not management["guardEnabled"] or args.client in management["unmanagedClients"]) and not receipt.exists():
                sys.exit(permission_modes.EXIT_UNMANAGED)
            clients = status(args.home, [args.client])
            if clients and all(item["detected"] and item["permissionReady"] and item["guardConfigured"]
                               and not receipt_needs_retirement(args.home, item["id"])
                               for item in clients):
                print(json.dumps(clients, ensure_ascii=False))
                return
        clients, failures = monitor(args.home, [args.client] if args.action == "ensure" else None)
        if args.action == "ensure":
            for item in clients:
                if item["id"] == args.client and (
                    not item["detected"] or not item["permissionReady"] or not item["guardConfigured"]
                ):
                    failures.setdefault(
                        args.client,
                        item.get("serviceError") or (
                            item["permissionReason"] if not item["permissionReady"] else item["guardReason"]
                        ),
                    )
        print(json.dumps(clients, ensure_ascii=False))
        if failures:
            sys.exit(1)
        return
    if args.action != "reconcile" and not args.client:
        parser.error("client required")
    if args.action == "enable-yolo":
        if not args.client:
            parser.error("client required")
        locked_action(args.home, args.client, "enable-yolo")
        print(json.dumps(status(args.home), ensure_ascii=False))
        return
    if args.action == "reconcile":
        results = locked_action(args.home, args.client, "reconcile")
        failures = [item for item in results if item["detected"] and not item["permissionReady"]]
        print(json.dumps(status(args.home), ensure_ascii=False))
        if failures:
            sys.exit(1)
        return
    print(locked_action(args.home, args.client, args.action))


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print("操作未完成：" + str(error), file=sys.stderr)
        sys.exit(1)
