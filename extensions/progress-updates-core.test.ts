/**
 * Hermetic unit tests for `extensions/progress-updates-core.ts` and the event
 * wiring of `extensions/progress-updates.ts`.
 *
 * No pi process, no provider, no filesystem: the core is pure functions and
 * the extension is exercised through a stub `pi` that captures the registered
 * handlers. Run with `node --test extensions/progress-updates-core.test.ts`.
 */

import assert from "node:assert/strict";
import { test } from "node:test";

import {
	AFTER_SECONDS,
	AFTER_TOOL_CALLS,
	MAX_CONSECUTIVE_NUDGES,
	MIN_CALLS_FOR_TIME,
	createProgressState,
	evaluateProgress,
	type ProgressState,
} from "./progress-updates-core.ts";
import progressUpdates, { PROGRESS_GUIDELINE, PROGRESS_REMINDER } from "./progress-updates.ts";

/* ------------------------------------------------------------------ */
/* Transcript helpers                                                  */
/* ------------------------------------------------------------------ */

function user(content: string, timestamp?: number) {
	return {
		role: "user",
		content,
		...(timestamp === undefined ? {} : { timestamp }),
	};
}

function assistant(content: unknown, timestamp?: number) {
	return {
		role: "assistant",
		content,
		...(timestamp === undefined ? {} : { timestamp }),
	};
}

function text(value: string) {
	return { type: "text", text: value };
}

function thinking(value: string) {
	return { type: "thinking", thinking: value };
}

function toolCall(name = "read") {
	return { type: "toolCall", id: name, name, arguments: {} };
}

function toolCalls(count: number) {
	return Array.from({ length: count }, (_value, index) => toolCall(`call_${index}`));
}

function toolResult() {
	return { role: "toolResult", content: [{ type: "text", text: "ok" }] };
}

/** Append one assistant message carrying `count` toolCall blocks. */
function appendCalls(base: unknown[], count: number, timestamp?: number): unknown[] {
	return [...base, assistant(toolCalls(count), timestamp)];
}

/* ------------------------------------------------------------------ */
/* Core: thresholds and the two triggers                               */
/* ------------------------------------------------------------------ */

test("constants match the frozen contract", () => {
	assert.equal(AFTER_TOOL_CALLS, 5);
	assert.equal(AFTER_SECONDS, 120);
	assert.equal(MIN_CALLS_FOR_TIME, 2);
	assert.equal(MAX_CONSECUTIVE_NUDGES, 3);
});

test("4 calls do not remind, exactly 5 calls remind", () => {
	const base = [user("start", 1_000)];
	const first = evaluateProgress(base, 1_000);
	const second = evaluateProgress(appendCalls(base, 4), 1_001, first.state);
	assert.equal(second.remind, false);
	assert.equal(second.state.calls, 4);
	const third = evaluateProgress(appendCalls(base, 5), 1_002, second.state);
	assert.equal(third.remind, true);
	assert.equal(third.state.calls, 5);
	assert.equal(third.state.nudges, 1);
	assert.equal(third.state.callsAtLastNudge, 5);
});

test("the first request never reminds even with calls already present", () => {
	const result = evaluateProgress(appendCalls([user("start", 1_000)], 5), 1_001);
	assert.equal(result.remind, false);
	assert.equal(result.state.hasTicked, true);
});

test("0 calls never remind even long past the time threshold", () => {
	const messages = [user("start", 1_000)];
	let state: ProgressState = createProgressState();
	for (const now of [1_000, 1_000 + AFTER_SECONDS * 1000, 1_000 + 10 * AFTER_SECONDS * 1000]) {
		const result = evaluateProgress(messages, now, state);
		assert.equal(result.remind, false);
		state = result.state;
	}
	assert.equal(state.calls, 0);
});

/* ------------------------------------------------------------------ */
/* Core: what counts and what resets                                   */
/* ------------------------------------------------------------------ */

