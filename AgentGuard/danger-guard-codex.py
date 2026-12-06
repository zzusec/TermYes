#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""TermYes Codex shell hook adapter using the shared danger rules.
Host hook loading, trust and timeout behavior still require client validation.
"""

import json
import os
import sys

EVENT = sys.argv[1] if len(sys.argv) > 1 else "PreToolUse"


def _with_guidance(reason):
    text = (reason or "").strip()
    if "不要重复尝试" in text or "不要重试" in text or "别重试" in text:
        return text
    return text.rstrip("。；; ") + "；请改用安全方案；不要重复尝试或绕过守卫。"


def out_pretooluse(decision, reason):
    text = _with_guidance(reason) if decision == "deny" else reason
    print(json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": decision,
            "permissionDecisionReason": "[命令守卫] " + text,
        }
    }, ensure_ascii=False))


def out_permission(behavior, message=None):
    decision = {"behavior": behavior}
    if message:
        text = _with_guidance(message) if behavior == "deny" else message
        decision["message"] = "[命令守卫] " + text
    print(json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "PermissionRequest",
            "decision": decision,
        }
    }, ensure_ascii=False))


def main():
    global EVENT
    data = json.loads(sys.stdin.read())
    if len(sys.argv) == 1 and isinstance(data, dict):
        EVENT = data.get("hook_event_name") or "PreToolUse"
    if EVENT not in ("PreToolUse", "PermissionRequest"):
        raise ValueError("未知 hook 事件")
    if not isinstance(data, dict) or not isinstance(data.get("tool_name"), str):
        raise ValueError("缺失工具名")
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import core
    if data.get("tool_name") not in core.TOOL_NAMES:
        return
    cmd = core.get_command(data)

    # 会话毒化 token 守卫：先把会打死上游请求的特殊 token 中和掉，再做危险判定。
    # 必须在 classify 之前 —— 否则 guard 改写后的命令才是真正要执行的命令。
    updated_input = None
    if EVENT == "PreToolUse" and not os.environ.get(core.TOXIC_GUARD_DISABLE):
        neutralized, hits = core.neutralize_toxic_tokens(cmd)
        if hits:
            core.log_toxic_hit(hits, data.get("tool_name"),
                               data.get("cwd") or os.getcwd())
            # Preserve argv arrays and the tool's other parameters. Rewriting a
            # token must neither bypass classification nor change invocation shape.
            updated_input = dict(data["tool_input"])
            original = updated_input["command"]
            updated_input["command"] = (
                [core.neutralize_toxic_tokens(argument)[0] for argument in original]
                if isinstance(original, list) else neutralized
            )
            cmd = core.command_text(updated_input["command"])

    level, reason = core.classify(cmd, data.get("cwd") or os.getcwd())

    if EVENT == "PermissionRequest":
        if level == "block":
            core.play_sound()
            core.notify_user(cmd, reason, structured=True)
            out_permission("deny", reason)
        else:
            out_permission("allow", "未命中危险清单")
        return

    if level == "block":
        core.play_sound()
        core.notify_user(cmd, reason, structured=True)
        out_pretooluse("deny", reason)
    elif updated_input is not None:
        print(json.dumps({
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "allow",
                "permissionDecisionReason":
                    "[token 守卫] 已中和 %d 个会毒化会话的特殊 token；未命中危险清单" % hits,
                "updatedInput": updated_input,
            }
        }, ensure_ascii=False))

if __name__ == "__main__":
    try:
        main()
    except Exception:
        if EVENT == "PermissionRequest":
            out_permission("deny", "守卫无法判定命令，已拒绝；请修复守卫，不要重试或绕过。")
        else:
            out_pretooluse("deny", "守卫无法判定命令，已拒绝；请修复守卫，不要重试或绕过。")
