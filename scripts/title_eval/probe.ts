/**
 * Title-eval probe — a pi extension that regenerates a title for every line of
 * a fixtures file, so `scripts/title_eval/report.ts` can judge the CURRENT
 * prompt/basis code against the audited baseline (DESIGN-title-v2.md §8-L2).
 *
 * It runs inside `pi -p`, not under node, because a title is produced by the
 * same path the product uses: `ModelRegistry.find()` + the provider's
 * `streamSimple()` with auth injected by `getApiKeyAndHeaders()` (copying
 * `extensions/title.ts`'s `completeModel()` verbatim on purpose — a probe that
 * invents its own request shape would measure a different feature).
 *
 * Driving it:
 *
 *   PI_TITLE_EVAL_FIXTURES=/tmp/pi-title-eval/fixtures.jsonl \
 *   PI_TITLE_EVAL_OUT=/tmp/pi-title-eval/results.jsonl \
 *   PI_TITLE_EVAL_MODE=refine \
 *   pi -p --no-session --no-tools -e scripts/title_eval/probe.ts
 *
 * Invoked with no `PI_TITLE_EVAL_FIXTURES` (the normal case: this file is not a
 * bundled extension, so pi only loads it when asked) it does nothing.
 *
 * One result per line: `{ id, project, existingName, generated, width,
 * elapsedMs, raw?, error? }`, appended synchronously so a killed run still
 * leaves every completed line. A failing fixture records `generated: null` and
 * an `error` and does not stop the run: one provider hiccup must not invalidate
 * 60 samples.
 *
 * No session is written (`--no-session`), and the model is the session's own
 * unless `PI_TITLE_EVAL_MODEL=provider/modelId` is set — the eval must never be
 * able to touch `~/.pi`.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import type {
	AssistantMessage,
	Context,
	Model,
	Provider,
	SimpleStreamOptions,
} from "@earendil-works/pi-ai";
import { appendFileSync, readFileSync, writeFileSync } from "node:fs";
import { buildBasis, buildPrompt, displayWidth, finalizeTitle, stripUserPreamble } from "../../extensions/title-core.ts";
import type { PromptMode, TitleConfig } from "../../extensions/title-core.ts";

/** One fixture as `fixtures.ts` writes it. */
interface Fixture {
	id: string;
	project: string;
	userText: string;
	assistantTail: string;
	toolLines: string[];
	avoidNames: string[];
	existingName: string;
}

/**
 * The eval's title config. Defaults mirror the shipped ones (32 display columns,
 * 40 code points); `maxChars`/`maxWidth` are not env-tunable because the gate
 * must measure the configuration users actually get.
 */
const TITLE_CONFIG: TitleConfig = {
	enabled: true,
	maxChars: 40,
	maxWidth: 32,
	lang: null,
	model: null,
	refine: true,
	refineAfterTurns: 2,
	avoidSiblings: 12,
};

/** Budgets from DESIGN §4: user 800 chars, assistant 800, 20 tool lines, 12 names. */
const BASIS_BUDGET = { user: 800, assistant: 800, tools: 20, avoid: 12 };

/** Default per-fixture wall clock; `pi`'s own retry ladder can otherwise run for minutes. */
const DEFAULT_TIMEOUT_MS = 30_000;

/** Title completion token budget (DESIGN §5: 64, not the old 1024). */
const MAX_TOKENS = 64;

interface RegistryLike {
	complete?: (model: Model<any>, context: Context, options?: SimpleStreamOptions) => Promise<AssistantMessage>;
	getProvider: (id: string) => Provider | undefined;
	find?: (provider: string, modelId: string) => Model<any> | undefined;
	getApiKeyAndHeaders: (model: Model<any>) => Promise<
		| { ok: true; apiKey?: string; headers?: Record<string, string>; baseUrl?: string; env?: Record<string, string> }
		| { ok: false; error: string }
	>;
}

