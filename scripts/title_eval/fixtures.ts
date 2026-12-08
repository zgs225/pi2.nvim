#!/usr/bin/env node
/**
 * Turn a slice of the real session library into a reusable title-eval fixture
 * file (JSONL, one line per sampled session).
 *
 * Why this exists (`.agents/notes/title-research/DESIGN-title-v2.md` §8-L2):
 * the title prompt can only be judged against the conversations it will actually
 * see, and those live in `~/.pi/agent/sessions/--<checkout>--/*.jsonl`. Running
 * the generator over that library requires the material the generator would
 * have had — the first user message, an assistant tail, the tool trail, the
 * project's sibling names — extracted ONCE and stored in `/tmp`, so a later run
 * costs only provider calls and never re-reads the library.
 *
 * Sampling is stratified by project directory (`ceil(limit/groups)` per group,
 * newest first): the library is dominated by a handful of long-lived checkouts,
 * and a uniform random draw would return 55 sessions about the same repository.
 *
 * What is NOT in a fixture: thinking blocks and tool-result payloads (they are
 * noise for naming, see the audit §7), and secrets — every text field passes
 * `redact()` before it is written, because `/tmp` fixtures are copied into bug
 * reports and shared with models.
 *
 * Reads `--sessions-dir` and writes exactly one file (`--out`, default under
 * `/tmp/pi-title-eval/`). It never writes to the session library.
 */

