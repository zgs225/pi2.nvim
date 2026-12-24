/**
 * Hermetic unit tests for `extensions/title-core.ts` (`make test-ts`).
 *
 * No pi process, no provider, no network, no fixtures from `~/.pi`: everything
 * below is a pure function plus (for `pickSiblingNames`) a tmpdir this file
 * creates and fills itself. The assertions are the behaviour table documented in
 * `doc/sessions.md#auto-session-titles` plus the measured bad patterns it lists.
 */

import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

import {
	LOOP_TITLE_TRIGGER_PREFIX,
	buildBasis,
	buildPrompt,
	displayWidth,
	finalizeTitle,
	goalObjectiveBasis,
	parseLoopTitleTrigger,
	parseTitleReply,
	pickSiblingNames,
	stripUserPreamble,
	summarizeToolCalls,
	truncateWidth,
	type TitleConfig,
} from "./title-core.ts";

const CFG: TitleConfig = {
	enabled: true,
	maxChars: 40,
	maxWidth: 32,
	lang: null,
	model: null,
	refine: true,
	refineAfterTurns: 2,
	avoidSiblings: 12,
};

const BUDGET = { user: 800, assistant: 800, tools: 20, avoid: 12 };

/* ------------------------------------------------------------------ */
/* displayWidth                                                        */
/* ------------------------------------------------------------------ */

test("displayWidth: ASCII counts one column each", () => {
	assert.equal(displayWidth("abc"), 3);
	assert.equal(displayWidth("fix login redirect"), 18);
	assert.equal(displayWidth(""), 0);
});

test("displayWidth: CJK counts two columns each", () => {
	assert.equal(displayWidth("中文"), 4);
	assert.equal(displayWidth("修复登录跳转"), 12);
	// Hangul syllables are wide too.
	assert.equal(displayWidth("한글"), 4);
});

test("displayWidth: emoji counts two columns", () => {
	assert.equal(displayWidth("😀"), 2);
	assert.equal(displayWidth("a😀b"), 4);
});

test("displayWidth: combining marks and zero-width joiners cost nothing", () => {
	assert.equal(displayWidth("e\u0301"), 1);
	assert.equal(displayWidth("a\u200bb"), 2);
	assert.equal(displayWidth("\ufe0f"), 0);
});

test("displayWidth: fullwidth forms are two columns", () => {
	assert.equal(displayWidth("，"), 2);
	assert.equal(displayWidth("ＡＢ"), 4);
});

test("displayWidth: mixed text adds up per code point", () => {
	assert.equal(displayWidth("修复 login"), 10);
});

/* ------------------------------------------------------------------ */
/* truncateWidth                                                       */
/* ------------------------------------------------------------------ */

test("truncateWidth: backs off to the word boundary, never mid-word", () => {
	assert.equal(truncateWidth("hello world foo", 9), "hello …");
});

test("truncateWidth: CJK may be cut between characters", () => {
	assert.equal(truncateWidth("中文字符串", 5), "中文…");
});

test("truncateWidth: leaves a title that already fits untouched", () => {
	assert.equal(truncateWidth("短标题", 32), "短标题");
	assert.equal(truncateWidth("fix login", 32), "fix login");
});

test("truncateWidth: degenerate budgets do not throw or return partial glyphs", () => {
	assert.equal(truncateWidth("", 32), "");
	assert.equal(truncateWidth("anything", 0), "");
	assert.equal(truncateWidth("中文字符串", 1), "…");
});

test("truncateWidth: a single long token is cut hard, not dropped", () => {
	const out = truncateWidth("abcdefghijklmnop", 5);
	assert.equal(out, "abcd…");
	assert.ok(displayWidth(out) <= 5);
});

test("truncateWidth: result never exceeds the budget in columns", () => {
	for (const max of [4, 8, 12, 20, 32]) {
		for (const text of ["hello world foo bar baz", "把 compose 拆成达梦和 mysql 两部分", "a中b文c"]) {
			assert.ok(displayWidth(truncateWidth(text, max)) <= max, `${text} @ ${max}`);
		}
	}
});