test("thinking blocks neither reset the count nor count as calls", () => {
	const messages = [user("start", 1_000), assistant([thinking("hmm"), ...toolCalls(4)], 1_100)];
	const first = evaluateProgress([user("start", 1_000)], 1_000);
	const second = evaluateProgress(messages, 1_200, first.state);
	assert.equal(second.state.calls, 4);
	assert.equal(second.remind, false);
	assert.equal(second.state.anchorKey, first.state.anchorKey);
});

test("visible assistant text resets the count and becomes the new anchor", () => {
	const first = evaluateProgress([user("start", 1_000)], 1_000);
	const fourCalls = evaluateProgress(appendCalls([user("start", 1_000)], 4), 1_100, first.state);
	assert.equal(fourCalls.state.calls, 4);
	const withText = evaluateProgress(
		[...appendCalls([user("start", 1_000)], 4), assistant([text("progress: found the bug")])],
		1_200,
		fourCalls.state,
	);
	assert.equal(withText.state.calls, 0);
	assert.equal(withText.state.nudges, 0);
	assert.notEqual(withText.state.anchorKey, fourCalls.state.anchorKey);
	assert.equal(withText.remind, false);
});

test("whitespace-only assistant text does not reset", () => {
	const base = [user("start", 1_000)];
	const first = evaluateProgress(base, 1_000);
	const four = evaluateProgress(appendCalls(base, 4), 1_100, first.state);
	const blank = evaluateProgress([...appendCalls(base, 4), assistant([text("   \n\t")])], 1_200, four.state);
	assert.equal(blank.state.calls, 4);
	assert.equal(blank.state.anchorKey, four.state.anchorKey);
});

test("text then toolCall in the same assistant message resets and counts afterwards", () => {
	const base = [user("start", 1_000)];
	const first = evaluateProgress(base, 1_000);
	const four = evaluateProgress(appendCalls(base, 4), 1_100, first.state);
	const mixed = evaluateProgress(
		[...appendCalls(base, 4), assistant([text("Next I will read the tests"), toolCall("read")])],
		1_200,
		four.state,
	);
	assert.equal(mixed.state.calls, 1);
	assert.notEqual(mixed.state.anchorKey, four.state.anchorKey);
	const remaining = evaluateProgress(
		[...appendCalls(base, 4), assistant([text("Next I will read the tests"), ...toolCalls(5)])],
		1_201,
		four.state,
	);
	assert.equal(remaining.remind, true);
	assert.equal(remaining.state.calls, 5);
});

test("a new user message resets the count and nudge streak", () => {
	const base = [user("first", 1_000)];
	const first = evaluateProgress(base, 1_000);
	const reminded = evaluateProgress(appendCalls(base, 5), 1_100, first.state);
	assert.equal(reminded.remind, true);
	assert.equal(reminded.state.nudges, 1);
	const next = evaluateProgress(
		[...appendCalls(base, 5), user("new instruction", 2_000)],
		2_000,
		reminded.state,
	);
	assert.equal(next.state.calls, 0);
	assert.equal(next.state.nudges, 0);
	assert.equal(next.state.callsAtLastNudge, 0);
	assert.equal(next.state.windowStartAt, 2_000);
});

test("toolResult, system and custom messages neither reset nor count", () => {
	const base = [user("start", 1_000)];
	const first = evaluateProgress(base, 1_000);
	const four = evaluateProgress(appendCalls(base, 4), 1_100, first.state);
	const noise = evaluateProgress(
		[
			...appendCalls(base, 4),
			toolResult(),
			{ role: "system", content: "mid-conversation patch" },
			{ role: "custom", content: "custom payload" },
			toolResult(),
		],
		1_200,
		four.state,
	);
	assert.equal(noise.state.calls, 4);
	assert.equal(noise.state.anchorKey, four.state.anchorKey);
	assert.equal(noise.remind, false);
});

