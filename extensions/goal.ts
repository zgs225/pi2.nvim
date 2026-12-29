/**
 * Autonomous `/goal` loop backend for pi2.nvim.
 *
 * The extension is injected by pi.nvim via `--extension <plugin>/extensions/goal.ts`.
 * Runtime options come from the JSON file named by `PI_NVIM_GOAL_FILE`; the
 * file is re-read on every event, so live setup() changes apply immediately.
 * A missing or corrupt file reuses the last good config and otherwise fails
 * closed (`enabled: false`) instead of silently running on defaults. The
 * handlers and the `/goal` command are always registered; every handler
 * re-checks `enabled` and the command reports that it is disabled.
 *
 * Pure state transitions, validation, prompt building, evidence extraction and
 * verdict parsing live in `extensions/goal-core.ts`; this file is the event
 * wiring, persistence, model call, verify command and `/goal` command shell.
 */

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { Buffer } from "node:buffer";
import { randomBytes } from "node:crypto";
import { lstatSync, readFileSync, unlinkSync } from "node:fs";
import { join } from "node:path";

import {
	type BudgetDimension,
	type EvaluatorUsage,
	type EvaluatorVerdict,
	type GoalCommand,
	type GoalConfig,
	type GoalEntryData,
	type GoalInput,
	type GoalState,
	type GoalTurnMarker,
	type TurnUsage,
	type VerdictRecord,
	addTurnUsage,
	applyEvaluatorFailure,
	applyGoalEdit,
	applyVerdicts,
	beginGoalTurn,
	budgetExceeded,
	buildEvaluatorPrompt,
	buildGoalSupersededPrompt,
	buildGoalTurnPrompt,
	createGoalRecord,
	emptyTurnUsage,
	extractTurnEvidence,
	findGoalTurnMarker,
	filterStaleGoalTurnMessages,
	foldGoalFromEntries,
	foldLastDigest,
	formatCostUsd,
	formatDurationMs,
	formatTokenCount,
	goalTurnOwnership,
	GOAL_SUPERSEDED_MESSAGE_TYPE,
	GOAL_TURN_MESSAGE_TYPE,
	MAX_PLAN_NOTE_CHARS,
	ownedPlanText,
	extractPlanGoalId,
	LEGACY_PLAN_FILE_REL_PATH,
	PLAN_NOTE_PREFIX,
	makeVerdictRecord,
	markRecovered,
	mergeStopPolicyVerdict,
	normalizeGoalInput,
	parseEvaluatorVerdict,
	parseGoalCommand,
	parseGoalConfig,
	parseStopPolicyOutput,
	pauseGoal,
	resolveRuntimeConfig,
	resumeGoal,
	shouldWriteDigest,
	validateGoalPatch,
} from "./goal-core.ts";

const ENV_FILE = "PI_NVIM_GOAL_FILE";
const STATE_ENTRY_TYPE = "pi2_goal_state";
const DIGEST_ENTRY_TYPE = "pi2_goal_digest";
const TURN_MESSAGE_TYPE = GOAL_TURN_MESSAGE_TYPE;
const SUPERSEDED_MESSAGE_TYPE = GOAL_SUPERSEDED_MESSAGE_TYPE;
const STATUS_KEY = "goal";

/* ------------------------------------------------------------------ */
/* Runtime config                                                      */
/* ------------------------------------------------------------------ */

/** Last successfully parsed runtime config; reused when a read fails. */
let lastGoodConfig: GoalConfig | null = null;
/** Set once, so a broken options file warns exactly one time per process. */
let configFallbackWarned = false;

/**
 * Read the runtime config. Synchronous and cheap: one `readFileSync` plus one
 * `JSON.parse` per call, on an event path that must not stall.
 *
 * `PI_NVIM_GOAL_FILE` unset means pi is not running under pi2.nvim: the stock
 * defaults apply unchanged. When the file *is* the intended source but cannot
 * be read or parsed, the decision belongs to `resolveRuntimeConfig`: the last
 * good config is reused, and with none available the result fails closed
 * (`enabled: false`), warning once.
 */
function readConfig(): GoalConfig {
	const path = process.env[ENV_FILE];
	if (!path) return parseGoalConfig(undefined);
	let raw: string | null = null;
	let readError: string | null = null;
	try {
		raw = readFileSync(path, "utf8");
	} catch (error) {
		readError = errorMessage(error);
	}
	if (readError === null && raw !== null) {
		try {
			const parsed = parseGoalConfig(JSON.parse(raw) as unknown);
			lastGoodConfig = parsed;
			return parsed;
		} catch {
			// Corrupt/half-written file: fall through to last-good / fail-closed.
		}
	}
	const fallback = resolveRuntimeConfig({ envSet: true, readError, raw, lastGood: lastGoodConfig });
	if (lastGoodConfig === null && !configFallbackWarned) {
		configFallbackWarned = true;
		notifySafe(
			lastCtx,
			"goal config unreadable; the goal extension stays disabled until the file is rewritten",
			"warning",
		);
	}
	return fallback;
}

/* ------------------------------------------------------------------ */
/* In-process state                                                    */
/* ------------------------------------------------------------------ */

let goal: GoalState | null = null;
let evaluating = false;
let lastRunError = false;
let sessionEpoch = 0;
let lastCtx: ExtensionContext | null = null;
let evaluatorModelWarned = false;
/** Settles waiting for the in-flight evaluation; processed, never dropped. */
const settleQueue: SettledInfo[] = [];
let drainingSettles = false;

/**
 * Token/cost spend accumulated from the assistant messages of every low-level
 * run (`agent_end`) in the current settle group. It is folded into the goal by
 * `handleSettled` (only when the group was a goal turn) and consumed exactly
 * once, so one settle can never inherit another's spend.
 */
let pendingTurnUsage: TurnUsage | null = null;
/** Set once, so malformed assistant usage warns at most once per process. */
let turnUsageWarned = false;

/** Report (once) when the `/goal` command is refused because it is disabled. */
const DISABLED_MESSAGE =
	"Goal extension is disabled (goal.enabled = false or the runtime config is unreadable).";

/* ------------------------------------------------------------------ */
/* Small helpers                                                       */
/* ------------------------------------------------------------------ */

function errorMessage(error: unknown): string {
	if (error instanceof Error) return error.message;
	if (typeof error === "string") return error;
	try {
		return JSON.stringify(error);
	} catch {
		return String(error);
	}
}

function nonEmptyString(value: unknown): string | null {
	return typeof value === "string" && value.trim() !== "" ? value : null;
}

function isObjectRecord(value: unknown): value is Record<string, unknown> {
	return typeof value === "object" && value !== null && !Array.isArray(value);
}

function oneLine(text: string): string {
	return text.replace(/\s+/g, " ").trim();
}

function clipText(text: string, max: number): string {
	if (max <= 0) return "";
	if (text.length <= max) return text;
	if (max === 1) return "…";
	return `${text.slice(0, max - 1)}…`;
}

function tailText(text: string, max: number): string {
	if (max <= 0) return "";
	if (text.length <= max) return text;
	return text.slice(text.length - max);
}

function notifySafe(
	ctx: ExtensionContext | null | undefined,
	message: string,
	level: "info" | "warning" | "error" = "info",
): void {
	try {
		const ui = ctx?.ui;
		if (ui !== null && ui !== undefined && typeof ui.notify === "function") {
			ui.notify(message, level);
		}
	} catch {
		// A stale context after a session replacement must not break handlers.
	}
}

function updateStatus(ctx: ExtensionContext | null | undefined): void {
	try {
		const ui = ctx?.ui;
		if (ui === null || ui === undefined || typeof ui.setStatus !== "function") return;
		if (goal === null) {
			ui.setStatus(STATUS_KEY, undefined);
			return;
		}
		const budget = goal.max_turns > 0 ? `${goal.turns_used}/${goal.max_turns}` : `${goal.turns_used}/unlimited`;
		const label =
			goal.status === "paused" && goal.paused_reason !== undefined
				? `paused:${goal.paused_reason}`
				: goal.status;
		const objective = clipText(oneLine(goal.objective), 40);
		ui.setStatus(STATUS_KEY, `goal ${label} ${budget} — ${objective}`);
	} catch {
		// Stale UI after a session replacement/reload: nothing left to update.
	}
}

function appendEntrySafe(
	pi: ExtensionAPI,
	ctx: ExtensionContext | null | undefined,
	customType: string,
	data: GoalEntryData,
): void {
	try {
		pi.appendEntry(customType, data);
	} catch (error) {
		notifySafe(ctx, `Goal: failed to persist state: ${errorMessage(error)}`, "warning");
	}
}

function persistState(pi: ExtensionAPI, ctx: ExtensionContext | null | undefined): void {
	appendEntrySafe(pi, ctx, STATE_ENTRY_TYPE, { v: 1, goal });
	updateStatus(ctx);
}

function persistDigest(pi: ExtensionAPI, ctx: ExtensionContext | null | undefined): void {
	appendEntrySafe(pi, ctx, DIGEST_ENTRY_TYPE, { v: 1, goal });
	updateStatus(ctx);
}

/* ------------------------------------------------------------------ */
/* Turn spend attribution                                              */
/* ------------------------------------------------------------------ */

interface MessageUsageRead {
	usage: TurnUsage;
	/** True when a present field was not a usable number (counted as 0). */
	odd: boolean;
}

/**
 * Read one assistant message's `usage` (`input`, `output`, `cacheRead`,
 * `cacheWrite`, `cost.total`). A missing/odd usage is never fatal: every
 * unusable field counts as 0 and is reported as `odd` so the caller can warn
 * once instead of losing (or over-counting) the turn.
 */