/* ------------------------------------------------------------------ */
/* stripUserPreamble                                                   */
/* ------------------------------------------------------------------ */

test("stripUserPreamble: drops a role preamble up to the first sentence end", () => {
	const input = "你负责制定计划、设计实现方案、设计验证方案和验收。真正任务是把 compose 拆成两部分";
	const out = stripUserPreamble(input, 800);
	assert.ok(!out.includes("你负责制定计划"), out);
	assert.ok(out.includes("真正任务是把 compose 拆成两部分"), out);
});

test("stripUserPreamble: drops an English role preamble", () => {
	const out = stripUserPreamble("You are a careful reviewer. Check the cache invalidation path", 800);
	assert.ok(!out.includes("You are"), out);
	assert.ok(out.includes("Check the cache invalidation path"), out);
});

test("stripUserPreamble: drops a READ-ONLY investigation label", () => {
	const out = stripUserPreamble("READ-ONLY investigation: is the schema built in one shot?", 800);
	assert.ok(!/read-only/i.test(out), out);
	assert.ok(out.includes("is the schema built in one shot?"), out);
});

test("stripUserPreamble: absolute paths are shrunk to their basename", () => {
	const out = stripUserPreamble("检查 /home/yuez/Workspace/Neovim/pi2.nvim/extensions/title.ts 的实现", 800);
	assert.ok(!out.includes("/home/yuez"), out);
	assert.ok(out.includes("title.ts"), out);
});

test("stripUserPreamble: ~/ paths are shrunk too", () => {
	const out = stripUserPreamble("看下 ~/.config/nvim/init.lua 为什么报错", 800);
	assert.ok(!out.includes("/.config/"), out);
	assert.ok(out.includes("init.lua"), out);
});

test("stripUserPreamble: @path references are removed", () => {
	const out = stripUserPreamble("@src/credential.ts 加 refresh token 支持", 800);
	assert.ok(!out.includes("@src/credential.ts"), out);
	assert.ok(out.includes("refresh token"), out);
});

test("stripUserPreamble: [file: …] references are removed", () => {
	const out = stripUserPreamble("[file: backend/docker-compose.yml] 拆成达梦与 mysql 两部分", 800);
	assert.ok(!out.includes("[file:"), out);
	assert.ok(out.includes("拆成达梦与 mysql 两部分"), out);
});

test("stripUserPreamble: code fences are removed whole", () => {
	const out = stripUserPreamble("同步文档：\n```python\nimport os\nprint(os.name)\n```\n然后更新 CHANGELOG", 800);
	assert.ok(!out.includes("```"), out);
	assert.ok(!out.includes("import os"), out);
	assert.ok(out.includes("CHANGELOG"), out);
});

test("stripUserPreamble: XML/HTML tags are removed", () => {
	const out = stripUserPreamble("<system-reminder>only edit this file</system-reminder>修好登录跳转", 800);
	assert.ok(!out.includes("<system-reminder>"), out);
	assert.ok(out.includes("修好登录跳转"), out);
});

test("stripUserPreamble: collapses runs of whitespace", () => {
	const out = stripUserPreamble("  把   compose  \n\n 拆成  两部分 ", 800);
	assert.equal(out, "把 compose 拆成 两部分");
});

test("stripUserPreamble: a working-directory / Repo label is dropped with its path", () => {
	// The label often comes *after* the role preamble, which is why it is peeled
	// inside the same loop rather than as one anchored pre-pass.
	const out = stripUserPreamble(
		"你是实现代理，工作目录 /home/yuez/Workspace/CQGA/backend。把 compose 拆成达梦和 mysql 两部分",
		800,
	);
	assert.equal(out, "把 compose 拆成达梦和 mysql 两部分");
	// A label that is the whole message keeps its value.
	assert.equal(stripUserPreamble("Repo: /home/yuez/x/CQGA/backend", 800), "backend");
});

