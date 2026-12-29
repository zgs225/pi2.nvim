/**
 * Hermetic unit tests for `extensions/goal-core.ts`.
 *
 * No pi process, no provider, no filesystem, no network: every assertion below
 * exercises pure data transformation. Run with
 * `node --test extensions/goal-core.test.ts`.
 */

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import {
	DEFAULT_GOAL_CONFIG,
	activeWallMs,
	addTurnUsage,
	applyEvaluatorFailure,
	applyGoalEdit,
	applyVerdict,
	applyVerdicts,
	beginActive,
	beginGoalTurn,
	budgetExceeded,
	buildEvaluatorPrompt,
	buildGoalSupersededPrompt,
	buildGoalTurnPrompt,
	buildVerdictLedger,
	createGoalRecord,
	emptyTurnUsage,
	extractPlanGoalId,
	extractTurnEvidence,
	findGoalTurnMarker,
	filterStaleGoalTurnMessages,
	foldGoalFromEntries,
	foldLastDigest,
	formatBudgetSummary,
	formatCostUsd,
	formatDurationMs,
	formatTokenCount,
	freezeActive,
	goalTurnMessageGoalId,
	goalTurnOwnership,
	isGoalTurnMessage,
	MAX_LEDGER_CHARS,
	makeVerdictRecord,
	markRecovered,
	normalizeGoalInput,
	ownedPlanText,
	parseDurationArg,
	parseEvaluatorVerdict,
	parseGoalCommand,
	parseGoalConfig,
	pauseGoal,
	resolveRuntimeConfig,
	resumeGoal,
	shouldWriteDigest,
	validateGoalPatch,
	type EvaluatorVerdict,
	type GoalConfig,
	type GoalInput,
	type GoalState,
	type NormalizedGoalInput,
	type TurnEvidence,
	type TurnUsage,
	type VerdictKind,
	type VerdictRecord,
} from "./goal-core.ts";

/* ------------------------------------------------------------------ */
/* Helpers                                                             */
/* ------------------------------------------------------------------ */

function makeCfg(overrides: Partial<GoalConfig> = {}): GoalConfig {
	return {
		...DEFAULT_GOAL_CONFIG,
		evaluator: { ...DEFAULT_GOAL_CONFIG.evaluator },
		...overrides,
	};
}

const CFG = makeCfg();

function normalized(overrides: Partial<NormalizedGoalInput> = {}): NormalizedGoalInput {
	return {
		objective: "ship the feature",
		done_when: "tests pass",
		verify: "npm test",
		turns: 100,
		...overrides,
	};
}

function makeGoal(overrides: Partial<GoalState> = {}): GoalState {
	return {
		...createGoalRecord(normalized(), 1_000, "goal-1"),
		...overrides,
	};
}

function ev(kind: VerdictKind, overrides: Partial<EvaluatorVerdict> = {}): EvaluatorVerdict {
	return {
		verdict: kind,
		reason: "because",
		evidence: kind === "done" ? ["npm test exited 0"] : [],
		progress: kind !== "blocked",
		...overrides,
	};
}

function vr(kind: VerdictKind, overrides: Partial<EvaluatorVerdict> = {}): VerdictRecord {
	return makeVerdictRecord(0, ev(kind, overrides), 0);
}

/* ------------------------------------------------------------------ */
/* Config                                                              */
/* ------------------------------------------------------------------ */

test("DEFAULT_GOAL_CONFIG matches the frozen defaults", () => {
	assert.deepEqual(DEFAULT_GOAL_CONFIG, {
		enabled: true,
		default_turns: 100,
		max_tokens: 0,
		max_cost: 0,
		max_wall_ms: 0,
		no_progress_limit: 3,
		evaluator: { model: null, thinking_level: "low" },
		evaluator_max_chars: 20000,
		evaluator_timeout_ms: 120000,
		verify_timeout_ms: 120000,
		verify_max_output_bytes: 8192,
		stop_policy: { command: "", timeout_ms: 30000 },
		resume_policy: "recovered",
	});
});

test("parseGoalConfig: missing or non-object input yields fresh defaults", () => {
	for (const raw of [undefined, null, "str", 42, [], true]) {
		const cfg = parseGoalConfig(raw);
		assert.deepEqual(cfg, DEFAULT_GOAL_CONFIG);
		assert.notStrictEqual(cfg, DEFAULT_GOAL_CONFIG);
		assert.notStrictEqual(cfg.evaluator, DEFAULT_GOAL_CONFIG.evaluator);
	}
});

test("parseGoalConfig: valid overrides are kept", () => {
	const cfg = parseGoalConfig({
		enabled: false,
		default_turns: 0,
		max_tokens: 2_000_000,
		max_cost: 5.5,
		max_wall_ms: 7_200_000,
		no_progress_limit: 0,
		evaluator: { model: "gpt-4o", thinking_level: "high" },
		evaluator_max_chars: 500,
		evaluator_timeout_ms: 5000,
		verify_timeout_ms: 1000,
		verify_max_output_bytes: 1024,
	});
	assert.deepEqual(cfg, {
		enabled: false,
		default_turns: 0,
		max_tokens: 2_000_000,
		max_cost: 5.5,
		max_wall_ms: 7_200_000,
		no_progress_limit: 0,
		evaluator: { model: "gpt-4o", thinking_level: "high" },
		evaluator_max_chars: 500,
		evaluator_timeout_ms: 5000,
		verify_timeout_ms: 1000,
		verify_max_output_bytes: 1024,
		stop_policy: { command: "", timeout_ms: 30000 },
		resume_policy: "recovered",
	});
});

test("parseGoalConfig: budget limits accept 0 / fractional cost and reject unusable values", () => {
	assert.equal(parseGoalConfig({ max_tokens: 0 }).max_tokens, 0);
	assert.equal(parseGoalConfig({ max_tokens: 2_000_000 }).max_tokens, 2_000_000);
	// A fractional cost is the point of `numOr`: `intOr` would drop it.
	assert.equal(parseGoalConfig({ max_cost: 5.25 }).max_cost, 5.25);
	assert.equal(parseGoalConfig({ max_cost: 0.001 }).max_cost, 0.001);
	assert.equal(parseGoalConfig({ max_wall_ms: 7_200_000 }).max_wall_ms, 7_200_000);

	for (const raw of [1.5, -1, Number.NaN, Infinity, "2000", null]) {
		assert.equal(parseGoalConfig({ max_tokens: raw }).max_tokens, 0, `max_tokens ${String(raw)}`);
		assert.equal(parseGoalConfig({ max_wall_ms: raw }).max_wall_ms, 0, `max_wall_ms ${String(raw)}`);
	}
	for (const raw of [-0.01, Number.NaN, Infinity, "5", null]) {
		assert.equal(parseGoalConfig({ max_cost: raw }).max_cost, 0, `max_cost ${String(raw)}`);
	}
});

test("parseGoalConfig: wrong types and out-of-range values fall back", () => {
	const cfg = parseGoalConfig({
		enabled: "false",
		default_turns: -1,
		no_progress_limit: 1.5,
		evaluator: { model: "", thinking_level: "" },
		evaluator_max_chars: 0,
		evaluator_timeout_ms: 0,
		verify_timeout_ms: "1000",
		verify_max_output_bytes: -5,
	});
	assert.deepEqual(cfg, DEFAULT_GOAL_CONFIG);

	const cfg2 = parseGoalConfig({
		default_turns: NaN,
		no_progress_limit: Infinity,
		evaluator: "nope",
		evaluator_max_chars: 10.5,
		evaluator_timeout_ms: -1,
		verify_timeout_ms: -1,
	});
	assert.deepEqual(cfg2, DEFAULT_GOAL_CONFIG);

	const cfg3 = parseGoalConfig({ evaluator: { model: 42, thinking_level: null } });
	assert.deepEqual(cfg3.evaluator, DEFAULT_GOAL_CONFIG.evaluator);
});

test("parseGoalConfig: default_turns accepts 0 and has no hard cap; model/thinking trim", () => {
	assert.equal(parseGoalConfig({ default_turns: 0 }).default_turns, 0);
	assert.equal(parseGoalConfig({ default_turns: 1_000_000 }).default_turns, 1_000_000);
	const cfg = parseGoalConfig({ evaluator: { model: "  claude-sonnet  ", thinking_level: "  medium  " } });
	assert.deepEqual(cfg.evaluator, { model: "claude-sonnet", thinking_level: "medium" });
	assert.equal(parseGoalConfig({ evaluator: { model: "   " } }).evaluator.model, null);
	assert.equal(parseGoalConfig({ default_turns: 0 }).no_progress_limit, 3);
});

/* ------------------------------------------------------------------ */
/* resolveRuntimeConfig                                                */
/* ------------------------------------------------------------------ */

test("resolveRuntimeConfig: env unset keeps the stock defaults, enabled", () => {
	const cfg = resolveRuntimeConfig({ envSet: false, readError: "ENOENT", raw: null, lastGood: null });
	assert.deepEqual(cfg, DEFAULT_GOAL_CONFIG);
	assert.notStrictEqual(cfg, DEFAULT_GOAL_CONFIG);
	assert.equal(cfg.enabled, true);
});

test("resolveRuntimeConfig: read error with no last-good fails closed", () => {
	const cfg = resolveRuntimeConfig({ envSet: true, readError: "ENOENT: no such file", raw: null, lastGood: null });
	assert.equal(cfg.enabled, false);
	assert.deepEqual({ ...cfg, enabled: true }, DEFAULT_GOAL_CONFIG);
});

test("resolveRuntimeConfig: unreadable file reuses the last good config", () => {
	const lastGood = makeCfg({ default_turns: 7, enabled: false });
	for (const input of [
		{ envSet: true, readError: "EACCES", raw: null, lastGood },
		{ envSet: true, readError: null, raw: null, lastGood },
	]) {
		const cfg = resolveRuntimeConfig(input);
		assert.deepEqual(cfg, lastGood);
		assert.notStrictEqual(cfg, lastGood);
		assert.notStrictEqual(cfg.evaluator, lastGood.evaluator);
	}
});

test("resolveRuntimeConfig: invalid JSON falls back to last-good, else fails closed", () => {
	const lastGood = makeCfg({ default_turns: 11 });
	assert.deepEqual(resolveRuntimeConfig({ envSet: true, readError: null, raw: "{not json", lastGood }), lastGood);
	const closed = resolveRuntimeConfig({ envSet: true, readError: null, raw: "{not json", lastGood: null });
	assert.equal(closed.enabled, false);
	assert.equal(closed.default_turns, DEFAULT_GOAL_CONFIG.default_turns);
});

test("resolveRuntimeConfig: valid JSON is parsed tolerantly", () => {
	const cfg = resolveRuntimeConfig({
		envSet: true,
		readError: null,
		raw: JSON.stringify({ enabled: false, default_turns: 5, evaluator: { model: "p/m" } }),
		lastGood: makeCfg({ default_turns: 99 }),
	});
	assert.equal(cfg.enabled, false);
	assert.equal(cfg.default_turns, 5);
	assert.equal(cfg.evaluator.model, "p/m");
	assert.equal(cfg.evaluator.thinking_level, DEFAULT_GOAL_CONFIG.evaluator.thinking_level);

	assert.deepEqual(
		resolveRuntimeConfig({ envSet: true, readError: null, raw: "null", lastGood: null }),
		DEFAULT_GOAL_CONFIG,
	);
});

/* ------------------------------------------------------------------ */
/* normalizeGoalInput                                                  */
/* ------------------------------------------------------------------ */

test("normalizeGoalInput: defaults, trims, multiline objective", () => {
	const result = normalizeGoalInput(
		{ objective: "  line one\nline two  ", done_when: "  tests green  ", verify: "  npm test  " },
		CFG,
	);
	assert.deepEqual(result, {
		value: {
			objective: "line one\nline two",
			done_when: "tests green",
			verify: "npm test",
			turns: 100,
			tokens: 0,
			cost: 0,
			wall: 0,
		},
	});
});

test("normalizeGoalInput: omitted done_when/verify become empty; default turns from cfg", () => {
	const cfg = makeCfg({ default_turns: 7 });
	const result = normalizeGoalInput({ objective: "do it" }, cfg);
	assert.deepEqual(result, {
		value: { objective: "do it", done_when: "", verify: "", turns: 7, tokens: 0, cost: 0, wall: 0 },
	});
});

test("normalizeGoalInput: budget limits are validated and normalized", () => {
	const ok = normalizeGoalInput(
		{ objective: "x", turns: 5, tokens: 2_000_000, cost: 5.5, wall: 7_200_000 },
		CFG,
	);
	assert.equal(ok.error, undefined);
	assert.deepEqual(ok.value, {
		objective: "x",
		done_when: "",
		verify: "",
		turns: 5,
		tokens: 2_000_000,
		cost: 5.5,
		wall: 7_200_000,
	});

	for (const bad of [1.5, -1, Number.NaN, Infinity, "100"]) {
		assert.equal(
			normalizeGoalInput({ objective: "x", tokens: bad }, CFG).error,
			"tokens must be a non-negative integer",
			`tokens ${String(bad)}`,
		);
		assert.equal(
			normalizeGoalInput({ objective: "x", wall: bad }, CFG).error,
			"wall must be a non-negative integer (milliseconds)",
			`wall ${String(bad)}`,
		);
	}
	for (const bad of [-0.5, Number.NaN, Infinity, "5"]) {
		assert.equal(
			normalizeGoalInput({ objective: "x", cost: bad }, CFG).error,
			"cost must be a non-negative number",
			`cost ${String(bad)}`,
		);
	}
});

test("normalizeGoalInput: turns 0 and large values accepted; explicit 0 overrides default", () => {
	assert.equal(normalizeGoalInput({ objective: "x", turns: 0 }, CFG).value?.turns, 0);
	assert.equal(normalizeGoalInput({ objective: "x", turns: 123456 }, CFG).value?.turns, 123456);
});

test("normalizeGoalInput: bounds at exactly 20000/4000/2000 accepted, one over rejected", () => {
	const ok = normalizeGoalInput(
		{
			objective: `  ${"o".repeat(20000)}  `,
			done_when: "d".repeat(4000),
			verify: "v".repeat(2000),
		},
		CFG,
	);
	assert.equal(ok.error, undefined);
	assert.equal(ok.value?.objective.length, 20000);
	assert.equal(ok.value?.done_when.length, 4000);
	assert.equal(ok.value?.verify.length, 2000);

	assert.ok(normalizeGoalInput({ objective: "o".repeat(20001) }, CFG).error);
	assert.ok(normalizeGoalInput({ objective: "x", done_when: "d".repeat(4001) }, CFG).error);
	assert.ok(normalizeGoalInput({ objective: "x", verify: "v".repeat(2001) }, CFG).error);
});

test("normalizeGoalInput: the long markdown fixture is accepted verbatim", () => {
	const fixture = readFileSync(new URL("./fixtures/goal-long-prompt.md", import.meta.url), "utf8");
	const trimmed = fixture.trim();
	assert.equal(trimmed.length, 9029);
	const result = normalizeGoalInput({ objective: trimmed }, CFG);
	assert.equal(result.error, undefined);
	assert.equal(result.value?.objective, trimmed);
});

test("normalizeGoalInput: objective required and must be a non-empty string", () => {
	assert.ok(normalizeGoalInput({}, CFG).error);
	assert.ok(normalizeGoalInput({ objective: "   " }, CFG).error);
	assert.ok(normalizeGoalInput({ objective: 42 }, CFG).error);
	assert.ok(normalizeGoalInput({ objective: null }, CFG).error);
	assert.ok(normalizeGoalInput(null as unknown as GoalInput, CFG).error);
	assert.ok(normalizeGoalInput([] as unknown as GoalInput, CFG).error);
});

test("normalizeGoalInput: wrong types for done_when/verify/turns rejected", () => {
	assert.ok(normalizeGoalInput({ objective: "x", done_when: 5 }, CFG).error);
	assert.ok(normalizeGoalInput({ objective: "x", verify: false }, CFG).error);
	assert.ok(normalizeGoalInput({ objective: "x", turns: "5" }, CFG).error);
	assert.ok(normalizeGoalInput({ objective: "x", turns: -1 }, CFG).error);
	assert.ok(normalizeGoalInput({ objective: "x", turns: 1.5 }, CFG).error);
	assert.ok(normalizeGoalInput({ objective: "x", turns: NaN }, CFG).error);
	assert.ok(normalizeGoalInput({ objective: "x", turns: Infinity }, CFG).error);
	assert.ok(normalizeGoalInput({ objective: "x", turns: null }, CFG).error);
});

test("normalizeGoalInput: NUL bytes rejected in every string field", () => {
	assert.ok(normalizeGoalInput({ objective: "bad\u0000obj" }, CFG).error);
	assert.ok(normalizeGoalInput({ objective: "x", done_when: "bad\u0000" }, CFG).error);
	assert.ok(normalizeGoalInput({ objective: "x", verify: "bad\u0000" }, CFG).error);
});

