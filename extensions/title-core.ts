/**
 * Pure logic for automatic session titles — the half of `extensions/title.ts`
 * that can be unit-tested without pi, a provider or a network.
 *
 * Why a separate file: every quality bug the audit behind this feature found
 * (`doc/sessions.md#auto-session-titles`) is a *decision*
 * — where to cut a title, what to strip from the user message, which words to
 * forbid — not an I/O problem. Keeping those decisions here means
 * `node --test extensions/title-core.test.ts` (`make test-ts`) can assert them
 * hermetically, while `title.ts` stays an event-wiring shell.
 *
 * Zero pi dependency on purpose: importing `@earendil-works/*` would make this
 * file impossible to load outside a pi process. Only node builtins are used,
 * and the file exports no `default` (it is not an extension entry point, so pi
 * can never pick it up when someone globs `extensions/*.ts`).
 */

import { closeSync, openSync, readSync, readdirSync, statSync } from "node:fs";
import { basename, join } from "node:path";
import { StringDecoder } from "node:string_decoder";

/** Title settings, mirroring pi2.nvim's `pi.TitleConfig` (`lua/pi/title.lua`). */
export interface TitleConfig {
	enabled: boolean;
	/** Fallback cap: code points. */
	maxChars: number;
	/** Primary cap: display columns (a CJK character is 2 columns). */
	maxWidth: number;
	lang: string | null;
	model: string | null;
	refine: boolean;
	refineAfterTurns: number;
	avoidSiblings: number;
}

/** `first` = draft after turn 0, `refine` = settle once, `regenerate` = user asked. */
export type PromptMode = "first" | "refine" | "regenerate";

/**
 * Prefix of the private RPC prompt pi2.nvim's loop module sends so a
 * fresh-context loop's *parent* session can be named.
 *
 * Why it exists: in fresh mode every round runs in a child session
 * (`pi.subsessions.spawn_round`), so the parent never gets a `turn_end` or an
 * `agent_settled` and the T1/T2 phases never fire — :PiSessions would show
 * `(unnamed)` for the whole loop. The loop prompt is the session's request, so
 * it travels here as a synthetic `prompt` RPC command that `title.ts`'s `input`
 * handler always consumes (`{ action: "handled" }`): it never becomes a user
 * message and never starts a run.
 *
 * Must stay byte-identical to `TITLE_TRIGGER_PREFIX` in `lua/pi/loop.lua`. The
 * double-underscore prefix is deliberately not a slash command (pi would route
 * that to an extension command) and not something a user types by accident.
 */
export const LOOP_TITLE_TRIGGER_PREFIX = "__pi2_internal_loop_title__ ";

/**
 * Payload of a loop-title trigger, or `null` when this input is not one.
 *
 * Two gates keep a real prompt safe: only the RPC source can be a trigger (a
 * user typing the prefix, or another extension sending it through
 * `sendUserMessage`, stays an ordinary message), and the payload must be
 * non-empty after trimming (there is nothing to name otherwise). The returned
 * payload is trimmed, so the caller can hand it straight to
 * `stripUserPreamble`/`buildBasis`.
 */
export function parseLoopTitleTrigger(text: unknown, source: unknown): string | null {
	if (source !== "rpc") return null;
	if (typeof text !== "string") return null;
	if (!text.startsWith(LOOP_TITLE_TRIGGER_PREFIX)) return null;
	const payload = text.slice(LOOP_TITLE_TRIGGER_PREFIX.length).trim();
	return payload === "" ? null : payload;
}

/** What one code point costs in display columns. */
function charWidth(code: number): number {
	// Zero-width: combining marks and the format/joiner block. Counting them as
	// 1 would make "é" (e + U+0301) two columns wide and every truncation check
	// disagree with what the sidebar actually draws.
	if (code >= 0x0300 && code <= 0x036f) return 0;
	if (code >= 0x200b && code <= 0x200f) return 0;
	if (code >= 0xfe00 && code <= 0xfe0f) return 0;
	// Wide: Hangul Jamo, CJK radicals → Yi, Hangul syllables, CJK compatibility
	// ideographs, CJK compatibility forms, fullwidth forms, emoji, and the two
	// astral CJK planes. This is East-Asian-Width "W/F" minus the rare Greek
	// ambiguous blocks — the audit only needs the CJK/emoji split right.
	if (code >= 0x1100 && code <= 0x115f) return 2;
	if (code >= 0x2e80 && code <= 0xa4cf) return 2;
	if (code >= 0xac00 && code <= 0xd7a3) return 2;
	if (code >= 0xf900 && code <= 0xfaff) return 2;
	if (code >= 0xfe30 && code <= 0xfe6f) return 2;
	if (code >= 0xff00 && code <= 0xff60) return 2;
	if (code >= 0xffe0 && code <= 0xffe6) return 2;
	if (code >= 0x1f300 && code <= 0x1f9ff) return 2;
	if (code >= 0x20000 && code <= 0x2fffd) return 2;
	if (code >= 0x30000 && code <= 0x3fffd) return 2;
	return 1;
}