function readMessageUsage(raw: unknown): MessageUsageRead | null {
	if (!isObjectRecord(raw)) return null;
	let odd = false;
	const num = (value: unknown): number => {
		if (value === undefined || value === null) return 0;
		if (typeof value !== "number" || !Number.isFinite(value) || value < 0) {
			odd = true;
			return 0;
		}
		return value;
	};
	let cost = 0;
	const rawCost = raw.cost;
	if (isObjectRecord(rawCost)) {
		cost = num(rawCost.total);
	} else if (rawCost !== undefined && rawCost !== null) {
		odd = true;
	}
	return {
		usage: {
			input_tokens: num(raw.input),
			output_tokens: num(raw.output),
			cache_read: num(raw.cacheRead),
			cache_write: num(raw.cacheWrite),
			cost,
		},
		odd,
	};
}

/** Add one run's spend to the settle group's accumulator. */
function addPendingUsage(delta: TurnUsage): void {
	const base = pendingTurnUsage ?? emptyTurnUsage();
	pendingTurnUsage = {
		input_tokens: base.input_tokens + delta.input_tokens,
		output_tokens: base.output_tokens + delta.output_tokens,
		cache_read: base.cache_read + delta.cache_read,
		cache_write: base.cache_write + delta.cache_write,
		cost: base.cost + delta.cost,
	};
}

/** Take (and clear) the settle group's accumulated spend. */
function takePendingTurnUsage(): TurnUsage | null {
	const value = pendingTurnUsage;
	pendingTurnUsage = null;
	return value;
}

/**
 * User-facing explanation of a budget pause, naming the dimension and the
 * used/limit numbers (`token budget exhausted (1.2M/2M tokens)`).
 */
function budgetPauseMessage(goalState: GoalState, dimension: BudgetDimension): string {
	const usage = goalState.turn_usage ?? emptyTurnUsage();
	switch (dimension) {
		case "tokens":
			return `token budget exhausted (${formatTokenCount(usage.total_tokens)}/${formatTokenCount(
				goalState.max_tokens,
			)} tokens)`;
		case "cost":
			return `cost budget exhausted (${formatCostUsd(usage.cost)}/${formatCostUsd(goalState.max_cost)})`;
		case "wall":
			return `wall-clock budget exhausted (${formatDurationMs(goalState.wall_ms_used)}/${formatDurationMs(
				goalState.max_wall_ms,
			)})`;
		default:
			return `turn budget exhausted (${goalState.turns_used}/${goalState.max_turns})`;
	}
}

function resetRuntimeFlags(): void {
	evaluating = false;
	lastRunError = false;
	pendingTurnUsage = null;
	settleQueue.length = 0;
	drainingSettles = false;
}

/**
 * Drop the whole in-process goal memory (state + flags, epoch bumped so any
 * in-flight settle/evaluation drains into the void). Used when the extension
 * is disabled at `session_start`/`session_tree`: without it, a `/new` during
 * a disabled window would leave the previous goal in memory and a later
 * re-enable would resurrect it. Nothing is persisted — the branch still
 * folds its own state on the next enabled `session_start`, and the frontend
 * mirror already clears locally via `on_conversation_replaced`.
 */
function clearInMemoryGoal(): void {
	goal = null;
	sessionEpoch += 1;
	resetRuntimeFlags();
}

/**
 * Persist the superseded-boundary message (solution B, audit marker): a
 * `display: false` custom message that never starts a turn by itself. The
 * hard isolation is the `context_with_system` filter; this note only makes
 * the boundary explicit for any reader of the raw branch.
 */
function sendSupersededBoundary(
	pi: ExtensionAPI,
	ctx: ExtensionContext | null | undefined,
	previousGoalId: string | null,
	nextGoalId: string | null,
): void {
	try {
		pi.sendMessage(
			{
				customType: SUPERSEDED_MESSAGE_TYPE,
				content: buildGoalSupersededPrompt(previousGoalId, nextGoalId),
				display: false,
				details: { previous_goal_id: previousGoalId, goal_id: nextGoalId },
			},
			{ deliverAs: "nextTurn", triggerTurn: false },
		);
	} catch (error) {
		notifySafe(ctx, `Goal: failed to persist the superseded boundary: ${errorMessage(error)}`, "warning");
	}
}

/* ------------------------------------------------------------------ */
/* Evaluator model                                                     */
/* ------------------------------------------------------------------ */

interface EvaluatorModel {
	provider: string;
	id: string;
	maxTokens?: number;
}

interface EvaluatorResponse {
	content?: unknown;
	stopReason?: unknown;
	usage?: unknown;
	provider?: unknown;
	model?: unknown;
	errorMessage?: unknown;
}

interface ModelStreamLike {
	result?: () => Promise<EvaluatorResponse>;
}

interface ModelRegistryLike {
	find?: (provider: string, modelId: string) => EvaluatorModel | undefined;
	streamSimple?: (
		model: EvaluatorModel,
		context: unknown,
		options?: Record<string, unknown>,
	) => ModelStreamLike | Promise<EvaluatorResponse>;
	complete?: (
		model: EvaluatorModel,
		context: unknown,
		options?: Record<string, unknown>,
	) => Promise<EvaluatorResponse>;
	hasConfiguredAuth?: (model: EvaluatorModel) => unknown;
}

interface EvaluateResult {
	verdict?: EvaluatorVerdict;
	error?: string;
	usage: EvaluatorUsage;
}

function modelHasAuth(registry: ModelRegistryLike, model: EvaluatorModel): boolean {
	if (typeof registry.hasConfiguredAuth !== "function") return true;
	try {
		return registry.hasConfiguredAuth(model) !== false;
	} catch {
		return true;
	}
}

function resolveEvaluatorModel(
	ctx: ExtensionContext,
	cfg: GoalConfig,
): EvaluatorModel | null {
	const registry = ctx.modelRegistry as unknown as ModelRegistryLike | undefined;
	const sessionModel = ctx.model as unknown as EvaluatorModel | undefined;
	const pin = cfg.evaluator.model;
	if (pin !== null && pin.trim() !== "") {
		const trimmed = pin.trim();
		const slash = trimmed.indexOf("/");
		let found: EvaluatorModel | undefined;
		if (slash > 0 && slash < trimmed.length - 1) {
			const provider = trimmed.slice(0, slash);
			const id = trimmed.slice(slash + 1);
			try {
				found = registry?.find?.(provider, id);
			} catch {
				found = undefined;
			}
		}
		if (found !== undefined && modelHasAuth(registry ?? {}, found)) {
			return found;
		}
		if (!evaluatorModelWarned) {
			evaluatorModelWarned = true;
			notifySafe(
				ctx,
				`Goal evaluator model "${trimmed}" is not available; falling back to the session model.`,
				"warning",
			);
		}
	}
	return sessionModel ?? null;
}

function responseText(response: EvaluatorResponse): string {
	const content = response.content;
	if (typeof content === "string") return content.trim();
	if (!Array.isArray(content)) return "";
	const parts: string[] = [];
	for (const block of content) {
		if (block === null || typeof block !== "object") continue;
		const typed = block as { type?: unknown; text?: unknown };
		if (typed.type === "text" && typeof typed.text === "string") {
			parts.push(typed.text);
		}
	}
	return parts.join("").trim();
}

function recordEvaluatorUsage(
	pi: ExtensionAPI,
	response: EvaluatorResponse,
	model: EvaluatorModel,
	delta: EvaluatorUsage,
): void {
	const rawUsage = response.usage;
	if (rawUsage === null || typeof rawUsage !== "object" || Array.isArray(rawUsage)) return;
	const usage = rawUsage as Record<string, unknown>;
	const provider = nonEmptyString(response.provider) ?? nonEmptyString(model.provider);
	const modelId = nonEmptyString(response.model) ?? nonEmptyString(model.id);
	if (provider !== null && modelId !== null) {
		try {
			pi.appendUsage({
				kind: "goal-evaluator",
				provider,
				model: modelId,
				usage: rawUsage as never,
				note: "goal evaluation",
			});
		} catch {
			// Older/partial pi builds may not support appendUsage; usage is still
			// tracked in goal.evaluator_usage below.
		}
	}
	const input = typeof usage.input === "number" && Number.isFinite(usage.input) ? usage.input : 0;
	const output = typeof usage.output === "number" && Number.isFinite(usage.output) ? usage.output : 0;
	let cost = 0;
	if (usage.cost !== null && typeof usage.cost === "object" && !Array.isArray(usage.cost)) {
		const total = (usage.cost as Record<string, unknown>).total;
		if (typeof total === "number" && Number.isFinite(total)) cost = total;
	}
	delta.input_tokens += input;
	delta.output_tokens += output;
	delta.cost += cost;
}

/**
 * `setTimeout` clamps delays above 2^31-1 ms to 1 ms, so a huge configured
 * deadline must be capped or it would fire immediately.
 */
const MAX_TIMER_DELAY_MS = 2147483647;

/** Thrown when the evaluator reply misses `evaluator_timeout_ms`. */
class EvaluatorDeadlineError extends Error {}

/**
 * Run `work` under a deadline. On expiry `onExpire` is called (the caller
 * aborts the request) and the promise rejects **without** waiting for the
 * provider: a hung evaluator must never leave `evaluating` true forever, which
 * would silently stop the goal loop with no user-visible state change.
 */
