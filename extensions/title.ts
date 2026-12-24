/**
 * Auto session title generation (backend for pi2.nvim's `title` config).
 *
 * pi itself does not name sessions: `session_info.name` in the .jsonl is only
 * written when someone calls setSessionName(). This extension gives unnamed
 * sessions a display name by asking a model for a short title and persisting it
 * with pi.setSessionName(); pi2.nvim already routes the resulting
 * session_info_changed into :PiSessions / :PiResume, so the name shows up with
 * no extra plumbing.
 *
 * Two phases (see `doc/sessions.md#auto-session-titles`):
 *
 *  T1 `turn_end` with `turnIndex === 0` — a draft, built from the *cleaned user
 *  text only*, or from the `/goal` objective when the session has no user
 *  message. The first assistant turn is deliberately ignored: 28.5% of them
 *  carry no text at all and 99% of the rest are `I'll start by…` narration, so
 *  it dilutes attention instead of adding signal.
 *
 *  T2 `agent_settled` — one refinement for the whole session, built from a tail
 *  window (the last messages, tool payloads and thinking dropped): titling by
 *  the head locks in the opening framing, titling by the tail name what the
 *  session became. Runs only when the current name is still ours.
 *
 * Async — the extension runner awaits handlers, so awaiting a model call inside
 * turn_end would stall the agent loop between turns (and block the next
 * provider request). Both phases are fire-and-forget microtasks; progress is
 * surfaced through ctx.ui.setStatus(STATUS_KEY, "generating"), which pi2.nvim
 * renders as a spinner in the :PiSessions row.
 *
 * Provenance — a generation can outlive the name it was started for (the user
 * renames the session, or switches/fork a session, while the model is
 * thinking). Every write is therefore recorded as a `pi2_title` custom entry
 * (persisted, never part of the LLM context — same pattern as extensions/todo.ts)
 * and the current name only counts as "ours" when it equals the name in the last
 * such entry. That rule needs no in-memory state, so it stays correct across
 * resume, reload and session replacement.
 *
 * Config — options travel via the PI_NVIM_TITLE_FILE runtime file (JSON:
 * {"enabled","maxChars","maxWidth","lang","model","refine","refineAfterTurns",
 * "avoidSiblings"}) published by pi2.nvim's config.setup(). The process env is
 * frozen at spawn but the file is re-read on every trigger, so a live setup()
 * call applies immediately. Outside pi2.nvim the file is absent: the defaults
 * below apply.
 *
 * Pure logic (prompt, cleaning, truncation, sibling dedup, final gate) lives in
 * `extensions/title-core.ts` and is unit-tested by `make test-ts`; this file is
 * the event wiring, the model call and the lifecycle.
 */

import type { AssistantMessage, Context, Model, Provider, SimpleStreamOptions } from "@earendil-works/pi-ai";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { readFileSync } from "node:fs";

import {
	type PromptMode,
	type TitleConfig,
	buildBasis,
	buildPrompt,
	finalizeTitle,
	goalObjectiveBasis,
	loopFallbackTitle,
	parseLoopTitleTrigger,
	pickSiblingNames,
	stripUserPreamble,
	summarizeToolCalls,
} from "./title-core.ts";

const ENV_FILE = "PI_NVIM_TITLE_FILE";
const STATUS_KEY = "pi-title";
const STATUS_GENERATING = "generating";
/** Provenance record: `pi.appendEntry(ENTRY_TYPE, ...)`. */
const ENTRY_TYPE = "pi2_title";

/** Character budget for the cleaned user text handed to the model. */
const USER_BUDGET = 800;
/** T2 material: the last N messages, flattened. */
const TAIL_MESSAGES = 20;
/** T2 material: total character budget for the tail window. */
const TAIL_BUDGET = 2000;
/** Tool lines taken from the last assistant message. */
const TOOL_LINES = 20;