test("stripUserPreamble: the floor rule keeps a short trailing body's preamble", () => {
	// First strip happens (the brief is long enough to be a brief); a second
	// strip would leave < 40 chars, so the trailing preamble stays put.
	const out = stripUserPreamble("你是助手。只读调研任务：给擅长领域加层级", 800);
	assert.ok(!out.includes("你是助手"), out);
	assert.ok(out.includes("只读"), out);
});

test("stripUserPreamble: a message that is nothing but preamble is kept verbatim", () => {
	assert.equal(stripUserPreamble("只读", 800), "只读");
	assert.equal(stripUserPreamble("READ-ONLY", 800), "READ-ONLY");
});

test("stripUserPreamble: clips to the character budget", () => {
	const long = `把 compose 拆成两部分${"并验证启动".repeat(300)}`;
	const out = stripUserPreamble(long, 100);
	assert.ok(out.length <= 101, `${out.length}`);
	assert.ok(out.endsWith("…"), out);
});

/* ------------------------------------------------------------------ */
/* goalObjectiveBasis                                                  */
/* ------------------------------------------------------------------ */

test("goalObjectiveBasis: no goal entries yields an empty basis", () => {
	assert.equal(goalObjectiveBasis([]), "");
	assert.equal(
		goalObjectiveBasis([{ type: "message", message: { role: "assistant", content: "hi" } }]),
		"",
	);
});

test("goalObjectiveBasis: goal:null and non-goal custom entries are skipped", () => {
	assert.equal(goalObjectiveBasis([{ type: "custom", customType: "pi2_goal_state", data: { v: 1, goal: null } }]), "");
	assert.equal(
		goalObjectiveBasis([
			{ type: "custom", customType: "other", data: { v: 1, goal: { objective: "not a goal" } } },
		]),
		"",
	);
});

test("goalObjectiveBasis: a data version other than 1 is ignored", () => {
	assert.equal(
		goalObjectiveBasis([
			{ type: "custom", customType: "pi2_goal_state", data: { v: 2, goal: { objective: "v2 goal" } } },
		]),
		"",
	);
});

test("goalObjectiveBasis: the earliest valid goal wins", () => {
	const entries = [
		{ type: "custom", customType: "pi2_goal_state", data: { v: 1, goal: { objective: "first goal" } } },
		{ type: "custom", customType: "pi2_goal_state", data: { v: 1, goal: { objective: "second goal" } } },
	];
	assert.equal(goalObjectiveBasis(entries), "first goal");
});

test("goalObjectiveBasis: a blank objective is skipped in favour of the next valid one", () => {
	const entries = [
		{ type: "custom", customType: "pi2_goal_state", data: { v: 1, goal: { objective: "   \n\t " } } },
		{ type: "custom", customType: "pi2_goal_state", data: { v: 1, goal: { objective: "real goal" } } },
	];
	assert.equal(goalObjectiveBasis(entries), "real goal");
});

test("goalObjectiveBasis: objective and done_when are whitespace-collapsed", () => {
	const entries = [
		{
			type: "custom",
			customType: "pi2_goal_state",
			data: {
				v: 1,
				goal: { objective: "  ship\n  the   feature ", done_when: " tests   pass\nand lint " },
			},
		},
	];
	assert.equal(goalObjectiveBasis(entries), "ship the feature (done when: tests pass and lint)");
});

test("goalObjectiveBasis: malformed data never throws", () => {
	assert.equal(goalObjectiveBasis([null as never]), "");
	assert.equal(goalObjectiveBasis([{ type: "custom", customType: "pi2_goal_state" }]), "");
	assert.equal(
		goalObjectiveBasis([{ type: "custom", customType: "pi2_goal_state", data: "not an object" }]),
		"",
	);
	assert.equal(
		goalObjectiveBasis([{ type: "custom", customType: "pi2_goal_state", data: [1, 2] }]),
		"",
	);
	assert.equal(
		goalObjectiveBasis([{ type: "custom", customType: "pi2_goal_state", data: { v: 1, goal: "not an object" } }]),
		"",
	);
	assert.equal(
		goalObjectiveBasis([{ type: "custom", customType: "pi2_goal_state", data: { v: 1, goal: { objective: 42 } } }]),
		"",
	);
});