function withEvaluatorDeadline<T>(work: Promise<T>, timeoutMs: number, onExpire: () => void): Promise<T> {
	if (!(timeoutMs > 0)) return work;
	const delay = Math.min(timeoutMs, MAX_TIMER_DELAY_MS);
	return new Promise<T>((resolve, reject) => {
		let settled = false;
		const timer = setTimeout(() => {
			if (settled) return;
			settled = true;
			onExpire();
			reject(new EvaluatorDeadlineError(`evaluator timed out after ${timeoutMs} ms`));
		}, delay);
		const unref = (timer as { unref?: () => void }).unref;
		if (typeof unref === "function") unref.call(timer);
		work.then(
			(value) => {
				if (settled) return;
				settled = true;
				clearTimeout(timer);
				resolve(value);
			},
			(error: unknown) => {
				if (settled) return;
				settled = true;
				clearTimeout(timer);
				reject(error);
			},
		);
	});
}

async function callEvaluatorModel(
	registry: ModelRegistryLike,
	model: EvaluatorModel,
	context: { systemPrompt: string; messages: Array<{ role: "user"; content: string; timestamp: number }> },
	cfg: GoalConfig,
): Promise<EvaluatorResponse> {
	const level = cfg.evaluator.thinking_level;
	const controller = typeof AbortController === "function" ? new AbortController() : null;
	const run = async (): Promise<EvaluatorResponse> => {
		if (typeof registry.streamSimple === "function") {
			const options: Record<string, unknown> = {};
			if (controller !== null) options.signal = controller.signal;
			if (typeof level === "string" && level.trim() !== "") options.reasoning = level.trim();
			const stream = registry.streamSimple(model, context, options);
			if (
				stream !== null &&
				typeof stream === "object" &&
				typeof (stream as ModelStreamLike).result === "function"
			) {
				return await (stream as ModelStreamLike).result!();
			}
			return await (stream as Promise<EvaluatorResponse>);
		}
		if (typeof registry.complete === "function") {
			const options: Record<string, unknown> = {};
			if (controller !== null) options.signal = controller.signal;
			if (typeof level === "string" && level.trim() !== "") options.reasoningEffort = level.trim();
			const response = await registry.complete(model, context, options);
			if (
				response !== null &&
				typeof response === "object" &&
				typeof (response as unknown as ModelStreamLike).result === "function"
			) {
				return await (response as unknown as ModelStreamLike).result!();
			}
			return response;
		}
		throw new Error(`no completion method available for "${model.provider}/${model.id}"`);
	};
	return await withEvaluatorDeadline(run(), cfg.evaluator_timeout_ms, () => {
		if (controller === null) return;
		try {
			controller.abort();
		} catch {
			// A provider that rejects abort is harmless: the deadline already told
			// us to stop waiting for the reply.
		}
	});
}

async function evaluateGoalTurn(
	pi: ExtensionAPI,
	goalSnapshot: GoalState,
	ctx: ExtensionContext,
	cfg: GoalConfig,
): Promise<EvaluateResult> {
	const usage: EvaluatorUsage = { input_tokens: 0, output_tokens: 0, cost: 0 };
	const registry = ctx.modelRegistry as unknown as ModelRegistryLike | undefined;
	const model = resolveEvaluatorModel(ctx, cfg);
	if (model === null || registry === undefined) {
		return { error: "no evaluator model available", usage };
	}
	let lastError = "evaluator failed";
	for (let attempt = 0; attempt < 2; attempt += 1) {
		let response: EvaluatorResponse | undefined;
		try {
			const branch = ctx.sessionManager.getBranch();
			const evidence = extractTurnEvidence(branch);
			const prompt = buildEvaluatorPrompt(goalSnapshot, evidence, cfg, ownedPlanText(readGoalPlan(ctx, goalSnapshot.id), goalSnapshot.id));
			const context = {
				systemPrompt: prompt.systemPrompt,
				messages: [{ role: "user" as const, content: prompt.userPrompt, timestamp: Date.now() }],
			};
			response = await callEvaluatorModel(registry, model, context, cfg);
		} catch (error) {
			lastError = `evaluator request failed: ${errorMessage(error)}`;
			continue;
		}
		if (response === undefined || response === null || typeof response !== "object") {
			lastError = "evaluator returned no response";
			continue;
		}
		recordEvaluatorUsage(pi, response, model, usage);
		if (response.stopReason === "error" || response.stopReason === "aborted") {
			const extra =
				typeof response.errorMessage === "string" && response.errorMessage.trim() !== ""
					? `: ${response.errorMessage.trim()}`
					: "";
			lastError = `evaluator reply ${String(response.stopReason)}${extra}`;
			continue;
		}
		const text = responseText(response);
		if (text === "") {
			lastError = "evaluator returned an empty reply";
			continue;
		}
		const parsed = parseEvaluatorVerdict(text);
		if (parsed.verdict !== undefined) {
			return { verdict: parsed.verdict, usage };
		}
		lastError = parsed.error ?? "invalid evaluator verdict";
	}
	return { error: lastError, usage };
}

function withUsage(current: GoalState, delta: EvaluatorUsage): GoalState {
	const dIn = Number.isFinite(delta.input_tokens) ? delta.input_tokens : 0;
	const dOut = Number.isFinite(delta.output_tokens) ? delta.output_tokens : 0;
	const dCost = Number.isFinite(delta.cost) ? delta.cost : 0;
	if (dIn === 0 && dOut === 0 && dCost === 0) return current;
	const base = current.evaluator_usage ?? { input_tokens: 0, output_tokens: 0, cost: 0 };
	return {
		...current,
		evaluator_usage: {
			input_tokens: base.input_tokens + dIn,
			output_tokens: base.output_tokens + dOut,
			cost: base.cost + dCost,
		},
	};
}

/* ------------------------------------------------------------------ */
/* Stop policy                                                         */
/* ------------------------------------------------------------------ */

/** Warn-once marks keyed by failure kind; bounded, process lifetime. */
const stopPolicyWarned = new Set<string>();

function warnStopPolicyOnce(
	ctx: ExtensionContext | null | undefined,
	kind: string,
	message: string,
): void {
	if (stopPolicyWarned.has(kind)) return;
	if (stopPolicyWarned.size > 64) stopPolicyWarned.clear();
	stopPolicyWarned.add(kind);
	notifySafe(ctx, message, "warning");
}

/**
 * `pi.exec` spawns with stdin ignored, so the JSON payload is piped into the
 * policy command by a shell wrapper instead of being written to a pipe.
 * `$1` is the JSON (an argv value, never re-parsed as shell) and `$2` is the
 * user's command.
 */
const STOP_POLICY_PIPE_COMMAND = 'printf %s "$1" | sh -c "$2"';

interface StopPolicyRunResult {
	verdict?: EvaluatorVerdict;
	/** Failure kind used for the warn-once dedupe, or null on success. */
	failure?: string;
}

/**
 * Run the configured stop policy for one evaluator verdict and return its
 * merged override, or `null` when the policy is off or its output is unusable
 * (the evaluator's verdict then stands). `continue` from the policy skips the
 * verify gate (it is not `done`); `done` still runs the normal verify gate.
 */
async function runStopPolicy(
	pi: ExtensionAPI,
	goalState: GoalState,
	verdict: EvaluatorVerdict,
	ctx: ExtensionContext,
	cfg: GoalConfig,
): Promise<EvaluatorVerdict | null> {
	const command = cfg.stop_policy.command.trim();
	if (command === "") return null;
	const timeout = cfg.stop_policy.timeout_ms;
	const payload = JSON.stringify({
		goal: {
			id: goalState.id,
			objective: goalState.objective,
			done_when: goalState.done_when,
			verify: goalState.verify,
			turns_used: goalState.turns_used,
			max_turns: goalState.max_turns,
		},
		verdict: {
			verdict: verdict.verdict,
			reason: verdict.reason,
			evidence: verdict.evidence,
			progress: verdict.progress,
		},
		plan_path: resolvePlanPath(ctx, goalState.id),
	});
	let stdout = "";
	let stderr = "";
	let code: number | undefined;
	let killed = false;
	let truncated = false;
	let runError: string | undefined;
	try {
		const cwd = ctx.sessionManager.getCwd();
		const result = await pi.exec(
			"sh",
			["-c", STOP_POLICY_PIPE_COMMAND, "pi-goal-stop-policy", payload, command],
			{ cwd, timeout },
		);
		if (result === null || result === undefined || typeof result !== "object") {
			runError = "stop policy command returned no result";
		} else {
			if (typeof result.stdout === "string") stdout = result.stdout;
			if (typeof result.stderr === "string") stderr = result.stderr;
			if (typeof result.code === "number") code = result.code;
			killed = result.killed === true;
			truncated = result.truncated === true;
			const errField = (result as { error?: unknown }).error;
			if (typeof errField === "string" && errField.trim() !== "") {
				runError = `stop policy command error: ${errField.trim()}`;
			}
		}
	} catch (error) {
		runError = `stop policy command failed to run: ${errorMessage(error)}`;
	}

	if (runError !== undefined) {
		warnStopPolicyOnce(ctx, "error", `Goal: ${runError}; the evaluator's verdict stands.`);
		return null;
	}
	if (killed || truncated || code === undefined) {
		warnStopPolicyOnce(
			ctx,
			"timeout",
			`Goal: stop policy timed out or was killed; the evaluator's verdict stands.`,
		);
		return null;
	}
	if (code !== 0) {
		const detail = tailText(`${stdout}${stderr}`.trim(), 500);
		warnStopPolicyOnce(
			ctx,
			"exit",
			`Goal: stop policy exited ${code}${detail === "" ? "" : ` (${clipText(oneLine(detail), 200)})`}; the evaluator's verdict stands.`,
		);
		return null;
	}
	if (stdout.trim() === "") {
		warnStopPolicyOnce(ctx, "empty", "Goal: stop policy wrote no output; the evaluator's verdict stands.");
		return null;
	}
	const parsed = parseStopPolicyOutput(stdout);
	if (parsed.verdict === undefined) {
		warnStopPolicyOnce(
			ctx,
			"invalid",
			`Goal: stop policy output is unusable (${parsed.error ?? "invalid verdict"}); the evaluator's verdict stands.`,
		);
		return null;
	}
	return mergeStopPolicyVerdict(verdict, parsed.verdict);
}