/** Copy of `extensions/title.ts`'s `completeModel()` — same request, same auth. */
async function completeModel(
	registry: RegistryLike,
	model: Model<any>,
	context: Context,
	options: SimpleStreamOptions,
): Promise<AssistantMessage> {
	const provider =
		typeof registry.getProvider === "function" ? registry.getProvider(model.provider) : undefined;
	if (provider && typeof provider.streamSimple === "function") {
		const merged: SimpleStreamOptions = { ...options };
		let requestModel = model;
		if (typeof registry.getApiKeyAndHeaders === "function") {
			const auth = await registry.getApiKeyAndHeaders(model);
			if (auth && auth.ok === false) {
				throw new Error(auth.error);
			}
			if (auth?.ok) {
				if (auth.apiKey) merged.apiKey = auth.apiKey;
				if (auth.headers) merged.headers = { ...auth.headers, ...(merged.headers ?? {}) };
				if (auth.env) merged.env = { ...auth.env, ...(merged.env ?? {}) };
				// stream() reads model.baseUrl, not options.baseUrl.
				if (auth.baseUrl) requestModel = { ...model, baseUrl: auth.baseUrl };
			}
		}
		return await provider.streamSimple(requestModel, context, merged).result();
	}
	if (typeof registry.complete === "function") {
		return registry.complete(model, context, options);
	}
	throw new Error(`no provider available for "${model.provider}"`);
}

function textOf(message: AssistantMessage): string {
	return message.content
		.filter((block): block is { type: "text"; text: string } => block.type === "text")
		.map((block) => block.text)
		.join("")
		.trim();
}

/** Reject instead of hanging when a provider stalls (print mode has no timeout). */
function withTimeout<T>(promise: Promise<T>, ms: number, label: string): Promise<T> {
	if (!Number.isFinite(ms) || ms <= 0) return promise;
	return new Promise<T>((resolve, reject) => {
		const timer = setTimeout(() => reject(new Error(`${label} timed out after ${ms} ms`)), ms);
		promise.then(
			(value) => {
				clearTimeout(timer);
				resolve(value);
			},
			(error: unknown) => {
				clearTimeout(timer);
				reject(error);
			},
		);
	});
}

function readFixtures(path: string): Fixture[] {
	const fixtures: Fixture[] = [];
	for (const line of readFileSync(path, "utf8").split("\n")) {
		const trimmed = line.trim();
		if (trimmed === "") continue;
		try {
			const parsed = JSON.parse(trimmed) as Partial<Fixture>;
			if (typeof parsed.id === "string" && typeof parsed.userText === "string") {
				fixtures.push({
					id: parsed.id,
					project: typeof parsed.project === "string" ? parsed.project : "",
					userText: parsed.userText,
					assistantTail: typeof parsed.assistantTail === "string" ? parsed.assistantTail : "",
					toolLines: Array.isArray(parsed.toolLines) ? parsed.toolLines.filter((v) => typeof v === "string") : [],
					avoidNames: Array.isArray(parsed.avoidNames) ? parsed.avoidNames.filter((v) => typeof v === "string") : [],
					existingName: typeof parsed.existingName === "string" ? parsed.existingName : "",
				});
			}
		} catch {
			// A hand-edited or truncated line is skipped, never fatal.
		}
	}
	return fixtures;
}

/** `provider/modelId` pin, else the session's model. Pin misses fall back loudly. */
function resolveModel(registry: RegistryLike, sessionModel: Model<any> | undefined): Model<any> | undefined {
	const spec = (process.env.PI_TITLE_EVAL_MODEL ?? "").trim();
	if (spec !== "" && typeof registry.find === "function") {
		const slash = spec.indexOf("/");
		const provider = slash > 0 ? spec.slice(0, slash) : "";
		const modelId = slash > 0 ? spec.slice(slash + 1) : spec;
		try {
			const found = provider !== "" ? registry.find(provider, modelId) : undefined;
			if (found !== undefined) return found;
			process.stderr.write(
				`[title-eval] model "${spec}" is not in the registry; using the session model\n`,
			);
		} catch (error) {
			process.stderr.write(
				`[title-eval] model lookup failed for "${spec}": ${error instanceof Error ? error.message : String(error)}\n`,
			);
		}
	}
	return sessionModel;
}

function modeFromEnv(): PromptMode {
	const raw = (process.env.PI_TITLE_EVAL_MODE ?? "refine").trim();
	return raw === "first" || raw === "regenerate" ? raw : "refine";
}

function timeoutFromEnv(): number {
	const raw = Number(process.env.PI_TITLE_EVAL_TIMEOUT_MS ?? "");
	return Number.isFinite(raw) && raw > 0 ? raw : DEFAULT_TIMEOUT_MS;
}