/* ------------------------------------------------------------------ */
/* summarizeToolCalls                                                  */
/* ------------------------------------------------------------------ */

test("summarizeToolCalls: read/edit/write become name + basename", () => {
	const lines = summarizeToolCalls({
		role: "assistant",
		content: [
			{ type: "toolCall", id: "1", name: "read", arguments: { path: "backend/docker-compose.yml" } },
			{ type: "toolCall", id: "2", name: "edit", arguments: { path: "/a/b/src/App.tsx" } },
			{ type: "toolCall", id: "3", name: "write", arguments: { path: "notes/todo.md" } },
		],
	});
	assert.deepEqual(lines, ["read docker-compose.yml", "edit App.tsx", "write todo.md"]);
});

test("summarizeToolCalls: bash is flattened and clipped to 60 chars", () => {
	const lines = summarizeToolCalls({
		content: [
			{ type: "toolCall", id: "1", name: "bash", arguments: { command: "docker compose\n  config  --quiet" } },
			{ type: "toolCall", id: "2", name: "bash", arguments: { command: "x".repeat(200) } },
		],
	});
	assert.equal(lines[0], "bash docker compose config --quiet");
	// "bash " + 60 command chars + the ellipsis.
	assert.ok(lines[1].length <= 66, `${lines[1].length}`);
	assert.ok(lines[1].startsWith("bash xxx"));
});

test("summarizeToolCalls: unknown tools degrade to the bare name", () => {
	assert.deepEqual(summarizeToolCalls({ content: [{ type: "toolCall", name: "subagent", arguments: {} }] }), [
		"subagent",
	]);
});

test("summarizeToolCalls: thinking and text blocks leave no residue", () => {
	const lines = summarizeToolCalls({
		content: [
			{ type: "thinking", thinking: "the user wants a rename" },
			{ type: "text", text: "I'll start by reading the file" },
			{ type: "toolCall", id: "1", name: "read", arguments: { path: "src/a.ts" } },
		],
	});
	assert.deepEqual(lines, ["read a.ts"]);
});

test("summarizeToolCalls: dedupes repeated calls and caps at 20 lines", () => {
	const dup = summarizeToolCalls({
		content: [
			{ type: "toolCall", name: "read", arguments: { path: "a.ts" } },
			{ type: "toolCall", name: "read", arguments: { path: "a.ts" } },
		],
	});
	assert.deepEqual(dup, ["read a.ts"]);
	const many = Array.from({ length: 40 }, (_v, i) => ({
		type: "toolCall",
		name: "read",
		arguments: { path: `src/f${i}.ts` },
	}));
	assert.equal(summarizeToolCalls({ content: many }).length, 20);
});

test("summarizeToolCalls: never throws on junk input", () => {
	assert.deepEqual(summarizeToolCalls(null), []);
	assert.deepEqual(summarizeToolCalls(undefined), []);
	assert.deepEqual(summarizeToolCalls({}), []);
	assert.deepEqual(summarizeToolCalls("just a string"), []);
	assert.deepEqual(summarizeToolCalls(42), []);
	assert.deepEqual(summarizeToolCalls({ content: "text" }), []);
	assert.deepEqual(summarizeToolCalls({ content: [null, 1, "x", { type: "toolCall" }] }), []);
	assert.deepEqual(summarizeToolCalls({ content: [{ type: "toolCall", name: "read", arguments: null }] }), [
		"read",
	]);
});

/* ------------------------------------------------------------------ */
/* buildBasis                                                          */
/* ------------------------------------------------------------------ */

test("buildBasis: emits the four sections in order", () => {
	const basis = buildBasis(
		{
			userText: "把 compose 拆成达梦和 mysql 两部分",
			assistantText: "拆分完成，两边各自独立启动",
			toolLines: ["read docker-compose.yml", "bash docker compose config"],
			avoidNames: ["提交并推送", "设计文档修订"],
		},
		BUDGET,
	);
	assert.equal(
		basis,
		[
			"<avoid>\n提交并推送 / 设计文档修订\n</avoid>",
			"<user>\n把 compose 拆成达梦和 mysql 两部分\n</user>",
			"<tools>\nread docker-compose.yml\nbash docker compose config\n</tools>",
			"<assistant>\n拆分完成，两边各自独立启动\n</assistant>",
		].join("\n\n"),
	);
});

