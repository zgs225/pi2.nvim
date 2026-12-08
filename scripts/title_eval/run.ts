#!/usr/bin/env node
/**
 * Orchestrate the offline title-quality gate:
 *
 *   fixtures.ts  → sample the real session library into /tmp JSONL (cached)
 *   probe.ts     → regenerate one title per fixture with the CURRENT prompt code
 *   report.ts    → six metrics vs the audited baseline + exit code
 *
 * Why each step is a separate process: fixtures/report are plain node scripts
 * (hermetic, no pi), while the regeneration step must run inside `pi -p` so the
 * model call goes through the same registry/auth path the product uses. Keeping
 * them separate also means the expensive step can be skipped
 * (`--report-only`) and the fixtures can be reused offline.
 *
 * Isolation (hard rule, AGENTS.md / scripts/checks/rules/test_isolation.py):
 * the library is only ever READ, `pi` runs with `--no-session` so nothing is
 * written under `~/.pi`, and every artifact lives in `/tmp/pi-title-eval`
 * (`PI_TITLE_EVAL_DIR` overrides the root).
 *
 * Exit codes: 0 all metrics within the baseline, 1 a metric regressed,
 * 2 the eval could not run (missing pi, unreadable library, incomplete run).
 */

import { spawnSync } from "node:child_process";
import { closeSync, existsSync, mkdirSync, openSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const FIXTURES_TS = join(HERE, "fixtures.ts");
const PROBE_TS = join(HERE, "probe.ts");
const REPORT_TS = join(HERE, "report.ts");

interface Args {
	limit: string;
	sessionsDir: string | null;
	mode: string;
	reportOnly: boolean;
	keep: boolean;
	refresh: boolean;
	samples: number;
	model: string | null;
}

function parseArgs(argv: string[]): Args {
	const args: Args = {
		limit: "60",
		sessionsDir: null,
		mode: "refine",
		reportOnly: false,
		keep: false,
		refresh: false,
		samples: 15,
		model: null,
	};
	for (let i = 0; i < argv.length; i += 1) {
		const arg = argv[i];
		const next = (): string => {
			i += 1;
			return argv[i] ?? "";
		};
		if (arg === "--limit") args.limit = next();
		else if (arg === "--sessions-dir") args.sessionsDir = next();
		else if (arg === "--mode") args.mode = next();
		else if (arg === "--report-only") args.reportOnly = true;
		else if (arg === "--keep") args.keep = true;
		else if (arg === "--refresh") args.refresh = true;
		else if (arg === "--samples") args.samples = Math.max(0, Number(next()) || 0);
		else if (arg === "--model") args.model = next();
		else if (arg === "--help" || arg === "-h") {
			process.stdout.write(
				[
					"usage: run.ts [options]",
					"",
					"  --limit N|full     fixtures to sample (default 60; full = whole audit sample)",
					"  --sessions-dir DIR session library (default $PI_AGENT_DIR/sessions or ~/.pi/agent/sessions)",
					"  --mode first|refine  which prompt mode to regenerate with (default refine)",
					"  --model provider/id  title model (default: the session model)",
					"  --samples N        blind-review rows in the report (default 15)",
					"  --refresh          resample fixtures even when the cache exists",
					"  --report-only      score the existing results, never fail the run",
					"  --keep             keep results.jsonl after a passing run",
					"",
					"Artifacts: ${PI_TITLE_EVAL_DIR:-/tmp/pi-title-eval}/{fixtures,results}.jsonl + run.log",
				].join("\n"),
			);
			process.exit(0);
		} else if (arg.startsWith("--")) {
			process.stderr.write(`[title-eval] unknown option ${arg}\n`);
			process.exit(2);
		}
	}
	return args;
}

function countJsonl(path: string, skipSummary: boolean): number {
	if (!existsSync(path)) return 0;
	let count = 0;
	for (const line of readFileSync(path, "utf8").split("\n")) {
		const trimmed = line.trim();
		if (trimmed === "") continue;
		if (skipSummary) {
			try {
				const parsed = JSON.parse(trimmed) as { summary?: unknown };
				if (parsed.summary === true) continue;
			} catch {
				continue;
			}
		}
		count += 1;
	}
	return count;
}

/** Which sample a cached fixture file holds, so `--limit` cannot silently lie. */
interface FixtureMeta {
	limit: string;
	sessionsDir: string;
	count: number;
	sampledAt: string;
}

function readMeta(path: string): FixtureMeta | null {
	try {
		const parsed = JSON.parse(readFileSync(path, "utf8")) as Partial<FixtureMeta>;
		if (typeof parsed.limit !== "string" || typeof parsed.sessionsDir !== "string") return null;
		if (typeof parsed.count !== "number") return null;
		return {
			limit: parsed.limit,
			sessionsDir: parsed.sessionsDir,
			count: parsed.count,
			sampledAt: typeof parsed.sampledAt === "string" ? parsed.sampledAt : "",
		};
	} catch {
		return null;
	}
}

function tailOf(path: string, lines: number): string {
	if (!existsSync(path)) return "";
	const all = readFileSync(path, "utf8").split("\n").filter((line) => line !== "");
	return all.slice(-lines).join("\n");
}

function main(): void {
	const args = parseArgs(process.argv.slice(2));
	const root = process.env.PI_TITLE_EVAL_DIR ?? "/tmp/pi-title-eval";
	const fixturesPath = join(root, "fixtures.jsonl");
	const metaPath = join(root, "fixtures.meta.json");
	const resultsPath = join(root, "results.jsonl");
	const logPath = join(root, "run.log");
	mkdirSync(root, { recursive: true });

	const reportArgs = [
		REPORT_TS,
		"--fixtures",
		fixturesPath,
		"--results",
		resultsPath,
		"--samples",
		String(args.samples),
	];
	if (args.reportOnly) reportArgs.push("--report-only");

	if (args.reportOnly) {
		// Re-score without touching the provider: the whole point of caching the
		// fixtures + results.
		const code = spawnSync(process.execPath, reportArgs, { stdio: "inherit" }).status;
		process.exit(code ?? 2);
	}

	// 1. Fixtures (cached: they only depend on the library, not on the prompt).
	// The cache is keyed on the sample shape — a cached 60-fixture file must not
	// be silently scored as a `--limit 6` run, which would report a denominator
	// the user never asked for.
	const sessionsKey =
		args.sessionsDir ?? (process.env.PI_AGENT_DIR ? join(process.env.PI_AGENT_DIR, "sessions") : "default");
	const fixturesCount = countJsonl(fixturesPath, false);
	const meta = readMeta(metaPath);
	const cacheValid =
		fixturesCount > 0 &&
		meta !== null &&
		meta.limit === args.limit &&
		meta.sessionsDir === sessionsKey &&
		meta.count === fixturesCount;
	if (!cacheValid || args.refresh) {
		if (fixturesCount > 0 && meta !== null && !args.refresh) {
			process.stderr.write(
				`[title-eval] cached fixtures are for limit=${meta.limit} / ${meta.sessionsDir}; resampling for ` +
					`limit=${args.limit} / ${sessionsKey}\n`,
			);
		}
		process.stderr.write("[title-eval] sampling fixtures from the session library\n");
		const fixturesArgs = [FIXTURES_TS, "--limit", args.limit, "--out", fixturesPath];
		if (args.sessionsDir !== null) fixturesArgs.push("--sessions-dir", args.sessionsDir);
		const fixturesRun = spawnSync(process.execPath, fixturesArgs, { stdio: ["ignore", "inherit", "inherit"] });
		if ((fixturesRun.status ?? 1) !== 0) {
			process.stderr.write("[title-eval] fixture sampling failed; nothing was regenerated\n");
			process.exit(2);
		}
		writeFileSync(
			metaPath,
			`${JSON.stringify({
				limit: args.limit,
				sessionsDir: sessionsKey,
				count: countJsonl(fixturesPath, false),
				sampledAt: new Date().toISOString(),
			}, null, 2)}\n`,
		);
	} else {
		process.stderr.write(
			`[title-eval] reusing ${fixturesCount} cached fixture(s) in ${fixturesPath} ` +
				"(pass --refresh to resample)\n",
		);
	}
	const expected = countJsonl(fixturesPath, false);
	if (expected === 0) {
		process.stderr.write(`[title-eval] ${fixturesPath} is empty; refusing to run\n`);
		process.exit(2);
	}

	// 2. Regeneration inside `pi -p`.
	const piBin = process.env.PI_BIN ?? "pi";
	const piCheck = spawnSync(piBin, ["--version"], { stdio: "ignore" });
	if (piCheck.error !== undefined || (piCheck.status ?? 1) !== 0) {
		process.stderr.write(`[title-eval] "${piBin}" not found; this gate needs the pi binary and a provider\n`);
		process.exit(2);
	}
	rmSync(resultsPath, { force: true });
	const logFd = openSync(logPath, "w");
	const perFixtureMs = Number(process.env.PI_TITLE_EVAL_TIMEOUT_MS ?? "") || 30_000;
	const runTimeoutMs = Math.max(300_000, expected * (perFixtureMs + 15_000));
	let probeStatus: number | null = null;
	try {
		const probeRun = spawnSync(
			piBin,
			[
				"-p",
				// Ephemeral: no session file, so the eval can never write to ~/.pi.
				"--no-session",
				// The eval only asks for a title; tools/skills/MCP would add latency
				// and could change the model's context between runs.
				"--no-tools",
				"--no-mcp",
				"--no-skills",
				"--no-context-files",
				"-e",
				PROBE_TS,
			],
			{
				cwd: root,
				stdio: ["ignore", logFd, logFd],
				timeout: runTimeoutMs,
				killSignal: "SIGKILL",
				env: {
					...process.env,
					PI_TITLE_EVAL_FIXTURES: fixturesPath,
					PI_TITLE_EVAL_OUT: resultsPath,
					PI_TITLE_EVAL_MODE: args.mode,
					PI_TITLE_EVAL_TIMEOUT_MS: String(perFixtureMs),
					...(args.model !== null ? { PI_TITLE_EVAL_MODEL: args.model } : {}),
				},
			},
		);
		probeStatus = probeRun.status;
		if (probeRun.error !== undefined) {
			process.stderr.write(`[title-eval] pi run failed: ${probeRun.error.message}\n`);
			probeStatus = 2;
		}
	} finally {
		closeSync(logFd);
	}
	const produced = countJsonl(resultsPath, true);
	if (produced === 0) {
		process.stderr.write(`[title-eval] pi produced no results. Last log lines (${logPath}):\n`);
		process.stderr.write(`${tailOf(logPath, 20)}\n`);
		process.exit(2);
	}
	if (produced !== expected) {
		process.stderr.write(
			`[title-eval] warning: ${produced} of ${expected} fixture(s) produced a result ` +
				`(status ${probeStatus ?? "?"}); see ${logPath}\n`,
		);
	}

	// 3. Score.
	const reportRun = spawnSync(
		process.execPath,
		[...reportArgs, "--expected", String(expected)],
		{ stdio: "inherit" },
	);
	const code = reportRun.status ?? 2;

	// Keep the results for diagnosis on failure; a clean pass may drop them.
	if (args.keep || code !== 0) {
		process.stderr.write(`[title-eval] kept ${resultsPath} (log: ${logPath})\n`);
	} else {
		rmSync(resultsPath, { force: true });
		process.stderr.write(
			`[title-eval] results dropped (pass --keep to retain); fixtures cached in ${fixturesPath}\n`,
		);
	}
	process.exit(code);
}

main();