/* ------------------------------------------------------------------ */
/* Verify gate                                                         */
/* ------------------------------------------------------------------ */

interface VerifyOutcome {
	ok: boolean;
	failureVerdict?: EvaluatorVerdict;
}

async function runVerify(
	pi: ExtensionAPI,
	goalState: GoalState,
	ctx: ExtensionContext,
	cfg: GoalConfig,
): Promise<VerifyOutcome> {
	const command = goalState.verify.trim();
	if (command === "") return { ok: true };
	// `verify_max_output_bytes` bounds what we *keep and feed back* — it is a
	// feedback budget, not a kill threshold. It must never be passed as
	// `pi.exec`'s `maxBuffer`: pi terminates the command and reports
	// `truncated: true`, `killed: true` and a nonzero `code` once the buffer is
	// exceeded, so a green command with normal output (a test runner prints far
	// more than the default 8 KiB) would always be judged as a failure. pi's own
	// default buffer (256 MiB) applies; the output is tail-clipped below.
	const maxBytes = cfg.verify_max_output_bytes;
	let stdout = "";
	let stderr = "";
	let code: number | undefined;
	let killed = false;
	let truncated = false;
	let runError: string | undefined;
	try {
		const cwd = ctx.sessionManager.getCwd();
		const result = await pi.exec("sh", ["-c", goalState.verify], {
			cwd,
			timeout: cfg.verify_timeout_ms,
		});
		if (result === null || result === undefined || typeof result !== "object") {
			runError = "verify command returned no result";
		} else {
			if (typeof result.stdout === "string") stdout = result.stdout;
			if (typeof result.stderr === "string") stderr = result.stderr;
			if (typeof result.code === "number") code = result.code;
			killed = result.killed === true;
			truncated = result.truncated === true;
			const errField = (result as { error?: unknown }).error;
			if (typeof errField === "string" && errField.trim() !== "") {
				runError = `verify command error: ${errField.trim()}`;
			}
		}
	} catch (error) {
		runError = `verify command failed to run: ${errorMessage(error)}`;
	}
	const combined = `${stdout}${stderr}`.trim();
	const outputTail = tailText(combined, maxBytes);
	const evidence = [outputTail === "" ? "(no output)" : outputTail];
	if (runError === undefined && code === 0 && !killed) {
		return { ok: true };
	}
	const reason =
		runError ??
		`verify command failed (exit ${code === undefined ? "unknown" : code}${killed ? ", killed" : ""}${
			truncated ? ", truncated" : ""
		})`;
	const failureVerdict: EvaluatorVerdict = {
		verdict: "continue",
		reason: clipText(reason, 1000),
		evidence,
		progress: false,
		next_step: "Make the verification command pass.",
	};
	return { ok: false, failureVerdict };
}

/* ------------------------------------------------------------------ */
/* Goal plan artifact (in pi's session directory)                    */
/* ------------------------------------------------------------------ */

/** Hard size limit of the plan artifact; larger is ignored, never truncated. */
const MAX_PLAN_BYTES = 25000;

/**
 * Warn-once marks keyed by `<path>\0<stamp>\0<kind>`.
 *
 * A plan file the model rewrites every turn re-arms the warning for its new
 * version (the stamp carries mtime + size), but a handler that fires before
 * every LLM call never repeats itself for the same version of the same file.
 */
const planWarned = new Set<string>();

function warnPlanOnce(ctx: ExtensionContext | null | undefined, key: string, message: string): void {
	if (planWarned.has(key)) return;
	// Bounded: only the current version of one file per cwd is a live entry.
	if (planWarned.size > 256) planWarned.clear();
	planWarned.add(key);
	notifySafe(ctx, message, "warning");
}

/** Sanitize an id for use in a plan filename: keep [A-Za-z0-9_-], replace the rest with `_`. */
function sanitizePlanIdPart(value: string): string {
	return value.replace(/[^A-Za-z0-9_-]/g, "_");
}

/**
 * Resolve the plan file path for `goalId` inside pi's session directory:
 * `<sessionDir>/<sanitizedSessionId>.<sanitizedGoalId>.goal.md`.
 *
 * Returns `null` when the session is ephemeral (`--no-session`: no session
 * file) or any of session file / dir / id is unavailable or empty. All
 * sessionManager calls are guarded (typeof check + try/catch) because older
 * pi builds / test doubles may lack them.
 */
function resolvePlanPath(
	ctx: ExtensionContext | null | undefined,
	goalId: string,
): string | null {
	if (ctx === null || ctx === undefined) return null;
	if (typeof goalId !== "string" || goalId === "") return null;
	try {
		const sm = ctx.sessionManager as unknown as {
			getSessionFile?: unknown;
			getSessionDir?: unknown;
			getSessionId?: unknown;
		};
		if (sm === null || sm === undefined) return null;
		let sessionFile: unknown = undefined;
		let sessionDir: unknown = undefined;
		let sessionId: unknown = undefined;
		if (typeof sm.getSessionFile === "function") sessionFile = sm.getSessionFile();
		if (typeof sm.getSessionDir === "function") sessionDir = sm.getSessionDir();
		if (typeof sm.getSessionId === "function") sessionId = sm.getSessionId();
		if (typeof sessionFile !== "string" || sessionFile === "") return null;
		if (typeof sessionDir !== "string" || sessionDir === "") return null;
		if (typeof sessionId !== "string" || sessionId === "") return null;
		const fileName = `${sanitizePlanIdPart(sessionId)}.${sanitizePlanIdPart(goalId)}.goal.md`;
		return join(sessionDir, fileName);
	} catch {
		return null;
	}
}

/**
 * Read the goal plan artifact at `file`.
 *
 * Policy mirrors `lua/pi/loop_prompt.lua`'s project override: the file belongs
 * to the model, so the harness NEVER creates, rewrites or truncates it — it
 * only reads what is already there (and deletes it on goal end, see
 * `cleanupGoalPlan`). A missing file is silent (no note is injected); a
 * symlink, a non-regular file, an oversized file, invalid UTF-8 and a NUL
 * byte are ignored with at most one warning per process+path+mtime. A UTF-8
 * BOM is stripped.
 *
 * Only called inside a goal turn (turn start / evaluation / the transient
 * `context_with_system` note), never at setup/load/session_start, so the
 * startup budget stays untouched; the size check bounds the read.
 *
 * Returns `""` for "nothing usable", never throws.
 */
function readPlanFileAt(
	ctx: ExtensionContext | null | undefined,
	file: string | null,
): string {
	if (typeof file !== "string" || file === "") return "";

	let stats: ReturnType<typeof lstatSync> | undefined;
	try {
		// Missing is the normal case (nothing was written yet): stay silent.
		stats = lstatSync(file, { throwIfNoEntry: false });
	} catch (error) {
		warnPlanOnce(ctx, `${file}\0\0stat`, `Goal: cannot inspect the plan file ${file}: ${errorMessage(error)}`);
		return "";
	}
	if (stats === undefined) return "";
	const stamp = `${file}\0${stats.mtimeMs}\0${stats.size}`;
	if (stats.isSymbolicLink()) {
		warnPlanOnce(ctx, `${stamp}\0type`, `Goal: ignoring the plan file symlink ${file}`);
		return "";
	}
	if (!stats.isFile()) {
		warnPlanOnce(ctx, `${stamp}\0type`, `Goal: ignoring ${file} (not a regular file)`);
		return "";
	}
	if (stats.size > MAX_PLAN_BYTES) {
		warnPlanOnce(
			ctx,
			`${stamp}\0size`,
			`Goal: ignoring ${file} (${stats.size} bytes; the plan file limit is ${MAX_PLAN_BYTES})`,
		);
		return "";
	}

	let bytes: Buffer;
	try {
		bytes = readFileSync(file);
	} catch (error) {
		warnPlanOnce(ctx, `${stamp}\0read`, `Goal: cannot read the plan file ${file}: ${errorMessage(error)}`);
		return "";
	}
	const text = bytes.toString("utf8");
	// Re-encoding is a strict UTF-8 check: a decode that does not round-trip to
	// the same bytes contained an invalid sequence (decoded as U+FFFD).
	if (!Buffer.from(text, "utf8").equals(bytes)) {
		warnPlanOnce(ctx, `${stamp}\0utf8`, `Goal: ignoring ${file} (invalid UTF-8)`);
		return "";
	}
	if (text.includes("\u0000")) {
		warnPlanOnce(ctx, `${stamp}\0nul`, `Goal: ignoring ${file} (it contains a NUL byte)`);
		return "";
	}
	return text.startsWith("\uFEFF") ? text.slice(1) : text;
}

/** Read the current goal's plan from its session-directory path (`""` when ephemeral or unusable). */
function readGoalPlan(ctx: ExtensionContext | null | undefined, goalId: string): string {
	return readPlanFileAt(ctx, resolvePlanPath(ctx, goalId));
}