/** A "word" character for the purpose of not cutting a word in half. */
function isWordChar(char: string): boolean {
	return /[0-9A-Za-z]/.test(char);
}

/**
 * Display width in terminal columns: CJK / fullwidth / emoji count 2,
 * combining marks and zero-width joiners count 0, everything else 1.
 *
 * Why it exists: `max_chars` counts *code points*, so "40 chars" is up to 80
 * columns for Chinese — and 67.9% of the titles in the 40-char era were wider
 * than the ~30 columns `:PiSessions` gives them (`lua/pi/ui/sessions.lua`
 * `fit_row`). The width, not the code-point count, is what the user sees get
 * chopped, so the primary budget has to be measured in columns.
 * Approximation only (no full East-Asian-Width table): a ±1 column disagreement
 * with Lua's `strdisplaywidth` is harmless, `fit_row` still clips.
 */
export function displayWidth(text: string): number {
	let width = 0;
	for (let i = 0; i < text.length; i += 1) {
		const code = text.codePointAt(i) ?? 0;
		// Surrogate pair: `codePointAt` returned the astral code point, so skip
		// the low surrogate.
		if (code > 0xffff) i += 1;
		width += charWidth(code);
	}
	return width;
}

/**
 * Truncate to `maxWidth` display columns at a word/punctuation boundary,
 * appending "…" (one column) when something was cut.
 *
 * Why: 23.6% of the audited names ended in "…" and 84% of those were cut *inside*
 * a word ("Inventory of relational migrations schem…"), which is what makes a
 * sidebar full of names unreadable. Latin text therefore backs off to the last
 * whitespace; CJK may be cut between characters (that is a legal break there),
 * so `中文字符串` at 5 columns is `中文…`, never `中文…` with half a glyph.
 */
export function truncateWidth(text: string, maxWidth: number): string {
	const max = Number.isFinite(maxWidth) ? Math.floor(maxWidth) : 0;
	if (max <= 0) return "";
	if (displayWidth(text) <= max) return text;
	// The ellipsis costs one column, so the body gets the rest.
	const budget = max - 1;
	const chars = Array.from(text);
	let width = 0;
	let cut = 0;
	for (let i = 0; i < chars.length; i += 1) {
		const cost = charWidth(chars[i].codePointAt(0) ?? 0);
		if (width + cost > budget) break;
		width += cost;
		cut = i + 1;
	}
	if (cut === 0) return "…";
	let head = chars.slice(0, cut).join("");
	const dropped = chars[cut];
	const last = chars[cut - 1];
	if (dropped !== undefined && last !== undefined && isWordChar(dropped) && isWordChar(last)) {
		// Cut landed inside a Latin word: drop the partial word, keeping the
		// separator that preceded it ("hello world foo" @9 → "hello …").
		const boundary = /\S+$/.exec(head);
		if (boundary !== null && boundary.index > 0) head = head.slice(0, boundary.index);
	}
	head = head.replace(/[,，、;；:：.]+$/, "");
	if (/\s$/.test(head)) head = head.replace(/\s+$/, " ");
	return head === "" ? "…" : `${head}…`;
}

/** Shorter than this, a prompt is the request itself — never a padded brief. */
const PREAMBLE_FLOOR = 40;

/** A label-only terminator (`Repo:`, `只读任务：`) may not swallow a whole sentence. */
const MAX_LABEL_CHARS = 24;

/** Sentence enders for a role preamble: strip through the first one. */
const PREAMBLE_ENDERS = ["。", "\n", "\r", "！", "？", ". ", "! ", "? "];

/** Label enders — only used when the prefix before them is short (a label). */
const LABEL_ENDERS = ["：", ":", "，", ","];

/**
 * A leading `Label: value` line (`Repo:`, `工作目录 …`) plus the value token.
 *
 * 51.5% of the audited first messages open with one of these, and 66.7% of them
 * carry an absolute path; after the path→basename step this is the only thing
 * left of the "where" half of a dispatch brief.
 */