/**
 * First-attempt completion budget. A title is one short line; 1024 tokens for
 * every request (the previous behaviour) is a needless billing and latency
 * increase.
 */
const TITLE_TOKENS = 64;
/**
 * Retry budget when the first reply carries no text at all. Some reasoning
 * models keep emitting reasoning after the adapter sends thinking:disabled and
 * burn the whole small budget there, returning nothing (measured on CommandCode
 * DeepSeek V4 Flash).
 */
const RETRY_TOKENS = 1024;
/** A title is cosmetic: never let it hold a run hostage. */
const TITLE_TIMEOUT_MS = 10_000;
/** A recorded failure is a one-line breadcrumb, not a stack dump. */
const ERROR_MAX_CHARS = 300;

/** Defaults when the runtime file is absent (e.g. pi run outside pi2.nvim). */
const DEFAULT_CONFIG: TitleConfig = {
	enabled: true,
	maxChars: 40,
	maxWidth: 32,
	lang: null,
	model: null,
	refine: true,
	refineAfterTurns: 2,
	avoidSiblings: 12,
};

/** Payload of one `pi2_title` entry: the provenance record of a write attempt. */
interface TitleEntry {
	/** The name we wrote. Absent on failure entries. */
	name?: string;
	source: "auto";
	phase: "first" | "refine";
	/** True when this write is the T2 settlement. */
	refined?: boolean;
	status?: "failed";
	error?: string;
}

/**
 * Read the runtime config published by pi2.nvim.
 *
 * Re-read on every trigger on purpose (same as extensions/todo.ts): the env var
 * points at a file whose content changes when the user calls setup() again, so
 * `title.enabled = false` applies to an already running RPC process. A missing
 * or corrupt file is not an error — it means "pi outside pi2.nvim", where the
 * defaults are the documented behaviour.
 */
function readConfig(): TitleConfig {
	const cfg: TitleConfig = { ...DEFAULT_CONFIG };
	const path = process.env[ENV_FILE];
	if (!path) return cfg;
	try {
		const parsed = JSON.parse(readFileSync(path, "utf8")) as Record<string, unknown>;
		if (typeof parsed.enabled === "boolean") cfg.enabled = parsed.enabled;
		if (typeof parsed.maxChars === "number" && parsed.maxChars > 0) cfg.maxChars = parsed.maxChars;
		if (typeof parsed.maxWidth === "number" && parsed.maxWidth > 0) cfg.maxWidth = parsed.maxWidth;
		if (typeof parsed.lang === "string" && parsed.lang !== "") cfg.lang = parsed.lang;
		if (typeof parsed.model === "string" && parsed.model !== "") cfg.model = parsed.model;
		if (typeof parsed.refine === "boolean") cfg.refine = parsed.refine;
		if (typeof parsed.refineAfterTurns === "number" && parsed.refineAfterTurns >= 0) {
			cfg.refineAfterTurns = Math.floor(parsed.refineAfterTurns);
		}
		if (typeof parsed.avoidSiblings === "number" && parsed.avoidSiblings >= 0) {
			cfg.avoidSiblings = Math.floor(parsed.avoidSiblings);
		}
	} catch {
		// Unreadable/corrupt file: fall back to the defaults above.
	}
	return cfg;
}

// In-memory state of *this process* only. Everything durable (which name is
// ours) comes from the session entries instead — see `lastAutoName()`.
let pending = false;
let turnCount = 0;
let refined = false;

/** Current session name, or `undefined` when pi/session is gone (post-replace). */
function readName(pi: ExtensionAPI): string | undefined {
	try {
		const name = pi.getSessionName();
		return typeof name === "string" ? name.trim() : "";
	} catch {
		// Stale extension instance after a session replacement.
		return undefined;
	}
}

/**
 * Data of the last `pi2_title` entry, or null when this branch has none.
 *
 * Scanning the entries (instead of caching the name we wrote) is what makes the
 * ownership rule stateless: after a resume, a reload or a fork the entry is
 * still there, and a user rename is still simply "the name no longer matches".
 */