test("buildBasis: omits empty sections entirely (no empty tags)", () => {
	const basis = buildBasis(
		{ userText: "修好登录跳转", assistantText: "   ", toolLines: [], avoidNames: [] },
		BUDGET,
	);
	assert.equal(basis, "<user>\n修好登录跳转\n</user>");
	assert.equal(buildBasis({ userText: "", assistantText: "", toolLines: [], avoidNames: [] }, BUDGET), "");
});

test("buildBasis: respects the per-section budgets", () => {
	const basis = buildBasis(
		{
			userText: "x".repeat(50),
			assistantText: "y".repeat(50),
			toolLines: ["a", "b", "c", "d"],
			avoidNames: ["n1", "n2", "n3"],
		},
		{ user: 10, assistant: 0, tools: 2, avoid: 1 },
	);
	assert.ok(basis.includes(`<user>\n${"x".repeat(9)}…\n</user>`), basis);
	assert.ok(!basis.includes("<assistant>"), basis);
	assert.ok(basis.includes("<tools>\na\nb\n</tools>"), basis);
	assert.ok(basis.includes("<avoid>\nn1\n</avoid>"), basis);
});

/* ------------------------------------------------------------------ */
/* buildPrompt                                                         */
/* ------------------------------------------------------------------ */

test("buildPrompt: first mode asks for the title only and carries the basis", () => {
	const basis = "<user>\n修好登录跳转\n</user>";
	const prompt = buildPrompt(CFG, basis, { mode: "first" });
	assert.ok(prompt.includes("Reply with only the title."), prompt);
	assert.ok(prompt.includes(basis), prompt);
	assert.ok(!prompt.includes("Current title:"), prompt);
	assert.ok(!prompt.includes("different title"), prompt);
});

test("buildPrompt: refine mode carries the current title and asks for a different one", () => {
	const prompt = buildPrompt(CFG, "<user>\n修好登录跳转\n</user>", {
		mode: "refine",
		currentTitle: "登录问题",
	});
	assert.ok(prompt.includes("Current title: 登录问题"), prompt);
	assert.ok(prompt.includes("only a different title"), prompt);
});

test("buildPrompt: regenerate mode behaves like refine", () => {
	const prompt = buildPrompt(CFG, "<user>\nx\n</user>", { mode: "regenerate", currentTitle: "旧标题" });
	assert.ok(prompt.includes("Current title: 旧标题"), prompt);
	assert.ok(prompt.includes("only a different title"), prompt);
});

test("buildPrompt: a configured lang is written into the prompt verbatim", () => {
	const prompt = buildPrompt({ ...CFG, lang: "zh-CN" }, "<user>\n修好登录跳转\n</user>", { mode: "first" });
	assert.ok(prompt.includes("zh-CN"), prompt);
	assert.ok(prompt.includes("never translate it into English"), prompt);
});

test("buildPrompt: without lang it demands the user excerpt's language", () => {
	const prompt = buildPrompt(CFG, "<user>\n修好登录跳转\n</user>", { mode: "first" });
	assert.ok(prompt.includes("SAME language as the <user> excerpt"), prompt);
	assert.ok(prompt.includes("never translate it into English"), prompt);
});

test("buildPrompt: states both length budgets", () => {
	const prompt = buildPrompt({ ...CFG, maxWidth: 32, maxChars: 40 }, "", { mode: "first" });
	assert.ok(prompt.includes("at most 32 display columns"), prompt);
	assert.ok(prompt.includes("at most 40 characters"), prompt);
	assert.ok(prompt.includes("2 columns"), prompt);
});

