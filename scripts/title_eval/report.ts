#!/usr/bin/env node
/**
 * Score a title-eval run: six metrics over `results.jsonl`, compared with the
 * audited baseline of the 40-character era, plus an exit code.
 *
 * Baselines describe the OLD (40-character era) implementation and come from
 * the audit reproduced in `doc/sessions.md#auto-session-titles` (leak/language/
 * empty, over-width, near-duplicates, ellipsis); they are repeated in
 * `BASELINE` below with their provenance. They describe the OLD
 * code, so "no regression" means "the new prompt is not worse than the thing it
 * replaces" — the design's per-metric targets (≤10% over-width, ≤2% language
 * mismatch) are stricter and live in DESIGN-title-v2.md §8-L2.
 *
 * Verdict rule: a metric REGRESSES when `current > baseline * 1.05` (5%
 * relative tolerance, for sample noise) and the baseline is non-zero. Any
 * regression exits 1; `--report-only` prints the table and always exits 0 so
 * the numbers can be read without failing a script.
 *
 * Inputs: `--fixtures` (for the user text behind the language check) and
 * `--results`. Both are written by `fixtures.ts` / `probe.ts` under
 * `/tmp/pi-title-eval`; this file writes nothing.
 */

import { readFileSync } from "node:fs";

interface Fixture {
	id: string;
	project: string;
	userText: string;
	existingName: string;
}

interface Result {
	id: string;
	project: string;
	existingName: string;
	generated: string | null;
	width: number;
	elapsedMs: number;
	error?: string;
}

/**
 * Audited baselines for the 40-character era (`max_chars = 40`, no width cap,
 * no dedup context, no reply cleaning). `null` = not in the design's 6-metric
 * gate table, so it is reported but never gates.
 */
const BASELINE: Record<string, number> = {
	/** audit §3: 928/3925 named sessions ended in `…` (23.6%). */
	ellipsisRate: 0.236,
	/** audit §4: 94/252 of the 40-char era exceeded 32 display columns (37.3%). */
	overWidthRate: 0.379,
	/** audit §5: 293/3794 sessions in a project fell into a difflib≥0.80 cluster (7.7%). */
	nearDupRate: 0.077,
	/** audit §3: 255/3925 titles were in a different language than the conversation (6.5%). */
	languageMismatchRate: 0.065,
	/** audit §3: markdown 11 + prompt echo 3 + control tokens 2 = 16/3925; 11/3925 documented (0.45%). */
	leakRate: 0.0045,
	/** audit §3: 308 unnamed of 4243 (7.3%); 0.073 recorded for the 3925-session corpus. */
	emptyRate: 0.073,
};

/** Regression tolerance: 5% relative, per the design's "no metric may regress". */
const TOLERANCE = 1.05;
/** Display-column cap the eval measures against (`title.max_width` default). */
const MAX_WIDTH = 32;
/** Near-duplicate threshold: character-bigram Dice ≥ 0.80 (audit §5 uses difflib 0.80). */
const NEAR_DUP_THRESHOLD = 0.8;

interface Args {
	fixtures: string;
	results: string;
	reportOnly: boolean;
	samples: number;
	expected: number | null;
}

function parseArgs(argv: string[]): Args {
	const args: Args = {
		fixtures: "/tmp/pi-title-eval/fixtures.jsonl",
		results: "/tmp/pi-title-eval/results.jsonl",
		reportOnly: false,
		samples: 15,
		expected: null,
	};
	for (let i = 0; i < argv.length; i += 1) {
		const arg = argv[i];
		const next = (): string => {
			i += 1;
			return argv[i] ?? "";
		};
		if (arg === "--fixtures") args.fixtures = next();
		else if (arg === "--results") args.results = next();
		else if (arg === "--report-only") args.reportOnly = true;
		else if (arg === "--samples") args.samples = Math.max(0, Number(next()) || 0);
		else if (arg === "--expected") args.expected = Math.max(0, Number(next()) || 0);
		else if (arg === "--help" || arg === "-h") {
			process.stdout.write(
				"usage: report.ts [--fixtures FILE] [--results FILE] [--samples N] [--expected N] [--report-only]\n",
			);
			process.exit(0);
		} else if (arg.startsWith("--")) {
			process.stderr.write(`[report] unknown option ${arg}\n`);
			process.exit(2);
		}
	}
	return args;
}

