/**
 * Pure logic for the progress-updates extension (`extensions/progress-updates.ts`).
 *
 * The extension sees the full transcript before every LLM call and must decide
 * whether the model has gone too long without writing assistant text the user
 * can actually see (pi collapses consecutive tool calls into a summary). All of
 * the counting, windowing and nudge-limit rules live here so
 * `node --test extensions/progress-updates-core.test.ts` can assert them
 * hermetically; the extension file only owns event wiring and module state.
 *
 * Zero pi dependency on purpose (same split as `extensions/title-core.ts`):
 * this file imports nothing at all, so it can be loaded outside a pi process.
 */

/** Tool calls in the current window before a reminder is due. */
export const AFTER_TOOL_CALLS = 5;
/** Elapsed time in the current window before a reminder is due ... */
export const AFTER_SECONDS = 120;
/** ... provided at least this many calls happened since the last reminder. */
export const MIN_CALLS_FOR_TIME = 2;
/** Cap on consecutive reminders without a new user message / visible text. */
export const MAX_CONSECUTIVE_NUDGES = 3;

/**
 * User-role messages that are NOT user input: other extensions' `context`
 * hooks run before `context_with_system` and push synthetic `user` messages
 * into the request (todo's status note, bg-tasks' completion wake notes,
 * compaction's post-compaction state snapshot). Treating them as a user prompt
 * would reset the counting window on every request — with the default todo
 * extension active and a non-empty list, L2 would never fire. Our own
 * `[progress]` reminder is listed too (it is transient and never in a later
 * transcript, but ignoring it is the same rule).
 */
export const INJECTED_USER_NOTE_PREFIXES = [
	"[todo]",
	"[SYSTEM NOTIFICATION - NOT USER INPUT]",
	"[pi2 state]",
	"[progress]",
];

export interface ProgressState {
	/** Identity of the message (and block) that started the current window. */
	anchorKey: string | null;
	/** Anchor message timestamp in ms, when the transcript provides one. */
	anchorTimestamp: number | null;
	/** First `now` at which an anchor without a timestamp was observed. */
	anchorObservedAt: number | null;
	/** Assistant toolCall blocks since the anchor. */
	calls: number;
	/** Reminders sent since the anchor last changed. */
	nudges: number;
	/** Value of `calls` when the last reminder was sent. */
	callsAtLastNudge: number;
	/** Start (ms) of the timing window since the last anchor/reminder. */
	windowStartAt: number | null;
	/** Visible transcript length last observed, to detect a shortened transcript. */
	messageCount: number;
	/** False on the very first evaluation, so the first request never reminds. */
	hasTicked: boolean;
}

export interface ProgressEvaluation {
	remind: boolean;
	state: ProgressState;
}

interface Anchor {
	key: string;
	timestamp: number | null;
}

/** Characters kept from the anchor's text; the rest only contributes its length. */
const FINGERPRINT_HEAD_CHARS = 256;
const INJECTED_NOTE_HEAD_CHARS = 64;

interface TextSummary {
	length: number;
	head: string;
}

function textSummary(text: string): TextSummary {
	return { length: text.length, head: text.slice(0, FINGERPRINT_HEAD_CHARS) };
}

/**
 * Bounded text extraction from message content (string or block array).
 * Only `text` blocks contribute; thinking, tool calls and images do not, so a
 * base64 image payload is never serialized or hashed on every request.
 */
function contentTextSummary(content: unknown, maxChars: number = FINGERPRINT_HEAD_CHARS): TextSummary {
	if (typeof content === "string") {
		return { length: content.length, head: content.slice(0, maxChars) };
	}
	if (!Array.isArray(content)) {
		return { length: 0, head: "" };
	}
	let length = 0;
	let head = "";
	for (const block of content) {
		if (!isRecord(block) || block.type !== "text" || typeof block.text !== "string") continue;
		length += block.text.length;
		if (head.length < maxChars) {
			head += block.text.slice(0, maxChars - head.length);
		}
	}
	return { length, head };
}

function isInjectedUserNote(message: Record<string, unknown>): boolean {
	const head = contentTextSummary(message.content, INJECTED_NOTE_HEAD_CHARS).head.trimStart();
	return INJECTED_USER_NOTE_PREFIXES.some((prefix) => head.startsWith(prefix));
}

function createAnchorKey(
	role: "user" | "assistant",
	index: number,
	blockIndex: number,
	timestamp: number | null,
	summary: TextSummary,
): string {
	return [
		role,
		String(index),
		String(blockIndex),
		timestamp === null ? "none" : String(timestamp),
		String(summary.length),
		hashContent(summary.head),
	].join(":");
}

/** FNV-1a: cheap deterministic identity for the bounded text head. */
function hashContent(text: string): string {
	let hash = 0x811c9dc5;
	for (let i = 0; i < text.length; i += 1) {
		hash ^= text.charCodeAt(i);
		hash = Math.imul(hash, 0x01000193);
	}
	return (hash >>> 0).toString(16);
}

function isRecord(value: unknown): value is Record<string, unknown> {
	return typeof value === "object" && value !== null;
}

function messageTimestamp(message: Record<string, unknown>): number | null {
	const timestamp = message.timestamp;
	return typeof timestamp === "number" && Number.isFinite(timestamp) ? timestamp : null;
}

interface ScanResult {
	calls: number;
	anchor: Anchor | null;
	/**
	 * Messages that are real transcript entries: injected user-role notes are
	 * excluded, so a todo note appearing/disappearing between requests cannot
	 * look like a shortened transcript and reset the window.
	 */
	meaningfulCount: number;
}

