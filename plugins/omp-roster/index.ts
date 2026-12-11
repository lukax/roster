import { execFile } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
import { streamSimple } from "@oh-my-pi/pi-ai";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

const exec = promisify(execFile);
const controller = join(homedir(), "Applications/Roster.app/Contents/Resources/scripts/models.sh");
const preferences = join(homedir(), "Library/Preferences/local.roster.model-controls");
const bundled = ["qwen", "deepseek", "deepseek41-coder"];
const provider = "roster";
// `roster start omp` selects a stable API id before omp loads this provider.
// Bind just that selection to its wire id; leave normal /model labels alone.
const launchModel = process.env.ROSTER_LAUNCH_MODEL;
const launchPort = process.env.ROSTER_LAUNCH_PORT;

async function preference(key: string) {
	try {
		return (await exec("/usr/bin/defaults", ["read", preferences, key], { timeout: 2000 })).stdout.trim();
	} catch (error) {
		if (error instanceof Error && "code" in error && error.code === 1) return undefined; // Unset key or domain.
		throw error;
	}
}

async function routerURL() {
	const [enabled, savedPort] = await Promise.all([preference("unifiedRouterEnabled"), preference("unifiedRouterPort")]);
	if (/^(0|no|false)$/i.test(enabled ?? "")) return;
	const port = Number(launchPort ?? savedPort);
	if (launchPort !== undefined && (!Number.isInteger(port) || port < 1024 || port > 65535)) return;
	return `http://127.0.0.1:${Number.isInteger(port) && port >= 1024 && port <= 65535 ? port : 11435}`;
}

async function inspect(...args: string[]) {
	return (await exec(controller, args, { timeout: 5000, maxBuffer: 256 * 1024 })).stdout.trim();
}

async function endpoint(id: string) {
	const match = /^(\d+) (ready|sleeping)$/.exec(await inspect("endpoint", id));
	const port = Number(match?.[1]);
	return port >= 1024 && port <= 65535 ? { url: `http://127.0.0.1:${port}`, status: match![2] === "sleeping" ? "sleep" : "ready" } : undefined;
}

async function modelRows(url: string): Promise<unknown[] | undefined> {
	const response = await fetch(`${url}/v1/models`, { redirect: "error", signal: AbortSignal.timeout(2000) });
	if (!response.ok) throw new Error(`Model metadata: HTTP ${response.status}`);
	const body: unknown = await response.json();
	return body && typeof body === "object" && "data" in body && Array.isArray(body.data) ? body.data : undefined;
}

type ModelRow = { id: string; meta: { n_ctx: number } };

function validModel(row: unknown): row is ModelRow {
	if (!row || typeof row !== "object" || !("id" in row) || typeof row.id !== "string" || !row.id.trim()) return false;
	const meta = "meta" in row && row.meta;
	return !!meta && typeof meta === "object" && "n_ctx" in meta && typeof meta.n_ctx === "number"
		&& Number.isSafeInteger(meta.n_ctx) && meta.n_ctx >= 2;
}

function isRouterModel(row: unknown): row is ModelRow & { roster_name: string; roster_status?: unknown } {
	return validModel(row) && "roster_name" in row && typeof row.roster_name === "string" && !!row.roster_name.trim();
}

// A worker or another OpenAI-compatible server may occupy the configured port.
// Only accept Roster's installed-model schema; never infer a route from a wire ID.
async function routerRows(url: string) {
	const rows = await modelRows(url).catch(() => undefined);
	return rows?.every(isRouterModel) ? rows : undefined;
}

async function describe(id: string) {
	const target = await endpoint(id);
	if (!target) return;
	const { url, status } = target;
	const rows = await modelRows(url);
	const row = rows?.[0];
	if (rows?.length !== 1 || !validModel(row)) return;
	return { id, name: row.id, status, wire: row.id, url, context: row.meta.n_ctx, unified: false };
}