const LABEL_LINE =
	/^(?:Repo|Repository|仓库|工作目录|工作区|Project root|Cwd)\s*[:：]?\s*([^\s。．，,；;：:！!？?]+)/i;

/**
 * Where the leading role preamble ends, or -1 when this line has none.
 *
 * Every alternative is a pattern measured in the audit (§7): 51.5% of first
 * user messages open with `你是…` / `你负责…` / `You are…` / `READ-ONLY` /
 * `Repo:`, and those words carry zero title signal while eating the budget.
 */
function preambleCut(text: string): number {
	const head = /^(?:你(?:是|负责)|You are\b|You're\b|READ[-\s]?ONLY\b|只读)/i.exec(text);
	if (head === null) return -1;
	let end = -1;
	for (const ender of PREAMBLE_ENDERS) {
		const index = text.indexOf(ender, head[0].length - 1);
		if (index < 0) continue;
		const after = index + ender.length;
		if (end < 0 || after < end) end = after;
	}
	for (const ender of LABEL_ENDERS) {
		const index = text.indexOf(ender, head[0].length - 1);
		if (index < 0) continue;
		// "你是实现代理，读仓库" is still a preamble; "只读审计任务：给…加层级"
		// only is one when the label itself is short.
		if (displayWidth(text.slice(0, index)) > MAX_LABEL_CHARS) continue;
		const after = index + ender.length;
		if (end < 0 || after < end) end = after;
	}
	return end;
}

/**
 * Trim a preamble down to `budget` code points, marking the cut with "…".
 * Code points, not columns: this is a text budget for the prompt, and the
 * display width is enforced separately on the title output.
 */
function clipChars(text: string, budget: number): string {
	const limit = Number.isFinite(budget) ? Math.floor(budget) : 0;
	if (limit <= 0) return "";
	const chars = Array.from(text);
	if (chars.length <= limit) return chars.join("");
	return `${chars.slice(0, Math.max(0, limit - 1)).join("")}…`;
}

/**
 * Strip role preamble, absolute paths, `@file` refs, `[file: …]` refs, code
 * fences and XML tags; collapse whitespace; clip to `budget` code points.
 *
 * Why: this is the "context is filthy" fix (§7). 51.5% of first messages open
 * with a role brief, 66.7% carry an absolute path inside the first 200 chars,
 * 8.3% are a byte-identical dispatch template shared by 25-34 sessions. Handing
 * that to a title model produces "工作目录 /home/…" or a name that restates the
 * brief instead of the task.
 *
 * Each rule maps to a measured bad pattern:
 *  - fences (` ``` ) and `#` headings → the "## 需求 Excel 原文" / "```python"
 *    names (0.3% of the corpus leaked markdown into the stored name);
 *  - `@path` and `[file: …]` → the "@src/x.ts can you…" shape opencode names
 *    with, kept literal by weaker models;
 *  - absolute paths → 66.7%; only the basename carries signal ("docker-compose.yml"),
 *    the rest is a copy of what `:PiSessions` already groups by checkout;
 *  - `<xxx …>` tags → pi's own `<system-reminder>` / `<background-task>` markup,
 *    which is pure noise for naming;
 *  - the 40-char floor → never eat the body: a short message that happens to
 *    start with "你是" *is* the request, and a cascade of preamble strips must
 *    not peel the text down to a stub.
 */
export function stripUserPreamble(text: string, budget: number): string {
	if (typeof text !== "string" || text === "") return "";
	let out = text;
	// Code fences, including an unterminated one that ran to the end.
	out = out.replace(/```[\s\S]*?```/g, "\n");
	out = out.replace(/```[\s\S]*$/, "\n");
	// XML/HTML tags (pi's own context wrappers among them).
	out = out.replace(/<[/!]?[A-Za-z][^<>]{0,400}>/g, " ");
	// `[file: path]` references.
	out = out.replace(/\[\s*file\s*:[^\]]*\]/gi, " ");
	// URLs first, so the path rule below cannot leave "http:/y" behind.
	out = out.replace(/\bhttps?:\/\/\S+/gi, " ");
	// `@path` references — not preceded by a word char, so mail addresses survive.
	out = out.replace(/(?<![\w.])@[A-Za-z0-9_.\-/]*[A-Za-z0-9_\-]/g, " ");
	// Absolute and home-relative paths → basename ("/home/y/x/docker-compose.yml"
	// → "docker-compose.yml"). CJK is not in the class, so prose around a path
	// is untouched.
	out = out.replace(/(?:~|\/)[\w.@+-]+(?:\/[\w.@+-]+)+/g, (match) => basename(match));
	// Label lines are handled inside the loop below: they can appear *after* a
	// role preamble ("你是实现代理，工作目录 /x/y。把 compose 拆成…"), so they have
	// to be peeled in the same order the text presents them.
	for (let pass = 0; pass < 4; pass += 1) {
		// "Repo: src/x.ts" / "工作目录 /home/y/CQGA/backend。把…": the label and the
		// path it points at are scaffolding — `:PiSessions` already groups by
		// checkout, so repeating it in the basis only invites the model to name
		// the session after the project. No floor rule here: a label is
		// unambiguous, unlike a role sentence.
		const label = LABEL_LINE.exec(out);
		if (label !== null) {
			const rest = out.slice(label[0].length).replace(/^[\s.。．;；,，:：]+/, "").trim();
			if (rest === "") {
				// The label *is* the whole message: keep its value, the one
				// informative token ("Repo: src/x.ts" → "src/x.ts").
				out = label[1];
				break;
			}
			out = rest;
			continue;
		}
		// Role preamble: peel one sentence, then keep peeling only while the body
		// is still long enough to be a brief rather than the whole request.
		const cut = preambleCut(out);
		if (cut <= 0) break;
		const rest = out.slice(cut).trim();
		if (rest === "") break;
		if (pass > 0 && Array.from(rest).length < PREAMBLE_FLOOR) break;
		out = rest;
	}
	// Collapse whitespace: the model reads one paragraph, not a layout, and
	// "多  余   空白" in a brief is noise that costs budget.
	out = out.replace(/\s+/g, " ").trim();
	return clipChars(out, budget);
}

/**
 * First-attempt basis for a session with no user message: the objective of the
 * earliest `/goal` state entry.
 *
 * Why: a `/goal` run is driven entirely by `custom_message` turn prompts and
 * `pi2_goal_state` entries — it has no `role:"user"` message at all, so the
 * user-text scan yields "" and the session would stay unnamed forever. The
 * objective (plus `done_when` when present) is the user's request in that shape,
 * so it feeds the same T1 prompt. Malformed entries are skipped, never thrown on.
 */
export function goalObjectiveBasis(
	entries: readonly { type?: unknown; customType?: unknown; data?: unknown }[],
): string {
	if (!Array.isArray(entries)) return "";
	for (const entry of entries) {
		if (entry === null || typeof entry !== "object") continue;
		if (entry.type !== "custom" || entry.customType !== "pi2_goal_state") continue;
		const data = entry.data;
		if (data === null || typeof data !== "object" || Array.isArray(data)) continue;
		const record = data as { v?: unknown; goal?: unknown };
		if (record.v !== 1) continue;
		const goal = record.goal;
		if (goal === null || typeof goal !== "object" || Array.isArray(goal)) continue;
		const goalRecord = goal as { objective?: unknown; done_when?: unknown };
		if (typeof goalRecord.objective !== "string") continue;
		const objective = goalRecord.objective.replace(/\s+/g, " ").trim();
		if (objective === "") continue;
		const doneWhen =
			typeof goalRecord.done_when === "string" ? goalRecord.done_when.replace(/\s+/g, " ").trim() : "";
		return doneWhen === "" ? objective : `${objective} (done when: ${doneWhen})`;
	}
	return "";
}

/** Flatten a shell command into one title-friendly line. */
function flattenCommand(command: string, limit: number): string {
	const flat = command.replace(/\s+/g, " ").trim();
	const chars = Array.from(flat);
	return chars.length <= limit ? flat : `${chars.slice(0, limit).join("")}…`;
}

/**
 * Tool-call summary lines for one message, e.g. `read backend/a.ts`.
 *
 * Why: the old `entryText()` dropped tool calls entirely, yet the audit's
 * highest-signal material for "what was this session about" is exactly the file
 * and command trail — 28.5% of first assistant turns contain *no* text at all,
 * only tool calls. `thinking` blocks are ignored on purpose (their content is
 * narration, and a reasoning model can fill the whole budget with it).
 *
 * Accepts `unknown` and never throws: callers pass raw RPC/event payloads.
 */
export function summarizeToolCalls(message: unknown): string[] {
	try {
		if (message === null || typeof message !== "object") return [];
		const raw = Array.isArray(message)
			? message
			: (message as { content?: unknown }).content;
		if (!Array.isArray(raw)) return [];
		const out: string[] = [];
		const seen = new Set<string>();
		for (const block of raw) {
			if (block === null || typeof block !== "object") continue;
			const call = block as { type?: unknown; name?: unknown; arguments?: unknown };
			if (call.type !== "toolCall") continue;
			const name = typeof call.name === "string" ? call.name.trim() : "";
			if (name === "") continue;
			const args =
				call.arguments !== null && typeof call.arguments === "object"
					? (call.arguments as Record<string, unknown>)
					: {};
			let line = name;
			if (name === "read" || name === "edit" || name === "write") {
				const file = typeof args.path === "string" ? args.path.trim() : "";
				const base = file === "" ? "" : basename(file);
				line = base === "" || base === "." || base === "/" ? name : `${name} ${base}`;
			} else if (name === "bash") {
				const command = typeof args.command === "string" ? flattenCommand(args.command, 60) : "";
				line = command === "" ? name : `${name} ${command}`;
			}
			if (seen.has(line)) continue;
			seen.add(line);
			out.push(line);
			if (out.length >= 20) break;
		}
		return out;
	} catch {
		return [];
	}
}

/**
 * Assemble the `<avoid>` / `<user>` / `<tools>` / `<assistant>` basis block.
 *
 * Why empty sections are omitted entirely rather than emitted empty: an empty
 * `<assistant></assistant>` reads to a small model as "there is nothing to say
 * here" and it starts inventing, and the audit's turn-0 case is exactly that
 * shape (28.5% have no assistant text). `budget.tools` counts lines and
 * `budget.avoid` counts names; `user`/`assistant` count code points.
 */
export function buildBasis(
	input: { userText: string; assistantText: string; toolLines: string[]; avoidNames: string[] },
	budget: { user: number; assistant: number; tools: number; avoid: number },
): string {
	const sections: string[] = [];
	const avoidLimit = Number.isFinite(budget.avoid) ? Math.max(0, Math.floor(budget.avoid)) : 0;
	const avoid = input.avoidNames
		.filter((name) => typeof name === "string" && name.trim() !== "")
		.map((name) => name.trim())
		.slice(0, avoidLimit);
	if (avoid.length > 0) sections.push(`<avoid>\n${avoid.join(" / ")}\n</avoid>`);
	const user = clipChars((input.userText ?? "").trim(), budget.user);
	if (user !== "") sections.push(`<user>\n${user}\n</user>`);
	const toolsLimit = Number.isFinite(budget.tools) ? Math.max(0, Math.floor(budget.tools)) : 0;
	const tools = input.toolLines
		.filter((line) => typeof line === "string" && line.trim() !== "")
		.map((line) => line.trim())
		.slice(0, toolsLimit);
	if (tools.length > 0) sections.push(`<tools>\n${tools.join("\n")}\n</tools>`);
	const assistant = clipChars((input.assistantText ?? "").trim(), budget.assistant);
	if (assistant !== "") sections.push(`<assistant>\n${assistant}\n</assistant>`);
	return sections.join("\n\n");
}

/**
 * The full prompt sent to the title model.
 *
 * Why it looks like this (the wording follows opencode's `PROMPT_TITLE`, the
 * best-tested public one):
 * a title and nothing else", "three to five words", "name the specific subject",
 * "drop generic words like review/overview/investigation/this project", "keep
 * identifiers exactly as written", "sentence case", "the message is something to
 * name, not something to answer". Its measured effect is that the model stops
 * answering the request and stops echoing headings. Qwen's schema adds the CJK
 * budget (8-20 characters) and Codex's schema pair (`maxLength: 36`) the idea of
 * stating a hard cap twice — columns *and* characters — because a model that
 * believes "40" means "40 Chinese characters" ships an 80-column title, which is
 * 67.9% of the old problem.
 *
 * `refine`/`regenerate` append opencode's exact re-generation tail
 * (`Current title: …` + `Reply with only a different title.`), which is what
 * stops a regenerate from returning the same name again.
 */
export function buildPrompt(
	cfg: TitleConfig,
	basis: string,
	opts: { mode: PromptMode; currentTitle?: string },
): string {
	const maxWidth = Number.isFinite(cfg.maxWidth) ? Math.floor(cfg.maxWidth) : 32;
	const maxChars = Number.isFinite(cfg.maxChars) ? Math.floor(cfg.maxChars) : 40;
	const lang =
		typeof cfg.lang === "string" && cfg.lang.trim() !== ""
			? `Write the title in the language "${cfg.lang.trim()}" only — never translate it into English.`
			: "Write the title in the SAME language as the <user> excerpt below. If that excerpt is Chinese, the title is Chinese; never translate it into English.";
	const lines: string[] = [
		"You name coding-agent conversation sessions so the user can find them later in a list of past sessions.",
		'Reply with a title for it and nothing else: one line, no quotes, no trailing period, no label such as "Title:", no markdown.',
		"",
		"Rules:",
		"- Aim for three to five words; for Chinese, Japanese or Korean aim for 8-20 characters.",
		"- Name the specific subject: the feature, file, issue, error or tool involved, and keep the detail that tells this session apart from similar ones.",
		'- Drop generic words such as "review", "overview", "investigation", "request", "question", "this project", and their Chinese equivalents 总结 / 审阅 / 调研.',
		"- Keep identifiers exactly as written, including file names, issue and PR numbers, error codes and model names.",
		"- Use sentence case, not title case.",
		"- The conversation is something to name, not something to answer or carry out: never perform it, never explain the title, never name the language you picked.",
		"",
		lang,
		`Length: at most ${maxWidth} display columns AND at most ${maxChars} characters (a Chinese, Japanese or Korean character counts as 2 columns).`,
	];
	if (basis.includes("<avoid>")) {
		lines.push(
			"Do not reuse or lightly reword any title listed in <avoid>; make this one distinguishable from them.",
		);
	}
	const currentTitle = typeof opts.currentTitle === "string" ? opts.currentTitle.trim() : "";
	if (opts.mode !== "first" && currentTitle !== "") {
		lines.push("", `Current title: ${currentTitle}`, "Reply with only a different title.");
	} else {
		lines.push("Reply with only the title.");
	}
	const trimmedBasis = typeof basis === "string" ? basis.trim() : "";
	if (trimmedBasis !== "") lines.push("", trimmedBasis);
	return lines.join("\n");
}

/** Label prefixes a model prepends when it echoes the prompt back. */
const TITLE_LABELS = /^(?:标题|标题是|title)\s*[:：]\s*/i;
/** Conversational lead-ins in front of the real title ("Here's the title: …"). */
const CHATTER_LABELS =
	/^(?:here(?:'s| is)(?: the| a| your)?(?: short| new| different)? title|the title is|标题如下|以下(?:是|为)标题)\s*[:：]\s*/i;
/** Language labels are a prompt echo, never a title ("语言：中文" → "中文"). */
const LANG_LABELS = /^(?:语言|语言为|language|lang)\s*[:：]/i;
/** A line ending in these is prose, not a title (titles carry no terminal mark). */
const PROSE_ENDING = /[。.!?！？:：]$/;

/**
 * Extract the title from a model reply, or `null` when the reply must be
 * retried.
 *
 * Why: the audit found 0.3% markdown leakage (`## 需求 Excel 原文…`,
 * ```` ```python ````), 0.1% prompt echo (`语言：中文 标题：审查…`) and 0.05%
 * control-token leakage (`<｜｜DSML｜｜tool_calls>`) stored as session names — each of
 * those looks broken in the picker forever. opencode takes the *first non-empty
 * line* (`.split("\n").find(l => l.length > 0)`), which drops "Here's a title:"
 * preambles and post-hoc explanations in one move.
 *
 * Rejections (`#`, a fence, a `语言：` label, C0/C1 control characters, the
 * fullwidth `｜` of a leaked DSML token) return `null` on purpose: the caller
 * retries once, because a fenced or echoed reply means the model ignored the
 * format instruction, not that the session has no title.
 *
 * `标题：` / `Title:` are *unwrapped* rather than rejected (the content after
 * the colon is a usable title); a `语言：` label is rejected, because its
 * content is a language name — the audit's "Chinese" / "中文" titles.
 */
export function parseTitleReply(text: string): string | null {
	if (typeof text !== "string") return null;
	const lines: string[] = [];
	for (const line of text.split(/\r?\n/)) {
		const trimmed = line.trim();
		if (trimmed !== "") lines.push(trimmed);
	}
	if (lines.length === 0) return null;
	for (let index = 0; index < lines.length; index += 1) {
		const line = lines[index];
		// "好了。" / "Here's a title:" is a lead-in: a title never ends in a
		// terminal mark, so skip it while another line follows (measured sample:
		// "好了。\n**修复登录重定向**\n说明" → "修复登录重定向").
		if (index < lines.length - 1 && PROSE_ENDING.test(line)) continue;
		return cleanTitleLine(line);
	}
	return null;
}

/** Clean one candidate line into a title, or `null` when it must be retried. */
function cleanTitleLine(line: string): string | null {
	// Code fence or markdown heading: the model did not answer with a title.
	if (/^```/.test(line) || /^#/.test(line)) return null;
	if (LANG_LABELS.test(line)) return null;
	const labelled = TITLE_LABELS.exec(line) ?? CHATTER_LABELS.exec(line);
	let out = labelled !== null ? line.slice(labelled[0].length).trim() : line;
	if (out === "") return null;
	// Markdown emphasis: **bold** / *italic* / `code`. Underscores are NOT
	// stripped — `org_unit.unit_type` is an identifier the prompt told the model
	// to keep verbatim.
	out = out.replace(/[*`]/g, "");
	// Trim quotes and terminal punctuation until stable ("**修复登录。**" needs
	// both passes to fully unwrap).
	for (let pass = 0; pass < 3; pass += 1) {
		const before = out;
		out = out.trim();
		out = out.replace(/^["'“”‘’`]+/, "").replace(/["'“”‘’`]+$/, "");
		out = out.replace(/[\s.。!！?？,，:：;；]+$/, "");
		if (out === before) break;
	}
	out = out.trim();
	if (out === "") return null;
	// C0/C1 controls (ANSI/OSC-8 injection, orphan surrogates) and the fullwidth
	// vertical bar left over from a leaked `<｜｜DSML｜｜…>` token.
	if (/[\u0000-\u001f\u007f-\u009f｜]/.test(out)) return null;
	return out;
}

/** Read one `session_info` name from the head of a JSONL file. */
function sessionNameFromLine(line: string): string | null {
	const trimmed = line.trim();
	if (trimmed === "" || !trimmed.includes('"session_info"')) return null;
	try {
		const parsed = JSON.parse(trimmed) as { type?: unknown; name?: unknown };
		if (parsed === null || typeof parsed !== "object") return null;
		if (parsed.type !== "session_info") return null;
		if (typeof parsed.name !== "string") return null;
		const name = parsed.name.trim();
		return name === "" ? null : name;
	} catch {
		return null;
	}
}

/** Chunk size for the head-read; 64 KiB keeps one syscall per typical header. */
const READ_CHUNK = 64 * 1024;

/**
 * First `session_info` name in a file, reading at most `maxBytes`.
 *
 * Streams line by line instead of `JSON.parse`-ing the whole file: a session
 * transcript is up to 12 MB and only its first few hundred bytes matter, so a
 * full decode per sibling would turn a cheap lookup into seconds (see AGENTS.md
 * "startup cost is a hard budget"). `StringDecoder` keeps multi-byte characters
 * intact across chunk boundaries.
 */
function firstSessionName(file: string, maxBytes: number): string | null {
	let fd: number | null = null;
	try {
		fd = openSync(file, "r");
		const decoder = new StringDecoder("utf8");
		const buffer = Buffer.allocUnsafe(READ_CHUNK);
		let read = 0;
		let carry = "";
		while (read < maxBytes) {
			const size = Math.min(buffer.length, maxBytes - read);
			const got = readSync(fd, buffer, 0, size, null);
			if (got <= 0) return sessionNameFromLine(carry + decoder.end());
			read += got;
			carry += decoder.write(buffer.subarray(0, got));
			let index = carry.indexOf("\n");
			while (index >= 0) {
				const line = carry.slice(0, index);
				carry = carry.slice(index + 1);
				const name = sessionNameFromLine(line);
				if (name !== null) return name;
				index = carry.indexOf("\n");
			}
		}
		return sessionNameFromLine(carry + decoder.end());
	} catch {
		return null;
	} finally {
		if (fd !== null) {
			try {
				closeSync(fd);
			} catch {
				// Already closed / not open: nothing to do.
			}
		}
	}
}

/**
 * Names of the most recent *other* sessions in one session directory.
 *
 * Why: 7.7% of sessions fall into an intra-project near-duplicate cluster
 * (`提交并推送`×7, `设计文档修订`×3, `枚举迁移替换` / `枚举引用迁移`) because the
 * model never learns what its siblings are called. Feeding the last N names as
 * a negative example is the cheapest fix that needs no new dependency — the
 * data is already on disk.
 *
 * Bounded by construction: newest `limit` files by mtime, ≤ `maxBytes` per file,
 * stop as soon as the names are collected. Any I/O error (permissions, a file
 * that vanished, a truncated line) silently skips that file — a missing sibling
 * list is a slightly worse title, never a failed run.
 */
export function pickSiblingNames(
	sessionDir: string,
	opts: { limit: number; maxBytes?: number; excludeFile?: string },
): string[] {
	const limit = Number.isFinite(opts.limit) ? Math.max(0, Math.floor(opts.limit)) : 0;
	if (limit === 0) return [];
	const maxBytes =
		typeof opts.maxBytes === "number" && Number.isFinite(opts.maxBytes) && opts.maxBytes > 0
			? Math.floor(opts.maxBytes)
			: 262144;
	let entries: string[];
	try {
		entries = readdirSync(sessionDir);
	} catch {
		return [];
	}
	const skip = new Set<string>();
	if (typeof opts.excludeFile === "string" && opts.excludeFile !== "") {
		skip.add(opts.excludeFile);
		skip.add(basename(opts.excludeFile));
	}
	const candidates: Array<{ file: string; mtime: number }> = [];
	for (const entry of entries) {
		if (!entry.endsWith(".jsonl")) continue;
		if (skip.has(entry)) continue;
		const full = join(sessionDir, entry);
		try {
			candidates.push({ file: full, mtime: statSync(full).mtimeMs });
		} catch {
			// Unreadable entry: ignore it rather than failing the whole lookup.
		}
	}
	candidates.sort((a, b) => b.mtime - a.mtime);
	const names: string[] = [];
	for (const candidate of candidates) {
		const name = firstSessionName(candidate.file, maxBytes);
		if (name !== null) names.push(name);
		if (names.length >= limit) break;
	}
	return names;
}

/**
 * Final gate for a generated title: parse → clamp to display columns → clamp to
 * code points. `""` means "give up, keep the previous name / fall back".
 *
 * Both clamps are needed: the column clamp is what the sidebar draws, the
 * code-point clamp is the documented `title.max_chars` contract that must not
 * silently change meaning. The hard cut keeps one column for its own "…".
 */
/**
 * Deterministic fallback title for a fresh-context loop's parent session.
 *
 * The parent never completes a turn, so the bundled title extension's AI
 * phases may never run (or may be disabled). A local fallback derived from the
 * resolved loop prompt keeps the parent nameable and non-empty while AI naming
 * (when enabled) still refines it afterwards. Mirrors `pi.loop_present`'s
 * prompt-title extraction closely enough for a stable `Loop: …` label.
 */
export function loopFallbackTitle(prompt: string, maxWidth = 40): string {
	let text = stripUserPreamble(prompt, 800);
	const lines = text
		.split(/\r?\n/)
		.map((line) => line.trim())
		.filter((line) => line !== "");
	let line = lines.length > 0 ? lines[0] : "";
	if (/^\/loop\b/i.test(line)) {
		const tokens = line
			.split(/\s+/)
			.slice(1)
			.filter(
				(token) =>
					!/^(?:start|status|list|stop|pause|resume|run)$/i.test(token) &&
					!/^(?:\d+(?:\.\d+)?[smhd]|(?:cron|at|tz|max|for|until|pace|context|interval)=)/i.test(token),
			);
		line = tokens.join(" ");
	}
	line = line
		.replace(/^[#>*\-\s]+/, "")
		.replace(/[`*_~]/g, "")
		.replace(/\s+/g, " ")
		.trim();
	if (line === "") return "Fresh loop";
	const width = Number.isFinite(maxWidth) && maxWidth > 0 ? Math.floor(maxWidth) : 40;
	return truncateWidth(`Loop: ${line}`, Math.max(8, width));
}

export function finalizeTitle(raw: string, cfg: TitleConfig): string {
	const parsed = parseTitleReply(raw);
	if (parsed === null) return "";
	const maxWidth = Number.isFinite(cfg.maxWidth) ? Math.floor(cfg.maxWidth) : 0;
	const maxChars = Number.isFinite(cfg.maxChars) && cfg.maxChars > 0 ? Math.floor(cfg.maxChars) : 0;
	let title = truncateWidth(parsed, maxWidth);
	if (title === "") return "";
	if (maxChars > 0) {
		const chars = Array.from(title);
		if (chars.length > maxChars) {
			title =
				maxChars > 1
					? `${chars.slice(0, maxChars - 1).join("")}…`
					: chars.slice(0, maxChars).join("");
		}
	}
	return title;
}