function readJsonl(path: string): Array<Record<string, unknown>> {
	let text: string;
	try {
		text = readFileSync(path, "utf8");
	} catch (error) {
		process.stderr.write(
			`[report] cannot read ${path}: ${error instanceof Error ? error.message : String(error)}\n`,
		);
		process.exit(2);
	}
	const rows: Array<Record<string, unknown>> = [];
	for (const line of text.split("\n")) {
		const trimmed = line.trim();
		if (trimmed === "") continue;
		try {
			const parsed = JSON.parse(trimmed) as unknown;
			if (parsed !== null && typeof parsed === "object" && !Array.isArray(parsed)) {
				rows.push(parsed as Record<string, unknown>);
			}
		} catch {
			// Truncated trailing line from a killed probe: ignore it.
		}
	}
	return rows;
}

function toFixtures(rows: Array<Record<string, unknown>>): Fixture[] {
	const fixtures: Fixture[] = [];
	for (const row of rows) {
		if (typeof row.id !== "string") continue;
		fixtures.push({
			id: row.id,
			project: typeof row.project === "string" ? row.project : "",
			userText: typeof row.userText === "string" ? row.userText : "",
			existingName: typeof row.existingName === "string" ? row.existingName : "",
		});
	}
	return fixtures;
}

function toResults(rows: Array<Record<string, unknown>>): Result[] {
	const results: Result[] = [];
	for (const row of rows) {
		// The probe's trailer is not a sample.
		if (row.summary === true || typeof row.id !== "string") continue;
		results.push({
			id: row.id,
			project: typeof row.project === "string" ? row.project : "",
			existingName: typeof row.existingName === "string" ? row.existingName : "",
			generated: typeof row.generated === "string" ? row.generated : null,
			width: typeof row.width === "number" && Number.isFinite(row.width) ? row.width : 0,
			elapsedMs: typeof row.elapsedMs === "number" && Number.isFinite(row.elapsedMs) ? row.elapsedMs : 0,
			error: typeof row.error === "string" ? row.error : undefined,
		});
	}
	return results;
}

/** CJK ideographs, kana and hangul — the scripts the prompt promises to follow. */
const CJK = /[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uac00-\ud7af]/;

/** Characters that must never survive into a stored title (parseTitleReply's rejects). */
const CONTROL_OR_PIPE = /[\u0000-\u001f\u007f-\u009f｜]/;

function isLeak(title: string): boolean {
	return (
		title.includes("```") ||
		title.startsWith("#") ||
		title.includes("语言：") ||
		title.includes("标题：") ||
		CONTROL_OR_PIPE.test(title)
	);
}

function normalizeTitle(text: string): string {
	return text.toLowerCase().replace(/[\s\p{P}\p{S}]/gu, "");
}

function bigrams(normalized: string): Map<string, number> {
	const chars = Array.from(normalized);
	const counts = new Map<string, number>();
	for (let i = 0; i + 1 < chars.length; i += 1) {
		const gram = chars[i] + chars[i + 1];
		counts.set(gram, (counts.get(gram) ?? 0) + 1);
	}
	return counts;
}

/** Sørensen–Dice over character bigrams, the script-free stand-in for difflib 0.80. */
function dice(a: string, b: string): number {
	if (a === b) return a === "" ? 0 : 1;
	const left = bigrams(a);
	const right = bigrams(b);
	let leftTotal = 0;
	for (const count of left.values()) leftTotal += count;
	let rightTotal = 0;
	for (const count of right.values()) rightTotal += count;
	if (leftTotal === 0 || rightTotal === 0) return 0;
	let shared = 0;
	for (const [gram, count] of left) {
		shared += Math.min(count, right.get(gram) ?? 0);
	}
	return (2 * shared) / (leftTotal + rightTotal);
}

/** Extra context a bare rate hides, printed under the table. */
interface Coverage {
	/** Sessions in projects that have ≥2 generated titles (the near-dup denominator). */
	nearDupSessions: number;
	nearDupProjects: number;
	/** Results whose fixture was missing, so the language check could not run. */
	missingFixtures: number;
}

interface Metrics {
	ellipsisRate: number;
	overWidthRate: number;
	nearDupRate: number;
	languageMismatchRate: number;
	leakRate: number;
	emptyRate: number;
}

const METRIC_ORDER: Array<keyof Metrics> = [
	"ellipsisRate",
	"overWidthRate",
	"nearDupRate",
	"languageMismatchRate",
	"leakRate",
	"emptyRate",
];