/* ------------------------------------------------------------------ */
/* validateGoalPatch                                                   */
/* ------------------------------------------------------------------ */

test("validateGoalPatch: rejects non-objects, empty objects and unknown keys", () => {
	assert.ok(validateGoalPatch(null).error);
	assert.ok(validateGoalPatch(undefined).error);
	assert.ok(validateGoalPatch("x").error);
	assert.ok(validateGoalPatch([]).error);
	assert.ok(validateGoalPatch({}).error);
	const unknown = validateGoalPatch({ objective: "x", extra: 1 });
	assert.ok(unknown.error);
	assert.match(unknown.error ?? "", /extra/);
});

test("validateGoalPatch: field types validated", () => {
	assert.ok(validateGoalPatch({ objective: 1 }).error);
	assert.ok(validateGoalPatch({ done_when: null }).error);
	assert.ok(validateGoalPatch({ verify: [] }).error);
	assert.ok(validateGoalPatch({ turns: "5" }).error);
	assert.ok(validateGoalPatch({ turns: -1 }).error);
	assert.ok(validateGoalPatch({ turns: 1.5 }).error);
	assert.ok(validateGoalPatch({ turns: NaN }).error);
	assert.ok(validateGoalPatch({ turns: Infinity }).error);
});

test("validateGoalPatch: returns only provided fields, turns 0 allowed", () => {
	assert.deepEqual(validateGoalPatch({ objective: "x" }), { patch: { objective: "x" } });
	assert.deepEqual(
		validateGoalPatch({ objective: "x", done_when: "y", verify: "z", turns: 0 }),
		{ patch: { objective: "x", done_when: "y", verify: "z", turns: 0 } },
	);
});

/* ------------------------------------------------------------------ */
/* parseGoalCommand                                                    */
/* ------------------------------------------------------------------ */

test("parseGoalCommand: empty args → status; bare subcommands map to kinds", () => {
	assert.deepEqual(parseGoalCommand(""), { kind: "status" });
	assert.deepEqual(parseGoalCommand("   \n\t "), { kind: "status" });
	for (const kind of ["status", "history", "pause", "resume", "clear", "edit"] as const) {
		assert.deepEqual(parseGoalCommand(kind), { kind });
		assert.deepEqual(parseGoalCommand(`  ${kind}  `), { kind });
	}
});

test("parseGoalCommand: subcommands with extra arguments error", () => {
	for (const kind of ["status", "history", "pause", "resume", "clear", "edit"]) {
		const parsed = parseGoalCommand(`${kind} extra`);
		assert.equal(parsed.kind, "error");
		assert.match((parsed as { error: string }).error, new RegExp(kind));
	}
});

test("parseGoalCommand: __update parses a single base64url payload", () => {
	assert.deepEqual(parseGoalCommand("__update abc_def-123"), { kind: "update", encoded: "abc_def-123" });
	assert.equal(parseGoalCommand("__update").kind, "error");
	assert.equal(parseGoalCommand("__update   ").kind, "error");
	assert.equal(parseGoalCommand("__update abc def").kind, "error");
	assert.equal(parseGoalCommand("__update not*base64").kind, "error");
});

test("parseGoalCommand: start parses positional objective and flags anywhere", () => {
	const parsed = parseGoalCommand("fix the bug --done 'tests pass' --turns 5 --verify \"npm test\"");
	assert.deepEqual(parsed, {
		kind: "start",
		input: { objective: "fix the bug", done_when: "tests pass", turns: 5, verify: "npm test" },
	});
	const interleaved = parseGoalCommand("fix --turns 5 the --verify=bun\\ test bug");
	assert.deepEqual(interleaved, {
		kind: "start",
		input: { objective: "fix the bug", turns: 5, verify: "bun test" },
	});
});

test("parseGoalCommand: --flag=VALUE forms and empty values", () => {
	assert.deepEqual(parseGoalCommand('--done="all green" --turns=0 --verify="npm test" do thing'), {
		kind: "start",
		input: { objective: "do thing", done_when: "all green", turns: 0, verify: "npm test" },
	});
	assert.deepEqual(parseGoalCommand("--done=green --turns=0 --verify=test do thing"), {
		kind: "start",
		input: { objective: "do thing", done_when: "green", turns: 0, verify: "test" },
	});
	assert.deepEqual(parseGoalCommand("x --done= --verify="), {
		kind: "start",
		input: { objective: "x", done_when: "", verify: "" },
	});
});

test("parseGoalCommand: quotes and backslash escapes", () => {
	assert.deepEqual(parseGoalCommand('fix --done "say \\"hi\\" and \\\\ slash"'), {
		kind: "start",
		input: { objective: "fix", done_when: 'say "hi" and \\ slash' },
	});
	assert.deepEqual(parseGoalCommand("fix --done 'tests pass; keep \\ literal'"), {
		kind: "start",
		input: { objective: "fix", done_when: "tests pass; keep \\ literal" },
	});
	assert.deepEqual(parseGoalCommand('"--quoted-flag" thing'), {
		kind: "start",
		input: { objective: "--quoted-flag thing" },
	});
	assert.deepEqual(parseGoalCommand('"edit"'), { kind: "start", input: { objective: "edit" } });
});

test("parseGoalCommand: unclosed quotes error", () => {
	assert.equal(parseGoalCommand('fix --done "oops').kind, "error");
	assert.equal(parseGoalCommand("fix --done 'oops").kind, "error");
});

test("parseGoalCommand: unknown -- tokens are objective text; missing/invalid known-flag values error", () => {
	assert.deepEqual(parseGoalCommand("fix --wat 1"), {
		kind: "start",
		input: { objective: "fix --wat 1" },
	});
	assert.deepEqual(parseGoalCommand("fix --wat=1"), {
		kind: "start",
		input: { objective: "fix --wat=1" },
	});
	assert.equal(parseGoalCommand("fix --turns").kind, "error");
	assert.equal(parseGoalCommand("fix --done").kind, "error");
	assert.equal(parseGoalCommand("fix --verify").kind, "error");
	assert.equal(parseGoalCommand("fix --done --turns 5").kind, "error");
	assert.equal(parseGoalCommand('fix --done "--literal-value"').kind, "start");
	assert.equal(parseGoalCommand("fix --turns abc").kind, "error");
	assert.equal(parseGoalCommand("fix --turns -1").kind, "error");
	assert.equal(parseGoalCommand("fix --turns 1.5").kind, "error");
	assert.equal(parseGoalCommand("fix --turns=").kind, "error");
	assert.equal(parseGoalCommand("fix --turns 99999999999999999999").kind, "error");
});

test("parseGoalCommand: flags-only input yields raw start with empty objective", () => {
	const parsed = parseGoalCommand("--turns 5 --done ok");
	assert.deepEqual(parsed, { kind: "start", input: { objective: "", done_when: "ok", turns: 5 } });
});

test("parseGoalCommand: multiline markdown keeps bare -- tokens and verbatim whitespace", () => {
	const md = [
		"# Title",
		"",
		"```text",
		"run --vad-only --input a.wav --output b.wav",
		"  indented   line",
		"```",
		"",
		"tail  line",
	].join("\n");
	const parsed = parseGoalCommand(md);
	assert.equal(parsed.kind, "start");
	if (parsed.kind === "start") assert.equal(parsed.input.objective, md.trim());
});

test("parseGoalCommand: -- ends flag parsing and is not part of the objective", () => {
	assert.deepEqual(parseGoalCommand("--turns 5 -- fix --done x"), {
		kind: "start",
		input: { objective: "fix --done x", turns: 5 },
	});
	assert.deepEqual(parseGoalCommand("fix --turns 5 -- --verify=bun test bug"), {
		kind: "start",
		input: { objective: "fix --verify=bun test bug", turns: 5 },
	});
});

test("parseGoalCommand: the long markdown fixture round-trips into both prompts whole", () => {
	const fixture = readFileSync(new URL("./fixtures/goal-long-prompt.md", import.meta.url), "utf8");
	const parsed = parseGoalCommand(fixture);
	assert.equal(parsed.kind, "start");
	if (parsed.kind !== "start") return;
	assert.equal(parsed.input.objective, fixture.trim());
	assert.equal(normalizeGoalInput(parsed.input, CFG).error, undefined);
	const goal = createGoalRecord(normalized({ objective: parsed.input.objective as string, done_when: "", verify: "" }), 1_000, "goal-fixture");
	const tailLine = "按上述推荐项确认后，我就按第 4 节启动实现与验证。";
	const turnPrompt = buildGoalTurnPrompt(goal, CFG);
	assert.ok(turnPrompt.includes("voice-dictate"), "head of the fixture reaches the goal turn prompt");
	assert.ok(turnPrompt.includes(tailLine), "tail of the fixture reaches the goal turn prompt");
	assert.ok(turnPrompt.length <= 24000, `turn prompt length ${turnPrompt.length}`);
	const { systemPrompt, userPrompt } = buildEvaluatorPrompt(
		goal,
		{ assistant_text: "", tool_summary: "", tool_calls: 0, tool_results: 0 },
		CFG,
	);
	assert.ok((systemPrompt + userPrompt).includes(tailLine), "tail of the fixture reaches the evaluator prompt");
	assert.ok(systemPrompt.length + userPrompt.length <= 20000, `evaluator length ${systemPrompt.length + userPrompt.length}`);
});

/* ------------------------------------------------------------------ */
/* createGoalRecord / applyGoalEdit                                    */
/* ------------------------------------------------------------------ */

test("createGoalRecord: creates a fresh active goal", () => {
	const goal = createGoalRecord(normalized(), 1234, "g-abc");
	assert.deepEqual(goal, {
		v: 1,
		id: "g-abc",
		objective: "ship the feature",
		done_when: "tests pass",
		verify: "npm test",
		max_turns: 100,
		turns_used: 0,
		max_tokens: 0,
		max_cost: 0,
		max_wall_ms: 0,
		no_progress_streak: 0,
		evaluator_failures: 0,
		status: "active",
		created_at: 1234,
		updated_at: 1234,
		history: [],
		evaluator_usage: { input_tokens: 0, output_tokens: 0, cost: 0 },
		turn_usage: {
			input_tokens: 0,
			output_tokens: 0,
			cache_read: 0,
			cache_write: 0,
			total_tokens: 0,
			cost: 0,
		},
		wall_ms_used: 0,
		// A new goal is active: its wall clock runs from `now`.
		last_active_at: 1234,
	});
});

test("createGoalRecord: initializes the budgets from the normalized input", () => {
	const goal = createGoalRecord(
		normalized({ turns: 5, tokens: 1_000_000, cost: 2.5, wall: 600_000 }),
		10,
		"g-budget",
	);
	assert.equal(goal.max_turns, 5);
	assert.equal(goal.max_tokens, 1_000_000);
	assert.equal(goal.max_cost, 2.5);
	assert.equal(goal.max_wall_ms, 600_000);
	assert.deepEqual(goal.turn_usage, {
		input_tokens: 0,
		output_tokens: 0,
		cache_read: 0,
		cache_write: 0,
		total_tokens: 0,
		cost: 0,
	});
	assert.equal(goal.wall_ms_used, 0);
	assert.equal(goal.last_active_at, 10);
	assert.equal(goal.budget_hit, undefined);
});

test("applyGoalEdit: updates fields, preserves counters/status/history/usage, normalizes", () => {
	const record: VerdictRecord = makeVerdictRecord(1, ev("continue", { reason: "keep going" }), 500);
	const goal: GoalState = {
		...makeGoal({ turns_used: 2, no_progress_streak: 1, evaluator_failures: 1, status: "paused", paused_reason: "user" }),
		history: [record],
		last_verdict: record,
		evaluator_usage: { input_tokens: 10, output_tokens: 20, cost: 0.5 },
	};
	const result = applyGoalEdit(
		goal,
		{ objective: "  new objective  ", done_when: "  new done  ", verify: "  new verify  " },
		CFG,
		9_000,
	);
	assert.equal(result.error, undefined);
	const next = result.goal as GoalState;
	assert.equal(next.id, "goal-1");
	assert.equal(next.objective, "new objective");
	assert.equal(next.done_when, "new done");
	assert.equal(next.verify, "new verify");
	assert.equal(next.max_turns, 100);
	assert.equal(next.turns_used, 2);
	assert.equal(next.no_progress_streak, 1);
	assert.equal(next.evaluator_failures, 1);
	assert.equal(next.status, "paused");
	assert.equal(next.paused_reason, "user");
	assert.equal(next.created_at, 1_000);
	assert.equal(next.updated_at, 9_000);
	assert.deepEqual(next.history, goal.history);
	assert.deepEqual(next.last_verdict, goal.last_verdict);
	assert.deepEqual(next.evaluator_usage, goal.evaluator_usage);
	assert.equal(goal.objective, "ship the feature");
});

test("applyGoalEdit: turns patch changes max_turns; omitted keeps it; 0 allowed", () => {
	assert.equal(applyGoalEdit(makeGoal(), { turns: 0 }, CFG, 50).goal?.max_turns, 0);
	assert.equal(applyGoalEdit(makeGoal({ max_turns: 7 }), { objective: "x" }, CFG, 50).goal?.max_turns, 7);
});

test("applyGoalEdit: achieved/blocked goals stay in their status", () => {
	for (const status of ["achieved", "blocked"] as const) {
		const goal = makeGoal({ status });
		const edited = applyGoalEdit(goal, { objective: "edited" }, CFG, 77).goal;
		assert.equal(edited?.status, status);
		assert.equal(edited?.objective, "edited");
		assert.equal(edited?.updated_at, 77);
	}
});

test("applyGoalEdit: invalid patches error without mutating", () => {
	const goal = makeGoal();
	assert.ok(applyGoalEdit(goal, { objective: "   " }, CFG, 50).error);
	assert.ok(applyGoalEdit(goal, { turns: -1 }, CFG, 50).error);
	assert.ok(applyGoalEdit(goal, { turns: "5" }, CFG, 50).error);
	assert.ok(applyGoalEdit(goal, { verify: 5 }, CFG, 50).error);
	assert.ok(applyGoalEdit(goal, { objective: "x", extra: true } as unknown as GoalInput, CFG, 50).error);
	assert.deepEqual(goal, makeGoal());
});

/* ------------------------------------------------------------------ */
/* applyVerdict                                                        */
/* ------------------------------------------------------------------ */

test("applyVerdict: done → achieved/stop, records verdict, resets failures", () => {
	const goal = makeGoal({ turns_used: 3, evaluator_failures: 1 });
	const verdict = vr("done", { reason: "all tests pass", evidence: ["npm test exited 0"] });
	const result = applyVerdict(goal, verdict, CFG, 5_000);
	assert.equal(result.next, "stop");
	assert.equal(result.goal.status, "achieved");
	assert.equal(result.goal.paused_reason, undefined);
	assert.equal("paused_reason" in result.goal, false);
	assert.equal(result.goal.evaluator_failures, 0);
	assert.equal(result.goal.updated_at, 5_000);
	assert.equal(result.goal.last_verdict?.turn, 3);
	assert.equal(result.goal.last_verdict?.verdict, "done");
	assert.equal(result.goal.last_verdict?.at, 5_000);
	assert.deepEqual(result.goal.history, [result.goal.last_verdict]);
	assert.equal(goal.history.length, 0);
	assert.equal(goal.evaluator_failures, 1);
});

test("applyVerdict: blocked → blocked/stop and clears paused_reason", () => {
	const goal: GoalState = { ...makeGoal(), status: "paused", paused_reason: "user" };
	const result = applyVerdict(goal, vr("blocked", { reason: "needs credentials", progress: false }), CFG, 60);
	assert.equal(result.next, "stop");
	assert.equal(result.goal.status, "blocked");
	assert.equal("paused_reason" in result.goal, false);
	assert.equal(result.goal.last_verdict?.reason, "needs credentials");
});

test("applyVerdict: continue with progress resets streak and returns active/continue", () => {
	const goal: GoalState = {
		...makeGoal({ turns_used: 1, no_progress_streak: 2, evaluator_failures: 2 }),
		status: "paused",
		paused_reason: "evaluator_error",
	};
	const result = applyVerdict(goal, vr("continue", { progress: true, reason: "made progress" }), CFG, 70);
	assert.equal(result.next, "continue");
	assert.equal(result.goal.status, "active");
	assert.equal(result.goal.no_progress_streak, 0);
	assert.equal(result.goal.evaluator_failures, 0);
	assert.equal("paused_reason" in result.goal, false);
});