function lastTitleEntry(ctx: ExtensionContext): TitleEntry | null {
	let entries: unknown[];
	try {
		const raw = ctx.sessionManager.getEntries();
		if (!Array.isArray(raw)) return null;
		entries = raw;
	} catch {
		// Stale ctx after a session replacement: not ours to judge.
		return null;
	}
	for (let index = entries.length - 1; index >= 0; index -= 1) {
		const entry = entries[index] as { type?: unknown; customType?: unknown; data?: unknown };
		if (entry === null || typeof entry !== "object") continue;
		if (entry.type !== "custom" || entry.customType !== ENTRY_TYPE) continue;
		const data = entry.data as Record<string, unknown> | undefined;
		if (data === null || typeof data !== "object") return null;
		return data as unknown as TitleEntry;
	}
	return null;
}

/** Name written by our last entry, or "" when we never wrote one. */
function lastAutoName(ctx: ExtensionContext): string {
	const name = lastTitleEntry(ctx)?.name;
	return typeof name === "string" ? name : "";
}

/**
 * True when the current name is ours to (over)write: either empty, or exactly
 * the name our own last write produced. A user-set name is never overwritten.
 */
function canWrite(pi: ExtensionAPI, ctx: ExtensionContext): boolean {
	const name = readName(pi);
	if (name === undefined) return false;
	if (name === "") return true;
	const mine = lastAutoName(ctx);
	return mine !== "" && mine === name;
}

/** Active branch entries with compaction applied, or [] when ctx is stale. */
function contextEntries(ctx: ExtensionContext): Array<{ type?: string; message?: unknown }> {
	try {
		const entries = ctx.sessionManager.buildContextEntries();
		return Array.isArray(entries) ? (entries as Array<{ type?: string; message?: unknown }>) : [];
	} catch {
		return [];
	}
}

/** Text blocks of one message, flattened. Thinking/tool payloads are dropped. */
function messageText(message: { content?: unknown } | undefined): string {
	if (message === undefined || message === null) return "";
	if (typeof message.content === "string") return message.content;
	if (!Array.isArray(message.content)) return "";
	const parts: string[] = [];
	for (const block of message.content) {
		if (block === null || typeof block !== "object") continue;
		const text = block as { type?: unknown; text?: unknown };
		if (text.type === "text" && typeof text.text === "string") parts.push(text.text);
	}
	return parts.join("");
}

/**
 * Basis for one piece of user text: the preamble-cleaned message plus the
 * sibling names of this project as a negative example (7.7% of sessions land in
 * an intra-project near-duplicate cluster).
 *
 * No project/cwd line: :PiSessions already groups by checkout, so repeating it
 * only spends width. `""` means "nothing to work with" — keep the session
 * unnamed rather than asking a model to name an empty prompt.
 *
 * Shared by T1 (first user message) and the fresh-loop trigger (the loop
 * prompt), so a loop-owned session is named from the same cleaned material as
 * any other session.
 */
function userTextBasis(ctx: ExtensionContext, cfg: TitleConfig, rawText: string): string {
	const userText = stripUserPreamble(rawText, USER_BUDGET);
	if (userText === "") return "";
	const avoidNames =
		cfg.avoidSiblings > 0
			? pickSiblingNames(ctx.sessionManager.getSessionDir(), {
					limit: cfg.avoidSiblings,
					excludeFile: ctx.sessionManager.getSessionFile(),
				})
			: [];
	return buildBasis(
		{ userText, assistantText: "", toolLines: [], avoidNames },
		{ user: USER_BUDGET, assistant: 0, tools: 0, avoid: cfg.avoidSiblings },
	);
}

/**
 * T1 material: the cleaned first user message (or a `/goal` objective when the
 * session has no user message).
 *
 * The first assistant turn is deliberately ignored (see the module comment).
 */
