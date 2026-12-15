/**
 * Parallel tool-calling guidance for pi2.nvim RPC sessions.
 *
 * Loaded into every RPC process (parent and sub-session child) unconditionally:
 * pi executes sibling tool calls from one assistant message concurrently by
 * default, and this static guideline nudges the model to batch independent
 * read-only calls instead of spending a turn on each one. It pairs the nudge
 * with the safety boundary: dependent calls and edits/writes/stateful bash
 * must stay sequential, so the model does not parallelize a read with the
 * edit that consumes it.
 *
 * The guideline goes through pi's structured `systemPromptOptions.promptGuidelines`
 * (not a returned systemPrompt), so pi diffs the prompt sections and keeps the
 * cache prefix stable; the text is byte-constant across turns (same rationale
 * as extensions/vision.ts CAPABILITY_NOTE). The `includes` check keeps a
 * reused options object from growing a duplicate bullet on every turn.
 */
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const PARALLEL_GUIDELINE = [
	"When several independent calls are needed (for example multiple read calls, separate read-only grep/find/ls searches, or independent read-only bash commands), issue them together in one assistant message instead of one call per turn — pi runs sibling tool calls concurrently.",
	"Do not batch calls whose arguments depend on another call's result, and keep edits, writes, and stateful bash commands sequential.",
].join(" ");

export default function parallelTools(pi: ExtensionAPI): void {
	pi.on("before_agent_start", (event) => {
		const options = event.systemPromptOptions;
		const rules = options.promptGuidelines ?? [];
		if (!rules.includes(PARALLEL_GUIDELINE)) {
			options.promptGuidelines = [...rules, PARALLEL_GUIDELINE];
		}
	});
}