test("buildPrompt: forbids the audited bad patterns", () => {
	const prompt = buildPrompt(CFG, "", { mode: "first" });
	for (const banned of ["overview", "investigation", "this project", "总结", "审阅", "调研"]) {
		assert.ok(prompt.includes(banned), banned);
	}
	assert.ok(prompt.includes("sentence case"), prompt);
	assert.ok(prompt.includes("no markdown"), prompt);
	assert.ok(prompt.includes("never perform it"), prompt);
});

test("buildPrompt: only warns about <avoid> when the basis has one", () => {
	assert.ok(buildPrompt(CFG, "<avoid>\nx\n</avoid>", { mode: "first" }).includes("Do not reuse"));
	assert.ok(!buildPrompt(CFG, "<user>\nx\n</user>", { mode: "first" }).includes("Do not reuse"));
});

/* ------------------------------------------------------------------ */
/* parseTitleReply                                                     */
/* ------------------------------------------------------------------ */

test("parseTitleReply: takes the first non-empty line", () => {
	assert.equal(parseTitleReply("\n\n修复登录跳转\n第二行说明"), "修复登录跳转");
});

test("parseTitleReply: skips a prose lead-in and takes the bold title", () => {
	assert.equal(parseTitleReply("好了。\n**修复登录重定向**\n说明"), "修复登录重定向");
});

test("parseTitleReply: a code fence is a retry signal, never the fence text", () => {
	const out = parseTitleReply("```\nTitle: 修复登录\n```");
	assert.ok(out === null || out === "修复登录", String(out));
	assert.equal(parseTitleReply("```python\nprint(1)\n```"), null);
});

test("parseTitleReply: unwraps a `Title:` / `标题：` label", () => {
	assert.equal(parseTitleReply("Title: Credential refresh tokens"), "Credential refresh tokens");
	assert.equal(parseTitleReply("标题：修复登录重定向"), "修复登录重定向");
	assert.equal(parseTitleReply("Title:"), null);
});

test("parseTitleReply: rejects a `语言：` prompt echo", () => {
	assert.equal(parseTitleReply("语言：中文"), null);
	assert.equal(parseTitleReply("Language: Chinese"), null);
});

test("parseTitleReply: rejects markdown headings", () => {
	assert.equal(parseTitleReply("## 需求 Excel 原文"), null);
	assert.equal(parseTitleReply("# 修复登录"), null);
});

test("parseTitleReply: strips quotes, backticks and trailing punctuation", () => {
	assert.equal(parseTitleReply('"修复登录重定向。"'), "修复登录重定向");
	assert.equal(parseTitleReply("“修好登录跳转”"), "修好登录跳转");
	assert.equal(parseTitleReply("`Credential refresh tokens.`"), "Credential refresh tokens");
	assert.equal(parseTitleReply("修复登录跳转！"), "修复登录跳转");
	assert.equal(parseTitleReply("check："), "check");
});

test("parseTitleReply: keeps identifiers intact (no underscore stripping)", () => {
	assert.equal(parseTitleReply("将 org_unit.unit_type 转成 GA/T 2000.159"), "将 org_unit.unit_type 转成 GA/T 2000.159");
});

test("parseTitleReply: rejects C0/C1 control characters and the leaked ｜ token", () => {
	assert.equal(parseTitleReply("修复\u0007登录"), null);
	assert.equal(parseTitleReply("修复\u009b登录"), null);
	assert.equal(parseTitleReply("<｜｜DSML｜｜tool_calls>"), null);
});

test("parseTitleReply: empty and whitespace-only replies are null", () => {
	assert.equal(parseTitleReply(""), null);
	assert.equal(parseTitleReply("   \n\n  "), null);
});

/* ------------------------------------------------------------------ */
/* pickSiblingNames                                                    */
/* ------------------------------------------------------------------ */