/**
 * Walk the transcript in order and count assistant toolCall blocks since the
 * last reset anchor:
 *  - a real user message resets the count and becomes the anchor; synthetic
 *    user-role notes injected by other extensions' context hooks are ignored;
 *  - a visible assistant text block (non-empty after trim) resets the count
 *    and becomes the anchor at that block's position — so a text block that
 *    precedes toolCall blocks in the same assistant message resets first and
 *    then counts those calls (a text block after toolCall blocks is the latest
 *    anchor, so those calls sit before it and do not count);
 *  - thinking blocks neither reset nor count;
 *  - toolResult / system / custom messages neither reset nor count.
 */
function scanTranscript(messages: readonly unknown[]): ScanResult {
	let calls = 0;
	let anchor: Anchor | null = null;
	let meaningfulCount = 0;

	for (let index = 0; index < messages.length; index += 1) {
		const message = messages[index];
		if (!isRecord(message) || typeof message.role !== "string") continue;

		if (message.role === "user") {
			if (isInjectedUserNote(message)) continue;
			meaningfulCount += 1;
			const timestamp = messageTimestamp(message);
			calls = 0;
			anchor = {
				key: createAnchorKey("user", index, -1, timestamp, contentTextSummary(message.content)),
				timestamp,
			};
			continue;
		}

		meaningfulCount += 1;
		if (message.role !== "assistant") continue;

		const timestamp = messageTimestamp(message);
		const content = message.content;
		if (typeof content === "string") {
			if (content.trim() !== "") {
				calls = 0;
				anchor = {
					key: createAnchorKey("assistant", index, -1, timestamp, textSummary(content)),
					timestamp,
				};
			}
			continue;
		}
		if (!Array.isArray(content)) continue;

		for (let blockIndex = 0; blockIndex < content.length; blockIndex += 1) {
			const block = content[blockIndex];
			if (!isRecord(block)) continue;
			if (block.type === "text" && typeof block.text === "string" && block.text.trim() !== "") {
				calls = 0;
				anchor = {
					key: createAnchorKey("assistant", index, blockIndex, timestamp, textSummary(block.text)),
					timestamp,
				};
			} else if (block.type === "toolCall") {
				calls += 1;
			}
		}
	}

	return { calls, anchor, meaningfulCount };
}

/** Fresh state for a new extension instance / the first evaluation. */
export function createProgressState(): ProgressState {
	return {
		anchorKey: null,
		anchorTimestamp: null,
		anchorObservedAt: null,
		calls: 0,
		nudges: 0,
		callsAtLastNudge: 0,
		windowStartAt: null,
		messageCount: 0,
		hasTicked: false,
	};
}

/**
 * Evaluate the full transcript at `now` (ms) against the previous state and
 * return whether a progress reminder should be injected plus the next state.
 *
 * Pure: `previous` is never mutated, and the returned state is all the
 * extension needs to keep across calls.
 */
export function evaluateProgress(
	messages: readonly unknown[],
	now: number,
	previous?: ProgressState,
): ProgressEvaluation {
	const prev = previous ?? createProgressState();
	const { calls, anchor, meaningfulCount } = scanTranscript(messages);
	const anchorKey = anchor?.key ?? null;

	// A new anchor (new user message or new visible text), a shortened
	// transcript (compaction / branch switch), or a call count that went
	// backwards all invalidate the old window and nudge streak.
	const reset = anchorKey !== prev.anchorKey || meaningfulCount < prev.messageCount || calls < prev.calls;

	let nudges = reset ? 0 : prev.nudges;
	let callsAtLastNudge = reset ? 0 : prev.callsAtLastNudge;
	let anchorTimestamp: number | null;
	let anchorObservedAt: number | null;
	let windowStartAt: number | null;

	if (reset) {
		anchorTimestamp = anchor?.timestamp ?? null;
		anchorObservedAt = anchor !== null && anchor.timestamp === null ? now : null;
		// The window starts at the anchor time when known; an anchor without a
		// timestamp starts at its first observation (`now`).
		windowStartAt = anchor === null ? null : (anchor.timestamp ?? now);
	} else {
		anchorTimestamp = prev.anchorTimestamp;
		anchorObservedAt = prev.anchorObservedAt;
		windowStartAt = prev.windowStartAt;
		if (anchor !== null && windowStartAt === null) {
			anchorObservedAt = anchorObservedAt ?? now;
			windowStartAt = anchorObservedAt;
		}
	}

	let remind = false;
	if (
		prev.hasTicked &&
		anchor !== null &&
		windowStartAt !== null &&
		calls > 0 &&
		nudges < MAX_CONSECUTIVE_NUDGES
	) {
		const callsSinceNudge = calls - callsAtLastNudge;
		const elapsedMs = now - windowStartAt;
		const byCalls = callsSinceNudge >= AFTER_TOOL_CALLS;
		const byTime = callsSinceNudge >= MIN_CALLS_FOR_TIME && elapsedMs >= AFTER_SECONDS * 1000;
		if (byCalls || byTime) {
			remind = true;
			nudges += 1;
			callsAtLastNudge = calls;
			windowStartAt = now;
		}
	}

	const state: ProgressState = {
		anchorKey,
		anchorTimestamp,
		anchorObservedAt,
		calls,
		nudges,
		callsAtLastNudge,
		windowStartAt,
		messageCount: meaningfulCount,
		hasTicked: true,
	};
	return { remind, state };
}