import { closeSync, mkdirSync, openSync, readSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";
import { homedir } from "node:os";
import { pickSiblingNames, summarizeToolCalls } from "../../extensions/title-core.ts";

/** One sampled conversation, everything the title prompt needs. */
export interface Fixture {
	/** Session file name without `.jsonl` (`<timestamp>_<id>`), stable across runs. */
	id: string;
	/** Project directory name (`pi2.nvim`, `k3s-admin`, …); grouping key for near-dups. */
	project: string;
	/** First non-empty user message, secrets redacted. */
	userText: string;
	/** Trailing assistant text (thinking/tool results dropped), ≤ TAIL_CHARS. */
	assistantTail: string;
	/** `read a.ts` / `bash pnpm test` style lines from the first assistant messages. */
	toolLines: string[];
	/** Names of sibling sessions in the same project directory. */
	avoidNames: string[];
	/** The name the old code stored, if any (`session_info.name`, last one wins). */
	existingName: string;
}

const DEFAULT_LIMIT = 60;
/** Bytes of the head read; the first user message and early tool trail live here. */
const HEAD_BYTES = 4 * 1024 * 1024;
/** Bytes of the tail read; only the last assistant text matters. */
const TAIL_BYTES = 2 * 1024 * 1024;
/** How much assistant text a fixture carries into the basis. */
const TAIL_CHARS = 2000;
/** Assistant messages scanned for the tool trail (the audit's "highest signal"). */
const TOOL_MESSAGE_LIMIT = 20;
/** Sibling names used as the `<avoid>` negative examples. */
const AVOID_LIMIT = 12;
/**
 * Sessions aimed for per project.
 *
 * The sample must span more than one conversation of the same checkout, or
 * `nearDupRate` — the metric that watches the audit's 7.7% intra-project
 * near-duplicate clusters — has no pairs to compare and reports a vacuous 0%.
 * Covering every group of a 200-checkout library with `ceil(limit/groups) = 1`
 * session each is exactly that failure, so the number of projects is derived
 * from this target instead of from the library's group count.
 */
const PER_PROJECT_TARGET = 3;

interface Args {
	sessionsDir: string;
	limit: number;
	out: string;
}

function parseArgs(argv: string[]): Args {
	const envDir = process.env.PI_AGENT_DIR ?? "";
	const args: Args = {
		sessionsDir: envDir !== "" ? join(envDir, "sessions") : join(homedir(), ".pi", "agent", "sessions"),
		limit: DEFAULT_LIMIT,
		out: "/tmp/pi-title-eval/fixtures.jsonl",
	};
	for (let i = 0; i < argv.length; i += 1) {
		const arg = argv[i];
		const next = (): string => {
			i += 1;
			return argv[i] ?? "";
		};
		if (arg === "--sessions-dir") args.sessionsDir = next();
		else if (arg === "--limit") {
			const raw = next();
			// `full` = the whole audit sample (600+), the design's other preset.
			args.limit = raw === "full" ? Number.POSITIVE_INFINITY : Math.max(1, Number(raw) || 0);
		} else if (arg === "--out") args.out = next();
		else if (arg === "--help" || arg === "-h") {
			process.stdout.write(
				"usage: fixtures.ts [--sessions-dir DIR] [--limit N|full] [--out FILE]\n",
			);
			process.exit(0);
		} else if (arg.startsWith("--")) {
			process.stderr.write(`[fixtures] unknown option ${arg}\n`);
			process.exit(2);
		}
	}
	return args;
}

/** Read up to `maxBytes` from the start of a file. */
function readHead(file: string, maxBytes: number): string {
	const size = statSync(file).size;
	if (size === 0) return "";
	const length = Math.min(size, maxBytes);
	const buffer = Buffer.allocUnsafe(length);
	const fd = openSync(file, "r");
	try {
		let offset = 0;
		while (offset < length) {
			const got = readSync(fd, buffer, offset, length - offset, offset);
			if (got <= 0) break;
			offset += got;
		}
		return buffer.subarray(0, offset).toString("utf8");
	} finally {
		closeSync(fd);
	}
}

/** Read up to `maxBytes` from the end of a file, dropping a partial first line. */
function readTail(file: string, maxBytes: number): string {
	const size = statSync(file).size;
	if (size === 0) return "";
	const start = Math.max(0, size - maxBytes);
	const length = size - start;
	const buffer = Buffer.allocUnsafe(length);
	const fd = openSync(file, "r");
	try {
		let offset = 0;
		while (offset < length) {
			const got = readSync(fd, buffer, offset, length - offset, start + offset);
			if (got <= 0) break;
			offset += got;
		}
		let text = buffer.subarray(0, offset).toString("utf8");
		if (start > 0) {
			const newline = text.indexOf("\n");
			text = newline < 0 ? "" : text.slice(newline + 1);
		}
		return text;
	} finally {
		closeSync(fd);
	}
}

interface Entry {
	type?: unknown;
	message?: { role?: unknown; content?: unknown };
	name?: unknown;
	cwd?: unknown;
}

function parseLine(line: string): Entry | null {
	const trimmed = line.trim();
	if (trimmed === "" || trimmed[0] !== "{") return null;
	try {
		const parsed = JSON.parse(trimmed) as unknown;
		return parsed !== null && typeof parsed === "object" ? (parsed as Entry) : null;
	} catch {
		// A truncated last line (head read) or a partial JSONL write: ignore it.
		return null;
	}
}

/** Concatenated `text` blocks of a message (images/tool calls dropped). */
function messageText(message: { content?: unknown } | undefined): string {
	if (message === undefined) return "";
	const content = message.content;
	if (typeof content === "string") return content;
	if (!Array.isArray(content)) return "";
	const parts: string[] = [];
	for (const block of content) {
		if (block === null || typeof block !== "object") continue;
		const typed = block as { type?: unknown; text?: unknown };
		if (typed.type === "text" && typeof typed.text === "string") parts.push(typed.text);
	}
	return parts.join("");
}

/** Secret scrubber. Fixtures leave the machine, so this is not optional. */
const REDACTIONS: Array<[RegExp, string]> = [
	[/sk-[A-Za-z0-9]{16,}/g, "<redacted>"],
	[/ghp_[A-Za-z0-9]{20,}/g, "<redacted>"],
	[/AKIA[0-9A-Z]{16}/g, "<redacted>"],
	[/xox[baprs]-[A-Za-z0-9-]+/g, "<redacted>"],
	[/-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----/g, "<redacted>"],
	[/password\s*[=:]\s*\S+/gi, "<redacted>"],
];

function redact(text: string): string {
	let out = text;
	for (const [pattern, replacement] of REDACTIONS) out = out.replace(pattern, replacement);
	return out;
}

/** The `<checkout>` half of `--home-yuez-Workspace-x--` when the header has no cwd. */
function projectFromDirName(dirName: string): string {
	const decoded = dirName.replace(/^--/, "").replace(/--$/, "").replace(/-/g, "/");
	const name = basename(decoded);
	return name !== "" ? name : dirName;
}

/** Extract one fixture, or `null` when the session has no user message to name. */
function extract(file: string, dirName: string): Fixture | null {
	const head = readHead(file, HEAD_BYTES);
	const headLines = head.split("\n");
	const size = statSync(file).size;
	// A small file was read completely: the head IS the tail, do not read twice.
	const tail = size <= HEAD_BYTES ? head : readTail(file, TAIL_BYTES);

	let cwd = "";
	let userText = "";
	let existingName = "";
	const toolLines: string[] = [];
	const seenTools = new Set<string>();
	let toolMessages = 0;

	for (const line of headLines) {
		const entry = parseLine(line);
		if (entry === null) continue;
		if (entry.type === "session") {
			if (typeof entry.cwd === "string" && entry.cwd !== "") cwd = entry.cwd;
			continue;
		}
		if (entry.type === "session_info") {
			if (typeof entry.name === "string" && entry.name.trim() !== "") existingName = entry.name.trim();
			continue;
		}
		if (entry.type !== "message" || entry.message === undefined) continue;
		const role = entry.message.role;
		if (role === "user") {
			if (userText === "") userText = messageText(entry.message).trim();
			continue;
		}
		if (role !== "assistant") continue;
		if (toolMessages >= TOOL_MESSAGE_LIMIT) continue;
		toolMessages += 1;
		for (const line2 of summarizeToolCalls(entry.message)) {
			if (seenTools.has(line2) || toolLines.length >= TOOL_MESSAGE_LIMIT) continue;
			seenTools.add(line2);
			toolLines.push(line2);
		}
	}

	// Names are rewritten in place (`session_info` appended each time), so the
	// last one in the file is the name the user actually sees.
	const assistantParts: string[] = [];
	for (const line of tail.split("\n")) {
		const entry = parseLine(line);
		if (entry === null) continue;
		if (entry.type === "session_info") {
			if (typeof entry.name === "string" && entry.name.trim() !== "") existingName = entry.name.trim();
			continue;
		}
		if (entry.type !== "message" || entry.message === undefined) continue;
		if (entry.message.role === "user" && userText === "") {
			userText = messageText(entry.message).trim();
			continue;
		}
		if (entry.message.role !== "assistant") continue;
		const text = messageText(entry.message).trim();
		if (text !== "") assistantParts.push(text);
	}

	const assistantTail = assistantParts.join("\n").slice(-TAIL_CHARS).trim();
	if (userText === "") return null;

	let avoidNames: string[] = [];
	try {
		avoidNames = pickSiblingNames(dirname(file), { limit: AVOID_LIMIT, excludeFile: file });
	} catch {
		// A missing sibling list is a slightly worse title, never a failed run.
		avoidNames = [];
	}

	const project = cwd !== "" ? basename(cwd) : projectFromDirName(dirName);
	const name = existingName;
	return {
		id: basename(file).replace(/\.jsonl$/, ""),
		project,
		userText: redact(userText),
		assistantTail: redact(assistantTail),
		toolLines: toolLines.map((line) => redact(line)),
		avoidNames: avoidNames.map((sibling) => redact(sibling)).filter((sibling) => sibling !== name),
		existingName: redact(name),
	};
}

interface Group {
	dir: string;
	dirName: string;
	files: Array<{ file: string; mtime: number }>;
	newest: number;
}

/** Project directories with their session files, newest first inside a group. */
function listGroups(root: string): Group[] {
	const groups: Group[] = [];
	for (const entry of readdirSync(root, { withFileTypes: true })) {
		if (!entry.isDirectory()) continue;
		const dir = join(root, entry.name);
		const files: Array<{ file: string; mtime: number }> = [];
		try {
			for (const name of readdirSync(dir)) {
				if (!name.endsWith(".jsonl")) continue;
				const file = join(dir, name);
				try {
					files.push({ file, mtime: statSync(file).mtimeMs });
				} catch {
					// Vanished between readdir and stat: skip it.
				}
			}
		} catch {
			continue;
		}
		if (files.length === 0) continue;
		files.sort((a, b) => b.mtime - a.mtime);
		groups.push({ dir, dirName: entry.name, files, newest: files[0].mtime });
	}
	groups.sort((a, b) => b.newest - a.newest);
	return groups;
}

/**
 * Candidate order: pick the newest `limit / PER_PROJECT_TARGET` projects, then
 * round-robin inside them (newest file first), so each covered project
 * contributes several sessions while no single checkout dominates the sample.
 * Leftovers from every group are appended as a top-up pool — only consumed when
 * the balanced rounds cannot fill `limit` (a library of tiny projects) or when
 * extraction rejects a session for having no user message.
 */
function orderCandidates(groups: Group[], limit: number): Array<{ file: string; dirName: string }> {
	const covered = Number.isFinite(limit)
		? Math.max(1, Math.min(groups.length, Math.ceil(limit / PER_PROJECT_TARGET)))
		: groups.length;
	const selected = groups.slice(0, covered);
	const perGroup = Number.isFinite(limit)
		? Math.max(1, Math.ceil(limit / Math.max(1, selected.length)))
		: Number.POSITIVE_INFINITY;
	const ordered: Array<{ file: string; dirName: string }> = [];
	const used = new Set<string>();
	for (let round = 0; round < perGroup; round += 1) {
		for (const group of selected) {
			const candidate = group.files[round];
			if (candidate === undefined || used.has(candidate.file)) continue;
			used.add(candidate.file);
			ordered.push({ file: candidate.file, dirName: group.dirName });
		}
	}
	const leftovers: Array<{ file: string; dirName: string; mtime: number }> = [];
	for (const group of groups) {
		for (const candidate of group.files) {
			if (used.has(candidate.file)) continue;
			leftovers.push({ file: candidate.file, dirName: group.dirName, mtime: candidate.mtime });
		}
	}
	leftovers.sort((a, b) => b.mtime - a.mtime);
	for (const leftover of leftovers) ordered.push({ file: leftover.file, dirName: leftover.dirName });
	return ordered;
}

function main(): void {
	const args = parseArgs(process.argv.slice(2));
	let groups: Group[];
	try {
		groups = listGroups(args.sessionsDir);
	} catch (error) {
		process.stderr.write(
			`[fixtures] cannot read ${args.sessionsDir}: ${error instanceof Error ? error.message : String(error)}\n`,
		);
		process.exit(2);
	}
	if (groups.length === 0) {
		process.stderr.write(`[fixtures] no session files under ${args.sessionsDir}\n`);
		process.exit(2);
	}

	const candidates = orderCandidates(groups, args.limit);
	const fixtures: Fixture[] = [];
	for (const candidate of candidates) {
		if (fixtures.length >= args.limit) break;
		let fixture: Fixture | null = null;
		try {
			fixture = extract(candidate.file, candidate.dirName);
		} catch (error) {
			process.stderr.write(
				`[fixtures] skip ${basename(candidate.file)}: ${error instanceof Error ? error.message : String(error)}\n`,
			);
		}
		if (fixture !== null) fixtures.push(fixture);
	}

	if (fixtures.length === 0) {
		process.stderr.write("[fixtures] no usable session (every candidate had an empty user message)\n");
		process.exit(2);
	}

	mkdirSync(dirname(args.out), { recursive: true });
	writeFileSync(args.out, `${fixtures.map((fixture) => JSON.stringify(fixture)).join("\n")}\n`);

	const projects = new Set(fixtures.map((fixture) => fixture.project));
	process.stderr.write(
		`[fixtures] ${fixtures.length} fixture(s) from ${projects.size} project(s) ` +
			`(${groups.length} group(s), ${candidates.length} candidate(s) considered) -> ${args.out}\n`,
	);
}

main();