test("synthetic user-role notes injected by other extensions are ignored", () => {
	const base = [user("start", 1_000)];
	const four = evaluateProgress(appendCalls(base, 4), 1_100, evaluateProgress(base, 1_000).state);
	assert.equal(four.state.calls, 4);

	// The default todo extension pushes this synthetic user message on every
	// request while a list is non-empty; treating it as a user prompt would reset
	// the window every time and L2 would never fire.
	const withFiveCallsAndTodoNote = [
		...appendCalls(base, 5),
		{
			role: "user",
			content: "[todo] 1/2 completed — in progress: Do the work\n- ○ Remaining",
			timestamp: 1_200,
		},
	];
	const five = evaluateProgress(withFiveCallsAndTodoNote, 1_200, four.state);
	assert.equal(five.state.calls, 5);
	assert.equal(five.remind, true);
	assert.equal(five.state.anchorKey, four.state.anchorKey, "anchor stays on the real user message");

	const otherNotes = [
		{
			role: "user",
			content: "[SYSTEM NOTIFICATION - NOT USER INPUT]\n[Background bash tasks found ...]",
			timestamp: 1_300,
		},
		{
			role: "user",
			content: [{ type: "text", text: "[pi2 state] Post-compaction state snapshot" }],
			timestamp: 1_400,
		},
	];
	const afterNotes = evaluateProgress([...withFiveCallsAndTodoNote, ...otherNotes], 1_400, five.state);
	assert.equal(afterNotes.state.calls, 5);
	assert.equal(afterNotes.state.anchorKey, four.state.anchorKey);
	assert.equal(afterNotes.remind, false);
});

test("a todo note appearing or disappearing does not look like a shortened transcript", () => {
	const base = [user("start", 1_000)];
	const withTodo = [
		...appendCalls(base, 5),
		{ role: "user", content: "[todo] 1/1 completed", timestamp: 1_100 },
	];
	const first = evaluateProgress(withTodo, 1_100, evaluateProgress(base, 1_000).state);
	assert.equal(first.remind, true);

	// The list is cleared: the synthetic note vanishes from the next request and
	// one more tool call is appended. The nudge streak must survive (calls 6,
	// nudges still 1) instead of resetting as if the transcript had shortened.
	const noteGone = [...appendCalls(base, 5), assistant(toolCalls(1), 1_200)];
	const next = evaluateProgress(noteGone, 1_200, first.state);
	assert.equal(next.state.calls, 6);
	assert.equal(next.state.nudges, 1);
	assert.equal(next.remind, false);
});

test("a real user message after a todo note still resets the window", () => {
	const base = [user("start", 1_000)];
	const first = evaluateProgress(
		[...appendCalls(base, 5), { role: "user", content: "[todo] 1/1 completed", timestamp: 1_100 }],
		1_100,
		evaluateProgress(base, 1_000).state,
	);
	assert.equal(first.remind, true);
	const next = evaluateProgress(
		[
			...appendCalls(base, 5),
			{ role: "user", content: "[todo] 1/1 completed", timestamp: 1_100 },
			user("please also check the tests", 2_000),
		],
		2_000,
		first.state,
	);
	assert.equal(next.state.calls, 0);
	assert.equal(next.state.nudges, 0);
	assert.equal(next.state.windowStartAt, 2_000);
});

test("toolCall then text in the same assistant message leaves the text as the latest anchor", () => {
	const base = [user("start", 1_000)];
	const first = evaluateProgress(base, 1_000);
	const result = evaluateProgress(
		[user("start", 1_000), assistant([toolCall("read"), text("Here is where it stands.")])],
		1_200,
		first.state,
	);
	assert.equal(result.state.calls, 0);
	assert.equal(result.remind, false);
	assert.notEqual(result.state.anchorKey, first.state.anchorKey);
});

/* ------------------------------------------------------------------ */
/* Core: reminder spacing and consecutive cap                          */
/* ------------------------------------------------------------------ */