/** Generate one title; throws with a human-readable reason on any failure. */
async function generateOne(
	registry: RegistryLike,
	model: Model<any>,
	fixture: Fixture,
	mode: PromptMode,
	timeoutMs: number,
): Promise<{ generated: string; raw: string }> {
	const user = stripUserPreamble(fixture.userText, 800);
	const first = mode === "first";
	const basis = buildBasis(
		{
			userText: user,
			// T1 (`first`) deliberately sees only the cleaned request: the audit's
			// turn-0 assistant text is 28.5% empty and 99% "I'll start by…".
			assistantText: first ? "" : fixture.assistantTail,
			toolLines: first ? [] : fixture.toolLines,
			avoidNames: fixture.avoidNames,
		},
		BASIS_BUDGET,
	);
	const prompt = buildPrompt(TITLE_CONFIG, basis, { mode });
	const reply = await withTimeout(
		completeModel(
			registry,
			model,
			{ messages: [{ role: "user", content: prompt, timestamp: Date.now() }] },
			{ temperature: 0, maxTokens: MAX_TOKENS, reasoning: "off" } as SimpleStreamOptions,
		),
		timeoutMs,
		`title generation for ${fixture.id}`,
	);
	if (reply.stopReason === "error" || reply.stopReason === "aborted") {
		throw new Error(`generation failed: ${reply.errorMessage ?? reply.stopReason}`);
	}
	const raw = textOf(reply);
	const generated = finalizeTitle(raw, TITLE_CONFIG);
	if (generated === "") throw new Error("model reply had no usable title");
	return { generated, raw };
}

export default function titleEvalProbe(pi: ExtensionAPI): void {
	pi.on("session_start", async (_event, ctx) => {
		const fixturesPath = (process.env.PI_TITLE_EVAL_FIXTURES ?? "").trim();
		const outPath = (process.env.PI_TITLE_EVAL_OUT ?? "").trim();
		if (fixturesPath === "" || outPath === "") {
			// Loaded outside an eval run (someone's settings imported it): stay inert.
			return;
		}
		let fixtures: Fixture[];
		try {
			fixtures = readFixtures(fixturesPath);
		} catch (error) {
			process.stderr.write(
				`[title-eval] cannot read ${fixturesPath}: ${error instanceof Error ? error.message : String(error)}\n`,
			);
			return;
		}
		if (fixtures.length === 0) {
			process.stderr.write(`[title-eval] no fixtures in ${fixturesPath}\n`);
			return;
		}

		const registry = ctx.modelRegistry as unknown as RegistryLike;
		const model = resolveModel(registry, ctx.model);
		if (model === undefined) {
			process.stderr.write("[title-eval] no model available (set a default model or PI_TITLE_EVAL_MODEL)\n");
			return;
		}
		const mode = modeFromEnv();
		const timeoutMs = timeoutFromEnv();
		process.stderr.write(
			`[title-eval] ${fixtures.length} fixture(s), mode=${mode}, model=${model.provider}/${model.id}\n`,
		);

		// Fresh output every run: a stale trailing line would be read as a sample.
		writeFileSync(outPath, "");
		let ok = 0;
		let failed = 0;
		for (const [index, fixture] of fixtures.entries()) {
			const started = Date.now();
			try {
				const { generated, raw } = await generateOne(registry, model, fixture, mode, timeoutMs);
				ok += 1;
				appendFileSync(
					outPath,
					`${JSON.stringify({
						id: fixture.id,
						project: fixture.project,
						existingName: fixture.existingName,
						generated,
						width: displayWidth(generated),
						elapsedMs: Date.now() - started,
						raw: raw.slice(0, 300),
					})}\n`,
				);
				process.stderr.write(
					`[title-eval] ${index + 1}/${fixtures.length} ${fixture.project}: ${generated}\n`,
				);
			} catch (error) {
				failed += 1;
				const message = error instanceof Error ? error.message : String(error);
				appendFileSync(
					outPath,
					`${JSON.stringify({
						id: fixture.id,
						project: fixture.project,
						existingName: fixture.existingName,
						generated: null,
						width: 0,
						elapsedMs: Date.now() - started,
						error: message.slice(0, 500),
					})}\n`,
				);
				process.stderr.write(
					`[title-eval] ${index + 1}/${fixtures.length} ${fixture.project}: FAILED ${message}\n`,
				);
			}
		}
		appendFileSync(outPath, `${JSON.stringify({ summary: true, total: fixtures.length, ok, failed })}\n`);
		process.stderr.write(`[title-eval] done: ${ok} generated, ${failed} failed -> ${outPath}\n`);
		// Print mode exits by itself once every prompt is processed and this
		// handler returns; `ctx.shutdown()` is a documented no-op there.
	});
}