/** Build a tmpdir with four fixture sessions and deterministic mtimes. */
function makeSiblingDir(): { dir: string; exclude: string; huge: string } {
	const dir = mkdtempSync(join(tmpdir(), "pi-title-core-"));
	const named = join(dir, "2026-12-03T09-00-00_aaaa.jsonl");
	writeFileSync(
		named,
		`${JSON.stringify({ type: "session_header", id: "aaaa" })}\n${JSON.stringify({
			type: "session_info",
			name: "修复登录跳转",
		})}\n${JSON.stringify({ type: "message", message: { role: "user", content: "x" } })}\n`,
	);
	const headerOnly = join(dir, "2026-12-03T08-00-00_bbbb.jsonl");
	writeFileSync(
		headerOnly,
		`${JSON.stringify({ type: "session_header", id: "bbbb" })}\n${JSON.stringify({
			type: "session_info",
			id: "bbbb",
		})}\n`,
	);
	// One >256 KiB first line, so the name below it is past `maxBytes`.
	const huge = join(dir, "2026-12-03T07-00-00_cccc.jsonl");
	writeFileSync(
		huge,
		`${JSON.stringify({ type: "session_header", id: "cccc", pad: "z".repeat(300_000) })}\n${JSON.stringify({
			type: "session_info",
			name: "不该被读到",
		})}\n`,
	);
	const older = join(dir, "2026-12-02T10-00-00_dddd.jsonl");
	writeFileSync(
		older,
		`${JSON.stringify({ type: "session_info", name: "更早的会话" })}\n`,
	);
	// Newest first: named > headerOnly > huge > older.
	const base = 1_700_000_000;
	utimesSync(named, base + 40, base + 40);
	utimesSync(headerOnly, base + 30, base + 30);
	utimesSync(huge, base + 20, base + 20);
	utimesSync(older, base + 10, base + 10);
	return { dir, exclude: "2026-12-03T09-00-00_aaaa.jsonl", huge };
}

test("pickSiblingNames: newest first, skipping a nameless header and a >maxBytes file", () => {
	const { dir } = makeSiblingDir();
	assert.deepEqual(pickSiblingNames(dir, { limit: 10 }), ["修复登录跳转", "更早的会话"]);
});

test("pickSiblingNames: a file whose name is past maxBytes is skipped", () => {
	const { dir, exclude } = makeSiblingDir();
	const names = pickSiblingNames(dir, { limit: 10, excludeFile: exclude });
	assert.deepEqual(names, ["更早的会话"]);
	assert.ok(!names.includes("不该被读到"));
});

test("pickSiblingNames: excludeFile skips that session", () => {
	const { dir, exclude } = makeSiblingDir();
	assert.ok(!pickSiblingNames(dir, { limit: 10, excludeFile: exclude }).includes("修复登录跳转"));
	// An absolute path works as well as a bare filename.
	assert.ok(
		!pickSiblingNames(dir, { limit: 10, excludeFile: join(dir, exclude) }).includes("修复登录跳转"),
	);
});

test("pickSiblingNames: honours limit, limit 0 and maxBytes", () => {
	const { dir } = makeSiblingDir();
	assert.deepEqual(pickSiblingNames(dir, { limit: 1 }), ["修复登录跳转"]);
	assert.deepEqual(pickSiblingNames(dir, { limit: 0 }), []);
	// A generous maxBytes still finds both names, which sit in the first line.
	assert.deepEqual(pickSiblingNames(dir, { limit: 10, maxBytes: 4096 }), ["修复登录跳转", "更早的会话"]);
});

test("pickSiblingNames: a missing or empty directory yields no error", () => {
	assert.deepEqual(pickSiblingNames(join(tmpdir(), "pi-title-core-does-not-exist"), { limit: 5 }), []);
	const empty = mkdtempSync(join(tmpdir(), "pi-title-core-empty-"));
	mkdirSync(join(empty, "nested"));
	assert.deepEqual(pickSiblingNames(empty, { limit: 5 }), []);
});

/* ------------------------------------------------------------------ */
/* finalizeTitle                                                       */
/* ------------------------------------------------------------------ */

test("finalizeTitle: keeps a title that already fits", () => {
	assert.equal(finalizeTitle("修复登录跳转", CFG), "修复登录跳转");
	assert.equal(finalizeTitle("**Credential refresh tokens**", CFG), "Credential refresh tokens");
});