/**
 * Best-effort cleanup of a finished goal's plan files: the session-directory
 * plan for `goalId` and the legacy `<cwd>/.pi/goal.md` (only when its marker
 * names `goalId`). A candidate is unlinked only when it is a regular file
 * (never a symlink), within `MAX_PLAN_BYTES`, readable, and
 * `extractPlanGoalId(text) === goalId`. Every failure is swallowed — cleanup
 * must never break or block the goal flow.
 */
function cleanupGoalPlan(ctx: ExtensionContext | null | undefined, goalId: string): void {
	if (typeof goalId !== "string" || goalId === "") return;
	const candidates: string[] = [];
	const sessionPath = resolvePlanPath(ctx, goalId);
	if (sessionPath !== null) candidates.push(sessionPath);
	try {
		const cwdValue = ctx?.sessionManager.getCwd();
		if (typeof cwdValue === "string" && cwdValue !== "") {
			candidates.push(join(cwdValue, LEGACY_PLAN_FILE_REL_PATH));
		}
	} catch {
		// No cwd available: the session-path candidate above still stands.
	}
	for (const file of candidates) {
		try {
			const stats = lstatSync(file, { throwIfNoEntry: false });
			if (stats === undefined) continue;
			if (stats.isSymbolicLink() || !stats.isFile()) continue;
			if (stats.size > MAX_PLAN_BYTES) continue;
			const text = readFileSync(file, "utf8");
			if (extractPlanGoalId(text) !== goalId) continue;
			unlinkSync(file);
		} catch {
			// Best-effort: never surface cleanup failures to the goal flow.
		}
	}
}

/**
 * Newest `pi2_goal_turn` marker on the branch.
 *
 * Scans BACKWARDS and stops at the first marker: this runs before every LLM
 * call, so its cost must be bounded by one marker rather than by the branch
 * length. The tail slice keeps `findGoalTurnMarker`'s per-goal semantics (the
 * marker must name the current goal, and a malformed one yields `null`).
 */
function newestGoalTurnMarker(ctx: ExtensionContext, goalId: string): GoalTurnMarker | null {
	let branch: unknown;
	try {
		branch = ctx.sessionManager.getBranch();
	} catch {
		return null;
	}
	if (!Array.isArray(branch)) return null;
	for (let i = branch.length - 1; i >= 0; i -= 1) {
		const entry = branch[i];
		if (entry === null || typeof entry !== "object") continue;
		const record = entry as { type?: unknown; customType?: unknown };
		if (record.type !== "custom_message" || record.customType !== TURN_MESSAGE_TYPE) continue;
		return findGoalTurnMarker(branch.slice(i), goalId);
	}
	return null;
}

/**
 * The transient tail note carrying the plan body, or `null` for "inject
 * nothing".
 *
 * It fires only while the session has an active goal whose newest goal-turn
 * marker is still unadjudicated (`goalTurnOwnership(...) === "owned"`), i.e.
 * inside the goal turn the marker started — never on a user turn after the
 * verdict, and never once the goal is paused/achieved. The body is clipped
 * head-first with `clipText` and framed as data.
 */
function planNoteFor(ctx: ExtensionContext | null | undefined): string | null {
	const current = goal;
	if (current === null || current.status !== "active") return null;
	if (ctx === null || ctx === undefined) return null;
	if (!readConfig().enabled) return null;
	const marker = newestGoalTurnMarker(ctx, current.id);
	if (goalTurnOwnership(marker, current) !== "owned") return null;
	const text = ownedPlanText(readGoalPlan(ctx, current.id), current.id);
	if (text === "") return null;
	return `${PLAN_NOTE_PREFIX}\n${clipText(text, MAX_PLAN_NOTE_CHARS)}`;
}

/* ------------------------------------------------------------------ */
/* Goal turn scheduler                                                 */
/* ------------------------------------------------------------------ */

function tryStartGoalTurn(
	pi: ExtensionAPI,
	ctx: ExtensionContext,
	cfg: GoalConfig,
): void {
	if (evaluating) return;
	const current = goal;
	if (current === null || current.status !== "active") return;
	try {
		if (!ctx.isIdle()) return;
		if (typeof ctx.hasPendingMessages === "function" && ctx.hasPendingMessages()) return;
	} catch {
		return;
	}
	const now = Date.now();
	const begun = beginGoalTurn(current, now);
	if (begun.error === "budget_exhausted") {
		goal = begun.goal;
		persistState(pi, ctx);
		notifySafe(
			ctx,
			`Goal paused: turn budget exhausted (${begun.goal.turns_used}/${begun.goal.max_turns})`,
			"warning",
		);
		return;
	}
	if (!begun.started) return;
	goal = begun.goal;
	persistState(pi, ctx);
	const payload = {
		customType: TURN_MESSAGE_TYPE,
		content: buildGoalTurnPrompt(goal, cfg, undefined, resolvePlanPath(ctx, goal.id) ?? undefined),
		display: true,
		details: { goal_id: goal.id, turn: goal.turns_used, max_turns: goal.max_turns },
	};
	// Ownership of the run this starts is decided later from the persisted
	// `pi2_goal_turn` marker in the branch, not from an in-memory flag.
	try {
		pi.sendMessage(payload, { deliverAs: "followUp", triggerTurn: true });
	} catch (error) {
		goal = pauseGoal(goal, "error", Date.now());
		persistState(pi, ctx);
		notifySafe(
			ctx,
			`Goal paused: failed to start turn: ${errorMessage(error)}`,
			"error",
		);
	}
}

/* ------------------------------------------------------------------ */
/* Settled run handling                                                */
/* ------------------------------------------------------------------ */

interface SettledInfo {
	/**
	 * Marker state at the moment this run settled: the run's ownership
	 * provenance. Captured on arrival, not when the queue drains it, so a goal
	 * turn started in between cannot claim a settle that belongs to an older
	 * (user) run.
	 */
	marker: GoalTurnMarker | null;
	aborted: boolean;
	error: boolean;
}

/** Read the current goal's newest `pi2_goal_turn` marker from the branch. */
function readGoalTurnMarker(ctx: ExtensionContext): GoalTurnMarker | null {
	const current = goal;
	if (current === null) return null;
	try {
		return findGoalTurnMarker(ctx.sessionManager.getBranch(), current.id);
	} catch {
		// Unreadable branch: treat the run as an ordinary one and keep looping.
		return null;
	}
}

async function processEvaluation(
	pi: ExtensionAPI,
	ctx: ExtensionContext,
	cfg: GoalConfig,
	evalGoalId: string,
	epoch: number,
): Promise<boolean> {
	const snapshot = goal;
	if (snapshot === null) return false;
	const result = await evaluateGoalTurn(pi, snapshot, ctx, cfg);
	if (epoch !== sessionEpoch) return false;
	const cfgNow = readConfig();
	if (!cfgNow.enabled) return false;

	let current = goal;
	let usageChanged = false;
	if (current !== null && current.id === evalGoalId) {
		const updated = withUsage(current, result.usage);
		if (updated !== current) {
			current = updated;
			goal = current;
			usageChanged = true;
		}
	}

	// The goal was cleared, replaced, paused or otherwise left the active state
	// while the evaluator was running: discard the verdict, but keep the usage
	// on the current goal when its identity still matches.
	if (current === null || current.id !== evalGoalId || current.status !== "active") {
		if (usageChanged && current !== null && current.id === evalGoalId) {
			persistState(pi, ctx);
		}
		return current !== null && current.status === "active";
	}

	if (result.error !== undefined || result.verdict === undefined) {
		const failed = applyEvaluatorFailure(current, cfgNow, Date.now());
		goal = failed.goal;
		persistState(pi, ctx);
		if (failed.paused) {
			notifySafe(ctx, "Goal paused: evaluator_error (evaluator failed twice)", "warning");
			return false;
		}
		notifySafe(
			ctx,
			`Goal evaluation failed: ${result.error ?? "invalid evaluator verdict"}; continuing.`,
			"warning",
		);
		return true;
	}

	const verdict = result.verdict;
	let effectiveVerdict = verdict;
	if (cfgNow.stop_policy.command.trim() !== "") {
		const policyOutcome = await runStopPolicy(pi, current, verdict, ctx, cfgNow);
		if (epoch !== sessionEpoch) return false;
		if (!readConfig().enabled) return false;
		const latestAfterPolicy = goal;
		if (latestAfterPolicy === null || latestAfterPolicy.id !== evalGoalId || latestAfterPolicy.status !== "active") {
			return latestAfterPolicy !== null && latestAfterPolicy.status === "active";
		}
		current = latestAfterPolicy;
		if (policyOutcome !== null) effectiveVerdict = policyOutcome;
	}
	let verifyVerdict: EvaluatorVerdict | undefined;
	if (effectiveVerdict.verdict === "done" && current.verify.trim() !== "") {
		const verify = await runVerify(pi, current, ctx, cfgNow);
		if (epoch !== sessionEpoch) return false;
		if (!readConfig().enabled) return false;
		const latest = goal;
		if (latest === null || latest.id !== evalGoalId || latest.status !== "active") {
			return latest !== null && latest.status === "active";
		}
		current = latest;
		if (!verify.ok) verifyVerdict = verify.failureVerdict;
	}

	const at = Date.now();
	const records: VerdictRecord[] = [];
	if (verifyVerdict === undefined) {
		records.push(makeVerdictRecord(current.turns_used, effectiveVerdict, at));
	} else {
		// A failed verify keeps BOTH verdicts in one transition: history records
		// what the evaluator claimed (`done`), while the effective verify record
		// (`progress: false`) drives the transition, the next turn's next_step and
		// the no-progress streak — otherwise the synthetic verdict's `progress:
		// true` would reset the only guardrail that stops an endless loop.
		records.push(makeVerdictRecord(current.turns_used, effectiveVerdict, at, { source: "evaluator" }));
		records.push(
			makeVerdictRecord(current.turns_used, verifyVerdict, at, {
				source: "verify",
				evaluator_progress: effectiveVerdict.progress,
			}),
		);
	}
	const outcome = applyVerdicts(current, records, cfgNow, at);
	goal = outcome.goal;
	persistState(pi, ctx);
	if (outcome.next === "stop") {
		if (goal.status === "achieved") {
			cleanupGoalPlan(ctx, goal.id);
			notifySafe(ctx, `Goal achieved: ${clipText(oneLine(effectiveVerdict.reason), 200)}`, "info");
		} else if (goal.status === "blocked") {
			notifySafe(ctx, `Goal blocked: ${clipText(oneLine(effectiveVerdict.reason), 200)}`, "warning");
		}
		return false;
	}
	if (outcome.next === "pause") {
		if (goal.paused_reason === "no_progress") {
			notifySafe(
				ctx,
				`Goal paused: no_progress — no progress detected (limit ${cfgNow.no_progress_limit})`,
				"warning",
			);
		} else {
			notifySafe(
				ctx,
				`Goal paused: turn budget exhausted (${goal.turns_used}/${goal.max_turns})`,
				"warning",
			);
		}
		return false;
	}
	return true;
}

