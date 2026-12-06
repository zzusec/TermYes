#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""TermYes shell hook adapter. Normal calls retain native permissions.
Warnings/errors deny; no ask/force_ask and no silent error fallback.
Host hook loading, trust and timeout behavior still require client validation.
"""

import json
import os
import sys


def _with_guidance(reason):
    text = (reason or "").strip()
    if "不要重复尝试" in text or "不要重试" in text or "别重试" in text:
        return text
    return text.rstrip("。；; ") + "；请改用安全方案；不要重复尝试或绕过守卫。"


def emit(decision, reason):
    text = _with_guidance(reason) if decision == "deny" else reason
    print(json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": decision,
            "permissionDecisionReason": "[命令守卫] " + text,
        }
    }, ensure_ascii=False))


def main():
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import core
    data = json.loads(sys.stdin.read())
    if not isinstance(data, dict) or not isinstance(data.get("tool_name"), str):
        raise ValueError("缺失工具名")
    if data.get("tool_name") not in core.TOOL_NAMES:
        return
    cmd = core.get_command(data)

    level, reason = core.classify(cmd, data.get("cwd") or os.getcwd())
    if level == "block":
        core.play_sound()
        core.notify_user(cmd, reason, structured=True)
        emit("deny", reason)

if __name__ == "__main__":
    try:
        main()
    except Exception:
        emit("deny", "守卫无法判定命令，已拒绝；请修复守卫，不要重试或绕过。")
