/** TermYes OpenCode v2 adapter: a missing/broken bridge is a tool error, never permission. */
import { spawnSync } from "node:child_process";
import * as path from "node:path";
import { fileURLToPath } from "node:url";

export default {
	id: "termyes.guard",
	async setup(api) {
		const here = path.dirname(fileURLToPath(import.meta.url));
		const guard = path.join(here, "..", "hooks", "termosaic", "opencode", "danger-guard-pi.py");
		await api.tool.transform((registry) => {
			registry.update("shell", (tool) => {
				const execute = tool.execute;
				tool.execute = async (input, context) => {
					const command = input?.command;
					if (typeof command !== "string" || !command.trim()) throw new Error("[命令守卫] 无效的命令");
					let out;
					try {
						// The bridge inherits the host daemon's env, not a separate CLI caller's env.
						const result = spawnSync("/usr/bin/python3", [guard, JSON.stringify({
							command, cwd: path.resolve(api.location.directory, input.workdir || "."),
						})], { encoding: "utf8", timeout: 8000, maxBuffer: 1024 * 1024 });
						if (result.error || result.signal || result.status !== 0 || !result.stdout) throw new Error();
						out = JSON.parse(result.stdout);
					} catch {
						throw new Error("[命令守卫] 守卫异常或超时，已停止执行");
					}
					if (out?.level !== "safe") {
						const rawReason = String(out?.reason || "无法判定命令").trim();
						const fullReason = /不要重复尝试|不要重试|别重试/.test(rawReason)
							? rawReason
							: rawReason.replace(/[。；;\s]+$/, "") + "；请改用安全方案；不要重复尝试或绕过守卫。";
						throw new Error("[命令守卫] " + fullReason);
					}
					return execute(input, context);
				};
			});
		});
	},
};