const METRIC_LABEL: Record<keyof Metrics, string> = {
	ellipsisRate: "`ellipsisRate` (ends in `…`)",
	overWidthRate: "`overWidthRate` (> 32 columns)",
	nearDupRate: "`nearDupRate` (in-project Dice ≥ 0.80)",
	languageMismatchRate: "`languageMismatchRate` (CJK vs user)",
	leakRate: "`leakRate` (markdown/echo/control)",
	emptyRate: "`emptyRate` (no title)",
};

function computeMetrics(
	results: Result[],
	fixtures: Map<string, Fixture>,
): { metrics: Metrics; coverage: Coverage } {
	const generated = results.filter(
		(result): result is Result & { generated: string } =>
			typeof result.generated === "string" && result.generated.trim() !== "",
	);
	const total = results.length;

	let ellipsis = 0;
	let overWidth = 0;
	let leaks = 0;
	let mismatched = 0;
	let missingFixtures = 0;
	for (const result of generated) {
		const title = result.generated;
		if (title.endsWith("…")) ellipsis += 1;
		if (result.width > MAX_WIDTH) overWidth += 1;
		if (isLeak(title)) leaks += 1;
		const fixture = fixtures.get(result.id);
		const user = fixture?.userText ?? "";
		if (fixture === undefined) missingFixtures += 1;
		if (user !== "") {
			const userCjk = CJK.test(user);
			const titleCjk = CJK.test(title);
			if (userCjk !== titleCjk) mismatched += 1;
		}
	}

	// Near-duplicates: per project, mark every session that shares a ≥0.80 pair
	// with another session of the same project (the audit's "cluster coverage").
	const byProject = new Map<string, Array<Result & { generated: string }>>();
	for (const result of generated) {
		const list = byProject.get(result.project) ?? [];
		list.push(result);
		byProject.set(result.project, list);
	}
	let comparable = 0;
	let inCluster = 0;
	let comparableProjects = 0;
	for (const list of byProject.values()) {
		if (list.length < 2) continue; // the audit counts only projects with ≥2 sessions
		comparableProjects += 1;
		comparable += list.length;
		const normalized = list.map((result) => normalizeTitle(result.generated));
		const flagged = new Set<number>();
		for (let i = 0; i < list.length; i += 1) {
			for (let j = i + 1; j < list.length; j += 1) {
				if (dice(normalized[i], normalized[j]) < NEAR_DUP_THRESHOLD) continue;
				flagged.add(i);
				flagged.add(j);
			}
		}
		inCluster += flagged.size;
	}

	const denom = generated.length > 0 ? generated.length : 1;
	return {
		metrics: {
			ellipsisRate: ellipsis / denom,
			overWidthRate: overWidth / denom,
			nearDupRate: comparable > 0 ? inCluster / comparable : 0,
			languageMismatchRate: mismatched / denom,
			leakRate: leaks / denom,
			emptyRate: total > 0 ? (total - generated.length) / total : 0,
		},
		coverage: {
			nearDupSessions: comparable,
			nearDupProjects: comparableProjects,
			missingFixtures,
		},
	};
}

function fmtRate(value: number): string {
	return `${(value * 100).toFixed(1)}%`;
}

function fmtDelta(current: number, baseline: number): string {
	const delta = (current - baseline) * 100;
	const sign = delta > 0 ? "+" : "";
	return `${sign}${delta.toFixed(1)}pp`;
}

function verdictOf(current: number, baseline: number): "PASS" | "REGRESS" | "n/a" {
	return baseline > 0 && current > baseline * TOLERANCE ? "REGRESS" : "PASS";
}

/** Deterministic sample order (a fixed LCG seed) so a review list is reproducible. */
function sampleResults(results: Result[], count: number): Result[] {
	const pool = results.slice();
	let seed = 0x9e3779b9;
	for (let i = pool.length - 1; i > 0; i -= 1) {
		seed = (seed * 1103515245 + 12345) & 0x7fffffff;
		const j = seed % (i + 1);
		const tmp = pool[i];
		pool[i] = pool[j];
		pool[j] = tmp;
	}
	return pool.slice(0, count);
}