function firstBasis(ctx: ExtensionContext, cfg: TitleConfig): string {
	const entries = contextEntries(ctx);
	let basisText = "";
	for (const entry of entries) {
		if (entry.type !== "message") continue;
		const message = entry.message as { role?: unknown; content?: unknown } | undefined;
		if (message === null || typeof message !== "object" || message.role !== "user") continue;
		const text = messageText(message);
		if (text.trim() === "") continue;
		basisText = stripUserPreamble(text, USER_BUDGET);
		break;
	}
	// A `/goal` session has no user message: its objective stands in for one.
	if (basisText === "") basisText = goalObjectiveBasis(entries);
	if (basisText === "") return "";
	const avoidNames =
		cfg.avoidSiblings > 0
			? pickSiblingNames(ctx.sessionManager.getSessionDir(), {
					limit: cfg.avoidSiblings,
					excludeFile: ctx.sessionManager.getSessionFile(),
				})
			: [];
	return buildBasis(
		{ userText: basisText, assistantText: "", toolLines: [], avoidNames },
		{ user: USER_BUDGET, assistant: 0, tools: 0, avoid: cfg.avoidSiblings },
	);
}

/**
 * T2 material: the tail window — the last TAIL_MESSAGES user/assistant messages
 * flattened into plain text, TAIL_BUDGET characters filled from the end (the
 * earliest segment that no longer fits is dropped), plus the tool trail of the
 * last assistant message.
 */
function refineBasis(ctx: ExtensionContext): string {
	const entries = contextEntries(ctx);
	const messages: Array<{ role: string; content: unknown }> = [];
	for (const entry of entries) {
		if (entry.type !== "message") continue;
		const message = entry.message as { role?: unknown; content?: unknown } | undefined;
		if (message === null || typeof message !== "object") continue;
		// Tool results and thinking blocks are excluded here: a payload is not a
		// subject, and thinking is narration (a reasoning model can fill the whole
		// budget with it).
		if (message.role !== "user" && message.role !== "assistant") continue;
		messages.push({ role: message.role, content: message.content });
	}
	const window = messages.slice(-TAIL_MESSAGES);
	if (window.length === 0) return "";
	const tail: Array<{ role: string; text: string }> = [];
	let used = 0;
	for (let index = window.length - 1; index >= 0; index -= 1) {
		const message = window[index];
		const text = messageText(message).trim();
		if (text === "") continue;
		const clean =
			message.role === "user" ? stripUserPreamble(text, TAIL_BUDGET) : text.replace(/\s+/g, " ").trim();
		if (clean === "") continue;
		const room = TAIL_BUDGET - used;
		if (room <= 0) break;
		const chars = Array.from(clean);
		// Cut mid-message rather than dropping it: with the budget spent, everything
		// older is what gets dropped ("drop the earliest segment").
		const clipped = chars.length > room ? chars.slice(0, room).join("") : clean;
		used += Array.from(clipped).length;
		tail.push({ role: message.role, text: clipped });
		if (clipped !== clean) break;
	}
	if (tail.length === 0) return "";
	tail.reverse();
	let toolLines: string[] = [];
	for (let index = window.length - 1; index >= 0; index -= 1) {
		if (window[index].role !== "assistant") continue;
		toolLines = summarizeToolCalls(window[index]);
		break;
	}
	return buildBasis(
		{
			userText: tail
				.filter((part) => part.role === "user")
				.map((part) => part.text)
				.join("\n"),
			assistantText: tail
				.filter((part) => part.role === "assistant")
				.map((part) => part.text)
				.join("\n"),
			toolLines,
			avoidNames: [],
		},
		{ user: TAIL_BUDGET, assistant: TAIL_BUDGET, tools: TOOL_LINES, avoid: 0 },
	);
}