async function handleSettled(
	pi: ExtensionAPI,
	ctx: ExtensionContext,
	info: SettledInfo,
	epoch: number,
): Promise<void> {
	const cfg = readConfig();
	// The settle group's spend belongs to this settle: consume it here, before
	// any early return, so a later settle can never inherit it.
	const spend = takePendingTurnUsage();
	const now = Date.now();
	if (!cfg.enabled || epoch !== sessionEpoch) return;
	if (goal === null || goal.status !== "active") return;

	// Ownership comes from the session branch: the last goal turn of THIS goal
	// that has not been evaluated yet. A run started for a goal that was
	// replaced/cleared in flight, or a turn a user interjected into, is an
	// ordinary run: its evidence is never charged to the goal.
	const owned = goalTurnOwnership(info.marker, goal) === "owned";

	// Charge this goal turn's own spend. Assistant messages are already counted
	// by pi itself, so this is deliberately NOT reported through `appendUsage`
	// (only the evaluator calls are) — reporting it again would double-count
	// session stats.
	if (owned && spend !== null) {
		goal = addTurnUsage(goal, spend);
		persistState(pi, ctx);
	}

	if (info.aborted || info.error) {
		if (!owned) return;
		const reason = info.aborted ? "aborted" : "error";
		goal = pauseGoal(goal, reason, now);
		persistState(pi, ctx);
		notifySafe(
			ctx,
			info.aborted ? "Goal paused: aborted" : "Goal paused: error",
			info.aborted ? "warning" : "error",
		);
		return;
	}

	if (!owned) {
		// An ordinary (user) turn settled: never evaluate it, but an active goal
		// still continues from the next settled turn.
		if (!evaluating) tryStartGoalTurn(pi, ctx, cfg);
		return;
	}

	// A goal that has spent a tokens/cost/wall budget must not pay for another
	// evaluator call. The turn budget keeps its own check after the verdict
	// (see `applyVerdicts`), because that is where `turns_used` stops increasing.
	const spendHit = budgetExceeded({ ...goal, max_turns: 0 }, now);
	if (spendHit !== null) {
		const paused = pauseGoal(goal, "budget_exhausted", now);
		goal = { ...paused, budget_hit: spendHit };
		persistState(pi, ctx);
		notifySafe(ctx, `Goal paused: ${budgetPauseMessage(goal, spendHit)}`, "warning");
		return;
	}

	const evalGoalId = goal.id;
	evaluating = true;
	let shouldContinue = false;
	try {
		shouldContinue = await processEvaluation(pi, ctx, cfg, evalGoalId, epoch);
	} catch (error) {
		notifySafe(ctx, `Goal: evaluation handling failed: ${errorMessage(error)}`, "warning");
	} finally {
		if (epoch === sessionEpoch) evaluating = false;
	}
	if (shouldContinue && epoch === sessionEpoch) {
		const latestCfg = readConfig();
		if (latestCfg.enabled) {
			tryStartGoalTurn(pi, lastCtx ?? ctx, latestCfg);
		}
	}
}

/** Queue a settled run; it is processed by `drainSettles`, never dropped. */
function enqueueSettle(info: SettledInfo): void {
	settleQueue.push(info);
}

/**
 * Drain queued settles **serially**, one evaluation at a time.
 *
 * A settle that arrives while an evaluation is in flight must not be dropped
 * (the old single-latch guard lost it), so it waits its turn in
 * `settleQueue` instead. Each item carries the marker read when that run
 * settled, so the drain order only affects evaluation order, never which goal
 * owns a run. A session change (`sessionEpoch`) clears the queue from
 * `resetRuntimeFlags`; this drain then stops without touching the flag the
 * new drain owns.
 */
async function drainSettles(pi: ExtensionAPI): Promise<void> {
	if (drainingSettles) return;
	drainingSettles = true;
	const epoch = sessionEpoch;
	try {
		while (settleQueue.length > 0 && epoch === sessionEpoch) {
			const info = settleQueue.shift();
			if (info === undefined) break;
			const ctx = lastCtx;
			if (ctx === null) continue;
			try {
				await handleSettled(pi, ctx, info, epoch);
			} catch (error) {
				notifySafe(ctx, `Goal: settled handling failed: ${errorMessage(error)}`, "warning");
			}
		}
	} finally {
		if (epoch === sessionEpoch) drainingSettles = false;
	}
}

/* ------------------------------------------------------------------ */
/* Session rehydration                                                 */
/* ------------------------------------------------------------------ */

/**
 * Read `event.reason` defensively (`session_start` carries
 * `"startup" | "reload" | "new" | "resume" | "fork"`). A missing or
 * non-string value becomes null, which `shouldWriteDigest` treats as
 * "not sure → write".
 */
function eventReason(event: unknown): string | null {
	if (typeof event !== "object" || event === null) return null;
	const reason = (event as { reason?: unknown }).reason;
	return typeof reason === "string" ? reason : null;
}

/**
 * With `goal.resume_policy = "auto"`, an `active` goal restored from a branch
 * keeps running instead of pausing with `recovered`: start the next goal turn
 * once the session is idle. Failures are reported, never thrown from a
 * `session_start` handler (the default `"recovered"` policy never triggers this).
 */
function maybeResumeAuto(pi: ExtensionAPI, ctx: ExtensionContext): void {
	try {
		if (goal === null || goal.status !== "active") return;
		const cfgNow = readConfig();
		if (cfgNow.resume_policy !== "auto") return;
		if (!ctx.isIdle()) return;
		tryStartGoalTurn(pi, ctx, cfgNow);
	} catch (error) {
		notifySafe(ctx, `Goal: cannot resume automatically: ${errorMessage(error)}`, "warning");
	}
}

/**
 * Restore `goal` from the session branch and mirror it back into the session
 * as a digest entry.
 *
 * `reason` is the trigger (`"startup"`/`"resume"`/… from `session_start`, or
 * `"tree"` for `/tree` navigation). The skip decision lives in
 * `shouldWriteDigest`: a redundant `{ goal: null }` digest is only skipped on a
 * plain process start/reopen, where pi2.nvim clears its own goal mirror; on
 * every branch or conversation change (`/tree`, fork, clone, new, reload,
 * unknown/missing reason) the digest is the only signal the frontend gets, so
 * it is always written.
 */
function rehydrate(pi: ExtensionAPI, ctx: ExtensionContext, reason: string | null | undefined): void {
	lastCtx = ctx;
	sessionEpoch += 1;
	resetRuntimeFlags();
	const now = Date.now();
	let writeDigest = true;
	try {
		const entries = ctx.sessionManager.getBranch();
		let restored = foldGoalFromEntries(entries, now);
		const cfgNow = readConfig();
		if (restored !== null && restored.status === "active" && cfgNow.resume_policy !== "auto") {
			restored = markRecovered(restored, now);
		}
		goal = restored;
		writeDigest = shouldWriteDigest({ goal, lastDigest: foldLastDigest(entries, now), reason });
	} catch (error) {
		// Unknown state (unreadable branch): always write, never guess.
		goal = null;
		writeDigest = true;
		notifySafe(ctx, `Goal: failed to restore session state: ${errorMessage(error)}`, "warning");
	}
	if (!writeDigest) {
		// Still refresh the status line/panel; only the session write is skipped.
		updateStatus(ctx);
		maybeResumeAuto(pi, ctx);
		return;
	}
	persistDigest(pi, ctx);
	maybeResumeAuto(pi, ctx);
}

/* ------------------------------------------------------------------ */
/* Command handlers                                                    */
/* ------------------------------------------------------------------ */

function generateGoalId(): string {
	try {
		return randomBytes(4).toString("hex");
	} catch {
		let id = "";
		while (id.length < 8) id += Math.floor(Math.random() * 16).toString(16);
		return id.slice(0, 8);
	}
}

function formatTurns(goalState: GoalState): string {
	return goalState.max_turns > 0
		? `${goalState.turns_used}/${goalState.max_turns}`
		: `${goalState.turns_used}/unlimited`;
}