function main(): void {
	const args = parseArgs(process.argv.slice(2));
	const fixtures = toFixtures(readJsonl(args.fixtures));
	const results = toResults(readJsonl(args.results));
	if (fixtures.length === 0) {
		process.stderr.write(`[report] no fixtures in ${args.fixtures}\n`);
		process.exit(2);
	}
	if (results.length === 0) {
		process.stderr.write(`[report] no results in ${args.results}\n`);
		process.exit(2);
	}
	if (args.expected !== null && results.length !== args.expected) {
		process.stderr.write(
			`[report] incomplete run: ${results.length} of ${args.expected} fixture(s) produced a row\n`,
		);
		if (!args.reportOnly) process.exit(2);
	}

	const fixtureById = new Map(fixtures.map((fixture) => [fixture.id, fixture]));
	const { metrics, coverage } = computeMetrics(results, fixtureById);
	const failures = results.filter((result) => result.generated === null).length;

	process.stdout.write(
		`## Title-quality eval — ${results.length} sample(s), ${failures} generation failure(s)\n\n`,
	);
	process.stdout.write(`fixtures: ${args.fixtures}\nresults: ${args.results}\n\n`);
	process.stdout.write("| metric | baseline | current | change | verdict |\n");
	process.stdout.write("|---|---:|---:|---:|---|\n");
	const regressions: Array<keyof Metrics> = [];
	for (const key of METRIC_ORDER) {
		const baseline = BASELINE[key];
		const current = metrics[key];
		// A metric whose denominator is empty cannot be judged: `nearDupRate` over
		// a sample with one session per project is 0/0. Printing that as `PASS`
		// would report a green gate that never looked at anything.
		const unmeasured = key === "nearDupRate" && coverage.nearDupSessions === 0;
		const verdict = unmeasured ? "n/a" : verdictOf(current, baseline);
		if (verdict === "REGRESS") regressions.push(key);
		const cell = unmeasured ? "n/a" : fmtRate(current);
		const delta = unmeasured ? "n/a" : fmtDelta(current, baseline);
		process.stdout.write(
			`| ${METRIC_LABEL[key]} | ${fmtRate(baseline)} | ${cell} | ${delta} | ${verdict} |\n`,
		);
	}
	process.stdout.write("\n");
	process.stdout.write(
		`verdict rule: REGRESS when current > baseline × ${TOLERANCE}; a zero baseline never gates\n`,
	);
	process.stdout.write(
		`near-dup denominator: ${coverage.nearDupSessions} session(s) in ${coverage.nearDupProjects} ` +
			"project(s) with at least two samples\n",
	);
	if (coverage.nearDupSessions === 0) {
		process.stdout.write(
			"warning: no project contributed two samples, so `nearDupRate` was NOT measured " +
				"(raise --limit; `fixtures.ts` aims for 3 sessions per covered project)\n",
		);
	}
	if (coverage.missingFixtures > 0) {
		process.stdout.write(
			`warning: ${coverage.missingFixtures} result(s) had no fixture row; the language check skipped them\n`,
		);
	}

	const failed = results.filter((result) => result.generated === null);
	if (failed.length > 0) {
		// The reason matters: a timeout is an infrastructure problem, an empty
		// reply is a prompt/model problem, and `emptyRate` cannot tell them apart.
		process.stdout.write(`\n### Generation failures (${failed.length})\n\n`);
		for (const result of failed.slice(-10)) {
			const reason = result.error === undefined || result.error === "" ? "no reason recorded" : result.error;
			process.stdout.write(`- \`${result.id}\` (${result.project || "?"}): ${reason}\n`);
		}
		if (failed.length > 10) process.stdout.write(`- … ${failed.length - 10} more\n`);
		process.stdout.write("\n");
	}

	if (args.samples > 0) {
		const sampled = sampleResults(
			results.filter((result) => typeof result.generated === "string" && result.generated !== ""),
			args.samples,
		);
		if (sampled.length > 0) {
			process.stdout.write(`\n### Blind-review samples (${sampled.length})\n\n`);
			process.stdout.write("| project | generated | existing name |\n|---|---|---|\n");
			for (const result of sampled) {
				const cell = (text: string): string => text.replace(/\|/g, "\\|").replace(/\n/g, " ");
				process.stdout.write(
					`| ${cell(result.project)} | ${cell(result.generated ?? "")} | ${cell(result.existingName)} |\n`,
				);
			}
			process.stdout.write("\n");
		}
	}

	if (args.reportOnly) {
		process.stdout.write("RESULT: report-only, exit 0\n");
		process.exit(0);
	}
	if (regressions.length > 0) {
		process.stdout.write(
			`RESULT: REGRESS — ${regressions.length} metric(s): ${regressions.join(", ")}\n`,
		);
		process.exit(1);
	}
	process.stdout.write("RESULT: PASS — no metric worse than the audited baseline\n");
}

main();