/** `ctx.ui.setStatus` bound for one extension instance, never throwing. */
function bindStatus(ctx: ExtensionContext): (text: string | undefined) => void {
	const ui = ctx.ui;
	if (ui === null || typeof ui !== "object" || typeof ui.setStatus !== "function") return () => {};
	const setStatus = ui.setStatus.bind(ui);
	return (text: string | undefined): void => {
		try {
			setStatus(STATUS_KEY, text);
		} catch {
			// Stale ctx after a session replacement or reload: the status row (and
			// the session it belonged to) is already gone.
		}
	};
}

/**
 * One AbortSignal that aborts when either the agent turn (`parent`) or the
 * timeout fires, plus a disposer that clears the timer and the listeners.
 *
 * Why: a model call must not outlive the run it belongs to (Escape aborts the
 * turn — the title is pointless then) and must not hang the "generating" status
 * forever when a provider stalls.
 */
function titleSignal(parent: AbortSignal | undefined): { signal: AbortSignal; dispose: () => void } {
	const timeout = new AbortController();
	const timer = setTimeout(
		() => timeout.abort(new Error(`title generation timed out after ${TITLE_TIMEOUT_MS} ms`)),
		TITLE_TIMEOUT_MS,
	);
	// A cosmetic title must never keep the pi process alive.
	timer.unref?.();
	const anyOf = (AbortSignal as unknown as { any?: (signals: AbortSignal[]) => AbortSignal }).any;
	if (anyOf === undefined) {
		// Node < 20.3: bridge both signals by hand.
		if (parent === undefined) return { signal: timeout.signal, dispose: () => clearTimeout(timer) };
		const bridge = new AbortController();
		const onTimeout = (): void => bridge.abort(timeout.signal.reason);
		const onParent = (): void => bridge.abort(parent.reason);
		timeout.signal.addEventListener("abort", onTimeout);
		if (parent.aborted) bridge.abort(parent.reason);
		else parent.addEventListener("abort", onParent);
		return {
			signal: bridge.signal,
			dispose: () => {
				clearTimeout(timer);
				timeout.signal.removeEventListener("abort", onTimeout);
				parent.removeEventListener("abort", onParent);
			},
		};
	}
	const signal = parent === undefined ? timeout.signal : anyOf.call(AbortSignal, [timeout.signal, parent]);
	return { signal, dispose: () => clearTimeout(timer) };
}

/**
 * One-shot completion that honors SimpleStreamOptions (including reasoning).
 *
 * ModelRegistry.complete() in pi 0.84 is typed as SimpleStreamOptions but
 * calls runtime.complete() → provider.stream(), which only understands
 * reasoningEffort. `reasoning: "off"` is dropped. Prefer
 * provider.streamSimple() so the simple-options adapter maps it; inject
 * auth because that path skips ModelRuntime.prepareRequest(). Fall back to
 * registry.complete() only when streamSimple is unavailable.
 */
interface RegistryLike {
	complete?: (
		model: Model<any>,
		context: Context,
		options?: SimpleStreamOptions,
	) => Promise<AssistantMessage>;
	getProvider: (id: string) => Provider | undefined;
	find?: (provider: string, modelId: string) => Model<any> | undefined;
	getApiKeyAndHeaders: (model: Model<any>) => Promise<
		| {
				ok: true;
				apiKey?: string;
				headers?: Record<string, string>;
				baseUrl?: string;
				env?: Record<string, string>;
		  }
		| { ok: false; error: string }
	>;
}