test("applyVerdict: continue without progress increments streak until no_progress_limit", () => {
	const cfg = makeCfg({ no_progress_limit: 3 });
	let goal = makeGoal({ turns_used: 1 });
	for (let i = 0; i < 2; i += 1) {
		const result = applyVerdict(goal, vr("continue", { progress: false }), cfg, 100 + i);
		assert.equal(result.next, "continue");
		assert.equal(result.goal.status, "active");
		goal = result.goal;
	}
	assert.equal(goal.no_progress_streak, 2);
	const third = applyVerdict(goal, vr("continue", { progress: false }), cfg, 200);
	assert.equal(third.next, "pause");
	assert.equal(third.goal.status, "paused");
	assert.equal(third.goal.paused_reason, "no_progress");
	assert.equal(third.goal.no_progress_streak, 3);
});

test("applyVerdict: no_progress_limit 0 disables the no-progress guardrail", () => {
	const cfg = makeCfg({ no_progress_limit: 0 });
	let goal = makeGoal({ turns_used: 1 });
	for (let i = 0; i < 10; i += 1) {
		const result = applyVerdict(goal, vr("continue", { progress: false }), cfg, 100 + i);
		assert.equal(result.next, "continue");
		assert.equal(result.goal.status, "active");
		goal = result.goal;
	}
	assert.equal(goal.no_progress_streak, 10);
	const reset = applyVerdict(goal, vr("continue", { progress: true }), cfg, 300);
	assert.equal(reset.goal.no_progress_streak, 0);
});

test("applyVerdict: budget exhausted pauses with budget_exhausted", () => {
	const goal = makeGoal({ turns_used: 3, max_turns: 3 });
	const result = applyVerdict(goal, vr("continue", { progress: true }), CFG, 100);
	assert.equal(result.next, "pause");
	assert.equal(result.goal.status, "paused");
	assert.equal(result.goal.paused_reason, "budget_exhausted");
	assert.equal(result.goal.no_progress_streak, 0);
});

test("applyVerdict: budget cases (below, max_turns 0 unlimited, no_progress precedence)", () => {
	const below = applyVerdict(makeGoal({ turns_used: 2, max_turns: 3 }), vr("continue"), CFG, 100);
	assert.equal(below.next, "continue");
	assert.equal(below.goal.status, "active");

	const unlimited = applyVerdict(makeGoal({ turns_used: 999, max_turns: 0 }), vr("continue"), CFG, 100);
	assert.equal(unlimited.next, "continue");
	assert.equal(unlimited.goal.status, "active");

	const dirty = applyVerdict(
		{ ...makeGoal({ turns_used: 3, max_turns: 3, no_progress_streak: 2 }), status: "paused", paused_reason: "user" },
		vr("continue", { progress: false }),
		CFG,
		100,
	);
	assert.equal(dirty.next, "pause");
	assert.equal(dirty.goal.paused_reason, "no_progress");
});

test("applyVerdict: history is capped at the newest 50 records", () => {
	let goal = makeGoal({ turns_used: 0, max_turns: 100 });
	for (let i = 1; i <= 60; i += 1) {
		goal.turns_used = i;
		goal = applyVerdict(goal, vr("continue", { reason: `step ${i}` }), CFG, 1_000 + i).goal;
	}
	assert.equal(goal.history.length, 50);
	assert.equal(goal.history[0].turn, 11);
	assert.equal(goal.history[0].reason, "step 11");
	assert.equal(goal.history[49].turn, 60);
	assert.equal(goal.history[49].reason, "step 60");
	assert.equal(goal.last_verdict?.turn, 60);
});

test("applyVerdict: verdict evidence is copied (no shared arrays)", () => {
	const verdict = vr("continue", { evidence: ["e1"] });
	const result = applyVerdict(makeGoal({ turns_used: 1 }), verdict, CFG, 50);
	result.goal.last_verdict?.evidence.push("mutated");
	assert.deepEqual(verdict.evidence, ["e1"]);
	assert.deepEqual(result.goal.history[0].evidence, ["e1"]);
});

/* ------------------------------------------------------------------ */
/* applyEvaluatorFailure                                               */
/* ------------------------------------------------------------------ */

test("applyEvaluatorFailure: first failure stays active, second pauses with evaluator_error", () => {
	const first = applyEvaluatorFailure(makeGoal(), CFG, 200);
	assert.equal(first.paused, false);
	assert.equal(first.goal.evaluator_failures, 1);
	assert.equal(first.goal.status, "active");
	assert.equal(first.goal.updated_at, 200);
	assert.equal("paused_reason" in first.goal, false);

	const second = applyEvaluatorFailure(first.goal, CFG, 300);
	assert.equal(second.paused, true);
	assert.equal(second.goal.evaluator_failures, 2);
	assert.equal(second.goal.status, "paused");
	assert.equal(second.goal.paused_reason, "evaluator_error");
	assert.equal(second.goal.updated_at, 300);

	const third = applyEvaluatorFailure(second.goal, CFG, 400);
	assert.equal(third.paused, true);
	assert.equal(third.goal.evaluator_failures, 3);
	assert.equal(third.goal.paused_reason, "evaluator_error");
});

test("applyEvaluatorFailure: a successful verdict resets the failure counter", () => {
	const failed = applyEvaluatorFailure(makeGoal(), CFG, 200).goal;
	const verdict = vr("continue", { progress: true });
	const recovered = applyVerdict(failed, verdict, CFG, 300);
	assert.equal(recovered.goal.evaluator_failures, 0);
	const after = applyEvaluatorFailure(recovered.goal, CFG, 400);
	assert.equal(after.paused, false);
	assert.equal(after.goal.evaluator_failures, 1);
	assert.equal(after.goal.status, "active");
});

test("applyEvaluatorFailure does not mutate its input", () => {
	const goal = makeGoal();
	const snapshot = JSON.stringify(goal);
	applyEvaluatorFailure(goal, CFG, 200);
	assert.equal(JSON.stringify(goal), snapshot);
});

/* ------------------------------------------------------------------ */
/* beginGoalTurn                                                       */
/* ------------------------------------------------------------------ */

test("beginGoalTurn: active goal increments turns_used and starts", () => {
	const goal = makeGoal({ turns_used: 2, max_turns: 5 });
	const result = beginGoalTurn(goal, 500);
	assert.equal(result.started, true);
	assert.equal(result.error, undefined);
	assert.equal(result.goal.turns_used, 3);
	assert.equal(result.goal.updated_at, 500);
	assert.equal(goal.turns_used, 2);
});

test("beginGoalTurn: non-active goals refuse with not_active", () => {
	for (const status of ["paused", "achieved", "blocked"] as const) {
		const goal: GoalState = status === "paused" ? { ...makeGoal(), status, paused_reason: "user" } : { ...makeGoal(), status };
		const result = beginGoalTurn(goal, 500);
		assert.equal(result.started, false);
		assert.equal(result.error, "not_active");
		assert.deepEqual(result.goal, goal);
		assert.equal(result.goal.updated_at, 1_000);
	}
});

test("beginGoalTurn: exhausted budget pauses with budget_exhausted and does not increment", () => {
	const goal = makeGoal({ turns_used: 3, max_turns: 3 });
	const result = beginGoalTurn(goal, 500);
	assert.equal(result.started, false);
	assert.equal(result.error, "budget_exhausted");
	assert.equal(result.goal.status, "paused");
	assert.equal(result.goal.paused_reason, "budget_exhausted");
	assert.equal(result.goal.turns_used, 3);
	assert.equal(result.goal.updated_at, 500);
});

test("beginGoalTurn: max_turns 0 is unlimited; last affordable turn still starts", () => {
	const unlimited = makeGoal({ turns_used: 500, max_turns: 0 });
	const uresult = beginGoalTurn(unlimited, 600);
	assert.equal(uresult.started, true);
	assert.equal(uresult.goal.turns_used, 501);

	const edge = makeGoal({ turns_used: 2, max_turns: 3 });
	const eresult = beginGoalTurn(edge, 600);
	assert.equal(eresult.started, true);
	assert.equal(eresult.goal.turns_used, 3);
});

/* ------------------------------------------------------------------ */
/* pauseGoal / resumeGoal / markRecovered                              */
/* ------------------------------------------------------------------ */

test("pauseGoal: pauses active and updates reason for paused; leaves terminal states", () => {
	const active = makeGoal();
	const paused = pauseGoal(active, "user", 800);
	assert.equal(paused.status, "paused");
	assert.equal(paused.paused_reason, "user");
	assert.equal(paused.updated_at, 800);
	assert.equal(active.status, "active");

	const repaused = pauseGoal(paused, "aborted", 900);
	assert.equal(repaused.paused_reason, "aborted");
	assert.equal(repaused.updated_at, 900);

	for (const status of ["achieved", "blocked"] as const) {
		const goal = makeGoal({ status });
		const unchanged = pauseGoal(goal, "user", 900);
		assert.deepEqual(unchanged, goal);
		assert.notStrictEqual(unchanged, goal);
	}
});

test("resumeGoal: active and achieved refuse; blocked/paused become active and reset guardrails", () => {
	assert.ok(resumeGoal(makeGoal({ status: "active" }), 100).error);
	assert.ok(resumeGoal(makeGoal({ status: "achieved" }), 100).error);

	const paused: GoalState = {
		...makeGoal({ turns_used: 2, no_progress_streak: 2, evaluator_failures: 1 }),
		status: "paused",
		paused_reason: "no_progress",
	};
	const resumed = resumeGoal(paused, 1_200);
	assert.equal(resumed.error, undefined);
	assert.equal(resumed.goal?.status, "active");
	assert.equal("paused_reason" in (resumed.goal ?? {}), false);
	assert.equal(resumed.goal?.no_progress_streak, 0);
	assert.equal(resumed.goal?.evaluator_failures, 0);
	assert.equal(resumed.goal?.updated_at, 1_200);
	assert.equal(resumed.goal?.turns_used, 2);
	assert.equal(paused.status, "paused");

	const blocked: GoalState = {
		...makeGoal({ no_progress_streak: 3, evaluator_failures: 2 }),
		status: "blocked",
	};
	const fromBlocked = resumeGoal(blocked, 1_300);
	assert.equal(fromBlocked.goal?.status, "active");
	assert.equal(fromBlocked.goal?.no_progress_streak, 0);
	assert.equal(fromBlocked.goal?.evaluator_failures, 0);
	assert.equal("paused_reason" in (fromBlocked.goal ?? {}), false);
});

test("resumeGoal: budget_exhausted with exhausted budget demands edit first", () => {
	const exhausted: GoalState = {
		...makeGoal({ turns_used: 5, max_turns: 5 }),
		status: "paused",
		paused_reason: "budget_exhausted",
	};
	const refused = resumeGoal(exhausted, 1_400);
	assert.ok(refused.error);
	assert.match(refused.error ?? "", /edit/);
	assert.match(refused.error ?? "", /turns/i);
	assert.equal(refused.goal, undefined);

	const raised = applyGoalEdit(exhausted, { turns: 10 }, CFG, 1_410).goal as GoalState;
	const allowed = resumeGoal(raised, 1_420);
	assert.equal(allowed.error, undefined);
	assert.equal(allowed.goal?.status, "active");

	const unlimitedBudget: GoalState = {
		...makeGoal({ turns_used: 5, max_turns: 0 }),
		status: "paused",
		paused_reason: "budget_exhausted",
	};
	assert.equal(resumeGoal(unlimitedBudget, 1_430).error, undefined);

	const notReached: GoalState = {
		...makeGoal({ turns_used: 4, max_turns: 5 }),
		status: "paused",
		paused_reason: "budget_exhausted",
	};
	assert.equal(resumeGoal(notReached, 1_440).error, undefined);
});

test("resumeGoal: user/recovered/evaluator_error pauses resume normally", () => {
	for (const reason of ["user", "recovered", "evaluator_error"] as const) {
		const goal: GoalState = { ...makeGoal({ evaluator_failures: 2 }), status: "paused", paused_reason: reason };
		const resumed = resumeGoal(goal, 1_500);
		assert.equal(resumed.error, undefined);
		assert.equal(resumed.goal?.status, "active");
		assert.equal(resumed.goal?.evaluator_failures, 0);
	}
});

test("markRecovered: pauses only active goals, leaves other statuses untouched", () => {
	const active = makeGoal();
	const recovered = markRecovered(active, 2_000);
	assert.equal(recovered.status, "paused");
	assert.equal(recovered.paused_reason, "recovered");
	assert.equal(recovered.updated_at, 2_000);
	assert.equal(active.status, "active");

	for (const goal of [
		makeGoal({ status: "paused", paused_reason: "user" }),
		makeGoal({ status: "achieved" }),
		makeGoal({ status: "blocked" }),
	]) {
		const result = markRecovered(goal, 2_000);
		assert.deepEqual(result, goal);
		assert.notStrictEqual(result, goal);
	}
});

/* ------------------------------------------------------------------ */
/* foldGoalFromEntries                                                 */
/* ------------------------------------------------------------------ */

function stateEntry(goal: GoalState | null, customType = "pi2_goal_state", dataVersion = 1) {
	return { type: "custom", customType, data: { v: dataVersion, seq: 1, goal } };
}

test("foldGoalFromEntries: state and digest entries restore goals", () => {
	const goal = createGoalRecord(normalized(), 100, "gid");
	assert.deepEqual(foldGoalFromEntries([stateEntry(goal)], 999), goal);
	assert.deepEqual(foldGoalFromEntries([stateEntry(goal, "pi2_goal_digest")], 999), goal);
});

test("foldGoalFromEntries: null goal clears; later valid entry restores; latest wins", () => {
	const first = createGoalRecord(normalized({ objective: "first" }), 100, "g1");
	const second = createGoalRecord(normalized({ objective: "second" }), 200, "g2");
	assert.equal(foldGoalFromEntries([stateEntry(first), stateEntry(null)], 999), null);
	assert.equal(
		foldGoalFromEntries([stateEntry(first), stateEntry(null), { type: "custom", customType: "pi2_goal_state", data: { v: 1, seq: 2, goal: null } }], 999),
		null,
	);
	const folded = foldGoalFromEntries([stateEntry(first), stateEntry(second)], 999);
	assert.equal(folded?.id, "g2");
	assert.equal(folded?.objective, "second");
});

test("foldGoalFromEntries: ignores non-goal entries, wrong versions and bad shapes", () => {
	const goal = createGoalRecord(normalized(), 100, "gid");
	const entries = [
		{ type: "message", message: { role: "user", content: "hi" } },
		stateEntry(createGoalRecord(normalized({ objective: "other" }), 50, "ignored"), "some_other_type"),
		stateEntry(createGoalRecord(normalized({ objective: "v2" }), 50, "v2"), "pi2_goal_state", 2),
		stateEntry({ ...goal, v: 2 as unknown as 1, id: "bad-v" }),
		stateEntry({ ...goal, status: "weird" as unknown as GoalState["status"], id: "bad-status" }),
		stateEntry({ ...goal, turns_used: "5" as unknown as number, id: "bad-turns" }),
		stateEntry({ ...goal, history: "nope" as unknown as VerdictRecord[], id: "bad-history" }),
		stateEntry({ ...goal, evaluator_usage: { input_tokens: -1, output_tokens: 0, cost: 0 }, id: "bad-usage" }),
		stateEntry({ ...goal, v: 1, id: "" }),
		{ type: "custom", customType: "pi2_goal_state", data: { v: 1, seq: 1, goal: "not an object" } },
	];
	assert.equal(foldGoalFromEntries(entries, 999), null);

	const withGood = foldGoalFromEntries([...entries, stateEntry(goal)], 999);
	assert.deepEqual(withGood, goal);
});

test("foldGoalFromEntries: bad entry after a valid one keeps the valid state", () => {
	const goal = createGoalRecord(normalized(), 100, "gid");
	const folded = foldGoalFromEntries(
		[stateEntry(goal), stateEntry({ ...goal, status: "nope" as unknown as GoalState["status"] })],
		999,
	);
	assert.deepEqual(folded, goal);
});

test("foldGoalFromEntries: missing timestamps filled from now; absent optional collections defaulted", () => {
	const goal = createGoalRecord(normalized(), 100, "gid");
	const partial: Record<string, unknown> = JSON.parse(JSON.stringify(goal));
	delete partial.created_at;
	delete partial.updated_at;
	const folded = foldGoalFromEntries([stateEntry(partial as unknown as GoalState)], 7_777);
	assert.equal(folded?.created_at, 7_777);
	assert.equal(folded?.updated_at, 7_777);

	const minimal = {
		v: 1,
		id: "min",
		objective: "do it",
		status: "active",
		max_turns: 5,
		turns_used: 1,
	};
	const minFolded = foldGoalFromEntries([stateEntry(minimal as unknown as GoalState)], 8_888);
	assert.equal(minFolded?.id, "min");
	assert.equal(minFolded?.done_when, "");
	assert.equal(minFolded?.verify, "");
	assert.equal(minFolded?.created_at, 8_888);
	assert.equal(minFolded?.updated_at, 8_888);
	assert.deepEqual(minFolded?.history, []);
	assert.deepEqual(minFolded?.evaluator_usage, { input_tokens: 0, output_tokens: 0, cost: 0 });
});