test("after a reminder, 4 more calls do not remind and the 5th does", () => {
	const base = [user("start", 1_000)];
	const first = evaluateProgress(base, 1_000);
	const firstNudge = evaluateProgress(appendCalls(base, 5), 1_100, first.state);
	assert.equal(firstNudge.remind, true);
	const plusFour = [...appendCalls(base, 5), assistant(toolCalls(4), 1_200)];
	const four = evaluateProgress(plusFour, 1_200, firstNudge.state);
	assert.equal(four.remind, false);
	assert.equal(four.state.calls, 9);
	const plusFive = [...appendCalls(base, 5), assistant(toolCalls(5), 1_300)];
	const five = evaluateProgress(plusFive, 1_300, four.state);
	assert.equal(five.remind, true);
	assert.equal(five.state.calls, 10);
	assert.equal(five.state.callsAtLastNudge, 10);
});

test("consecutive reminders stop at 3 and resume after visible text", () => {
	const base = [user("start", 1_000)];
	let state = evaluateProgress(base, 1_000).state;
	let messages = base;
	let lastRemind = false;
	for (let round = 1; round <= MAX_CONSECUTIVE_NUDGES + 1; round += 1) {
		messages = appendCalls(messages, 5, 1_000 + round * 10);
		const result = evaluateProgress(messages, 1_000 + round * 10, state);
		state = result.state;
		if (round <= MAX_CONSECUTIVE_NUDGES) {
			assert.equal(result.remind, true, `round ${round}`);
			assert.equal(state.nudges, round);
			lastRemind = result.remind;
		} else {
			assert.equal(result.remind, false, "4th consecutive reminder is suppressed");
			assert.equal(state.nudges, MAX_CONSECUTIVE_NUDGES);
			assert.equal(lastRemind, true);
		}
	}
	// Visible assistant text resets the streak; tool calls after it count again.
	const resumed = [...messages, assistant([text("Here is where things stand."), ...toolCalls(5)], 2_000)];
	const result = evaluateProgress(resumed, 2_000, state);
	assert.equal(result.remind, true);
	assert.equal(result.state.nudges, 1);
});

/* ------------------------------------------------------------------ */
/* Core: time trigger                                                  */
/* ------------------------------------------------------------------ */

test("time trigger: 2 calls + 120s remind, 119s does not", () => {
	const anchorAt = 1_000_000;
	const base = [user("start", anchorAt)];
	let state = evaluateProgress(base, anchorAt).state;
	const two = appendCalls(base, 2, anchorAt + 10);
	const at119 = evaluateProgress(two, anchorAt + 119_000, state);
	assert.equal(at119.remind, false);
	state = at119.state;
	const at120 = evaluateProgress(two, anchorAt + 120_000, state);
	assert.equal(at120.remind, true);
	assert.equal(at120.state.nudges, 1);
});

test("time trigger needs at least 2 calls since the last reminder", () => {
	const anchorAt = 1_000_000;
	const base = [user("start", anchorAt)];
	let state = evaluateProgress(base, anchorAt).state;
	const one = appendCalls(base, 1, anchorAt + 10);
	const late = evaluateProgress(one, anchorAt + 10 * 60_000, state);
	assert.equal(late.remind, false);
});

test("a time reminder resets the time window", () => {
	const anchorAt = 1_000_000;
	const base = [user("start", anchorAt)];
	let state = evaluateProgress(base, anchorAt).state;
	const two = appendCalls(base, 2, anchorAt + 10);
	const rem = evaluateProgress(two, anchorAt + AFTER_SECONDS * 1000, state);
	assert.equal(rem.remind, true);
	state = rem.state;
	const reminderAt = anchorAt + AFTER_SECONDS * 1000;
	const four = appendCalls(two, 2, reminderAt + 1_000);
	// Only 2 calls since the reminder (< AFTER_TOOL_CALLS) and < 120s elapsed.
	const early = evaluateProgress(four, reminderAt + 119_000, state);
	assert.equal(early.remind, false);
	state = early.state;
	const due = evaluateProgress(four, reminderAt + 120_000, state);
	assert.equal(due.remind, true);
	assert.equal(due.state.nudges, 2);
});

/* ------------------------------------------------------------------ */
/* Core: anchor changes, shortening and missing timestamps             */
/* ------------------------------------------------------------------ */

