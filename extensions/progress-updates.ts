/**
 * Progress updates: keep the user oriented during long runs of tool calls.
 *
 * L1 (prompt guideline): `before_agent_start` appends a byte-constant rule to
 * `event.systemPromptOptions.promptGuidelines` — pi's structured prompt
 * channel, so the prompt sections are diffed and the cache prefix stays
 * stable. The `includes` check keeps a reused options object from growing a
 * duplicate bullet on every turn.
 *
 * L2 (in-flight reminder): `context_with_system` evaluates the full transcript
 * before each LLM call and, when the model has gone long enough without
 * assistant text the user can see, appends one temporary `user` message at the
 * tail of a new messages array. The reminder is never persisted to the session
 * file and system messages (including mid-conversation patches) keep their
 * order and bytes. This hook is `context_with_system`, NOT `context`: pi runs
 * `restoreSystemMessages` after the `context` hooks to rebuild the leading
 * prompt/tool state, which folds mid-conversation system messages and
 * invalidates the entire cached prefix; `context_with_system` runs after that
 * restoration and owns the messages as-is, so appending a tail message keeps
 * the cached prefix intact.
 *
 * Fixed constants only — no config, environment variables, files, tools or UI.
 * The extension must load before any extension that returns `systemPrompt`
 * (vision / todo / subagent): pi discards later structured prompt modifications
 * once a handler returns a forced prompt string.
 *
 * Synthetic user-role notes injected by other extensions' `context` hooks
 * (todo's `[todo]` note, bg-tasks' `[SYSTEM NOTIFICATION - NOT USER INPUT]`
 * report, compaction's `[pi2 state]` snapshot) are not user input and are
 * ignored by the counting scan — otherwise the default todo extension would
 * reset the window on every request and L2 would never fire.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

import { createProgressState, evaluateProgress, type ProgressState } from "./progress-updates-core.ts";

export const PROGRESS_GUIDELINE = [
	"The user sees your assistant text but only a collapsed summary of consecutive tool calls.",
	"During multi-step work, keep them oriented with a brief one-sentence progress update at natural checkpoints — before your first tool call, before a new phase, after a notable finding, when changing direction, or when you are blocked — then continue with the next tool call in the same assistant message; never end your turn to wait after an update.",
	"Skip narrating trivial single calls, do not restate the plan or your internal reasoning, and keep the final answer self-contained.",
].join(" ");

export const PROGRESS_REMINDER = [
	"[progress] Several tool calls have run since your last user-visible update.",
	"The user only sees a collapsed summary of that work.",
	"Write one short sentence in your assistant text (what you found or did, and what comes next), then continue with the next tool call in the same assistant message.",
].join(" ");

// Module-level state survives across calls to the context_with_system handler.
let state: ProgressState = createProgressState();

export default function progressUpdates(pi: ExtensionAPI): void {
	// L1: byte-constant discipline guideline, structured prompt channel.
	pi.on("before_agent_start", (event) => {
		const options = event.systemPromptOptions;
		if (!options) return undefined;
		const rules = options.promptGuidelines ?? [];
		if (!rules.includes(PROGRESS_GUIDELINE)) {
			options.promptGuidelines = [...rules, PROGRESS_GUIDELINE];
		}
		return undefined;
	});

	// A new session or a branch switch must not inherit the previous window's
	// nudge streak.
	const resetState = (): void => {
		state = createProgressState();
	};
	pi.on("session_start", resetState);
	pi.on("session_tree", resetState);

	// L2: temporary tail reminder, never written to disk and never touching
	// the system messages carried by context_with_system.
	pi.on("context_with_system", (event) => {
		const now = Date.now();
		const evaluation = evaluateProgress(event.messages, now, state);
		state = evaluation.state;
		if (!evaluation.remind) return undefined;
		return {
			messages: [
				...event.messages,
				{ role: "user" as const, content: PROGRESS_REMINDER, timestamp: now },
			],
		};
	});
}