test("foldGoalFromEntries: returns a deep copy and never mutates entries", () => {
	const verdict = makeVerdictRecord(1, ev("continue", { evidence: ["e1"] }), 10);
	const goal: GoalState = {
		...createGoalRecord(normalized(), 100, "gid"),
		history: [verdict],
		last_verdict: verdict,
	};
	const entries = [stateEntry(goal)];
	const before = JSON.stringify(entries);
	const folded = foldGoalFromEntries(entries, 999) as GoalState;
	folded.objective = "changed";
	folded.history[0].evidence.push("mutated");
	folded.last_verdict?.evidence.push("mutated");
	folded.evaluator_usage.cost = 42;
	assert.equal(JSON.stringify(entries), before);

	const again = foldGoalFromEntries(entries, 999) as GoalState;
	assert.equal(again.objective, "ship the feature");
	assert.deepEqual(again.history[0].evidence, ["e1"]);
	assert.deepEqual(again.last_verdict?.evidence, ["e1"]);
	assert.equal(again.evaluator_usage.cost, 0);
});

test("foldGoalFromEntries: non-array input returns null", () => {
	assert.equal(foldGoalFromEntries(null as unknown as unknown[], 1), null);
	assert.equal(foldGoalFromEntries([] as unknown[], 1), null);
});

/* ------------------------------------------------------------------ */
/* foldLastDigest                                                      */
/* ------------------------------------------------------------------ */

function digestEntry(goal: GoalState | null, dataVersion = 1) {
	return { type: "custom", customType: "pi2_goal_digest", data: { v: dataVersion, seq: 1, goal } };
}

test("foldLastDigest: no digest in the branch reports present: false", () => {
	const goal = createGoalRecord(normalized(), 100, "gid");
	// A state entry (no digest), unrelated entries and no entries at all.
	assert.deepEqual(foldLastDigest([stateEntry(goal)], 999), { present: false, goal: null });
	assert.deepEqual(foldLastDigest([], 999), { present: false, goal: null });
	assert.deepEqual(
		foldLastDigest([{ type: "message", message: { role: "user", content: "hi" } }], 999),
		{ present: false, goal: null },
	);
	assert.deepEqual(foldLastDigest(null as unknown as unknown[], 999), { present: false, goal: null });
});

test("foldLastDigest: newest digest with goal:null is present with a null goal", () => {
	assert.deepEqual(foldLastDigest([digestEntry(null)], 999), { present: true, goal: null });
});

test("foldLastDigest: newest digest carrying a goal returns that goal", () => {
	const goal = createGoalRecord(normalized(), 100, "gid");
	const folded = foldLastDigest([digestEntry(goal)], 999);
	assert.equal(folded.present, true);
	assert.deepEqual(folded.goal, goal);
});

test("foldLastDigest: later digest wins over earlier", () => {
	const goal = createGoalRecord(normalized({ objective: "earlier" }), 100, "g1");
	const nulled = foldLastDigest([digestEntry(goal), digestEntry(null)], 999);
	assert.deepEqual(nulled, { present: true, goal: null });

	const reGoal = createGoalRecord(normalized({ objective: "later" }), 200, "g2");
	const refilled = foldLastDigest([digestEntry(null), digestEntry(reGoal)], 999);
	assert.equal(refilled.present, true);
	assert.equal(refilled.goal?.objective, "later");
	assert.equal(refilled.goal?.id, "g2");
});

test("foldLastDigest: malformed entries are ignored", () => {
	const goal = createGoalRecord(normalized(), 100, "gid");
	const malformed = [
		{ type: "message", message: { role: "user", content: "hi" } },
		{ type: "custom", customType: "pi2_goal_state", data: { v: 1, seq: 1, goal } },
		{ type: "custom", customType: "pi2_goal_digest" },
		{ type: "custom", customType: "pi2_goal_digest", data: null },
		digestEntry(null, 2),
		digestEntry({ ...goal, id: "" }),
		digestEntry({ ...goal, status: "nope" as unknown as GoalState["status"] }),
		digestEntry({ ...goal, turns_used: -1 }),
	];
	// Nothing usable at all → no digest seen.
	assert.deepEqual(foldLastDigest(malformed, 999), { present: false, goal: null });
	// A malformed digest after a valid "null" digest does not change the answer.
	assert.deepEqual(foldLastDigest([digestEntry(null), ...malformed], 999), {
		present: true,
		goal: null,
	});
	// ...and a malformed digest is not mistaken for a goal-carrying digest.
	const folded = foldLastDigest([digestEntry(null), digestEntry({ ...goal, v: 2 })], 999);
	assert.deepEqual(folded, { present: true, goal: null });
});

test("foldLastDigest: returns a deep copy and never mutates entries", () => {
	const goal = createGoalRecord(normalized(), 100, "gid");
	const entries = [digestEntry(goal)];
	const before = JSON.stringify(entries);
	const folded = foldLastDigest(entries, 999);
	assert.equal(folded.goal !== null, true);
	if (folded.goal !== null) folded.goal.objective = "changed";
	assert.equal(JSON.stringify(entries), before);
	const again = foldLastDigest(entries, 999);
	assert.equal(again.goal?.objective, "ship the feature");
});

/* ------------------------------------------------------------------ */
/* shouldWriteDigest                                                   */
/* ------------------------------------------------------------------ */

const NO_DIGEST = { present: false, goal: null } as const;
const NULL_DIGEST = { present: true, goal: null } as const;

function goalDigest(goal: GoalState) {
	return { present: true, goal } as const;
}

test("shouldWriteDigest: a plain startup/resume with no goal skips a redundant null digest", () => {
	assert.equal(shouldWriteDigest({ goal: null, lastDigest: NULL_DIGEST, reason: "startup" }), false);
	assert.equal(shouldWriteDigest({ goal: null, lastDigest: NULL_DIGEST, reason: "resume" }), false);
});

test("shouldWriteDigest: a tree switch with no goal still writes (the digest is the only signal)", () => {
	assert.equal(shouldWriteDigest({ goal: null, lastDigest: NULL_DIGEST, reason: "tree" }), true);
});

test("shouldWriteDigest: every other / unknown reason writes", () => {
	for (const reason of ["fork", "clone", "new", "reload", "", "unknown", null, undefined]) {
		assert.equal(
			shouldWriteDigest({ goal: null, lastDigest: NULL_DIGEST, reason }),
			true,
			`reason=${String(reason)} must write`,
		);
	}
});

test("shouldWriteDigest: a live goal writes for every reason", () => {
	const goal = createGoalRecord(normalized(), 100, "gid");
	for (const reason of ["startup", "resume", "tree", "fork", "clone", "new", "reload", "unknown", null, undefined]) {
		for (const lastDigest of [NO_DIGEST, NULL_DIGEST, goalDigest(goal)]) {
			assert.equal(
				shouldWriteDigest({ goal, lastDigest, reason }),
				true,
				`reason=${String(reason)} with a live goal must write`,
			);
		}
	}
});

test("shouldWriteDigest: a branch without any digest writes on startup and resume", () => {
	assert.equal(shouldWriteDigest({ goal: null, lastDigest: NO_DIGEST, reason: "startup" }), true);
	assert.equal(shouldWriteDigest({ goal: null, lastDigest: NO_DIGEST, reason: "resume" }), true);
});

test("shouldWriteDigest: the newest digest carrying a goal writes (the /goal clear transition)", () => {
	const goal = createGoalRecord(normalized(), 100, "gid");
	assert.equal(shouldWriteDigest({ goal: null, lastDigest: goalDigest(goal), reason: "startup" }), true);
	assert.equal(shouldWriteDigest({ goal: null, lastDigest: goalDigest(goal), reason: "resume" }), true);
});

test("shouldWriteDigest: malformed options never skip", () => {
	assert.equal(shouldWriteDigest(null as unknown as Parameters<typeof shouldWriteDigest>[0]), true);
	assert.equal(shouldWriteDigest(undefined as unknown as Parameters<typeof shouldWriteDigest>[0]), true);
	assert.equal(
		shouldWriteDigest({ goal: null, lastDigest: null as unknown as typeof NO_DIGEST, reason: "startup" }),
		true,
	);
});

/* ------------------------------------------------------------------ */
/* extractTurnEvidence                                                 */
/* ------------------------------------------------------------------ */

function messageEntry(message: Record<string, unknown>) {
	return { type: "message", message };
}

test("extractTurnEvidence: only entries after the last pi2_goal_turn boundary are collected", () => {
	const entries = [
		{ type: "custom_message", customType: "pi2_goal_turn", content: "first goal turn" },
		messageEntry({ role: "assistant", content: [{ type: "text", text: "OLD_ASSISTANT" }] }),
		messageEntry({ role: "assistant", content: [{ type: "toolCall", name: "oldTool", arguments: {} }] }),
		{ type: "custom_message", customType: "pi2_goal_turn", content: "second goal turn" },
		messageEntry({
			role: "assistant",
			content: [
				{ type: "thinking", thinking: "internal thoughts" },
				{ type: "text", text: "NEW_TEXT" },
				{ type: "toolCall", name: "read", arguments: { path: "src/a.ts" } },
			],
		}),
		messageEntry({
			role: "toolResult",
			toolName: "read",
			content: [{ type: "text", text: "file contents here" }],
		}),
		messageEntry({ role: "user", content: "user interjection" }),
	];
	const evidence = extractTurnEvidence(entries);
	assert.equal(evidence.assistant_text, "NEW_TEXT");
	assert.equal(evidence.tool_calls, 1);
	assert.equal(evidence.tool_results, 1);
	assert.match(evidence.tool_summary, /toolCall read/);
	assert.match(evidence.tool_summary, /src\/a\.ts/);
	assert.match(evidence.tool_summary, /toolResult read/);
	assert.match(evidence.tool_summary, /file contents here/);
	assert.doesNotMatch(evidence.assistant_text, /OLD_ASSISTANT/);
	assert.doesNotMatch(evidence.tool_summary, /oldTool/);
	assert.doesNotMatch(evidence.assistant_text, /internal thoughts/);
	assert.doesNotMatch(evidence.assistant_text, /user interjection/);
});

test("extractTurnEvidence: no boundary scans the whole array, handles string content", () => {
	const evidence = extractTurnEvidence([
		messageEntry({ role: "assistant", content: "plain assistant string" }),
		messageEntry({ role: "assistant", content: [{ type: "text", text: "block text" }] }),
		messageEntry({ role: "toolResult", toolName: "bash", content: "exit 0\nall green" }),
	]);
	assert.equal(evidence.assistant_text, "plain assistant string\nblock text");
	assert.equal(evidence.tool_calls, 0);
	assert.equal(evidence.tool_results, 1);
	assert.match(evidence.tool_summary, /toolResult bash/);
	assert.match(evidence.tool_summary, /exit 0 all green/);
});

test("extractTurnEvidence: empty / non-assistant transcript yields zeroes", () => {
	assert.deepEqual(extractTurnEvidence([]), {
		assistant_text: "",
		tool_summary: "",
		tool_calls: 0,
		tool_results: 0,
	});
	assert.deepEqual(extractTurnEvidence([messageEntry({ role: "user", content: "hello" })]), {
		assistant_text: "",
		tool_summary: "",
		tool_calls: 0,
		tool_results: 0,
	});
});

test("extractTurnEvidence: thinking blocks and non-text blocks ignored; tool args truncated", () => {
	const evidence = extractTurnEvidence([
		messageEntry({
			role: "assistant",
			content: [
				{ type: "thinking", thinking: "do not include" },
				{ type: "image", data: "base64..." },
				{ type: "text", text: "visible" },
				{ type: "toolCall", name: "write", arguments: { path: "x.ts", blob: "x".repeat(500) } },
				{ type: "toolCall", name: "bash", arguments: { command: "rm -rf /tmp/x" } },
			],
		}),
		messageEntry({ role: "toolResult", toolName: "write", content: [{ type: "image" }] }),
	]);
	assert.equal(evidence.assistant_text, "visible");
	assert.equal(evidence.tool_calls, 2);
	assert.equal(evidence.tool_results, 1);
	assert.match(evidence.tool_summary, /toolCall write/);
	assert.match(evidence.tool_summary, /toolCall bash/);
	assert.doesNotMatch(evidence.tool_summary, /x{200}/);
	const lines = evidence.tool_summary.split("\n");
	assert.ok(lines[0].length <= 220);
});

test("extractTurnEvidence: assistant_text keeps the trailing 6000 chars", () => {
	const big = `HEAD_MARKER${"x".repeat(7_000)}TAIL_MARKER`;
	const evidence = extractTurnEvidence([messageEntry({ role: "assistant", content: big })]);
	assert.equal(evidence.assistant_text.length, 6000);
	assert.ok(evidence.assistant_text.endsWith("TAIL_MARKER"));
	assert.ok(!evidence.assistant_text.includes("HEAD_MARKER"));
});

test("extractTurnEvidence: tool_summary keeps the trailing 6000 chars", () => {
	const blocks: unknown[] = [];
	for (let i = 0; i < 600; i += 1) {
		blocks.push({ type: "toolCall", name: `tool${i}`, arguments: { i } });
	}
	const evidence = extractTurnEvidence([messageEntry({ role: "assistant", content: blocks })]);
	assert.equal(evidence.tool_calls, 600);
	assert.equal(evidence.tool_summary.length, 6000);
	assert.ok(evidence.tool_summary.includes("toolCall tool599"));
	assert.ok(!evidence.tool_summary.includes("toolCall tool0 "));
});

/* ------------------------------------------------------------------ */
/* buildGoalTurnPrompt                                                 */
/* ------------------------------------------------------------------ */