test("a shortened transcript resets nudges and calls", () => {
	const base = [user("start", 1_000)];
	let state = evaluateProgress(base, 1_000).state;
	const full = appendCalls(base, 5, 1_100);
	const reminded = evaluateProgress(full, 1_100, state);
	assert.equal(reminded.remind, true);
	state = reminded.state;
	const shortened = evaluateProgress(base, 1_200, state);
	assert.equal(shortened.state.calls, 0);
	assert.equal(shortened.state.nudges, 0);
	assert.equal(shortened.state.callsAtLastNudge, 0);
});

test("an anchor identity change resets nudges even at the same length", () => {
	const base = [user("first task", 1_000)];
	let state = evaluateProgress(base, 1_000).state;
	const reminded = evaluateProgress(appendCalls(base, 5, 1_100), 1_100, state);
	assert.equal(reminded.remind, true);
	state = reminded.state;
	const switched = [user("branch task", 3_000)];
	const next = evaluateProgress(switched, 3_000, state);
	assert.equal(next.state.nudges, 0);
	assert.equal(next.state.calls, 0);
	assert.equal(next.state.windowStartAt, 3_000);
});

test("an anchor without a timestamp uses its first observation, not epoch 0", () => {
	const base = [user("start")];
	const first = evaluateProgress(base, 50_000);
	assert.equal(first.remind, false);
	assert.equal(first.state.anchorTimestamp, null);
	assert.equal(first.state.anchorObservedAt, 50_000);
	assert.equal(first.state.windowStartAt, 50_000);
	const two = appendCalls(base, 2);
	const oneSecondLater = evaluateProgress(two, 51_000, first.state);
	assert.equal(oneSecondLater.remind, false);
	const twoMinutesLater = evaluateProgress(two, 50_000 + AFTER_SECONDS * 1000, oneSecondLater.state);
	assert.equal(twoMinutesLater.remind, true);
});

/* ------------------------------------------------------------------ */
/* Extension wiring                                                    */
/* ------------------------------------------------------------------ */

type AnyHandler = (event: any, ctx?: unknown) => unknown;

function createStubPi() {
	const handlers = new Map<string, AnyHandler[]>();
	const on = (name: string, handler: AnyHandler) => {
		const list = handlers.get(name) ?? [];
		list.push(handler);
		handlers.set(name, list);
	};
	const pi = { on } as unknown as Parameters<typeof progressUpdates>[0];
	return { pi, handlers };
}

test("extension: before_agent_start appends the guideline once and is idempotent", () => {
	const { pi, handlers } = createStubPi();
	progressUpdates(pi);
	const before = handlers.get("before_agent_start");
	assert.ok(before && before.length === 1);
	const options: { promptGuidelines?: string[] } = { promptGuidelines: ["existing rule"] };
	const event = { systemPromptOptions: options };
	before[0](event);
	before[0](event);
	assert.deepEqual(options.promptGuidelines, ["existing rule", PROGRESS_GUIDELINE]);
	assert.equal(options.promptGuidelines?.filter((rule) => rule === PROGRESS_GUIDELINE).length, 1);
});

