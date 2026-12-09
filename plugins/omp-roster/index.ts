import { execFile } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
import { streamSimple } from "@oh-my-pi/pi-ai";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

const exec = promisify(execFile);
const controller = join(homedir(), "Applications/Roster.app/Contents/Resources/scripts/models.sh");
const bundled = ["qwen", "deepseek", "deepseek41-coder"];
const provider = "roster";

async function inspect(...args: string[]) {
	return (await exec(controller, args, { timeout: 5000, maxBuffer: 256 * 1024 })).stdout.trim();
}

async function endpoint(id: string) {
	const match = /^(\d+) (ready|sleeping)$/.exec(await inspect("endpoint", id));
	const port = Number(match?.[1]);
	return port >= 1024 && port <= 65535 ? `http://127.0.0.1:${port}` : undefined;
}

async function describe(id: string) {
	const url = await endpoint(id);
	if (!url) return;
	const response = await fetch(`${url}/v1/models`, { redirect: "error", signal: AbortSignal.timeout(2000) });
	if (!response.ok) throw new Error(`Model metadata: HTTP ${response.status}`);
	const body = await response.json();
	const row = body.data?.[0];
	const context = row?.meta?.n_ctx;
	if (body.data?.length !== 1 || typeof row?.id !== "string" || !row.id || !Number.isSafeInteger(context) || context < 2) return;
	return { id, wire: row.id as string, url, context: context as number };
}

// omp shows the provider model ID in /model. Keep installation identity in
// the selector even when two quants report the same llama.cpp model name.
function pickerID(id: string, wire: string, ids: Set<string>) {
	if (!id.startsWith("hub-")) return id;
	const label = wire.trim().replace(/[^\p{L}\p{N}._-]+/gu, "-").replace(/^-+|-+$/g, "") || "model";
	let end = Math.min(id.length, 12); // hub- plus eight registry-key characters
	for (const other of ids) {
		if (other === id) continue;
		while (end < id.length && other.startsWith(id.slice(0, end))) end++;
	}
	return `${label}-${id.slice(4, end)}`;
}

export default async function roster(pi: ExtensionAPI) {
	let registered = false;
	async function refresh() {
		const ids = new Set([...bundled, ...(await inspect("registered")).split(/\s+/).filter(id => /^hub-[a-zA-Z0-9_-]+$/.test(id))]);
		const observations = await Promise.allSettled(Array.from(ids, describe));
		const routes = new Map(observations.flatMap(obs => obs.status === "fulfilled" && obs.value
			? [[pickerID(obs.value.id, obs.value.wire, ids), obs.value] as const] : []));
		if (registered) { pi.unregisterProvider(provider); registered = false; }
		if (!routes.size) return 0;
		pi.registerProvider(provider, {
			baseUrl: routes.values().next().value!.url + "/v1", apiKey: "roster-local", api: "roster-chat",
			models: Array.from(routes, ([selector, r]) => {
				const safeContext = r.context >= 16384 ? Math.floor(r.context * 0.9) : r.context;
				return {
					id: selector, name: r.wire, input: ["text"], reasoning: false,
					contextWindow: safeContext, maxTokens: Math.min(32768, Math.floor(safeContext / 2)),
					cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
				};
			}),
			streamSimple(model, context, options) {
				const route = routes.get(model.id);
				if (!route) throw new Error("Model no longer registered. Run /roster in omp.");
				return streamSimple({ ...model, api: "openai-completions", id: route.wire, baseUrl: `${route.url}/v1`,
					compat: { supportsDeveloperRole: false, supportsStore: false, maxTokensField: "max_tokens" } }, context, {
					...options, apiKey: "roster-local",
					async onPayload(payload, target) {
						const final = (await options?.onPayload?.(payload, target)) ?? payload;
						if (await endpoint(route.id) !== route.url) throw new Error("Roster model stopped or moved. Start it in Roster, then run /roster.");
						if (!model.reasoning && final && typeof final === "object" && !Array.isArray(final)) {
							const body = final as Record<string, unknown>;
							const kwargs = body.chat_template_kwargs && typeof body.chat_template_kwargs === "object"
								? (body.chat_template_kwargs as Record<string, unknown>) : undefined;
							if (body.enable_thinking === undefined && kwargs?.enable_thinking === undefined) {
								return { ...body, enable_thinking: false, chat_template_kwargs: { ...(kwargs ?? {}), enable_thinking: false } };
							}
						}
						return final;
					},
				});
			},
		});
		registered = true;
		return routes.size;
	}
	pi.registerCommand("roster", {
		description: "Refresh local models from Roster",
		async handler(_args, ctx) {
			try {
				const count = await refresh();
				ctx.ui.notify(count ? `${count} Roster model(s) available in /model.` : "No verified models. Start a model in Roster, then run /roster.", "info");
			} catch (error) { ctx.ui.notify(`Cannot inspect Roster: ${error}`, "error"); }
		},
	});
	if (process.platform === "darwin") await refresh();
}