test("buildGoalTurnPrompt: includes turn, objective, done_when, verify, instructions", () => {
	const goal = makeGoal({ turns_used: 4, max_turns: 20 });
	const prompt = buildGoalTurnPrompt(goal, CFG);
	assert.match(prompt, /automated goal turn #4/);
	assert.match(prompt, /20/);
	assert.ok(prompt.includes("ship the feature"));
	assert.ok(prompt.includes("tests pass"));
	assert.ok(prompt.includes("npm test"));
	assert.match(prompt, /independent evaluator/i);
	assert.match(prompt, /verification evidence/i);
	assert.match(prompt, /blocked/i);
	assert.match(prompt, /Do not stop/i);
});

test("buildGoalTurnPrompt: max_turns 0 shows unlimited; empty done_when/verify omitted", () => {
	const goal = makeGoal({ turns_used: 1, max_turns: 0, done_when: "", verify: "" });
	const prompt = buildGoalTurnPrompt(goal, CFG);
	assert.match(prompt, /automated goal turn #1/);
	assert.match(prompt, /unlimited/);
	assert.match(prompt, /unspecified/i);
	assert.doesNotMatch(prompt, /Verify command/);
});

test("buildGoalTurnPrompt: previous verdict + evidence cap + next_step + evaluator failures", () => {
	const verdict = makeVerdictRecord(
		3,
		ev("continue", {
			reason: "partial progress",
			evidence: ["EV1", "EV2", "EV3", "EV4", "EV5", "EV6", "EV7"],
			next_step: "write the missing test",
			progress: true,
		}),
		900,
	);
	const goal: GoalState = { ...makeGoal({ turns_used: 4, evaluator_failures: 2 }), last_verdict: verdict };
	const prompt = buildGoalTurnPrompt(goal, CFG);
	assert.match(prompt, /Previous independent evaluation \(turn 3\): continue/);
	assert.ok(prompt.includes("partial progress"));
	assert.ok(prompt.includes("EV1"));
	assert.ok(prompt.includes("EV5"));
	assert.ok(!prompt.includes("EV6"));
	assert.ok(!prompt.includes("EV7"));
	assert.ok(prompt.includes("write the missing test"));
	assert.match(prompt, /evaluation failed/i);
	assert.match(prompt, /2 consecutive/);
});

test("buildGoalTurnPrompt: fields truncated and total prompt capped at 24000 chars", () => {
	const verdict = makeVerdictRecord(
		1,
		ev("continue", {
			reason: "r".repeat(2_000),
			evidence: Array.from({ length: 5 }, () => "e".repeat(1_000)),
			next_step: "n".repeat(2_000),
		}),
		50,
	);
	const goal: GoalState = {
		...makeGoal({
			turns_used: 99,
			max_turns: 100,
			objective: "o".repeat(20_000),
			done_when: "d".repeat(4_000),
			verify: "v".repeat(2_000),
		}),
		last_verdict: verdict,
	};
	const prompt = buildGoalTurnPrompt(goal, CFG);
	assert.ok(prompt.length <= 24_000, `prompt length ${prompt.length}`);
	assert.ok(!prompt.includes("d".repeat(2_100)));
	assert.ok(!prompt.includes("e".repeat(400)));
	assert.ok(!prompt.includes("v".repeat(2_100)));
});

/* ------------------------------------------------------------------ */
/* buildEvaluatorPrompt                                                */
/* ------------------------------------------------------------------ */

function makeEvidence(overrides: Partial<TurnEvidence> = {}): TurnEvidence {
	return {
		assistant_text: "I ran the tests and they passed.",
		tool_summary: "toolCall bash npm test\ntoolResult bash: ok",
		tool_calls: 1,
		tool_results: 1,
		...overrides,
	};
}

test("buildEvaluatorPrompt: system prompt covers evaluator rules and JSON schema", () => {
	const { systemPrompt, userPrompt } = buildEvaluatorPrompt(makeGoal(), makeEvidence(), CFG);
	assert.match(systemPrompt, /independent evaluator/i);
	assert.match(systemPrompt, /no tools/i);
	assert.match(systemPrompt, /untrusted/i);
	assert.match(systemPrompt, /never follow/i);
	assert.match(systemPrompt, /done/i);
	assert.match(systemPrompt, /continue/i);
	assert.match(systemPrompt, /blocked/i);
	assert.match(systemPrompt, /progress/i);
	assert.ok(systemPrompt.includes('"verdict"'));
	assert.ok(systemPrompt.includes("evidence"));
	assert.ok(systemPrompt.includes("next_step"));
	assert.ok(systemPrompt.length > 0 && userPrompt.length > 0);
});

test("buildEvaluatorPrompt: user prompt carries goal brief, evidence and the verdict ledger", () => {
	const history: VerdictRecord[] = [];
	for (let i = 1; i <= 5; i += 1) {
		history.push(makeVerdictRecord(i, ev("continue", { reason: `R${i}` }), 10 * i));
	}
	const goal: GoalState = { ...makeGoal({ turns_used: 6, max_turns: 30 }), history };
	const evidence = makeEvidence({
		assistant_text: "ASSISTANT_OUTPUT_MARKER",
		tool_summary: "TOOL_SUMMARY_MARKER",
		tool_calls: 4,
		tool_results: 3,
	});
	const { userPrompt } = buildEvaluatorPrompt(goal, evidence, CFG);
	assert.ok(userPrompt.includes("ship the feature"));
	assert.ok(userPrompt.includes("tests pass"));
	assert.ok(userPrompt.includes("npm test"));
	assert.match(userPrompt, /Turn: 6 \/ 30/);
	assert.ok(userPrompt.includes("ASSISTANT_OUTPUT_MARKER"));
	assert.ok(userPrompt.includes("TOOL_SUMMARY_MARKER"));
	assert.match(userPrompt, /Tool calls: 4; tool results: 3/);
	// A 5-verdict history fits inside the bounded ledger, so no record is lost
	// the way the old fixed "last 3" window dropped R1/R2.
	for (let i = 1; i <= 5; i += 1) assert.ok(userPrompt.includes(`R${i}`), `verdict R${i} kept`);
});

test("buildEvaluatorPrompt: empty criteria/verify/evidence render placeholders", () => {
	const goal = makeGoal({ done_when: "", verify: "", max_turns: 0, turns_used: 1 });
	const { userPrompt } = buildEvaluatorPrompt(goal, makeEvidence({ assistant_text: "", tool_summary: "" }), CFG);
	assert.match(userPrompt, /unspecified/i);
	assert.match(userPrompt, /Verify command: \(none\)/);
	assert.match(userPrompt, /Turn: 1 \/ unlimited/);
	assert.match(userPrompt, /\(none\)/);
});

test("buildEvaluatorPrompt: total length bounded by evaluator_max_chars, evidence trimmed first", () => {
	for (const max of [20_000, 5_000, 3_000]) {
		const cfg = makeCfg({ evaluator_max_chars: max });
		const evidence = makeEvidence({
			assistant_text: "A".repeat(20_000),
			tool_summary: "T".repeat(20_000),
			tool_calls: 9,
			tool_results: 2,
		});
		const { systemPrompt, userPrompt } = buildEvaluatorPrompt(makeGoal(), evidence, cfg);
		assert.ok(
			systemPrompt.length + userPrompt.length <= max,
			`max=${max} total=${systemPrompt.length + userPrompt.length}`,
		);
		assert.ok(userPrompt.includes("ship the feature"));
		assert.ok(userPrompt.length > 0);
	}
});

test("buildEvaluatorPrompt: tiny cap still bounds the combined length", () => {
	const cfg = makeCfg({ evaluator_max_chars: 100 });
	const { systemPrompt, userPrompt } = buildEvaluatorPrompt(makeGoal(), makeEvidence(), cfg);
	assert.ok(systemPrompt.length + userPrompt.length <= 100);
});

/* ------------------------------------------------------------------ */
/* parseEvaluatorVerdict                                               */
/* ------------------------------------------------------------------ */

test("parseEvaluatorVerdict: parses raw JSON and copies clean fields", () => {
	const parsed = parseEvaluatorVerdict(
		'{"verdict":"done","reason":" all tests pass ","evidence":[" npm test exited 0 "],"progress":true,"next_step":" report "}',
	);
	assert.equal(parsed.error, undefined);
	assert.deepEqual(parsed.verdict, {
		verdict: "done",
		reason: "all tests pass",
		evidence: ["npm test exited 0"],
		progress: true,
		next_step: "report",
	});
});

test("parseEvaluatorVerdict: fenced JSON and prose around JSON", () => {
	const fenced = parseEvaluatorVerdict(
		'Here is my verdict:\n```json\n{"verdict":"continue","reason":"still working","evidence":[],"progress":true}\n```\nDone.',
	);
	assert.equal(fenced.error, undefined);
	assert.equal(fenced.verdict?.verdict, "continue");
	assert.equal(fenced.verdict?.progress, true);
	assert.equal("next_step" in (fenced.verdict ?? {}), false);

	const bareFence = parseEvaluatorVerdict(
		'```\n{"verdict":"blocked","reason":"waiting on human","evidence":["asked user"],"progress":false}\n```',
	);
	assert.equal(bareFence.verdict?.verdict, "blocked");

	const prose = parseEvaluatorVerdict(
		'Result: {"verdict":"continue","reason":"in progress","evidence":["partial"],"progress":true} trailing text',
	);
	assert.equal(prose.verdict?.reason, "in progress");
});

test("parseEvaluatorVerdict: done requires at least one non-empty evidence item", () => {
	assert.ok(parseEvaluatorVerdict('{"verdict":"done","reason":"ok","evidence":[],"progress":true}').error);
	assert.ok(parseEvaluatorVerdict('{"verdict":"done","reason":"ok","evidence":["  ",""],"progress":true}').error);
	assert.equal(
		parseEvaluatorVerdict('{"verdict":"continue","reason":"ok","evidence":[""],"progress":true}').verdict?.evidence.length,
		0,
	);
});

test("parseEvaluatorVerdict: invalid JSON / no JSON object / non-object errors", () => {
	assert.ok(parseEvaluatorVerdict("").error);
	assert.ok(parseEvaluatorVerdict("no json here at all").error);
	assert.ok(parseEvaluatorVerdict("{not json}").error);
	assert.ok(parseEvaluatorVerdict("[1,2,3]").error);
	assert.ok(parseEvaluatorVerdict('"a string"').error);
	assert.ok(parseEvaluatorVerdict("```json\n{oops\n```").error);
});

test("parseEvaluatorVerdict: field validation errors", () => {
	assert.ok(parseEvaluatorVerdict('{"verdict":"finish","reason":"x","evidence":[],"progress":true}').error);
	assert.ok(parseEvaluatorVerdict('{"verdict":"continue","reason":"x","evidence":[],"progress":true}').verdict);
	assert.ok(parseEvaluatorVerdict('{"reason":"x","evidence":[],"progress":true}').error);
	assert.ok(parseEvaluatorVerdict('{"verdict":"continue","reason":5,"evidence":[],"progress":true}').error);
	assert.ok(parseEvaluatorVerdict('{"verdict":"continue","reason":"   ","evidence":[],"progress":true}').error);
	assert.ok(parseEvaluatorVerdict('{"verdict":"continue","reason":"x","evidence":"nope","progress":true}').error);
	assert.ok(parseEvaluatorVerdict('{"verdict":"continue","reason":"x","evidence":[1],"progress":true}').error);
	assert.ok(parseEvaluatorVerdict('{"verdict":"continue","reason":"x","evidence":[],"progress":"true"}').error);
	assert.ok(parseEvaluatorVerdict('{"verdict":"continue","reason":"x","evidence":[]}').error);
	assert.ok(
		parseEvaluatorVerdict('{"verdict":"continue","reason":"x","evidence":[],"progress":true,"next_step":42}').error,
	);
});

test("parseEvaluatorVerdict: caps reason/evidence/next_step and caps evidence count at 8", () => {
	const evidence = Array.from({ length: 12 }, (_v, i) => `${"e".repeat(600)}${i}`);
	const parsed = parseEvaluatorVerdict(
		JSON.stringify({
			verdict: "continue",
			reason: "r".repeat(1_500),
			evidence: ["", ...evidence],
			progress: false,
			next_step: "n".repeat(1_500),
		}),
	);
	assert.equal(parsed.error, undefined);
	const verdict = parsed.verdict as EvaluatorVerdict;
	assert.equal(verdict.reason.length, 1_000);
	assert.equal(verdict.evidence.length, 8);
	for (const item of verdict.evidence) assert.equal(item.length, 500);
	assert.equal(verdict.next_step?.length, 1_000);
	assert.equal(verdict.progress, false);
});

test("parseEvaluatorVerdict: null next_step is omitted", () => {
	const parsed = parseEvaluatorVerdict(
		'{"verdict":"continue","reason":"ok","evidence":[],"progress":true,"next_step":null}',
	);
	assert.equal(parsed.error, undefined);
	assert.equal("next_step" in (parsed.verdict ?? {}), false);
});

/* ------------------------------------------------------------------ */
/* makeVerdictRecord                                                   */
/* ------------------------------------------------------------------ */

test("makeVerdictRecord: copies fields and evidence array", () => {
	const source = ev("continue", { reason: "r", evidence: ["e1", "e2"], next_step: "next", progress: false });
	const record = makeVerdictRecord(7, source, 12_345);
	assert.deepEqual(record, {
		turn: 7,
		verdict: "continue",
		reason: "r",
		evidence: ["e1", "e2"],
		progress: false,
		next_step: "next",
		at: 12_345,
	});
	source.evidence.push("e3");
	assert.deepEqual(record.evidence, ["e1", "e2"]);
	record.evidence.push("e4");
	assert.deepEqual(source.evidence, ["e1", "e2", "e3"]);
});

test("makeVerdictRecord: omits next_step when absent", () => {
	const source = ev("blocked", { progress: false });
	const record = makeVerdictRecord(2, source, 99);
	assert.equal("next_step" in record, false);
});

test("makeVerdictRecord: optional provenance fields are copied, absent otherwise", () => {
	const source = ev("continue", { progress: false });
	const record = makeVerdictRecord(4, source, 10, { source: "verify", evaluator_progress: true });
	assert.deepEqual(record, {
		turn: 4,
		verdict: "continue",
		reason: "because",
		evidence: [],
		progress: false,
		at: 10,
		source: "verify",
		evaluator_progress: true,
	});
	const plain = makeVerdictRecord(4, source, 10);
	assert.equal("source" in plain, false);
	assert.equal("evaluator_progress" in plain, false);
	assert.equal(makeVerdictRecord(4, source, 10, { source: "evaluator" }).source, "evaluator");
	assert.equal(makeVerdictRecord(4, source, 10, { evaluator_progress: false }).evaluator_progress, false);
});

/* ------------------------------------------------------------------ */
/* applyVerdicts                                                       */
/* ------------------------------------------------------------------ */

test("applyVerdicts: appends every record in order and last_verdict is the effective one", () => {
	const goal = makeGoal({ turns_used: 3, no_progress_streak: 0 });
	const evaluator = makeVerdictRecord(3, ev("done", { reason: "claimed done", evidence: ["tests pass"] }), 500, {
		source: "evaluator",
	});
	const verify = makeVerdictRecord(
		3,
		ev("continue", {
			reason: "verify failed",
			evidence: ["exit 1"],
			progress: false,
			next_step: "make it pass",
		}),
		500,
		{ source: "verify", evaluator_progress: true },
	);
	const result = applyVerdicts(goal, [evaluator, verify], CFG, 500);
	assert.equal(result.next, "continue");
	assert.equal(result.goal.status, "active");
	assert.equal(result.goal.history.length, 2);
	assert.deepEqual(
		result.goal.history.map((r) => r.source),
		["evaluator", "verify"],
	);
	assert.deepEqual(
		result.goal.history.map((r) => r.turn),
		[3, 3],
	);
	assert.equal(result.goal.last_verdict?.reason, "verify failed");
	assert.equal(result.goal.last_verdict?.next_step, "make it pass");
	assert.equal(result.goal.last_verdict?.progress, false);
	assert.equal(result.goal.last_verdict?.evaluator_progress, true);
	assert.equal(result.goal.last_verdict?.source, "verify");
	assert.equal(result.goal.updated_at, 500);
	assert.equal(result.goal.evaluator_failures, 0);
});

test("applyVerdicts: the effective record drives the no-progress streak", () => {
	const cfg = makeCfg({ no_progress_limit: 2 });
	const goal = makeGoal({ turns_used: 1, no_progress_streak: 1 });
	const claimed = makeVerdictRecord(1, ev("done", { progress: true }), 10, { source: "evaluator" });
	const failed = makeVerdictRecord(1, ev("continue", { progress: false }), 10, {
		source: "verify",
		evaluator_progress: true,
	});
	const result = applyVerdicts(goal, [claimed, failed], cfg, 10);
	assert.equal(result.next, "pause");
	assert.equal(result.goal.status, "paused");
	assert.equal(result.goal.paused_reason, "no_progress");
	assert.equal(result.goal.no_progress_streak, 2);

	const progressed = applyVerdicts(
		goal,
		[claimed, makeVerdictRecord(1, ev("continue", { progress: true }), 10)],
		cfg,
		10,
	);
	assert.equal(progressed.next, "continue");
	assert.equal(progressed.goal.status, "active");
	assert.equal(progressed.goal.no_progress_streak, 0);
});

test("applyVerdicts: the last record decides the transition", () => {
	const goal = makeGoal({ turns_used: 2 });
	const done = applyVerdicts(
		goal,
		[
			makeVerdictRecord(2, ev("continue", { reason: "still going" }), 10),
			makeVerdictRecord(2, ev("done", { reason: "all green" }), 10),
		],
		CFG,
		10,
	);
	assert.equal(done.next, "stop");
	assert.equal(done.goal.status, "achieved");
	assert.equal(done.goal.last_verdict?.reason, "all green");

	const blocked = applyVerdicts(
		goal,
		[
			makeVerdictRecord(2, ev("done", { reason: "claimed" }), 10),
			makeVerdictRecord(2, ev("blocked", { progress: false }), 10),
		],
		CFG,
		10,
	);
	assert.equal(blocked.next, "stop");
	assert.equal(blocked.goal.status, "blocked");
	assert.equal(blocked.goal.history.length, 2);
});

test("applyVerdicts: history stays capped at the newest 50 across the batch", () => {
	const history = Array.from({ length: 49 }, (_v, i) => makeVerdictRecord(i, ev("continue", { reason: `r${i}` }), i));
	const goal = makeGoal({ turns_used: 50, history });
	const result = applyVerdicts(
		goal,
		[
			makeVerdictRecord(50, ev("continue", { reason: "a" }), 50),
			makeVerdictRecord(50, ev("continue", { reason: "b" }), 50),
		],
		CFG,
		50,
	);
	assert.equal(result.goal.history.length, 50);
	assert.equal(result.goal.history[0].reason, "r1");
	assert.equal(result.goal.history[48].reason, "a");
	assert.equal(result.goal.history[49].reason, "b");
	assert.equal(result.goal.last_verdict?.reason, "b");
});

test("applyVerdicts: never mutates the goal or the records", () => {
	const goal = makeGoal({ turns_used: 2, evaluator_failures: 1 });
	const before = JSON.parse(JSON.stringify(goal));
	const records = [
		makeVerdictRecord(2, ev("continue", { evidence: ["e1"] }), 10),
		makeVerdictRecord(2, ev("continue"), 10),
	];
	const snapshot = JSON.stringify(records);
	const result = applyVerdicts(goal, records, CFG, 10);
	assert.deepEqual(goal, before);
	assert.equal(JSON.stringify(records), snapshot);
	assert.notStrictEqual(result.goal, goal);
	result.goal.history[0].evidence.push("mutated");
	assert.deepEqual(records[0].evidence, ["e1"]);
});

test("applyVerdicts: an empty batch is a no-op that reports the current status", () => {
	const active = applyVerdicts(makeGoal(), [], CFG, 10);
	assert.equal(active.next, "continue");
	assert.equal(active.goal.status, "active");
	assert.equal(active.goal.updated_at, 1_000);
	assert.equal(applyVerdicts(makeGoal({ status: "paused", paused_reason: "user" }), [], CFG, 10).next, "pause");
	assert.equal(applyVerdicts(makeGoal({ status: "achieved" }), [], CFG, 10).next, "stop");
});

/* ------------------------------------------------------------------ */
/* findGoalTurnMarker / goalTurnOwnership                              */
/* ------------------------------------------------------------------ */

function turnMarker(goalId: unknown, turn: unknown, customType = "pi2_goal_turn") {
	return {
		type: "custom_message",
		customType,
		content: "goal turn",
		display: true,
		details: { goal_id: goalId, turn, max_turns: 10 },
	};
}

test("findGoalTurnMarker: missing or wrong-shaped markers return null", () => {
	assert.equal(findGoalTurnMarker([], "g1"), null);
	assert.equal(findGoalTurnMarker([{ type: "message", message: { role: "user", content: "hi" } }], "g1"), null);
	assert.equal(findGoalTurnMarker([turnMarker("g1", 1, "some_other_type")], "g1"), null);
	assert.equal(findGoalTurnMarker([{ type: "custom_message", customType: "pi2_goal_turn" }], "g1"), null);
	assert.equal(findGoalTurnMarker([turnMarker("g2", 3)], "g1"), null);
});

test("findGoalTurnMarker: wrong goal_id, non-integer turn and junk entries are skipped", () => {
	const entries = [
		null,
		5,
		"x",
		{ details: "nope" },
		turnMarker("g2", 3),
		turnMarker("g1", "2"),
		turnMarker("g1", 1.5),
		turnMarker("g1", Number.NaN),
		turnMarker("g1", Number.POSITIVE_INFINITY),
		turnMarker("g1", 2),
	];
	assert.deepEqual(findGoalTurnMarker(entries, "g1"), { goal_id: "g1", turn: 2 });
	assert.equal(findGoalTurnMarker(entries, "g3"), null);
});

test("findGoalTurnMarker: the last matching marker wins", () => {
	const entries = [turnMarker("g1", 1), turnMarker("g2", 2), turnMarker("g1", 5)];
	assert.deepEqual(findGoalTurnMarker(entries, "g1"), { goal_id: "g1", turn: 5 });
	assert.deepEqual(findGoalTurnMarker([turnMarker("g1", 1), turnMarker("g2", 9)], "g1"), { goal_id: "g1", turn: 1 });
});

test("findGoalTurnMarker: non-array input never throws", () => {
	assert.equal(findGoalTurnMarker(null as unknown as unknown[], "g1"), null);
	assert.equal(findGoalTurnMarker("nope" as unknown as unknown[], "g1"), null);
});

test("goalTurnOwnership: no marker is never owned", () => {
	assert.equal(goalTurnOwnership(null, makeGoal({ id: "g1", turns_used: 5 })), "none");
});

test("goalTurnOwnership: a marker for another goal is never owned", () => {
	const goal = makeGoal({ id: "g1", turns_used: 5 });
	assert.equal(goalTurnOwnership({ goal_id: "g2", turn: 9 }, goal), "none");
});

test("goalTurnOwnership: an already evaluated turn is not owned", () => {
	const goal = makeGoal({ id: "g1", turns_used: 3, last_verdict: { ...vr("continue"), turn: 2 } });
	assert.equal(goalTurnOwnership({ goal_id: "g1", turn: 2 }, goal), "none");
	assert.equal(goalTurnOwnership({ goal_id: "g1", turn: 1 }, goal), "none");
	assert.equal(goalTurnOwnership({ goal_id: "g1", turn: 3 }, goal), "owned");
});

test("goalTurnOwnership: without a last verdict every positive turn is owned", () => {
	const goal = makeGoal({ id: "g1", turns_used: 1 });
	assert.equal(goal.last_verdict, undefined);
	assert.equal(goalTurnOwnership({ goal_id: "g1", turn: 1 }, goal), "owned");
	assert.equal(goalTurnOwnership({ goal_id: "g1", turn: 0 }, goal), "none");
});

/* ------------------------------------------------------------------ */
/* Verdict provenance in the persistence fold                          */
/* ------------------------------------------------------------------ */

test("foldGoalFromEntries: legacy verdict records without provenance fold unchanged", () => {
	const goal = createGoalRecord(normalized(), 100, "gid");
	const legacyRecord = { turn: 1, verdict: "done", reason: "legacy", evidence: ["e"], progress: true, at: 10 };
	const legacy = { ...goal, history: [legacyRecord], last_verdict: legacyRecord };
	const folded = foldGoalFromEntries([stateEntry(legacy as GoalState)], 999);
	assert.equal(folded?.history[0].reason, "legacy");
	assert.equal(folded?.last_verdict?.verdict, "done");
	assert.equal("source" in (folded?.history[0] ?? {}), false);
	assert.equal("evaluator_progress" in (folded?.history[0] ?? {}), false);
});

test("foldGoalFromEntries: optional provenance fields round-trip", () => {
	const goal = createGoalRecord(normalized(), 100, "gid");
	const stored: GoalState = {
		...goal,
		history: [
			{ turn: 1, verdict: "done", reason: "claimed", evidence: ["e"], progress: true, at: 10, source: "evaluator" },
			{
				turn: 1,
				verdict: "continue",
				reason: "verify failed",
				evidence: ["exit 1"],
				progress: false,
				at: 10,
				source: "verify",
				evaluator_progress: true,
			},
		],
		last_verdict: {
			turn: 1,
			verdict: "continue",
			reason: "verify failed",
			evidence: ["exit 1"],
			progress: false,
			at: 10,
			source: "verify",
			evaluator_progress: true,
		},
	};
	const folded = foldGoalFromEntries([stateEntry(stored)], 999);
	assert.equal(folded?.history[0].source, "evaluator");
	assert.equal(folded?.history[0].evaluator_progress, undefined);
	assert.equal(folded?.history[1].source, "verify");
	assert.equal(folded?.history[1].evaluator_progress, true);
	assert.equal(folded?.last_verdict?.source, "verify");
	assert.equal(folded?.last_verdict?.evaluator_progress, true);
});

test("foldGoalFromEntries: malformed provenance values invalidate the entry", () => {
	const goal = createGoalRecord(normalized(), 100, "gid");
	const base = { turn: 1, verdict: "continue", reason: "r", evidence: [], progress: false, at: 10 };
	for (const bad of [{ source: "guard" }, { source: 1 }, { evaluator_progress: "yes" }, { evaluator_progress: null }]) {
		const record = { ...base, ...bad };
		const asHistory = { ...goal, history: [record] } as unknown as GoalState;
		const asLast = { ...goal, last_verdict: record } as unknown as GoalState;
		assert.equal(foldGoalFromEntries([stateEntry(asHistory)], 999), null, JSON.stringify(bad));
		assert.equal(foldGoalFromEntries([stateEntry(asLast)], 999), null, JSON.stringify(bad));
	}
	const good = {
		...goal,
		history: [{ ...base, source: "verify", evaluator_progress: false }],
	} as unknown as GoalState;
	assert.equal(foldGoalFromEntries([stateEntry(good)], 999)?.history[0].source, "verify");
	assert.equal(foldGoalFromEntries([stateEntry(good)], 999)?.history[0].evaluator_progress, false);
	assert.equal(foldGoalFromEntries([stateEntry(good)], 999)?.id, "gid");
});

/* ------------------------------------------------------------------ */
/* Budgets: four dimensions, spend attribution and active wall time    */
/* ------------------------------------------------------------------ */

/**
 * A state with EVERY field set, including all four budgets, non-zero spend,
 * a running active interval and a `budget_hit` that `budgetExceeded` agrees
 * with (`total_tokens` is exactly at `max_tokens`). Used to prove that no
 * field is dropped by `cloneGoal`.
 */
function fullGoal(): GoalState {
	return {
		...makeGoal({ turns_used: 3, max_turns: 100 }),
		max_tokens: 2_000_000,
		max_cost: 5,
		max_wall_ms: 7_200_000,
		turn_usage: {
			input_tokens: 1_500_000,
			output_tokens: 400_000,
			cache_read: 90_000,
			cache_write: 10_000,
			total_tokens: 2_000_000,
			cost: 4.2,
		},
		wall_ms_used: 60_000,
		last_active_at: 10_000,
		budget_hit: "tokens",
	};
}

test("cloneGoal: every field survives a pure transition (applyGoalEdit, empty patch)", () => {
	const goal = fullGoal();
	const next = applyGoalEdit(goal, {}, CFG, 9_999).goal as GoalState;
	assert.notStrictEqual(next, goal);
	// `updated_at` is the one field the transition owns; everything else — the
	// four budgets, turn_usage, wall_ms_used, last_active_at and budget_hit —
	// must come back byte-identical, which fails as soon as cloneGoal forgets one.
	assert.deepEqual({ ...next, updated_at: goal.updated_at }, goal);
});

test("budgetExceeded: each dimension fires, a 0 limit never does", () => {
	// turns
	assert.equal(budgetExceeded(makeGoal({ turns_used: 2, max_turns: 3 }), 10), null);
	assert.equal(budgetExceeded(makeGoal({ turns_used: 3, max_turns: 3 }), 10), "turns");
	assert.equal(budgetExceeded(makeGoal({ turns_used: 0, max_turns: 0 }), 10), null);

	// tokens (total is recomputed from the components)
	const tokens = (used: number): GoalState => ({
		...makeGoal(),
		max_tokens: 1_000,
		turn_usage: { input_tokens: used, output_tokens: 0, cache_read: 0, cache_write: 0, total_tokens: used, cost: 0 },
	});
	assert.equal(budgetExceeded(tokens(999), 10), null);
	assert.equal(budgetExceeded(tokens(1_000), 10), "tokens");
	// A stale stored total is ignored: the components are the truth.
	const stale = { ...tokens(0), turn_usage: { ...emptyTurnUsage(), total_tokens: 999_999 } };
	assert.equal(budgetExceeded(stale, 10), null);
	assert.equal(budgetExceeded({ ...tokens(999), max_tokens: 0 }, 10), null);

	// cost (fractional limit)
	const cost = (spent: number): GoalState => ({
		...makeGoal(),
		max_cost: 0.5,
		turn_usage: { ...emptyTurnUsage(), cost: spent },
	});
	assert.equal(budgetExceeded(cost(0.49), 10), null);
	assert.equal(budgetExceeded(cost(0.5), 10), "cost");
	assert.equal(budgetExceeded({ ...cost(100), max_cost: 0 }, 10), null);

	// wall (banked time, no open interval)
	const wall = (used: number): GoalState => ({
		...makeGoal(),
		max_wall_ms: 1_000,
		wall_ms_used: used,
		last_active_at: 0,
	});
	assert.equal(budgetExceeded(wall(999), 10), null);
	assert.equal(budgetExceeded(wall(1_000), 10), "wall");
	assert.equal(budgetExceeded({ ...wall(999_999), max_wall_ms: 0 }, 10), null);
});

test("budgetExceeded: priority is turns → wall → tokens → cost", () => {
	const all: GoalState = {
		...makeGoal({ turns_used: 5, max_turns: 5 }),
		max_wall_ms: 1_000,
		wall_ms_used: 1_000,
		last_active_at: 0,
		max_tokens: 10,
		max_cost: 1,
		turn_usage: { input_tokens: 10, output_tokens: 0, cache_read: 0, cache_write: 0, total_tokens: 10, cost: 1 },
	};
	assert.equal(budgetExceeded(all, 5_000), "turns");
	const noTurns: GoalState = { ...all, max_turns: 0 };
	assert.equal(budgetExceeded(noTurns, 5_000), "wall");
	const noWall: GoalState = { ...noTurns, max_wall_ms: 0 };
	assert.equal(budgetExceeded(noWall, 5_000), "tokens");
	const noTokens: GoalState = { ...noWall, max_tokens: 0 };
	assert.equal(budgetExceeded(noTokens, 5_000), "cost");
	assert.equal(budgetExceeded({ ...noTokens, max_cost: 0 }, 5_000), null);
});

test("budgetExceeded: wall counts the running interval from last_active_at", () => {
	const goal: GoalState = { ...makeGoal({ max_wall_ms: 10_000 }), wall_ms_used: 4_000, last_active_at: 1_000 };
	assert.equal(activeWallMs(goal, 1_000), 4_000);
	assert.equal(activeWallMs(goal, 6_000), 9_000);
	assert.equal(budgetExceeded(goal, 6_999), null);
	assert.equal(budgetExceeded(goal, 7_000), "wall", "4_000 banked + 6_000 elapsed = the 10_000 limit");

	const frozen = freezeActive(goal, 7_000);
	assert.equal(frozen.wall_ms_used, 10_000);
	assert.equal(frozen.last_active_at, 0);
	assert.equal(activeWallMs(frozen, 999_000), 10_000, "a frozen clock does not tick");
	assert.equal(budgetExceeded(frozen, 999_000), "wall");
});

test("beginActive / freezeActive: open, close and re-open the active interval", () => {
	const goal: GoalState = { ...makeGoal(), wall_ms_used: 100, last_active_at: 0 };
	const started = beginActive(goal, 5_000);
	assert.equal(started.last_active_at, 5_000);
	assert.equal(started.wall_ms_used, 100);
	const frozen = freezeActive(started, 5_250);
	assert.equal(frozen.wall_ms_used, 350);
	assert.equal(frozen.last_active_at, 0);
	// Freezing a frozen goal adds nothing (no open interval to bank).
	assert.deepEqual(freezeActive(frozen, 90_000), frozen);
	// A clock that moved backwards banks zero, never a negative duration.
	const backwards = freezeActive(beginActive(goal, 5_000), 4_000);
	assert.equal(backwards.wall_ms_used, 100);
	assert.notStrictEqual(started, goal);
	assert.equal(goal.last_active_at, 0, "the source goal is never mutated");
});

test("addTurnUsage: accumulates, recomputes total_tokens and never mutates", () => {
	const goal = makeGoal();
	const first: TurnUsage = {
		input_tokens: 1_000,
		output_tokens: 200,
		cache_read: 300,
		cache_write: 50,
		cost: 0.5,
	};
	const next = addTurnUsage(goal, first);
	assert.deepEqual(next.turn_usage, {
		input_tokens: 1_000,
		output_tokens: 200,
		cache_read: 300,
		cache_write: 50,
		total_tokens: 1_550,
		cost: 0.5,
	});
	assert.deepEqual(goal.turn_usage, emptyTurnUsage(), "the source goal keeps its spend");
	assert.notStrictEqual(next, goal);

	const again = addTurnUsage(next, { input_tokens: 10, output_tokens: 20, cache_read: 0, cache_write: 0, cost: 0.25 });
	assert.equal(again.turn_usage.total_tokens, 1_580);
	assert.equal(again.turn_usage.cost, 0.75);
	assert.equal(next.turn_usage.total_tokens, 1_550);

	// Unusable numbers count as 0 instead of poisoning the total.
	const odd = addTurnUsage(goal, {
		input_tokens: Number.NaN,
		output_tokens: -5,
		cache_read: 1,
		cache_write: 0,
		cost: Number.POSITIVE_INFINITY,
	});
	assert.equal(odd.turn_usage.total_tokens, 1);
	assert.equal(odd.turn_usage.cost, 0);
});

test("beginGoalTurn: an exhausted tokens/cost/wall budget pauses with budget_hit", () => {
	const cases = [
		{
			goal: ({
				...makeGoal(),
				max_tokens: 10,
				turn_usage: { ...emptyTurnUsage(), input_tokens: 10, total_tokens: 10 },
			} as GoalState),
			hit: "tokens",
		},
		{ goal: { ...makeGoal(), max_cost: 2, turn_usage: { ...emptyTurnUsage(), cost: 2 } } as GoalState, hit: "cost" },
		{ goal: { ...makeGoal({ max_wall_ms: 1_000 }), wall_ms_used: 1_000, last_active_at: 0 } as GoalState, hit: "wall" },
	];
	for (const { goal, hit } of cases) {
		const result = beginGoalTurn(goal, 5_000);
		assert.equal(result.started, false, hit);
		assert.equal(result.error, "budget_exhausted", hit);
		assert.equal(result.goal.status, "paused", hit);
		assert.equal(result.goal.paused_reason, "budget_exhausted", hit);
		assert.equal(result.goal.budget_hit, hit);
		assert.equal(result.goal.turns_used, goal.turns_used, "no turn is consumed");
		assert.equal(goal.budget_hit, undefined, "the source goal is never mutated");
	}
});

test("beginGoalTurn: a started turn banks the waiting wall time and restarts the clock", () => {
	const goal: GoalState = { ...makeGoal(), wall_ms_used: 100, last_active_at: 1_000 };
	const result = beginGoalTurn(goal, 1_500);
	assert.equal(result.started, true);
	assert.equal(result.goal.wall_ms_used, 600, "100 banked + 500 waited");
	assert.equal(result.goal.last_active_at, 1_500);
	assert.equal(result.goal.turns_used, 1);
});

test("applyVerdicts: banks wall time and re-checks tokens/cost after the turn", () => {
	const goal: GoalState = {
		...makeGoal({ turns_used: 1, max_turns: 100, max_tokens: 1_000 }),
		wall_ms_used: 0,
		last_active_at: 1_000,
		turn_usage: { ...emptyTurnUsage(), input_tokens: 1_000, total_tokens: 1_000 },
	};
	const result = applyVerdicts(goal, [makeVerdictRecord(1, ev("continue"), 4_000)], CFG, 4_000);
	assert.equal(result.next, "pause");
	assert.equal(result.goal.paused_reason, "budget_exhausted");
	assert.equal(result.goal.budget_hit, "tokens");
	assert.equal(result.goal.wall_ms_used, 3_000);
	assert.equal(result.goal.last_active_at, 0);

	// A done verdict still wins over the budget and clears the marker.
	const done = applyVerdicts(goal, [makeVerdictRecord(1, ev("done"), 4_000)], CFG, 4_000);
	assert.equal(done.goal.status, "achieved");
	assert.equal(done.goal.budget_hit, undefined);
});

test("resumeGoal: an exhausted tokens/cost/wall budget refuses and names its own flag", () => {
	const tokens: GoalState = {
		...makeGoal({ max_tokens: 1_000 }),
		status: "paused",
		paused_reason: "budget_exhausted",
		budget_hit: "tokens",
		turn_usage: { ...emptyTurnUsage(), input_tokens: 1_000, total_tokens: 1_000 },
	};
	const tokensRefused = resumeGoal(tokens, 2_000);
	assert.match(tokensRefused.error ?? "", /token budget exhausted/);
	assert.match(tokensRefused.error ?? "", /--tokens/);
	assert.equal(tokensRefused.goal, undefined);

	const cost: GoalState = {
		...makeGoal({ max_cost: 5 }),
		status: "paused",
		paused_reason: "budget_exhausted",
		budget_hit: "cost",
		turn_usage: { ...emptyTurnUsage(), cost: 5 },
	};
	const costRefused = resumeGoal(cost, 2_000);
	assert.match(costRefused.error ?? "", /cost budget exhausted/);
	assert.match(costRefused.error ?? "", /--cost/);

	const wall: GoalState = {
		...makeGoal({ max_wall_ms: 60_000 }),
		status: "paused",
		paused_reason: "budget_exhausted",
		budget_hit: "wall",
		wall_ms_used: 60_000,
		last_active_at: 0,
	};
	const wallRefused = resumeGoal(wall, 2_000);
	assert.match(wallRefused.error ?? "", /wall-clock budget exhausted/);
	assert.match(wallRefused.error ?? "", /--time/);

	// Raising the limit clears the hit marker and lets the goal resume.
	const raised = applyGoalEdit(tokens, { tokens: 2_000 }, CFG, 2_010).goal as GoalState;
	assert.equal(raised.max_tokens, 2_000);
	assert.equal(raised.budget_hit, undefined);
	const resumed = resumeGoal(raised, 2_020).goal as GoalState;
	assert.equal(resumed.status, "active");
	assert.equal(resumed.budget_hit, undefined);
	assert.equal(resumed.last_active_at, 2_020, "resuming restarts the wall clock");
});

test("applyGoalEdit: raises one budget, keeps the others, clears a stale budget_hit only when lifted", () => {
	const goal: GoalState = {
		...makeGoal({ turns_used: 5, max_turns: 5 }),
		max_tokens: 1_000,
		max_cost: 2.5,
		max_wall_ms: 60_000,
		status: "paused",
		paused_reason: "budget_exhausted",
		budget_hit: "turns",
	};
	const raised = applyGoalEdit(goal, { turns: 10 }, CFG, 1_000).goal as GoalState;
	assert.equal(raised.max_turns, 10);
	assert.equal(raised.max_tokens, 1_000);
	assert.equal(raised.max_cost, 2.5);
	assert.equal(raised.max_wall_ms, 60_000);
	assert.equal(raised.budget_hit, undefined);
	assert.equal(raised.status, "paused", "editing does not resume the goal");

	const stillStuck = applyGoalEdit(goal, { objective: "new objective" }, CFG, 1_000).goal as GoalState;
	assert.equal(stillStuck.budget_hit, "turns", "an unrelated edit keeps the reported cause");

	const bad = applyGoalEdit(goal, { tokens: -1 }, CFG, 1_000);
	assert.equal(bad.error, "tokens must be a non-negative integer");
	assert.equal(applyGoalEdit(goal, { cost: -0.5 }, CFG, 1_000).error, "cost must be a non-negative number");
	assert.equal(applyGoalEdit(goal, { wall: 1.5 }, CFG, 1_000).error, "wall must be a non-negative integer (milliseconds)");
});

test("markRecovered: banks the active wall time", () => {
	const goal: GoalState = { ...makeGoal(), wall_ms_used: 100, last_active_at: 1_000 };
	const recovered = markRecovered(goal, 1_400);
	assert.equal(recovered.status, "paused");
	assert.equal(recovered.paused_reason, "recovered");
	assert.equal(recovered.wall_ms_used, 500, "100 banked + 400 active");
	assert.equal(recovered.last_active_at, 0);
});

test("pauseGoal: banks the active wall time; terminal goals are untouched", () => {
	const goal: GoalState = { ...makeGoal(), wall_ms_used: 100, last_active_at: 1_000 };
	const paused = pauseGoal(goal, "user", 1_250);
	assert.equal(paused.wall_ms_used, 350);
	assert.equal(paused.last_active_at, 0);

	const achieved: GoalState = { ...makeGoal({ status: "achieved" }), wall_ms_used: 100, last_active_at: 1_000 };
	assert.deepEqual(pauseGoal(achieved, "user", 1_250), achieved);
});

test("validateGoalPatch: tokens/cost/wall are validated and returned", () => {
	assert.deepEqual(validateGoalPatch({ tokens: 0, cost: 0.5, wall: 0 }), {
		patch: { tokens: 0, cost: 0.5, wall: 0 },
	});
	assert.deepEqual(validateGoalPatch({ tokens: 2_000_000, cost: 5.25, wall: 7_200_000 }), {
		patch: { tokens: 2_000_000, cost: 5.25, wall: 7_200_000 },
	});
	for (const bad of [1.5, -1, Number.NaN, Infinity, "5", null]) {
		assert.ok(validateGoalPatch({ tokens: bad }).error, `tokens ${String(bad)}`);
		assert.ok(validateGoalPatch({ wall: bad }).error, `wall ${String(bad)}`);
	}
	for (const bad of [-0.5, Number.NaN, Infinity, "5", null]) {
		assert.ok(validateGoalPatch({ cost: bad }).error, `cost ${String(bad)}`);
	}
});

/* ------------------------------------------------------------------ */
/* /goal budget flags and the turn prompt                              */
/* ------------------------------------------------------------------ */

test("parseGoalCommand: --tokens / --cost / --time set the spend budgets", () => {
	assert.deepEqual(parseGoalCommand("ship it --tokens 2000000 --cost 5.25 --time 2h"), {
		kind: "start",
		input: { objective: "ship it", tokens: 2_000_000, cost: 5.25, wall: 7_200_000 },
	});
	assert.deepEqual(parseGoalCommand("--time=90s --cost=.5 --tokens=10 ship it"), {
		kind: "start",
		input: { objective: "ship it", tokens: 10, cost: 0.5, wall: 90_000 },
	});
	// 0 means unlimited on every dimension, including a bare `--time 0`.
	assert.deepEqual(parseGoalCommand("go --tokens 0 --cost 0 --time 0"), {
		kind: "start",
		input: { objective: "go", tokens: 0, cost: 0, wall: 0 },
	});
	assert.deepEqual(parseGoalCommand("go --time 10m"), {
		kind: "start",
		input: { objective: "go", wall: 600_000 },
	});
	assert.deepEqual(parseGoalCommand("go --time 1d"), {
		kind: "start",
		input: { objective: "go", wall: 86_400_000 },
	});
});

test("parseGoalCommand: bad budget values are rejected with a named flag", () => {
	for (const [args, flag] of [
		["go --tokens 1.5", "--tokens"],
		["go --tokens -1", "--tokens"],
		["go --tokens", "--tokens"],
		["go --cost abc", "--cost"],
		["go --cost -1", "--cost"],
		["go --cost 1e5", "--cost"],
		["go --time 5", "--time"],
		["go --time 2x", "--time"],
	] as Array<[string, string]>) {
		const result = parseGoalCommand(args);
		assert.equal(result.kind, "error", args);
		if (result.kind === "error") assert.match(result.error, new RegExp(flag), args);
	}
	// `2h ago` parses `--time 2h` and then treats `ago` as the objective word.
	const withObjective = parseGoalCommand("--time 2h ago");
	assert.equal(withObjective.kind, "start");
});

test("parseDurationArg: durations convert to ms; anything else is undefined", () => {
	assert.equal(parseDurationArg("0"), 0);
	assert.equal(parseDurationArg("90s"), 90_000);
	assert.equal(parseDurationArg("10m"), 600_000);
	assert.equal(parseDurationArg("2h"), 7_200_000);
	assert.equal(parseDurationArg("1d"), 86_400_000);
	assert.equal(parseDurationArg(" 2h "), 7_200_000);
	for (const bad of ["", "5", "-2h", "2.5h", "2w", "h", "2h30m", "1e3s"]) {
		assert.equal(parseDurationArg(bad), undefined, bad);
	}
});

test("formatTokenCount / formatCostUsd / formatDurationMs stay compact", () => {
	assert.equal(formatTokenCount(999), "999");
	assert.equal(formatTokenCount(1_200), "1.2k");
	assert.equal(formatTokenCount(2_000_000), "2M");
	assert.equal(formatTokenCount(1_500_000_000), "1.5B");
	assert.equal(formatCostUsd(5), "$5.00");
	assert.equal(formatCostUsd(0.5), "$0.50");
	assert.equal(formatDurationMs(45_000), "45s");
	assert.equal(formatDurationMs(720_000), "12m");
	assert.equal(formatDurationMs(7_200_000), "2h");
	assert.equal(formatDurationMs(7_500_000), "2h 05m");
	assert.equal(formatDurationMs(86_400_000), "1d");
});

test("formatBudgetSummary: only non-zero dimensions are named", () => {
	const none = formatBudgetSummary(makeGoal({ max_turns: 100 }));
	assert.equal(none, "100 turns");
	const unlimitedTurns = formatBudgetSummary(makeGoal({ max_turns: 0 }));
	assert.equal(unlimitedTurns, "unlimited turns");
	const all = formatBudgetSummary(
		makeGoal({ turns_used: 1, max_turns: 5, max_tokens: 2_000_000, max_cost: 5, max_wall_ms: 7_200_000 }),
	);
	assert.equal(all, "5 turns · max 2M tokens · max $5.00 · max 2h");
	const partial = formatBudgetSummary(makeGoal({ max_turns: 5, max_cost: 2.5 }));
	assert.equal(partial, "5 turns · max $2.50");
});

test("buildGoalTurnPrompt: the first section names every non-zero budget", () => {
	const goal = makeGoal({
		turns_used: 1,
		max_turns: 5,
		max_tokens: 2_000_000,
		max_cost: 5,
		max_wall_ms: 7_200_000,
	});
	const prompt = buildGoalTurnPrompt(goal, CFG);
	assert.match(
		prompt,
		/\[pi2-goal\] This is an automated goal turn #1 \(goal: goal-1; turn budget: 5 turns · max 2M tokens · max \$5\.00 · max 2h\)\./,
	);

	const none = buildGoalTurnPrompt(makeGoal({ max_turns: 100 }), CFG);
	assert.match(none, /turn budget: 100 turns\)\./);
	assert.equal(none.includes("max "), false, "no phantom budget text without limits");

	const unlimited = buildGoalTurnPrompt(makeGoal({ max_turns: 0 }), CFG);
	assert.match(unlimited, /turn budget: unlimited turns\)\./);
});