async function completeModel(
	registry: RegistryLike,
	model: Model<any>,
	context: Context,
	options: SimpleStreamOptions,
): Promise<AssistantMessage> {
	const provider =
		typeof registry.getProvider === "function" ? registry.getProvider(model.provider) : undefined;
	if (provider && typeof provider.streamSimple === "function") {
		const merged: SimpleStreamOptions = { ...options };
		let requestModel = model;
		if (typeof registry.getApiKeyAndHeaders === "function") {
			const auth = await registry.getApiKeyAndHeaders(model);
			if (auth && auth.ok === false) {
				throw new Error(auth.error);
			}
			if (auth?.ok) {
				if (auth.apiKey) merged.apiKey = auth.apiKey;
				if (auth.headers) merged.headers = { ...auth.headers, ...(merged.headers ?? {}) };
				if (auth.env) merged.env = { ...auth.env, ...(merged.env ?? {}) };
				// stream() reads model.baseUrl, not options.baseUrl.
				if (auth.baseUrl) requestModel = { ...model, baseUrl: auth.baseUrl };
			}
		}
		return await provider.streamSimple(requestModel, context, merged).result();
	}
	if (typeof registry.complete === "function") {
		return registry.complete(model, context, options);
	}
	throw new Error(`no provider available for "${model.provider}"`);
}

/** A pinned `title.model` ("provider/modelId"), else the session's own model. */
function resolveModel(
	registry: RegistryLike,
	sessionModel: Model<any> | undefined,
	cfg: TitleConfig,
): Model<any> | null {
	if (cfg.model !== null && typeof registry.find === "function") {
		const slash = cfg.model.indexOf("/");
		if (slash > 0) {
			const pinned = registry.find(cfg.model.slice(0, slash), cfg.model.slice(slash + 1));
			if (pinned !== undefined) return pinned;
		}
	}
	// An unresolvable pin falls back to the session model (never to a silent
	// upgrade: "pin unavailable" is not "spend the main model instead").
	return sessionModel ?? null;
}

/** Text of an assistant reply, thinking and tool calls dropped. */
function textOf(message: AssistantMessage): string {
	if (!Array.isArray(message?.content)) return "";
	const parts: string[] = [];
	for (const block of message.content) {
		if (block !== null && typeof block === "object" && block.type === "text" && typeof block.text === "string") {
			parts.push(block.text);
		}
	}
	return parts.join("").trim();
}

/** One completion attempt, bounded by the timeout and the agent's abort signal. */
async function runCompletion(
	registry: RegistryLike,
	model: Model<any>,
	context: Context,
	maxTokens: number,
	agentSignal: AbortSignal | undefined,
): Promise<AssistantMessage> {
	const { signal, dispose } = titleSignal(agentSignal);
	try {
		return await completeModel(registry, model, context, {
			temperature: 0,
			maxTokens,
			signal,
			// SimpleStreamOptions.reasoning is typed without "off"; streamSimple
			// still accepts it and maps it to reasoningEffort: undefined.
			reasoning: "off",
		} as SimpleStreamOptions);
	} finally {
		dispose();
	}
}

/**
 * Ask the model for a title and run it through the final gate. Throws with a
 * short, user-meaningful reason on every failure path so the caller can record
 * it.
 */
async function requestTitle(
	registry: RegistryLike,
	model: Model<any>,
	cfg: TitleConfig,
	prompt: string,
	agentSignal: AbortSignal | undefined,
): Promise<string> {
	const context: Context = { messages: [{ role: "user", content: prompt, timestamp: Date.now() }] };
	let reply = await runCompletion(registry, model, context, TITLE_TOKENS, agentSignal);
	if (reply.stopReason === "error" || reply.stopReason === "aborted") {
		throw new Error(`title completion ${reply.stopReason}: ${reply.errorMessage ?? "no message"}`);
	}
	let text = textOf(reply);
	if (text === "") {
		// Reasoning ate the small budget: one retry with room for it.
		reply = await runCompletion(registry, model, context, RETRY_TOKENS, agentSignal);
		if (reply.stopReason === "error" || reply.stopReason === "aborted") {
			throw new Error(`title completion ${reply.stopReason}: ${reply.errorMessage ?? "no message"}`);
		}
		text = textOf(reply);
	}
	if (text === "") throw new Error("title model returned no text");
	const title = finalizeTitle(text, cfg);
	if (title === "") throw new Error("title model returned no usable title line");
	return title;
}