test("finalizeTitle: a long CJK title is clamped to maxWidth columns with an ellipsis", () => {
	const raw = "把 compose 拆成达梦和 mysql 两部分并分别验证启动流程的正确性与回收策略";
	const out = finalizeTitle(raw, { ...CFG, maxWidth: 32, maxChars: 40 });
	assert.ok(displayWidth(out) <= 32, `${displayWidth(out)}: ${out}`);
	assert.ok(out.endsWith("…"), out);
});

test("finalizeTitle: the code-point cap is the fallback when it is tighter", () => {
	const out = finalizeTitle("Credential refresh tokens for the whole app", { ...CFG, maxWidth: 64, maxChars: 10 });
	assert.ok(Array.from(out).length <= 10, out);
	assert.ok(out.endsWith("…"), out);
});

test("finalizeTitle: unusable replies give up with an empty string", () => {
	assert.equal(finalizeTitle("", CFG), "");
	assert.equal(finalizeTitle("```\nTitle: 修复登录\n```", CFG), "");
	assert.equal(finalizeTitle("语言：中文", CFG), "");
});

/* ------------------------------------------------------------------ */
/* parseLoopTitleTrigger (fresh-context loop parent naming)            */
/* ------------------------------------------------------------------ */

test("parseLoopTitleTrigger: only the exact prefix from an rpc prompt is a trigger", () => {
	assert.equal(parseLoopTitleTrigger(`${LOOP_TITLE_TRIGGER_PREFIX}fix the login redirect`, "rpc"), "fix the login redirect");
	// The payload is trimmed; a multi-line loop prompt is one basis string.
	assert.equal(parseLoopTitleTrigger(`${LOOP_TITLE_TRIGGER_PREFIX}  port the migration\n`, "rpc"), "port the migration");
});

test("parseLoopTitleTrigger: a prefix sent from anywhere but rpc is ordinary input", () => {
	// Typed into the prompt panel, or injected by another extension.
	assert.equal(parseLoopTitleTrigger(`${LOOP_TITLE_TRIGGER_PREFIX}fix it`, "interactive"), null);
	assert.equal(parseLoopTitleTrigger(`${LOOP_TITLE_TRIGGER_PREFIX}fix it`, "extension"), null);
	assert.equal(parseLoopTitleTrigger(`${LOOP_TITLE_TRIGGER_PREFIX}fix it`, undefined), null);
});

test("parseLoopTitleTrigger: a different prefix is not a trigger", () => {
	assert.equal(parseLoopTitleTrigger("fix the login redirect", "rpc"), null);
	assert.equal(parseLoopTitleTrigger("__pi2_internal_loop_title fix it", "rpc"), null);
	assert.equal(parseLoopTitleTrigger("__pi2_internal_todo__ fix it", "rpc"), null);
	// The prefix must be at the START: a prompt that merely mentions it is a prompt.
	assert.equal(parseLoopTitleTrigger(`please run ${LOOP_TITLE_TRIGGER_PREFIX}fix it`, "rpc"), null);
});

test("parseLoopTitleTrigger: an empty or whitespace-only payload is not a trigger", () => {
	assert.equal(parseLoopTitleTrigger(LOOP_TITLE_TRIGGER_PREFIX, "rpc"), null);
	assert.equal(parseLoopTitleTrigger(`${LOOP_TITLE_TRIGGER_PREFIX}   \n\t`, "rpc"), null);
	// Non-string payloads (images-only prompts) can never match.
	assert.equal(parseLoopTitleTrigger(undefined, "rpc"), null);
	assert.equal(parseLoopTitleTrigger(null, "rpc"), null);
});

test("parseLoopTitleTrigger: the prefix is one token with a trailing space", () => {
	// The Lua side concatenates the loop prompt directly after it, so a missing
	// trailing space would glue prefix and prompt into an unparseable word.
	assert.ok(LOOP_TITLE_TRIGGER_PREFIX.endsWith(" "), LOOP_TITLE_TRIGGER_PREFIX);
	assert.equal(LOOP_TITLE_TRIGGER_PREFIX.trim(), LOOP_TITLE_TRIGGER_PREFIX.trimEnd());
});