async function discover() {
	const url = await routerURL();
	if (url) {
		const rows = await routerRows(url);
		if (rows) return {
			ids: new Set(rows.map(row => row.id)),
			models: rows.map(row => ({ id: row.id, name: row.roster_name,
				status: typeof row.roster_status === "string" && ["ready", "sleep", "loading", "stopped"].includes(row.roster_status) ? row.roster_status : "",
				wire: row.id, url, context: row.meta.n_ctx, unified: true })),
		};
	}
	// A session launched against the unified API must not silently rediscover
	// a direct worker when the chosen router disappears.
	if (launchPort !== undefined) return { ids: new Set<string>(), models: [] };
	const ids = new Set([...bundled, ...(await inspect("registered")).split(/\s+/).filter(id => /^hub-[a-zA-Z0-9_-]+$/.test(id))]);
	const observations = await Promise.allSettled(Array.from(ids, describe));
	return { ids, models: observations.flatMap(obs => obs.status === "fulfilled" && obs.value ? [obs.value] : []) };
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
		const { ids, models } = await discover();
		const routes = new Map(models.map(r => [r.unified && r.id === launchModel ? r.id : pickerID(r.id, r.name, ids), r] as const));
		if (registered) { pi.unregisterProvider(provider); registered = false; }
		if (!routes.size) return [];
		const displayName = (r: typeof models[number]) => r.status ? `${r.name} (${r.status})` : r.name;
		pi.registerProvider(provider, {
			baseUrl: routes.values().next().value!.url + "/v1", apiKey: "roster-local", api: "roster-chat",
			models: Array.from(routes, ([selector, r]) => {
				const safeContext = r.context >= 16384 ? Math.floor(r.context * 0.9) : r.context;
				return {
					id: selector, name: displayName(r), input: ["text"], reasoning: true,
					contextWindow: safeContext, maxTokens: Math.min(32768, Math.floor(safeContext / 2)),
					cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
				};
			}),
			streamSimple(model, context, options) {
				const route = routes.get(model.id);
				if (!route) throw new Error("Model no longer registered. Run /roster in omp.");
				// Thinking follows omp's level through the template switch, and each turn's reasoning
				// returns with its history: a model that cannot read why it made a call makes it again.
				return streamSimple({ ...model, api: "openai-completions", id: route.wire, baseUrl: `${route.url}/v1`,
					compat: { supportsDeveloperRole: false, supportsStore: false, maxTokensField: "max_tokens",
						supportsReasoningParams: true, thinkingFormat: "qwen", reasoningDisableMode: "qwen-enable-thinking-false",
						replayReasoningContent: true, qwenPreserveThinking: true } }, context, {
					...options, apiKey: "roster-local",
					// A replaced listener must never redirect a prompt away from this loopback route.
					fetch: (input, init) => fetch(input, { ...init, redirect: "manual" }),
					async onPayload(payload, target) {
						const final = (await options?.onPayload?.(payload, target)) ?? payload;
						if (route.unified) {
							if (await routerURL() !== route.url || !(await routerRows(route.url))?.some(r => r.id === route.id)) {
								throw new Error("Roster router or model changed. Run /roster to refresh.");
							}
						} else if ((await endpoint(route.id))?.url !== route.url) {
							throw new Error("Roster model stopped or moved. Start it in Roster, then run /roster.");
						}
						if (final && typeof final === "object" && !Array.isArray(final)) {
							// A template thinks when nothing says otherwise. State omp's choice in both
							// places the workers read it, so thinking is on only when omp asked for it.
							const body = final as Record<string, unknown>;
							const kwargs = body.chat_template_kwargs && typeof body.chat_template_kwargs === "object"
								? (body.chat_template_kwargs as Record<string, unknown>) : undefined;
							const thinking = (body.enable_thinking ?? kwargs?.enable_thinking) === true;
							return { ...body, enable_thinking: thinking, chat_template_kwargs: { ...(kwargs ?? {}), enable_thinking: thinking } };
						}
						return final;
					},
				});
			},
		});
		registered = true;
		return Array.from(routes, ([id, route]) => ({ id, name: displayName(route) }));
	}
	pi.registerCommand("roster", {
		description: "Refresh Roster status and choose a local model",
		async handler(_args, ctx) {
			try {
				const rows = await refresh();
				if (!rows.length) {
					ctx.ui.notify("No models available. Install a model in Roster, or start one if the router is off, then run /roster.", "info");
					return;
				}
				if (ctx.mode !== "tui") {
					ctx.ui.notify(`${rows.length} Roster model(s) available in /model:\n${rows.map(r => r.name).join("\n")}`, "info");
					return;
				}
				const choices = rows.map(r => `${r.name}  ·  ${r.id}`);
				const choice = await ctx.ui.select("Choose a Roster model", choices);
				if (choice === undefined) return;
				const row = rows[choices.indexOf(choice)];
				const model = row && ctx.modelRegistry.find(provider, row.id);
				if (!model || !(await pi.setModel(model))) ctx.ui.notify("Could not select this model. Run /roster to refresh.", "error");
				else ctx.ui.notify(`Selected ${row.name}`, "info");
			} catch (error) { ctx.ui.notify(`Cannot inspect Roster: ${error}`, "error"); }
		},
	});
	if (process.platform === "darwin") await refresh();
}