/**
 * Record a failed attempt. Best-effort: after a session replacement `pi` itself
 * is session-bound and throws, and there is no session left to record into —
 * the caller's status cleanup still has to run.
 */
function recordFailure(pi: ExtensionAPI, phase: "first" | "refine", error: unknown): void {
	const message = error instanceof Error ? error.message : String(error);
	try {
		pi.appendEntry(ENTRY_TYPE, {
			source: "auto",
			status: "failed",
			phase,
			error: Array.from(message).slice(0, ERROR_MAX_CHARS).join(""),
		} satisfies TitleEntry);
	} catch {
		// Stale pi after a session replacement: nothing durable left to write to.
	}
}

/** What one generation run is: which phase asked, and the material to name. */
interface GenerateOptions {
	mode: PromptMode;
	phase: "first" | "refine";
	basis: string;
	currentTitle?: string;
}

/**
 * Generate, verify provenance, persist. Returns the written name, or "" when
 * nothing was written (unusable reply, or a name that is no longer ours).
 *
 * Only values captured before the first await are used afterwards: a session
 * replacement reloads the extension and leaves `ctx` (and `pi`) stale, so
 * touching them later throws. The status is held for the whole run and cleared
 * in `finally` — a stuck "generating" spinner is the one failure mode users
 * notice immediately.
 */
async function generate(
	pi: ExtensionAPI,
	ctx: ExtensionContext,
	cfg: TitleConfig,
	opts: GenerateOptions,
): Promise<string> {
	const registry = ctx.modelRegistry as unknown as RegistryLike;
	const agentSignal = ctx.signal;
	const sessionModel = ctx.model;
	const startName = readName(pi);
	const setStatus = bindStatus(ctx);
	setStatus(STATUS_GENERATING);
	try {
		const model = resolveModel(registry, sessionModel, cfg);
		if (model === null) {
			throw new Error(`no model available for title generation${cfg.model ? ` (pinned ${cfg.model})` : ""}`);
		}
		const prompt = buildPrompt(cfg, opts.basis, { mode: opts.mode, currentTitle: opts.currentTitle });
		const title = await requestTitle(registry, model, cfg, prompt, agentSignal);
		// Recheck after the await: the user (or another handler) may have renamed
		// the session while the model was thinking. A user-set name always wins.
		if (readName(pi) !== startName) return "";
		pi.setSessionName(title);
		pi.appendEntry(ENTRY_TYPE, {
			name: title,
			source: "auto",
			phase: opts.phase,
			refined: opts.phase === "refine",
		} satisfies TitleEntry);
		return title;
	} catch (error) {
		recordFailure(pi, opts.phase, error);
		return "";
	} finally {
		setStatus(undefined);
	}
}