test("extension: context_with_system wiring, reminder shape and no context hook", () => {
	const { pi, handlers } = createStubPi();
	progressUpdates(pi);
	assert.equal(handlers.has("context"), false, "must not register the context hook");
	const contextHandlers = handlers.get("context_with_system");
	assert.ok(contextHandlers && contextHandlers.length === 1);
	const handler = contextHandlers[0];

	const system = { role: "system", content: "base system prompt", timestamp: 1 };
	const patch = { role: "system", content: "mid-conversation patch", timestamp: 2 };
	const start = Date.now();
	const baseUser = { role: "user", content: "do the work", timestamp: start };
	const messages = [system, patch, baseUser];

	// First request: 0 calls -> no reminder, undefined return.
	assert.equal(handler({ messages }), undefined);

	// 4 calls -> still below threshold, undefined.
	const fourMessages = [...messages, assistant(toolCalls(4), start)];
	assert.equal(handler({ messages: fourMessages }), undefined);

	// 5th call -> reminder appended to a new array, original untouched.
	const fiveMessages = [...messages, assistant(toolCalls(5), start)];
	const snapshot = JSON.stringify(fiveMessages);
	const result = handler({ messages: fiveMessages });
	assert.ok(result !== undefined && result !== null && typeof result === "object");
	const out = (result as { messages: unknown[] }).messages;
	assert.ok(Array.isArray(out));
	assert.notEqual(out, fiveMessages);
	assert.equal(out.length, fiveMessages.length + 1);
	assert.equal(fiveMessages.length, messages.length + 1, "original messages array is not mutated");
	assert.equal(JSON.stringify(fiveMessages), snapshot, "messages are not mutated at all");
	for (let index = 0; index < fiveMessages.length; index += 1) {
		assert.equal(out[index], fiveMessages[index], "system/user message order and identity preserved");
	}
	assert.equal(JSON.stringify(out.slice(0, -1)), snapshot, "system messages keep their exact bytes");
	const tail = out[out.length - 1] as { role?: unknown; content?: unknown; timestamp?: unknown };
	assert.equal(tail.role, "user");
	assert.equal(tail.content, PROGRESS_REMINDER);
	assert.equal(typeof tail.timestamp, "number");
});

test("extension: session_start and session_tree reset the nudge window", () => {
	for (const eventName of ["session_start", "session_tree"]) {
		const { pi, handlers } = createStubPi();
		progressUpdates(pi);
		const handler = handlers.get("context_with_system")?.[0];
		const reset = handlers.get(eventName)?.[0];
		assert.ok(handler, "context_with_system handler registered");
		assert.ok(reset, `${eventName} reset handler registered`);

		const start = 1_000_000;
		const base = [
			{ role: "system", content: "sys", timestamp: start },
			{ role: "user", content: "go", timestamp: start },
		];
		// Module-level state is shared across tests in this file: start from a
		// clean window so the first tick really is the first tick.
		reset({});
		const fiveCalls = [...base, assistant(toolCalls(5), start + 10)];
		assert.equal(handler({ messages: fiveCalls }), undefined, "first tick initializes the window");

		// Without a reset the next request (10 calls total) would remind. After a
		// session start or tree switch the state is fresh, so the first tick is
		// silent again and only the following accumulation reminds.
		const tenCalls = [...base, assistant(toolCalls(10), start + 20)];
		reset({});
		assert.equal(handler({ messages: tenCalls }), undefined, `${eventName} reset suppresses the stale window`);
		const fifteenCalls = [...base, assistant(toolCalls(15), start + 30)];
		assert.ok(handler({ messages: fifteenCalls }), "a new reminder fires after the reset window refills");
	}
});

test("extension: before_agent_start tolerates a missing systemPromptOptions", () => {
	const { pi, handlers } = createStubPi();
	progressUpdates(pi);
	const before = handlers.get("before_agent_start")?.[0];
	assert.ok(before);
	assert.equal(before({}), undefined);
});

test("extension: guideline and reminder constants are the frozen texts", () => {
	assert.equal(
		PROGRESS_GUIDELINE,
		[
			"The user sees your assistant text but only a collapsed summary of consecutive tool calls.",
			"During multi-step work, keep them oriented with a brief one-sentence progress update at natural checkpoints — before your first tool call, before a new phase, after a notable finding, when changing direction, or when you are blocked — then continue with the next tool call in the same assistant message; never end your turn to wait after an update.",
			"Skip narrating trivial single calls, do not restate the plan or your internal reasoning, and keep the final answer self-contained.",
		].join(" "),
	);
	assert.equal(
		PROGRESS_REMINDER,
		[
			"[progress] Several tool calls have run since your last user-visible update.",
			"The user only sees a collapsed summary of that work.",
			"Write one short sentence in your assistant text (what you found or did, and what comes next), then continue with the next tool call in the same assistant message.",
		].join(" "),
	);
});