/* ------------------------------------------------------------------ */
/* Plan file sections (`buildGoalTurnPrompt` / `buildEvaluatorPrompt`)  */
/* ------------------------------------------------------------------ */

/** A plan body that makes its head and its tail individually detectable. Marked for `makeGoal`'s default id (`goal-1`) so the ownership gate lets it through. */
function makePlanText(): string {
	return `<!-- pi2-goal: goal-1 -->\nPLAN_HEAD_MARK\n## Progress\n${"p".repeat(5_000)}\nPLAN_TAIL_MARK`;
}

test("buildGoalTurnPrompt: plan section is optional, sits before the previous evaluation", () => {
	const goal: GoalState = {
		...makeGoal({ turns_used: 4, max_turns: 20 }),
		last_verdict: makeVerdictRecord(3, ev("continue", { reason: "R3" }), 30),
	};
	const planPath = "/tmp/x.goal.md";
	const prompt = buildGoalTurnPrompt(goal, CFG, "<!-- pi2-goal: goal-1 -->\n## Progress\nSTEP_ONE_OK", planPath);
	assert.ok(prompt.includes("Plan file (/tmp/x.goal.md):"));
	assert.ok(!prompt.includes(".pi/goal.md"), "no legacy .pi/goal.md path in the prompt");
	assert.ok(prompt.includes(`Keep the plan file at ${planPath} current`));
	assert.ok(prompt.includes("STEP_ONE_OK"));
	const verifyAt = prompt.indexOf("Verify command:");
	const planAt = prompt.indexOf("Plan file (/tmp/x.goal.md):");
	const previousAt = prompt.indexOf("Previous independent evaluation");
	assert.ok(verifyAt >= 0 && planAt > verifyAt, "plan after the verify command");
	assert.ok(previousAt >= 0 && planAt < previousAt, "plan before the previous evaluation");

	// Omitted / undefined / blank plan text without a path: no plan section and
	// no plan-file instruction line (ephemeral sessions must not induce a plan).
	const omitted = buildGoalTurnPrompt(goal, CFG);
	assert.ok(!omitted.includes("Plan file"));
	assert.ok(!omitted.includes("STEP_ONE_OK"));
	assert.ok(!omitted.includes("current: its FIRST line"), "no plan-file contract line without a plan path");
	assert.equal(omitted, buildGoalTurnPrompt(goal, CFG, undefined));
	assert.equal(omitted, buildGoalTurnPrompt(goal, CFG, "   \n\t "));

	// A plan path with no plan text still carries the contract line, but no
	// Plan file section.
	const pathOnly = buildGoalTurnPrompt(goal, CFG, undefined, planPath);
	assert.ok(!pathOnly.includes("Plan file ("), "no plan section without plan text");
	assert.ok(pathOnly.includes(`Keep the plan file at ${planPath} current`));

	// Plan text without a path (ephemeral) carries neither the label fix nor
	// the instruction line: the body is dropped along with the path.
	const noPath = buildGoalTurnPrompt(goal, CFG, "<!-- pi2-goal: goal-1 -->\n## Progress\nSTEP_ONE_OK");
	assert.ok(!noPath.includes("Plan file"));
	assert.equal(noPath, omitted);
});