export default function autoTitle(pi: ExtensionAPI): void {
	// Fresh-context loops (`pi.loop` context=fresh) never give their parent a
	// turn: every round runs in a child session, so no turn_end / agent_settled
	// ever fires here and T1/T2 could never name the session. The loop module
	// therefore sends the loop prompt as a private RPC prompt prefixed with
	// LOOP_TITLE_TRIGGER_PREFIX; this handler consumes it and drafts a title from
	// that prompt.
	//
	// A trigger is ALWAYS consumed, whatever the config says: it is a frontend
	// signal, never a user message and never a run. Only the *generation* is
	// gated, and only an unnamed session is named — an existing (user or auto)
	// name is never overwritten by a trigger. Registered BEFORE the naming-API
	// guard below, because a pi too old to name sessions must still swallow the
	// trigger instead of turning it into a user message.
	pi.on("input", (event, ctx) => {
		const loopPrompt = parseLoopTitleTrigger(event.text, event.source);
		if (loopPrompt === null) return { action: "continue" };
		if (typeof pi.getSessionName !== "function" || typeof pi.setSessionName !== "function") {
			return { action: "handled" };
		}
		const cfg = readConfig();
		if (readName(pi) !== "") return { action: "handled" };
		if (!canWrite(pi, ctx)) return { action: "handled" };
		// Deterministic fallback first: even with AI titles disabled or the
		// model failing, a fresh-loop parent is never left `(unnamed)`.
		// When AI generation runs it reads this as its startName and may
		// refine it afterwards (a later user rename still wins).
		const fallback = loopFallbackTitle(loopPrompt, cfg.maxWidth);
		try {
			pi.setSessionName(fallback);
		} catch {
			// Naming API absent/throwing must never disturb the handled trigger.
		}
		if (!cfg.enabled) return { action: "handled" };
		if (pending) return { action: "handled" };
		const basis = userTextBasis(ctx, cfg, loopPrompt);
		if (basis === "") return { action: "handled" };
		pending = true;
		// Fire-and-forget like every other phase: the handler must return before
		// the model call, or the RPC `prompt` response would wait for it.
		queueMicrotask(() => {
			void (async () => {
				try {
					await generate(pi, ctx, cfg, { mode: "first", phase: "first", basis });
				} finally {
					pending = false;
				}
			})().catch(() => {});
		});
		return { action: "handled" };
	});

	if (typeof pi.getSessionName !== "function" || typeof pi.setSessionName !== "function") {
		// Ancient pi without session naming: nothing to do (and no way to tell).
		return;
	}

	// New process-level bookkeeping only. Ownership of the name is never cached:
	// it comes from the session entries on every check.
	pi.on("session_start", () => {
		pending = false;
		turnCount = 0;
		refined = false;
	});

	pi.on("turn_end", (event, ctx) => {
		turnCount += 1;
		const cfg = readConfig();
		if (!cfg.enabled) return;
		// T1: draft after the first turn of the run.
		if (event.turnIndex !== 0) return;
		// An errored/aborted turn carries no request worth naming.
		const stopReason = (event.message as { stopReason?: unknown } | undefined)?.stopReason;
		if (stopReason === "error" || stopReason === "aborted") return;
		if (pending) return;
		// `turnIndex` is per run, not per session: a second prompt starts at turn 0
		// again. Once a draft has been written, T2 (settlement) owns further
		// changes — never re-draft on every later prompt.
		if (lastAutoName(ctx) !== "") return;
		if (!canWrite(pi, ctx)) return;
		const basis = firstBasis(ctx, cfg);
		if (basis === "") return;
		pending = true;
		// Fire-and-forget: the runner awaits handlers, so awaiting a model call
		// here would stall the agent loop between turns.
		queueMicrotask(() => {
			void (async () => {
				try {
					await generate(pi, ctx, cfg, { mode: "first", phase: "first", basis });
				} finally {
					pending = false;
				}
			})().catch(() => {});
		});
	});

	pi.on("agent_settled", (event, ctx) => {
		const cfg = readConfig();
		if (!cfg.enabled || !cfg.refine) return;
		if (event.aborted) return;
		if (refined || pending) return;
		if (turnCount < cfg.refineAfterTurns) return;
		const name = readName(pi);
		if (name === undefined || name === "") return;
		const written = lastTitleEntry(ctx);
		// Only settle a name we wrote ourselves; a user-set name is final.
		if (written === null || written.name !== name) return;
		// Already settled (in this process or before a resume/reload): never redo it.
		if (written.refined === true) return;
		const basis = refineBasis(ctx);
		if (basis === "") return;
		pending = true;
		queueMicrotask(() => {
			void (async () => {
				try {
					const title = await generate(pi, ctx, cfg, {
						mode: "refine",
						phase: "refine",
						basis,
						currentTitle: name,
					});
					// Latch only on success: a failed attempt is retried at the next
					// settlement (and recorded as a `status: "failed"` entry meanwhile).
					if (title !== "") refined = true;
				} finally {
					pending = false;
				}
			})().catch(() => {});
		});
	});
}