function formatGoalSummary(goalState: GoalState): string {
	const spend = goalState.turn_usage ?? emptyTurnUsage();
	const wallUsed =
		goalState.wall_ms_used + (goalState.last_active_at > 0 ? Math.max(0, Date.now() - goalState.last_active_at) : 0);
	const budgetParts = [
		goalState.max_turns > 0 ? `turns ${formatTurns(goalState)}` : `turns ${goalState.turns_used}/unlimited`,
		`tokens ${formatTokenCount(spend.total_tokens)}/${
			goalState.max_tokens > 0 ? formatTokenCount(goalState.max_tokens) : "unlimited"
		}`,
		`cost ${formatCostUsd(spend.cost)}/${goalState.max_cost > 0 ? formatCostUsd(goalState.max_cost) : "unlimited"}`,
		`wall ${formatDurationMs(wallUsed)}/${
			goalState.max_wall_ms > 0 ? formatDurationMs(goalState.max_wall_ms) : "unlimited"
		}`,
	];
	const lines: string[] = [
		`Goal ${goalState.id}`,
		`Status: ${goalState.status}${goalState.paused_reason !== undefined ? ` (${goalState.paused_reason})` : ""}`,
		`Objective: ${goalState.objective}`,
		`Done when: ${goalState.done_when === "" ? "(unspecified)" : goalState.done_when}`,
		`Verify: ${goalState.verify === "" ? "(none)" : goalState.verify}`,
		`Turns used: ${formatTurns(goalState)}`,
		`Budget: ${budgetParts.join(" · ")}`,
		`Usage: ${formatTokenCount(spend.total_tokens)} tok · ${formatCostUsd(spend.cost)} · ${formatDurationMs(wallUsed)}`,
	];
	if (goalState.budget_hit !== undefined) {
		lines.push(`Budget hit: ${goalState.budget_hit}`);
	}
	const last = goalState.last_verdict;
	if (last !== undefined) {
		lines.push(`Last verdict: #${last.turn} ${last.verdict} — ${last.reason}`);
		lines.push(
			`  evidence: ${last.evidence.length > 0 ? last.evidence.join("; ") : "(none)"}`,
		);
		lines.push(`  progress: ${last.progress}`);
		if (last.next_step !== undefined) lines.push(`  next_step: ${last.next_step}`);
	}
	const usage = goalState.evaluator_usage;
	lines.push(
		`Evaluator usage: input=${usage.input_tokens} output=${usage.output_tokens} cost=${usage.cost}`,
	);
	return lines.join("\n");
}
function formatHistoryLine(record: GoalState["history"][number]): string {
	const reason = clipText(oneLine(record.reason), 200);
	const evidence =
		record.evidence.length > 0
			? clipText(record.evidence.map(oneLine).join("; "), 200)
			: "(none)";
	const next =
		record.next_step !== undefined
			? ` next_step: ${clipText(oneLine(record.next_step), 120)}`
			: "";
	return clipText(
		`#${record.turn} ${record.verdict} — ${reason} (progress=${record.progress}) evidence: ${evidence}${next}`,
		600,
	);
}

async function confirmReplace(ctx: ExtensionContext, existing: GoalState): Promise<boolean> {
	if (ctx.hasUI === false || typeof ctx.ui.confirm !== "function") {
		notifySafe(ctx, "Goal: cannot confirm replacing the existing goal without UI.", "warning");
		return false;
	}
	let confirmed: unknown;
	try {
		confirmed = await ctx.ui.confirm(
			"Replace existing goal?",
			`A goal is already ${existing.status}. Replace it and discard its history?`,
		);
	} catch (error) {
		notifySafe(ctx, `Goal: failed to confirm replacement: ${errorMessage(error)}`, "error");
		return false;
	}
	if (confirmed !== true) {
		notifySafe(ctx, "Goal replacement cancelled.", "info");
		return false;
	}
	return true;
}

async function confirmClear(ctx: ExtensionContext): Promise<boolean> {
	if (ctx.hasUI === false || typeof ctx.ui.confirm !== "function") {
		notifySafe(ctx, "Goal: cannot confirm clearing the goal without UI.", "warning");
		return false;
	}
	try {
		const confirmed = await ctx.ui.confirm(
			"Clear the active goal?",
			"This discards the current goal and its history.",
		);
		return confirmed === true;
	} catch (error) {
		notifySafe(ctx, `Goal: failed to confirm clear: ${errorMessage(error)}`, "error");
		return false;
	}
}

async function handleStart(
	pi: ExtensionAPI,
	ctx: ExtensionContext,
	cfg: GoalConfig,
	input: GoalInput,
): Promise<void> {
	const normalized = normalizeGoalInput(input, cfg);
	if (normalized.error !== undefined || normalized.value === undefined) {
		notifySafe(ctx, `Goal: ${normalized.error ?? "invalid goal input"}`, "error");
		return;
	}
	if (goal !== null) {
		const existing = goal;
		const replace = await confirmReplace(ctx, existing);
		if (!replace) return;
		// Re-read after the dialog: the goal may have been cleared or replaced
		// while it was open (a `/goal clear`, a `/tree` switch, another frontend).
		// Never overwrite something the user did not confirm replacing.
		if (goal === null || goal.id !== existing.id) {
			notifySafe(ctx, "Goal replacement aborted: the goal changed while confirming.", "warning");
			return;
		}
	}
	const latestCfg = readConfig();
	if (!latestCfg.enabled) {
		notifySafe(ctx, DISABLED_MESSAGE, "warning");
		return;
	}
	const previousGoalId = goal !== null ? goal.id : null;
	const now = Date.now();
	const record = createGoalRecord(normalized.value, now, generateGoalId());
	goal = record;
	persistState(pi, ctx);
	if (previousGoalId !== null) sendSupersededBoundary(pi, ctx, previousGoalId, record.id);
	if (previousGoalId !== null) cleanupGoalPlan(ctx, previousGoalId);
	const budget = record.max_turns > 0 ? `${record.max_turns} turns` : "unlimited";
	const budgets: string[] = [budget];
	if (record.max_tokens > 0) budgets.push(`max ${formatTokenCount(record.max_tokens)} tokens`);
	if (record.max_cost > 0) budgets.push(`max ${formatCostUsd(record.max_cost)}`);
	if (record.max_wall_ms > 0) budgets.push(`max ${formatDurationMs(record.max_wall_ms)}`);
	notifySafe(ctx, `Goal started (${record.id}, budget: ${budgets.join(" · ")}).`, "info");
	tryStartGoalTurn(pi, ctx, latestCfg);
}

function handlePause(pi: ExtensionAPI, ctx: ExtensionContext): void {
	if (goal === null) {
		notifySafe(ctx, "No goal in this session.", "error");
		return;
	}
	if (goal.status === "achieved") {
		notifySafe(ctx, "Goal is already achieved.", "error");
		return;
	}
	if (goal.status === "blocked") {
		notifySafe(ctx, "Goal is blocked and cannot be paused.", "error");
		return;
	}
	if (goal.status === "paused") {
		notifySafe(ctx, `Goal is already paused${goal.paused_reason !== undefined ? ` (${goal.paused_reason})` : ""}.`, "info");
		return;
	}
	goal = pauseGoal(goal, "user", Date.now());
	persistState(pi, ctx);
	notifySafe(ctx, "Goal paused.", "info");
}

function handleResume(pi: ExtensionAPI, ctx: ExtensionContext, cfg: GoalConfig): void {
	if (goal === null) {
		notifySafe(ctx, "No goal in this session.", "error");
		return;
	}
	const result = resumeGoal(goal, Date.now());
	if (result.error !== undefined || result.goal === undefined) {
		notifySafe(ctx, `Goal: ${result.error ?? "cannot resume goal"}`, "error");
		return;
	}
	goal = result.goal;
	persistState(pi, ctx);
	notifySafe(ctx, "Goal resumed.", "info");
	tryStartGoalTurn(pi, ctx, cfg);
}

async function handleClear(pi: ExtensionAPI, ctx: ExtensionContext): Promise<void> {
	if (goal === null) {
		notifySafe(ctx, "No goal in this session.", "info");
		return;
	}
	const confirmed = await confirmClear(ctx);
	if (!confirmed) return;
	if (goal === null) return;
	const previousGoalId = goal.id;
	goal = null;
	persistState(pi, ctx);
	cleanupGoalPlan(ctx, previousGoalId);
	sendSupersededBoundary(pi, ctx, previousGoalId, null);
	notifySafe(ctx, "Goal cleared.", "info");
}

async function handleEdit(
	pi: ExtensionAPI,
	ctx: ExtensionContext,
	cfg: GoalConfig,
): Promise<void> {
	if (goal === null) {
		notifySafe(ctx, "No goal in this session.", "error");
		return;
	}
	if (typeof ctx.ui.editor !== "function") {
		notifySafe(ctx, "Goal: editor is unavailable.", "error");
		return;
	}
	const prefill = JSON.stringify(
		{
			objective: goal.objective,
			done_when: goal.done_when,
			verify: goal.verify,
			turns: goal.max_turns,
			tokens: goal.max_tokens,
			cost: goal.max_cost,
			wall: goal.max_wall_ms,
		},
		null,
		2,
	);
	let edited: unknown;
	try {
		edited = await ctx.ui.editor("Edit goal (JSON)", prefill);
	} catch (error) {
		notifySafe(ctx, `Goal: failed to open editor: ${errorMessage(error)}`, "error");
		return;
	}
	if (edited === null || edited === undefined || typeof edited !== "string" || edited.trim() === "") {
		notifySafe(ctx, "Goal edit cancelled.", "info");
		return;
	}
	let raw: unknown;
	try {
		raw = JSON.parse(edited);
	} catch (error) {
		notifySafe(ctx, `Goal edit: invalid JSON: ${errorMessage(error)}`, "error");
		return;
	}
	const validated = validateGoalPatch(raw);
	if (validated.error !== undefined || validated.patch === undefined) {
		notifySafe(ctx, `Goal edit: ${validated.error ?? "invalid goal patch"}`, "error");
		return;
	}
	if (goal === null) {
		notifySafe(ctx, "No goal in this session.", "error");
		return;
	}
	const result = applyGoalEdit(goal, validated.patch, cfg, Date.now());
	if (result.error !== undefined || result.goal === undefined) {
		notifySafe(ctx, `Goal edit: ${result.error ?? "invalid goal input"}`, "error");
		return;
	}
	goal = result.goal;
	persistState(pi, ctx);
	notifySafe(ctx, "Goal edited.", "info");
}