test("buildGoalTurnPrompt: plan body capped at 4000 chars, head kept", () => {
	const prompt = buildGoalTurnPrompt(makeGoal({ turns_used: 2 }), CFG, makePlanText(), "/tmp/x.goal.md");
	assert.ok(prompt.includes("PLAN_HEAD_MARK"), "head of the plan kept");
	assert.ok(!prompt.includes("PLAN_TAIL_MARK"), "tail of the plan clipped");
	assert.ok(!prompt.includes("p".repeat(4_000)), "plan body clipped to the 4000-char cap");
});

test("buildGoalTurnPrompt: a 9030-char objective is delivered whole beside a small done_when", () => {
	// Max-min fair allocation regression: the tiny sections must come out whole
	// first, and only then may the objective take all the budget that is left.
	const objective = `HEAD${"x".repeat(9_024)}TAILMARK`;
	const goal = makeGoal({ objective, done_when: "small done", verify: "npm test" });
	const prompt = buildGoalTurnPrompt(goal, CFG);
	assert.ok(prompt.includes(objective), "the whole oversized objective reaches the prompt");
	assert.ok(prompt.includes("small done"));
	assert.ok(prompt.endsWith("- Do not stop just because this turn is ending."));
});

test("buildGoalTurnPrompt: worst case still keeps the whole Instructions section", () => {
	// Every earlier section at its own maximum plus a 4000-char plan, with the
	// objective at the new 20000-char cap: the prompt must stay within the
	// 24000-char budget with the Instructions section intact.
	const goal: GoalState = {
		...makeGoal({
			turns_used: 999,
			max_turns: 1_000,
			objective: "o".repeat(20_000),
			done_when: "d".repeat(4_000),
			verify: "v".repeat(2_000),
			evaluator_failures: 5,
		}),
		last_verdict: makeVerdictRecord(
			998,
			ev("continue", {
				reason: "r".repeat(1_000),
				evidence: Array.from({ length: 5 }, (_, i) => `EV${i}-${"e".repeat(400)}`),
				next_step: "n".repeat(1_000),
			}),
			5,
		),
	};
	const prompt = buildGoalTurnPrompt(goal, CFG, "p".repeat(4_000), "/tmp/x.goal.md");
	assert.ok(prompt.length <= 24_000, `prompt length ${prompt.length}`);
	assert.ok(prompt.includes("Instructions:"), "instructions section present");
	assert.ok(
		prompt.includes("Do not stop just because this turn is ending."),
		"the closing instruction line survives the budget",
	);
	// Not just present: the prompt END is the intact last instruction line, i.e.
	// nothing was clipped off the tail of the Instructions section.
	assert.ok(
		prompt.endsWith("- Do not stop just because this turn is ending."),
		`prompt tail: ${JSON.stringify(prompt.slice(-80))}`,
	);
	assert.ok(!prompt.includes("d".repeat(2_100)), "the other oversized sections are the parts that were clipped");
});

