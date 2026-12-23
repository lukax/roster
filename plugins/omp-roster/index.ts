import { execFile } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
import { createAssistantMessageEventStream, Effort, streamSimple, type AssistantMessageEventStream,
	type Context, type SimpleStreamOptions } from "@oh-my-pi/pi-ai";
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

async function metadata(url: string): Promise<unknown> {
	const response = await fetch(url, { redirect: "error", signal: AbortSignal.timeout(2000) });
	if (!response.ok) throw new Error(`Model metadata: HTTP ${response.status}`);
	return response.json();
}

async function modelRows(url: string): Promise<unknown[] | undefined> {
	const body = await metadata(`${url}/v1/models`);
	return body && typeof body === "object" && "data" in body && Array.isArray(body.data) ? body.data : undefined;
}

type ModelRow = { id: string; meta: { n_ctx: number } };
type RouterModel = ModelRow & {
	roster_name: string;
	roster_status?: unknown;
	roster_capabilities?: { vision?: unknown; thinking?: unknown };
};

function routerFeatures(row: RouterModel) {
	const { vision, thinking } = row.roster_capabilities ?? {};
	return { vision: vision === true, thinking: thinking === true };
}

// Older workers expose the template but not an explicit thinking switch.
// Only a variable in a Jinja expression or statement counts, not prose or comments.
function templateSwitch(template: unknown) {
	if (typeof template !== "string") return false;
	for (const [tag] of template.matchAll(/\{#[\s\S]*?#\}|\{%[\s\S]*?%\}|\{\{[\s\S]*?\}\}/g)) {
		if (tag.startsWith("{#") || !tag.includes("enable_thinking")) continue;
		if (/\benable_thinking\b/.test(tag.replace(/"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'/g, ""))) return true;
	}
	return false;
}

async function workerFeatures(url: string) {
	// The worker's /v1/models capabilities can be overridden by the operator.
	const props = await metadata(`${url}/props`).catch(() => undefined) as {
		modalities?: { vision?: unknown };
		chat_template_caps?: { supports_thinking?: unknown };
		chat_template?: unknown;
	} | undefined;
	const thinking = props?.chat_template_caps?.supports_thinking;
	return {
		vision: props?.modalities?.vision === true,
		thinking: typeof thinking === "boolean" ? thinking : templateSwitch(props?.chat_template),
	};
}

function validModel(row: unknown): row is ModelRow {
	if (!row || typeof row !== "object" || !("id" in row) || typeof row.id !== "string" || !row.id.trim()) return false;
	const meta = "meta" in row && row.meta;
	return !!meta && typeof meta === "object" && "n_ctx" in meta && typeof meta.n_ctx === "number"
		&& Number.isSafeInteger(meta.n_ctx) && meta.n_ctx >= 2;
}

function isRouterModel(row: unknown): row is RouterModel {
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
	const [rows, features] = await Promise.all([modelRows(url), workerFeatures(url)]);
	const row = rows?.[0];
	if (rows?.length !== 1 || !validModel(row)) return;
	return { id, name: row.id, status, wire: row.id, url, context: row.meta.n_ctx, unified: false, ...features };
}

async function discover() {
	const url = await routerURL();
	if (url) {
		const rows = await routerRows(url);
		if (rows) return {
			ids: new Set(rows.map(row => row.id)),
			models: rows.map(row => ({ id: row.id, name: row.roster_name,
				status: typeof row.roster_status === "string" && ["ready", "sleep", "loading", "stopped"].includes(row.roster_status) ? row.roster_status : "",
				wire: row.id, url, context: row.meta.n_ctx, unified: true, ...routerFeatures(row) })),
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

// Models can cycle through the same short lines in a changing order. Neither an exact
// suffix cycle nor a repeated tool call is necessary. Check overlapping windows so
// the decision is independent of how the server splits reasoning across SSE events.
class ReasoningLoop {
	private tail = "";

	push(delta: string) {
		this.tail += delta;
		let start = 0;
		for (; start + 4096 <= this.tail.length; start += 1024) {
			const counts = new Map<string, number>();
			let repeated = 0, characters = 0;
			for (const line of this.tail.slice(start, start + 4096).split("\n")) {
				if (!line.trim()) continue;
				const count = (counts.get(line) ?? 0) + 1;
				counts.set(line, count);
				// Discount three copies of each line. Require both sustained repetition
				// and a quarter of the window, not just indentation or a repeated quote.
				if (count > 3) {
					characters += line.length;
					if (++repeated >= 32 && characters >= 1024) return true;
				}
			}
		}
		if (start) this.tail = this.tail.slice(start);
		return false;
	}
}

// A resumed session can contain loops or switch to a model without reasoning
// replay. Filter only outgoing thinking blocks, never answers, calls or results.
function replayContext(context: Context, replay: boolean) {
	let messages: Context["messages"] | undefined;
	for (const [i, message] of context.messages.entries()) {
		if (message.role !== "assistant") continue;
		let content: typeof message.content | undefined;
		for (const [j, block] of message.content.entries()) {
			if (block.type === "thinking" && (!replay || new ReasoningLoop().push(block.thinking))) {
				content ??= message.content.slice(0, j);
			} else content?.push(block);
		}
		if (content) {
			messages ??= context.messages.slice();
			messages[i] = { ...message, content };
		}
	}
	return messages ? { ...context, messages } : context;
}

// Undefined means no thinking protocol; false disables this turn, not history replay.
function guardedStream(context: Context, options: SimpleStreamOptions | undefined, thinking: boolean | undefined,
	open: (context: Context, signal: AbortSignal | undefined, recovery: boolean) => AssistantMessageEventStream) {
	const caller = options?.signal;
	if (thinking === undefined) return open(replayContext(context, false), caller, false);
	if (options?.loopGuard?.enabled === false || process.env.PI_NO_THINKING_LOOP_GUARD === "1") return open(context, caller, false);
	const clean = replayContext(context, true);
	if (!thinking) return open(clean, caller, false);

	const output = createAssistantMessageEventStream();
	async function forward() {
		for (const recovery of [false, true]) {
			const stop = new AbortController();
			const signal = caller ? AbortSignal.any([caller, stop.signal]) : stop.signal;
			const source = open(clean, signal, recovery);
			let detector: ReasoningLoop | undefined;
			let committed = false;
			for await (const event of source) {
				// omp treats the next start as a restart. Never replay an attempt
				// that has already handed the caller an answer or a tool action.
				if (event.type === "toolcall_start" || (event.type === "text_delta" && event.delta)) committed = true;
				if (event.type === "thinking_start") detector = new ReasoningLoop();
				if (!committed && !signal.aborted && event.type === "thinking_delta" && detector?.push(event.delta)) {
					stop.abort();
					break;
				}
				output.push(event);
			}
			if (!stop.signal.aborted) {
				output.end(await source.result());
				return;
			}
		}
		throw new Error("The model kept repeating its reasoning. Try again with thinking off.");
	}
	void forward().catch(error => output.fail(error));
	return output;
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
					id: selector, name: displayName(r), input: r.vision ? ["text", "image"] : ["text"], reasoning: r.thinking,
					// A template switch is binary, not evidence of multiple effort levels.
					thinking: r.thinking ? { mode: "effort", efforts: [Effort.High], requiresEffort: false } : undefined,
					contextWindow: safeContext, maxTokens: Math.min(32768, Math.floor(safeContext / 2)),
					cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
				};
			}),
			streamSimple(model, context, options) {
				const route = routes.get(model.id);
				if (!route) throw new Error("Model no longer registered. Run /roster in omp.");
				const thinking = route.thinking
					? !!options?.reasoning && !options.disableReasoning && !options.forceReasoningOff
					: undefined;
				return guardedStream(context, options, thinking, (history, signal, recovery) => streamSimple({
					...model, api: "openai-completions", id: route.wire, baseUrl: `${route.url}/v1`,
					input: route.vision ? ["text", "image"] : ["text"], reasoning: route.thinking,
					// The only verified control is enable_thinking, not OpenAI reasoning_effort.
					compat: { supportsDeveloperRole: false, supportsStore: false, maxTokensField: "max_tokens",
						supportsReasoningParams: false, replayReasoningContent: route.thinking } }, history, {
					...options, signal, apiKey: "roster-local", reasoning: route.thinking ? options?.reasoning : undefined,
					// A replaced listener must never redirect a prompt away from this loopback route.
					fetch: (input, init) => fetch(input, { ...init, redirect: "manual" }),
					async onPayload(payload, target) {
						const final = (await options?.onPayload?.(payload, target)) ?? payload;
						// A restart can change the loaded projector or template without moving the route.
						let current;
						if (route.unified) {
							const row = await routerURL() === route.url && (await routerRows(route.url))?.find(r => r.id === route.id);
							if (!row) throw new Error("Roster router or model changed. Run /roster to refresh.");
							current = routerFeatures(row);
						} else {
							if ((await endpoint(route.id))?.url !== route.url) {
								throw new Error("Roster model stopped or moved. Start it in Roster, then run /roster.");
							}
							current = route.vision || route.thinking ? await workerFeatures(route.url) : route;
						}
						if ((route.vision && !current.vision) || (route.thinking && !current.thinking)) {
							throw new Error("Roster model capabilities changed. Run /roster to refresh.");
						}
						if (thinking !== undefined && final && typeof final === "object" && !Array.isArray(final)) {
							// A template thinks when nothing says otherwise. State omp's choice in both
							// places the workers read it, so thinking is on only when omp asked for it.
							const body = final as Record<string, unknown>;
							const kwargs = body.chat_template_kwargs && typeof body.chat_template_kwargs === "object"
								? (body.chat_template_kwargs as Record<string, unknown>) : undefined;
							const request: Record<string, unknown> = { ...body, enable_thinking: thinking,
								chat_template_kwargs: { ...(kwargs ?? {}), enable_thinking: thinking } };
							if (recovery && thinking) {
								// Toggling thinking can change the very first template token,
								// invalidating the entire cached prompt. Cap just this retry instead.
								const budget = body.reasoning_budget_tokens ?? body.thinking_budget_tokens;
								delete request.thinking_budget_tokens;
								request.reasoning_budget_tokens = typeof budget === "number" && budget >= 0 ? Math.min(budget, 256) : 256;
							}
							return request;
						}
						return final;
					},
				}));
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