function handleUpdate(
	pi: ExtensionAPI,
	ctx: ExtensionContext,
	cfg: GoalConfig,
	encoded: string,
): void {
	let decoded: string;
	try {
		decoded = Buffer.from(encoded, "base64url").toString("utf8");
	} catch (error) {
		notifySafe(ctx, `Goal update: invalid payload encoding: ${errorMessage(error)}`, "error");
		return;
	}
	let raw: unknown;
	try {
		raw = JSON.parse(decoded);
	} catch (error) {
		notifySafe(ctx, `Goal update: invalid JSON: ${errorMessage(error)}`, "error");
		return;
	}
	const validated = validateGoalPatch(raw);
	if (validated.error !== undefined || validated.patch === undefined) {
		notifySafe(ctx, `Goal update: ${validated.error ?? "invalid goal patch"}`, "error");
		return;
	}
	if (goal === null) {
		notifySafe(ctx, "No goal to edit", "error");
		return;
	}
	const result = applyGoalEdit(goal, validated.patch, cfg, Date.now());
	if (result.error !== undefined || result.goal === undefined) {
		notifySafe(ctx, `Goal update: ${result.error ?? "invalid goal input"}`, "error");
		return;
	}
	goal = result.goal;
	persistState(pi, ctx);
	notifySafe(ctx, "Goal updated.", "info");
}

async function handleCommand(
	pi: ExtensionAPI,
	args: string,
	ctx: ExtensionContext,
): Promise<void> {
	const cfg = readConfig();
	if (!cfg.enabled) {
		notifySafe(ctx, DISABLED_MESSAGE, "warning");
		return;
	}
	const command: GoalCommand = parseGoalCommand(args);
	switch (command.kind) {
		case "status":
			if (goal === null) notifySafe(ctx, "No goal in this session.", "info");
			else notifySafe(ctx, formatGoalSummary(goal), "info");
			return;
		case "history":
			if (goal === null) {
				notifySafe(ctx, "No goal in this session.", "info");
				return;
			}
			if (goal.history.length === 0) {
				notifySafe(ctx, "No goal verdict history yet.", "info");
				return;
			}
			notifySafe(ctx, goal.history.map(formatHistoryLine).join("\n"), "info");
			return;
		case "pause":
			handlePause(pi, ctx);
			return;
		case "resume":
			handleResume(pi, ctx, cfg);
			return;
		case "clear":
			await handleClear(pi, ctx);
			return;
		case "edit":
			await handleEdit(pi, ctx, cfg);
			return;
		case "update":
			handleUpdate(pi, ctx, cfg, command.encoded);
			return;
		case "start":
			await handleStart(pi, ctx, cfg, command.input);
			return;
		case "error":
			notifySafe(ctx, `Goal: ${command.error}`, "error");
			return;
	}
}

/* ------------------------------------------------------------------ */
/* Argument completions                                                */
/* ------------------------------------------------------------------ */

interface GoalCompletion {
	value: string;
	label: string;
}

const FLAG_COMPLETIONS: GoalCompletion[] = [
	{ value: "--done ", label: "--done " },
	{ value: "--turns ", label: "--turns " },
	{ value: "--tokens ", label: "--tokens " },
	{ value: "--cost ", label: "--cost " },
	{ value: "--time ", label: "--time " },
	{ value: "--verify ", label: "--verify " },
];

const SUBCOMMAND_COMPLETIONS: GoalCompletion[] = [
	{ value: "pause", label: "pause" },
	{ value: "resume", label: "resume" },
	{ value: "clear", label: "clear" },
	{ value: "edit", label: "edit" },
	{ value: "history", label: "history" },
	{ value: "status", label: "status" },
];

function getArgumentCompletions(prefix: string): GoalCompletion[] {
	const source = prefix.startsWith("--") ? FLAG_COMPLETIONS : SUBCOMMAND_COMPLETIONS;
	return source.filter((item) => item.value.startsWith(prefix));
}

/* ------------------------------------------------------------------ */
/* Extension entry point                                               */
/* ------------------------------------------------------------------ */

export default function goalExtension(pi: ExtensionAPI): void {
	// Handlers and the command are always registered: `readConfig()` is re-read
	// per event, so enabling the goal later does not need a new session and a
	// disabled extension can explain itself instead of silently doing nothing.
	pi.on("session_start", async (event, ctx) => {
		if (!readConfig().enabled) {
			clearInMemoryGoal();
			lastCtx = ctx;
			updateStatus(ctx);
			return;
		}
		// `startup`/`resume` may skip a redundant digest (the frontend cleared its
		// own mirror); `new`/`fork`/`reload`/missing must not.
		rehydrate(pi, ctx, eventReason(event));
	});

	pi.on("session_tree", async (_event, ctx) => {
		if (!readConfig().enabled) {
			clearInMemoryGoal();
			lastCtx = ctx;
			updateStatus(ctx);
			return;
		}
		// `/tree` navigation is a branch change: the digest is the only signal the
		// frontend gets, so this reason is never skippable.
		rehydrate(pi, ctx, "tree");
	});

	pi.on("agent_end", (event, ctx) => {
		lastCtx = ctx;
		const messages = Array.isArray(event?.messages) ? event.messages : [];
		let foundError = false;
		let oddUsage = false;
		// Accumulate BEFORE any early return: every run of the settle group —
		// including one that ends in error/abort — spent tokens/cost that the goal
		// must be charged for.
		const totals: TurnUsage = {
			input_tokens: 0,
			output_tokens: 0,
			cache_read: 0,
			cache_write: 0,
			cost: 0,
		};
		for (const raw of messages) {
			if (raw === null || typeof raw !== "object") continue;
			const message = raw as { role?: unknown; stopReason?: unknown; usage?: unknown };
			if (message.role !== "assistant") continue;
			if (message.stopReason === "error") foundError = true;
			const parsed = readMessageUsage(message.usage);
			if (parsed === null) {
				oddUsage = true;
				continue;
			}
			if (parsed.odd) oddUsage = true;
			totals.input_tokens += parsed.usage.input_tokens;
			totals.output_tokens += parsed.usage.output_tokens;
			totals.cache_read += parsed.usage.cache_read;
			totals.cache_write += parsed.usage.cache_write;
			totals.cost += parsed.usage.cost;
		}
		lastRunError = foundError;
		addPendingUsage(totals);
		if (oddUsage && !turnUsageWarned) {
			turnUsageWarned = true;
			notifySafe(
				ctx,
				"Goal: an assistant message reported no usable usage; its spend counts as zero.",
				"warning",
			);
		}
	});

	pi.on("agent_settled", (event, ctx) => {
		lastCtx = ctx;
		const aborted = event?.aborted === true;
		const error = lastRunError;
		lastRunError = false;
		// Ownership is decided in `handleSettled` from the persisted
		// `pi2_goal_turn` marker. Enqueue and return: a settle that arrives while
		// an evaluation is in flight waits for the drain instead of being dropped.
		enqueueSettle({ marker: readGoalTurnMarker(ctx), aborted, error });
		void drainSettles(pi);
	});

	// Scope isolation + transient plan injection: `context_with_system` owns
	// the messages as-is after pi restored the prompt/tool state, so dropping
	// stale `pi2_goal_turn` messages and appending one tail plan note keeps
	// the cached prefix intact — `context` would run `restoreSystemMessages`
	// and break it (same reasoning as `extensions/progress-updates.ts`).
	// Only goal-turn custom messages are ever dropped (see
	// `filterStaleGoalTurnMessages`); the plan body must never be persisted
	// (the `pi2_goal_turn` marker is replayed for the rest of the session),
	// so it is appended as one tail user-role note per request instead. The
	// filter runs even while disabled (goal is null then, so every goal turn
	// is stale). On an older pi without this hook the registration or the
	// handler throws and we degrade to "no note, no filter" silently.
	try {
		if (typeof pi.on === "function") {
			pi.on("context_with_system", (event, ctx) => {
				try {
					if (!Array.isArray(event?.messages)) return undefined;
					let messages = filterStaleGoalTurnMessages(event.messages, goal?.id ?? null);
					const note = planNoteFor(ctx ?? lastCtx);
					if (note !== null) {
						messages = [
							...messages,
							{ role: "user" as const, content: note, timestamp: Date.now() },
						];
					}
					return messages === event.messages ? undefined : { messages };
				} catch {
					// Filtering/plan injection are enhancements: never break an LLM request.
					return undefined;
				}
			});
		}
	} catch {
		// Older pi without `context_with_system`: no injection, no noise.
	}

	pi.registerCommand("goal", {
		description: "Manage an autonomous goal loop (start with /goal <objective>, then status/history/pause/resume/edit/clear)",
		getArgumentCompletions,
		handler: async (args, ctx) => {
			lastCtx = ctx;
			try {
				await handleCommand(pi, args, ctx);
			} catch (error) {
				notifySafe(ctx, `Goal command failed: ${errorMessage(error)}`, "error");
			}
		},
	});
}