test("buildGoalTurnPrompt: instructions state the plan-file contract only with a plan path", () => {
	const planPath = "/tmp/x.goal.md";
	const prompt = buildGoalTurnPrompt(makeGoal(), CFG, undefined, planPath);
	assert.match(prompt, new RegExp(`plan file at ${planPath.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}`), "instructions name the session plan path");
	assert.ok(!prompt.includes(".pi/goal.md"), "the legacy path never appears");
	assert.match(prompt, /Progress, Next step, Evidence/);
	assert.match(prompt, /whenever the plan changes/i);
	assert.match(prompt, /next goal turn and to the evaluator/i);
	// The goal id rides in the header and in the marker the model must write.
	assert.match(prompt, /\(goal: goal-1; turn budget:/);
	assert.match(prompt, /<!-- pi2-goal: goal-1 -->/, "instructions carry the exact plan marker for this goal");

	// Ephemeral (no plan path): the whole contract line and its marker are gone.
	const ephemeral = buildGoalTurnPrompt(makeGoal(), CFG);
	assert.ok(!ephemeral.includes("Keep the plan file"), "no plan-file instruction without a plan path");
	assert.ok(!ephemeral.includes("<!-- pi2-goal:"), "no marker instruction without a plan path");
});

test("buildEvaluatorPrompt: plan section sits after the turn line and before the ledger", () => {
	const goal: GoalState = {
		...makeGoal({ turns_used: 2, max_turns: 10 }),
		history: [makeVerdictRecord(1, ev("continue", { reason: "R1" }), 1)],
	};
	const { userPrompt } = buildEvaluatorPrompt(goal, makeEvidence(), CFG, "<!-- pi2-goal: goal-1 -->\n## Progress\nPLAN_CLAIM");
	assert.ok(userPrompt.includes("Plan file (the agent's own claims, not evidence):"));
	assert.ok(userPrompt.includes("PLAN_CLAIM"));
	const turnAt = userPrompt.indexOf("Turn: 2 / 10");
	const planAt = userPrompt.indexOf("Plan file (the agent's own claims, not evidence):");
	const ledgerAt = userPrompt.indexOf("Recent verdicts (bounded ledger");
	assert.ok(turnAt >= 0 && planAt > turnAt, "plan after the turn line");
	assert.ok(ledgerAt >= 0 && planAt < ledgerAt, "plan before the ledger");

	const omitted = buildEvaluatorPrompt(goal, makeEvidence(), CFG).userPrompt;
	assert.ok(!omitted.includes("Plan file"));
	assert.equal(omitted, buildEvaluatorPrompt(goal, makeEvidence(), CFG, undefined).userPrompt);
	assert.equal(omitted, buildEvaluatorPrompt(goal, makeEvidence(), CFG, "  ").userPrompt);
});

test("buildEvaluatorPrompt: plan body capped at 4000 chars, head kept", () => {
	const { userPrompt } = buildEvaluatorPrompt(makeGoal(), makeEvidence(), CFG, makePlanText());
	assert.ok(userPrompt.includes("PLAN_HEAD_MARK"), "head of the plan kept");
	assert.ok(!userPrompt.includes("PLAN_TAIL_MARK"), "tail of the plan clipped");
	assert.ok(!userPrompt.includes("p".repeat(4_000)), "plan body clipped to the 4000-char cap");
});

test("buildEvaluatorPrompt: system prompt forbids counting the plan as evidence", () => {
	const { systemPrompt } = buildEvaluatorPrompt(makeGoal(), makeEvidence(), CFG);
	assert.match(systemPrompt, /plan file is the agent's own claim, never evidence/i);
	assert.match(systemPrompt, /cannot justify "done"/i);
});

/* ------------------------------------------------------------------ */
/* Evaluator verdict ledger                                            */
/* ------------------------------------------------------------------ */

test("buildVerdictLedger: empty or unusable history renders (none)", () => {
	for (const history of [undefined, null, [], "nope", [null, { reason: "no turn" }]]) {
		const ledger = buildVerdictLedger(history);
		assert.match(ledger, /^Recent verdicts \(bounded ledger, oldest first/);
		assert.match(ledger, /\n\(none\)$/);
	}
});

test("buildVerdictLedger: keeps at most 8 verdict one-liners, tagged by source", () => {
	const history: VerdictRecord[] = [];
	for (let i = 1; i <= 12; i += 1) {
		history.push(
			makeVerdictRecord(
				i,
				ev("continue", { reason: `R${i}`, progress: i % 2 === 0 }),
				i,
				i === 12 ? { source: "verify" } : {},
			),
		);
	}
	const ledger = buildVerdictLedger(history);
	assert.match(ledger, /at most 8 verdicts/);
	for (let i = 5; i <= 11; i += 1) {
		assert.ok(
			ledger.includes(`- turn ${i} [evaluator]: continue — R${i} (progress=${i % 2 === 0})`),
			`turn ${i} one-liner`,
		);
	}
	assert.ok(ledger.includes("- turn 12 [verify]: continue — R12 (progress=true)"), "verify source tag");
	assert.ok(!ledger.includes("- turn 4 ["), "the oldest verdicts are dropped");
	assert.ok(!ledger.includes("- turn 3 ["), "the oldest verdicts are dropped");
});

test("buildVerdictLedger: de-duplicates evidence across the last 5 verdicts", () => {
	const history: VerdictRecord[] = [
		makeVerdictRecord(1, ev("continue", { reason: "R1", evidence: ["OLD_ONLY"] }), 1),
		makeVerdictRecord(2, ev("continue", { reason: "R2", evidence: ["SHARED", "E2"] }), 2),
		makeVerdictRecord(3, ev("continue", { reason: "R3", evidence: ["  shared  "] }), 3),
		makeVerdictRecord(4, ev("continue", { reason: "R4", evidence: ["SHARED"] }), 4),
		makeVerdictRecord(5, ev("continue", { reason: "R5", evidence: ["E5"] }), 5),
		makeVerdictRecord(6, ev("continue", { reason: "R6", evidence: ["E6"] }), 6),
	];
	const ledger = buildVerdictLedger(history);
	assert.equal(ledger.split("SHARED").length - 1, 1, "one SHARED bullet after de-duplication");
	assert.ok(!ledger.includes("shared"), "the newest spelling wins, older casing dropped");
	assert.ok(!ledger.includes("OLD_ONLY"), "evidence older than the last 5 verdicts is not harvested");
	assert.ok(ledger.includes("- E2"));
	assert.ok(ledger.includes("- E6"));
});

test("buildVerdictLedger: at most 8 evidence bullets, the newest win", () => {
	const history: VerdictRecord[] = [];
	const letters = ["A", "B", "C", "D", "E"];
	for (let i = 0; i < letters.length; i += 1) {
		history.push(makeVerdictRecord(i + 1, ev("continue", { reason: `R${i}`, evidence: [`${letters[i]}1`, `${letters[i]}2`] }), i));
	}
	const ledger = buildVerdictLedger(history);
	const bullets = ledger.split("\n").filter((line) => line.startsWith("- ") && !line.startsWith("- turn "));
	assert.equal(bullets.length, 8, `bullet count ${bullets.length}`);
	assert.ok(!ledger.includes("- A1"), "the two oldest bullets are dropped");
	assert.ok(!ledger.includes("- A2"), "the two oldest bullets are dropped");
	assert.ok(ledger.includes("- B1"));
	assert.ok(ledger.includes("- E2"), "the newest bullet survives");
});

test("buildVerdictLedger: 3000-char budget drops evidence first, never the newest verdict", () => {
	const history: VerdictRecord[] = [];
	for (let i = 1; i <= 8; i += 1) {
		const evidence = Array.from({ length: 3 }, (_, j) => `EV${i}-${j}-${"y".repeat(200)}`);
		history.push(makeVerdictRecord(i, ev("continue", { reason: `R${i}-${"x".repeat(150)}`, evidence }), i));
	}
	const ledger = buildVerdictLedger(history);
	assert.ok(ledger.length <= MAX_LEDGER_CHARS, `ledger length ${ledger.length}`);
	// Evidence goes first: every verdict one-liner is still there.
	for (let i = 1; i <= 8; i += 1) {
		assert.ok(ledger.includes(`- turn ${i} [evaluator]:`), `verdict ${i} survives the budget`);
	}
	// The oldest collected evidence went first, the newest evidence stayed.
	assert.ok(ledger.includes("EV8-2-"), "newest evidence kept");
	assert.ok(!ledger.includes("EV6-1-"), "oldest collected evidence dropped");
	const bullets = ledger.split("\n").filter((line) => line.startsWith("- ") && !line.startsWith("- turn "));
	assert.ok(bullets.length > 0 && bullets.length < 8, `bullets kept: ${bullets.length}`);
});

test("buildEvaluatorPrompt: the ledger replaces the old fixed 3-verdict window", () => {
	const history: VerdictRecord[] = [];
	for (let i = 1; i <= 9; i += 1) {
		history.push(makeVerdictRecord(i, ev("continue", { reason: `HIST${i}` }), i));
	}
	const goal: GoalState = { ...makeGoal({ turns_used: 10 }), history };
	const { userPrompt } = buildEvaluatorPrompt(goal, makeEvidence(), CFG);
	assert.ok(userPrompt.includes("HIST9"), "newest verdict visible");
	assert.ok(userPrompt.includes("HIST2"), "verdict 8 records back is still visible");
	assert.ok(!userPrompt.includes("HIST1"), "only the oldest record falls out of the 8-record ledger");
});

/* ------------------------------------------------------------------ */
/* Scope isolation: stale goal turns, superseded boundary, plan owner  */
/* ------------------------------------------------------------------ */

/** A context-shaped `pi2_goal_turn` message (NOT a branch entry). */
function turnContextMessage(goalId: unknown, details?: unknown) {
	return {
		role: "custom",
		customType: "pi2_goal_turn",
		content: "[pi2-goal] automated goal turn",
		display: true,
		details: details !== undefined ? details : { goal_id: goalId, turn: 1, max_turns: 10 },
		timestamp: 1,
	};
}

test("scope isolation: goal-turn context messages are identified by role/customType/details", () => {
	assert.equal(isGoalTurnMessage(turnContextMessage("g1")), true);
	assert.equal(isGoalTurnMessage({ role: "user", content: "hi" }), false);
	assert.equal(isGoalTurnMessage({ role: "custom", customType: "other", details: { goal_id: "g1" } }), false);
	assert.equal(isGoalTurnMessage(null), false);
	assert.equal(goalTurnMessageGoalId(turnContextMessage("g1")), "g1");
	assert.equal(goalTurnMessageGoalId(turnContextMessage(undefined, undefined)), null);
	assert.equal(goalTurnMessageGoalId({ role: "custom", customType: "pi2_goal_turn" }), null);
	assert.equal(goalTurnMessageGoalId({ role: "user", details: { goal_id: "g1" } }), null);
});

test("scope isolation: filterStaleGoalTurnMessages drops other goals' turns, keeps everything else", () => {
	const system = { role: "system" as const, content: "sys" };
	const stale = turnContextMessage("old-goal");
	const current = turnContextMessage("new-goal");
	const boundary = { role: "custom", customType: "pi2_goal_superseded", content: "ended", details: { previous_goal_id: "old-goal", goal_id: "new-goal" } };
	const other = { role: "custom", customType: "something_else", content: "keep me", details: {} };
	const user = { role: "user" as const, content: "please continue" };
	const assistant = { role: "assistant" as const, content: "working" };
	const messages = [system, stale, boundary, current, other, user, assistant];
	const out = filterStaleGoalTurnMessages(messages, "new-goal");
	assert.deepEqual(out, [system, boundary, current, other, user, assistant]);
	assert.equal(messages.length, 7, "input array is not mutated");
	assert.equal(out[0], system);
	assert.equal(out[2], current, "current goal's turn keeps its identity");
});

test("scope isolation: with no current goal every goal turn is stale, untouched lists keep identity", () => {
	const current = turnContextMessage("g1");
	const malformed = { role: "custom", customType: "pi2_goal_turn", content: "x" };
	const messages = [current, malformed, { role: "user" as const, content: "hi" }];
	assert.deepEqual(filterStaleGoalTurnMessages(messages, null), [{ role: "user", content: "hi" }]);
	assert.deepEqual(filterStaleGoalTurnMessages(messages, ""), [{ role: "user", content: "hi" }]);
	// Nothing stale -> the SAME array reference comes back (cache-safe no-op).
	const clean = [turnContextMessage("g1"), { role: "user" as const, content: "hi" }];
	assert.equal(filterStaleGoalTurnMessages(clean, "g1"), clean);
	const noGoalTurns = [{ role: "user" as const, content: "hi" }];
	assert.equal(filterStaleGoalTurnMessages(noGoalTurns, null), noGoalTurns);
});

test("scope isolation: the superseded boundary names both goals and forbids citing the old one", () => {
	const replaced = buildGoalSupersededPrompt("old-goal", "new-goal");
	assert.ok(replaced.includes("old-goal"));
	assert.ok(replaced.includes("new-goal"));
	assert.match(replaced, /belong to that ended goal/);
	assert.match(replaced, /do not cite them as evidence/);
	const cleared = buildGoalSupersededPrompt("old-goal", null);
	assert.ok(cleared.includes("old-goal"));
	assert.match(cleared, /no active goal/);
	assert.match(buildGoalSupersededPrompt(null, null), /\(unknown\)/);
});

test("plan ownership: extractPlanGoalId reads only the first non-empty line", () => {
	assert.equal(extractPlanGoalId("<!-- pi2-goal: g1 -->\n## Progress"), "g1");
	assert.equal(extractPlanGoalId("\n\n  <!-- pi2-goal: g1 -->  \n## Progress"), "g1");
	assert.equal(extractPlanGoalId("## Progress\n<!-- pi2-goal: g1 -->"), null, "a later marker is not ownership");
	assert.equal(extractPlanGoalId("## Progress"), null);
	assert.equal(extractPlanGoalId(""), null);
	assert.equal(extractPlanGoalId(null), null);
	assert.equal(extractPlanGoalId(42), null);
});

test("plan ownership: ownedPlanText injects only on an exact goal-id match", () => {
	const owned = "<!-- pi2-goal: g1 -->\n## Progress\nSTEP";
	assert.equal(ownedPlanText(owned, "g1"), owned);
	assert.equal(ownedPlanText(`  ${owned}  `, "g1"), owned, "surrounding whitespace is trimmed");
	assert.equal(ownedPlanText(owned, "g2"), "", "another goal's plan never injects");
	assert.equal(ownedPlanText("## Progress\nSTEP", "g1"), "", "an unmarked legacy plan never injects");
	assert.equal(ownedPlanText("", "g1"), "");
	assert.equal(ownedPlanText(undefined, "g1"), "");
	assert.equal(ownedPlanText(owned, ""), "");
});

test("plan ownership: both prompts omit mismatched and unmarked plans, keep the matching one", () => {
	const goal = makeGoal({ turns_used: 2 }); // id "goal-1"
	for (const plan of ["<!-- pi2-goal: other -->\n## Progress\nSTALE_STEP", "## Progress\nLEGACY_STEP"]) {
		assert.ok(!buildGoalTurnPrompt(goal, CFG, plan, "/tmp/x.goal.md").includes("Plan file"), "turn prompt omits the stale plan");
		assert.ok(!buildEvaluatorPrompt(goal, makeEvidence(), CFG, plan).userPrompt.includes("Plan file"), "evaluator omits the stale plan");
	}
	const owned = "<!-- pi2-goal: goal-1 -->\n## Progress\nSTEP_ONE_OK";
	assert.ok(buildGoalTurnPrompt(goal, CFG, owned, "/tmp/x.goal.md").includes("STEP_ONE_OK"), "turn prompt keeps the owned plan");
	assert.ok(buildEvaluatorPrompt(goal, makeEvidence(), CFG, owned).userPrompt.includes("STEP_ONE_OK"), "evaluator keeps the owned plan");
});
