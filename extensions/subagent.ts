/**
 * Sub-agent tools for pi2.nvim parent sessions.
 *
 * Observation tools (list/read) read the manifest + JSONL directly from disk.
 * Action tools tunnel through a silent host select (`__pi_subagent__`)
 * handled by lua/pi/ui/extension.lua.
 *
 * The parent system prompt gets a byte-constant orchestration note
 * (ORCHESTRATOR_NOTE via before_agent_start) with a compact delegation
 * policy. Tool existence is taught by each tool's `promptSnippet` in the
 * `Available tools` section; concrete child state comes from
 * list_subagents. Child (sub-session) processes
 * load extensions/subagent-child.ts instead (see lua/pi/cli.lua).
 *
 * Do not inject a live child inventory into the system prompt or `context`
 * event: that text changes with status and would bust the prompt-cache prefix
 * (see extensions/vision.ts CAPABILITY_NOTE). list_subagents is the live source.
 *
 * The tools carry a `promptSnippet` each, so pi lists them in the default
 * system prompt's `Available tools` section — without a snippet a registered
 * custom tool is omitted from that list entirely (pi's buildSystemPrompt filters
 * on `toolSnippets[name]`), and models that discover tools from that list never
 * see them. The snippets are static text from the tool definitions, so they stay
 * byte-constant across turns and do not disturb the prompt-cache prefix.
 *
 * `promptGuidelines` is deliberately left off: ORCHESTRATOR_NOTE below is the
 * single place that teaches the delegation discipline (when to spawn, what
 * each brief must contain), and pi appends guidelines flat to the prompt
 * without a tool-name prefix, so a second copy would only duplicate it and
 * drift out of sync.
 * The model/thinking_level choice heuristics are the one exception: they live
 * in those fields' schema descriptions (the point where the model decides),
 * and the note only points at them — one source of truth, no double-write.
 */

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { readFileSync, existsSync, readdirSync, statSync, accessSync, constants as fsConstants } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { Type } from "typebox";

const HOST_TITLE = "__pi_subagent__";

/**
 * Appended to the parent system prompt per turn (before_agent_start).
 * Byte-constant on purpose: any dynamic content (child ids, statuses,
 * timestamps) would break pi's prompt-cache prefix across turns (same
 * rationale as extensions/vision.ts CAPABILITY_NOTE). The note is a compact
 * delegation policy: when to spawn subagents, what to keep for yourself,
 * and what each child brief must contain. Tool existence is taught by the
 * `Available tools` entries below (promptSnippet), not by the note; concrete
 * child state comes from list_subagents. Model/thinking_level heuristics are
 * NOT here — they live in the field descriptions (see ModelRefSchema below).
 */
const ORCHESTRATOR_NOTE = [
	"You are a coding agent that may spawn subagents. Use them for parallelizable, modular, or context-heavy work: independent modules, broad exploration, large migrations, batch fixes, and separate review/testing. Keep architecture, interfaces, and final integration. Avoid them for small edits, tightly coupled changes, sequential dependencies, or shared runtime context. Give each subagent clear scope, exclusive files, acceptance criteria, and concise reports. Spawn only when coordination cost beats doing it yourself.",
	"When delegating independent sub-tasks, send them together in one dispatch_subagents batch (items run in parallel), and keep their file scopes disjoint.",
	'Constrain a read-only child with tools: ["read", "grep", "find", "ls"] so it cannot edit — a prompt alone will not stop it.',
	"Correct a child that is already running with message_subagent instead of spawning a replacement: mode steer (the default) lands after its current tool calls and before its next LLM call, queue waits until it stops. It never starts a run — a child that is not running belongs in dispatch_subagents({ target, message }).",
].join("\n");

const ModelRefSchema = Type.Object(
	{
		provider: Type.String({ description: "Provider id, e.g. 'anthropic'." }),
		id: Type.String({ description: "Model id within that provider, e.g. 'claude-sonnet-4-5'." }),
	},
	{
		description:
			"Model for a new child. Omit to inherit the parent's model. Deviate only with a concrete reason: a cheaper/faster model suffices for mechanical, fully-specified work (log triage, data extraction, mechanical refactors, running tests); the strongest available model is worth it for ambiguous design, cross-file architecture, deep debugging or security-sensitive review. An unknown model fails just this item, fast, with the list of available models — pick the correction from that list instead of retrying blind guesses.",
	},
);

function agentDir(): string {
	return process.env.PI_CODING_AGENT_DIR || join(homedir(), ".pi", "agent");
}

function encodeCwd(cwd: string): string {
	const encoded = cwd.replace(/^[\\/]+/, "").replace(/[\\/:]/g, "-");
	return `--${encoded}--`;
}

function manifestPath(): string {
	const cwd = process.cwd();
	return join(agentDir(), "sessions", encodeCwd(cwd), ".pi2-subsessions.json");
}

function loadManifest(): Record<string, any> {
	const path = manifestPath();
	if (!existsSync(path)) return {};
	try {
		return JSON.parse(readFileSync(path, "utf8"));
	} catch {
		return {};
	}
}

function parentSessionId(ctx: ExtensionContext): string | undefined {
	const id = ctx.sessionManager.getSessionId();
	return typeof id === "string" && id !== "" ? id : undefined;
}

function resolveLineage(sessionId: string, manifest: Record<string, any>): string {
	const meta = manifest.__lineage__;
	if (meta && typeof meta[sessionId] === "string") {
		return meta[sessionId];
	}
	return sessionId;
}

function isChildEntry(id: string): boolean {
	return id !== "" && !id.startsWith("__");
}

/** True when `path` is an existing, readable regular file. */
function isReadableFile(path: string): boolean {
	try {
		if (!statSync(path).isFile()) return false;
		accessSync(path, fsConstants.R_OK);
		return true;
	} catch {
		return false;
	}
}

/**
 * The checkout this child runs in, projected for list_subagents.
 *
 * Prefers `assigned_worktree` (a checkout the dispatch borrowed or adopted by
 * name — owned by someone else) and falls back to the row's own `worktree` (a
 * checkout this spawn created). `owned` / `reused` tell the parent which of the
 * two it is: an `owned` checkout is released automatically once clean, an
 * adopted/borrowed one is never touched. Absent/blank rows stay undefined —
 * JSON.stringify drops the key and keeps the documented shape.
 */
function childWorktree(
	entry: any,
): { path: string; name?: string; owned?: boolean; reused?: boolean } | undefined {
	const typed = entry?.assigned_worktree;
	const source =
		typed && typeof typed.path === "string" && typed.path !== ""
			? typed
			: entry?.worktree && typeof entry.worktree.path === "string" && entry.worktree.path !== ""
				? entry.worktree
				: undefined;
	if (!source) return undefined;
	const projected: { path: string; name?: string; owned?: boolean; reused?: boolean } = { path: source.path };
	if (typeof source.name === "string" && source.name !== "") projected.name = source.name;
	if (source.owned === true) projected.owned = true;
	if (source.reused === true) projected.reused = true;
	return projected;
}

function toolResult(data: unknown) {
	const text = typeof data === "string" ? data : JSON.stringify(data, null, 2);
	return {
		content: [{ type: "text" as const, text }],
		details: data,
	};
}

async function hostRequest(
	ctx: ExtensionContext,
	action: string,
	params: Record<string, unknown> = {},
	signal?: AbortSignal,
) {
	if (!ctx.hasUI) {
		return toolResult({ error: "host UI not available" });
	}
	const payload = JSON.stringify({ action, params });
	const result = await ctx.ui.select(HOST_TITLE, [payload], signal ? { signal } : undefined);
	if (!result) return toolResult({ error: "cancelled" });
	try {
		return toolResult(JSON.parse(result));
	} catch {
		return toolResult({ error: "invalid host response" });
	}
}

function findSessionFile(id: string): string | undefined {
	const dir = join(agentDir(), "sessions", encodeCwd(process.cwd()));
	if (!existsSync(dir)) {
		return undefined;
	}
	const suffix = `_${id}.jsonl`;
	for (const name of readdirSync(dir)) {
		if (name.endsWith(suffix)) {
			return join(dir, name);
		}
	}
	for (const name of readdirSync(dir)) {
		if (!name.endsWith(".jsonl")) continue;
		const path = join(dir, name);
		const first = readFileSync(path, "utf8").split("\n")[0];
		try {
			const header = JSON.parse(first);
			if (header?.id === id) return path;
		} catch {
			/* skip partial */
		}
	}
	return undefined;
}

/**
 * Transcript path recorded for `id` in this parent's manifest, if readable.
 *
 * The manifest row's `session_file` is authoritative, and it is the only way to
 * read a child that lives in another checkout: a child assigned a linked
 * worktree keeps its JSONL in *that* worktree's session directory, so the
 * filename scan below (which only looks at the parent's cwd) cannot find it.
 *
 * Only a row this session owns is used — an id must resolve to a child entry
 * whose `parent_id` matches this session's lineage. A row of another parent
 * (another manifest, or a sibling lineage) must never be projected from here,
 * and an unknown id simply falls through to the fallback scan. A recorded file
 * that vanished or is unreadable falls through too, so a stale path cannot turn
 * into a thrown read.
 */
function recordedTranscriptPath(id: string, ctx: ExtensionContext): string | undefined {
	if (!isChildEntry(id)) return undefined;
	const parent = parentSessionId(ctx);
	if (!parent) return undefined;
	const manifest = loadManifest();
	const entry = manifest[id];
	if (!entry || typeof entry !== "object") return undefined;
	if (entry.kind === "loop_round") return undefined;
	if (entry.parent_id !== resolveLineage(parent, manifest)) return undefined;
	const file = entry.session_file;
	if (typeof file !== "string" || file === "") return undefined;
	return isReadableFile(file) ? file : undefined;
}

function projectTail(path: string, tail: number): string[] {
	const lines = readFileSync(path, "utf8").split("\n").filter(Boolean);
	const slice = lines.slice(-tail);
	return slice.map((line, i) => {
		try {
			const entry = JSON.parse(line);
			if (entry.type === "message" && entry.message?.role) {
				const text =
					typeof entry.message.content === "string"
						? entry.message.content.slice(0, 500)
						: JSON.stringify(entry.message.content).slice(0, 500);
				// A failed turn persists an assistant message with empty content and
				// the reason in `errorMessage`; projecting the content alone renders
				// it as a bare `role: []` and hides why the run died.
				const error =
					typeof entry.message.errorMessage === "string" && entry.message.errorMessage !== ""
						? ` (error: ${entry.message.errorMessage.slice(0, 200)})`
						: "";
				return `[${i + 1}] ${entry.message.role}: ${text}${error}`;
			}
		} catch {
			/* skip */
		}
		return `[${i + 1}] (entry)`;
	});
}

/**
 * The checkout a spawn item runs its child in. Two mutually exclusive shapes:
 *
 * - `{ path }` — **borrow** an existing linked worktree. The extension never
 *   mutates git state here: the path must already be a linked worktree of the
 *   parent's repository, and nothing creates, prunes, merges or resets it.
 * - `{ create }` — **create** a checkout for this child, or **adopt** the one
 *   its `name` already resolves to (kept as is, never reset). The base is a
 *   strategy: `"head"` (default; the parent checkout's HEAD), `"fresh"` (the
 *   repository's remote default branch), or an explicit revision. A checkout
 *   the spawn created is owned and released when it settles clean; an adopted
 *   one belongs to whoever had it and is left untouched.
 *
 * Spawn-only on purpose: a reused child keeps the checkout it already runs in
 * (see the reuse variant below).
 */
const WorktreeCreateSchema = Type.Object(
	{
		base: Type.Optional(
			Type.String({
				description:
					"Base the new checkout starts from: 'head' (default; the parent checkout's HEAD, including its checked-out commit), 'fresh' (the repository's remote default branch, i.e. origin/HEAD), or any revision git accepts — a branch, tag, remote ref or sha, e.g. 'origin/main' or 'v1.2.0'. Validated by git; an unknown revision fails the item with the list of corrections to try.",
			}),
		),
		name: Type.Optional(
			Type.String({
				description:
					"Checkout name under <repo>/.worktrees/ (1-64 chars: letters, digits, '.', '_', '-'). Omit for a generated 'sub-…' name. If the name already resolves to a linked worktree of the same repository it is reused as is (base is then ignored), so a repeated dispatch or a follow-up task lands in the work already there.",
			}),
		),
		setup: Type.Optional(
			Type.Boolean({
				description:
					"Run worktree.setup_cmd (dependency install etc.) inside the new checkout. Default false — a dispatch already pays a git checkout plus the .worktreeinclude copy, and running an install per child is slow. Ignored when an existing checkout is reused.",
			}),
		),
	},
	{ description: "Create a checkout for this child (or adopt the one `name` already names)." },
);

const WorktreeRefSchema = Type.Union(
	[
		Type.Object(
			{
				path: Type.String({
					description:
						"Absolute path of the existing linked worktree, e.g. '/home/me/repo/.worktrees/auth-review'. It must already exist and belong to the parent's repository. Relative paths, paths outside that repository, and paths that are not linked worktrees are rejected.",
				}),
			},
			{
				description:
					"Borrow an existing linked worktree. Never created, reset or removed by this tool; the checkout is left exactly as it is when the child finishes.",
			},
		),
		Type.Object(
			{
				create: Type.Union([Type.Boolean(), WorktreeCreateSchema], {
					description:
						"`true` creates a checkout with the defaults; an object chooses the base strategy, name and setup.",
				}),
			},
			{
				description:
					"Create (or adopt by name) a checkout for this child. A checkout this spawn creates is owned: it is released automatically when it settles with no uncommitted work and no commits of its own, and kept (with its path reported) otherwise. Nothing is ever merged or applied for you.",
			},
		),
	],
	{
		description:
			"Checkout to run the new child in. Give either `path` (borrow an existing linked worktree of the parent's repository) or `create` (make one, or adopt the one `name` already names) — not both. Omitted: the child inherits the parent's cwd and edits the same working tree. Giving several items the same `path` or `name` deliberately shares that checkout; no isolation between those children is guaranteed, so give each child exclusive files. A worktree is file-level isolation only, not a sandbox.",
	},
);

const ItemRefSchema = Type.Optional(
	Type.String({
		description:
			"Correlation id for this item, echoed back in its entry of the batch snapshot. Defaults to the item's 0-based index as a string. Must be unique within the batch — a duplicate ref is rejected, because the host routes a child's completion by ref.",
	}),
);

/**
 * The two item shapes. Kept as a union (rather than one object with every field
 * optional) so the model is shown exactly two valid forms — the spawn-only
 * fields are simply absent on the reuse variant.
 *
 * The union is documentation, not enforcement: these TypeBox objects do not set
 * `additionalProperties: false`, so a payload that adds `name` / `model` /
 * `thinking_level` / `tools` / `worktree` to a reuse item still validates
 * against the reuse variant. lua/pi/subsessions/batch.lua:normalize_item is the
 * enforcement point and fails such an item with a self-correcting error.
 *
 * Union-of-objects is safe even for Google: pi only converts tool schemas to
 * the legacy `parameters` / strict OpenAPI form for tools that opt in via
 * `constrainedSampling` (these do not), and otherwise passes them through as
 * `parametersJsonSchema` (full JSON Schema). Only unions of *literals* need
 * StringEnum.
 */
const DispatchItemSchema = Type.Union([
	Type.Object({
		ref: ItemRefSchema,
		task: Type.String({
			description:
				"Complete brief for a new sub-agent: goal, constraints, expected output. The child has no interactive user and cannot ask questions, so leave nothing ambiguous. Spawns a new child session.",
		}),
		name: Type.Optional(
			Type.String({
				description:
					"Short 2-5 word label for this child (e.g. 'auth-review'), shown in :PiSessions, the dispatch block and the completion notice. Falls back to a truncated task when omitted; the child's own generated title may replace a fallback, never an explicit name.",
			}),
		),
		model: Type.Optional(ModelRefSchema),
		thinking_level: Type.Optional(
			Type.String({
				description:
					"Thinking level for the new child: 'off', 'minimal', 'low', 'medium', 'high', 'xhigh' or 'max'. Pair it with the model choice: low/off for mechanical, fully-specified tasks, high for deep debugging, design or cross-file architecture work. Only meaningful for a reasoning-capable model. Omitted: inherits the parent's level when the child also inherits the parent's model, otherwise the backend default.",
			}),
		),
		tools: Type.Optional(
			Type.Array(Type.String(), {
				description:
					"Tool allowlist for the new child (e.g. ['read', 'grep', 'find', 'ls'] for a read-only scout). Replaces the whole tool selection, so list every tool the child needs. Omit to inherit every tool. Rejected on reuse items (`{ target, message }`) — the child keeps its configuration.",
			}),
		),
		worktree: Type.Optional(WorktreeRefSchema),
	}),
	Type.Object({
		ref: ItemRefSchema,
		target: Type.String({
			description:
				"Existing sub-agent id (UUID) from list_subagents belonging to this session's lineage. Dormant, completed, failed and interrupted children are revived automatically (dormant revivals count toward subagent.max_children). Do not spawn a new child only because status is not active.",
		}),
		message: Type.String({
			description:
				"Follow-up message for that child. It keeps its prior conversation, its own model/thinking level and the checkout it already runs in. The spawn-only fields (`name`, `model`, `thinking_level`, `tools`, `worktree`) are rejected here rather than ignored — a revival cannot move a child to another worktree.",
		}),
	}),
]);

export default function subagentBridge(pi: ExtensionAPI) {
	// Static, cache-friendly prompt note (see ORCHESTRATOR_NOTE above).
	pi.on("before_agent_start", (event) => {
		return { systemPrompt: `${event.systemPrompt}\n\n${ORCHESTRATOR_NOTE}` };
	});

	pi.registerTool({
		name: "list_subagents",
		label: "List Sub-agents",
		promptSnippet: "List sub-agent sessions owned by this session (including dormant ones)",
		description:
			"List sub-agents owned by the current parent session, including dormant, completed, failed and interrupted children. Call this before dispatch_subagents when continuing prior work. Returns { subagents: [{ id, name, status, model, thinking_level, parent_epoch, last_active_at, worktree?, error? }] } — empty when the session id is not known yet. `status` is one of 'active', 'completed', 'failed', 'interrupted', 'dormant'; `error` is present on a child whose last run failed and carries the provider/runtime reason (e.g. a quota or auth error). `worktree` is present for a child that runs in its own checkout and reports `{ path, name?, owned?, reused? }`: `path` is the absolute checkout, `owned` marks one this dispatch created (released automatically once clean), `reused` one adopted by name from an earlier run; the field is absent for a child running in the parent's cwd. Use `id` (UUID) as the target — not the display name. Closed (dormant) children remain reusable.",
		parameters: Type.Object({}),
		async execute(_toolCallId, _params, _signal, _onUpdate, ctx) {
			const parent = parentSessionId(ctx);
			if (!parent) return toolResult({ subagents: [] });
			const manifest = loadManifest();
			const lineage = resolveLineage(parent, manifest);
			const subagents = Object.entries(manifest)
				.filter(
					([id, e]) =>
						isChildEntry(id) &&
						typeof e === "object" &&
						e.parent_id === lineage &&
						e.kind !== "loop_round",
				)
				.map(([id, e]) => ({
					id,
					name: e.name,
					status: e.status,
					parent_epoch: e.parent_epoch,
					model: e.config?.model,
					thinking_level: e.config?.thinking_level,
					last_active_at: e.last_active_at,
					// The checkout the child actually runs in: a borrowed/adopted one
					// (`assigned_worktree`, never owned) or one this dispatch created
					// (`worktree`, owned and released when clean). undefined is dropped
					// by JSON.stringify, so a child in the parent's cwd keeps the
					// documented shape.
					worktree: childWorktree(e),
					// Only set for a failed last run; JSON.stringify drops undefined, so
					// a healthy row keeps the documented shape.
					error: e.last_error,
				}));
			return toolResult({ subagents });
		},
	});

	pi.registerTool({
		name: "read_subagent",
		label: "Read Sub-agent",
		promptSnippet: "Read the projected tail of a sub-agent's session log",
		description:
			"Read the projected tail of a sub-agent session log (observation only, no host round-trip). Use it to inspect what a child is doing or how it finished without dispatching new work. The transcript is the `session_file` this parent's manifest records for the id when that file is readable — the only way to read a child dispatched into another linked worktree, whose JSONL lives in that checkout's session directory — and otherwise a file found by scanning this workspace's session directory (filename suffix, then JSONL header id). Returns { lines: string[] }, one line per non-empty JSONL line in the returned window (the last `tail` of them), each prefixed with its 1-based position in that window. A line renders as `[n] <role>: <content>` only when it parses as a JSON object with type 'message' and a message.role; `content` is then cut at 500 characters, so tool calls and tool results appear as truncated compact JSON rather than their full text, and a failed assistant turn appends ` (error: <errorMessage>)` so the reason survives its empty content. Every other line collapses to `[n] (entry)` — that includes thinking records and any line that does not parse as JSON. Unknown ids, and ids belonging to another parent's lineage, return { error: 'session file not found' }.",
		parameters: Type.Object({
			target: Type.String({ description: "Sub-agent session id (UUID) from list_subagents." }),
			tail: Type.Optional(
				Type.Number({ description: "Number of trailing JSONL entries to project (default 50)." }),
			),
		}),
		async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
			// Loop-round rows are not sub-agents: reject them from the manifest
			// before either the recorded path or the workspace scan can open their
			// transcript.
			const manifest = loadManifest();
			const entry = manifest[params.target];
			if (entry && typeof entry === "object" && entry.kind === "loop_round") {
				return toolResult({ error: "loop round session is not a sub-agent" });
			}
			// Recorded path first: authoritative, and the only way to reach a
			// child whose JSONL lives in another checkout.
			const path = recordedTranscriptPath(params.target, ctx) ?? findSessionFile(params.target);
			if (!path) return toolResult({ error: "session file not found" });
			return toolResult({ lines: projectTail(path, params.tail ?? 50) });
		},
	});

	pi.registerTool({
		name: "dispatch_subagents",
		label: "Dispatch Sub-agents",
		promptSnippet: "Run sub-agent tasks in parallel (fan out, or reuse an existing child)",
		description:
			"Run one or more sub-agent tasks in parallel. Each item is either { task, ... } (spawn a new child) or { target, message } (reuse an existing id from list_subagents). Prefer reuse when list_subagents already has a matching child — dormant, completed, failed and interrupted ids are revived automatically; do not spawn a new child only because status is not active. Spawn items take an optional `name`, `model`, `thinking_level`, `tools` and `worktree` (the checkout to run that child in: `{ path }` borrows an existing linked worktree of this repository, `{ create }` makes one — or adopts the one its `name` already names, which is how a follow-up task lands in earlier work; `create.base` is 'head' (default), 'fresh' or any revision; a checkout this spawn created is released once it settles clean and kept otherwise. `tools` and `worktree` replace the child's whole tool selection and its cwd, respectively, so list every tool it needs); on reuse items those five spawn-only fields are rejected rather than ignored (the revived child keeps its own configuration and checkout), and `target` must belong to this session's lineage. Returns the batch snapshot { batch_id, status, summary, items }, where `status` is 'running' until terminal ('completed', 'partial', 'failed' or 'cancelled'), item statuses are 'queued', 'spawning', 'running', 'ok', 'failed' or 'cancelled', and `summary` counts { total, done, ok, failed, cancelled, running }. A batch is limited to subagent.max_batch_size items (default 5) and to subagent.max_children concurrent children per parent lineage (default 5; dormant target revivals count toward the cap alongside new spawns, while reusing an alive child does not; hitting the cap auto-closes the oldest settled child outside this batch's reuse targets to make room, failing only if all live children are active); exceeding either returns { error } with no batch_id, as does an item that is neither a valid spawn nor a valid reuse. Collect results with wait:true, or poll_subagents / wait_subagents on the returned batch_id. Default failure policy: collect_errors.",
		parameters: Type.Object({
			items: Type.Array(DispatchItemSchema, {
				description:
					"One entry per sub-agent, spawned or reused; entries run in parallel. Max subagent.max_batch_size entries (default 5).",
			}),
			wait: Type.Optional(
				Type.Boolean({
					description:
						"When true, block until the batch reaches a terminal state and return that final snapshot (same as dispatch + wait_subagents). When false (default), return as soon as the batch is persisted, with status 'running'.",
				}),
			),
			timeout_ms: Type.Optional(
				Type.Number({
					description:
						"Max time to wait when `wait` is true, in milliseconds. Defaults to subagent.batch_timeout_ms (300000 = 5 min). On timeout returns { error: 'timeout waiting for batch', batch_id, status, summary }.",
				}),
			),
			cancel_siblings_on_fail: Type.Optional(
				Type.Boolean({
					description:
						"When true, the first item failure cancels this batch's remaining items that are still queued, spawning or running (a running child is aborted and closed). Default false: keep running and collect every item's result.",
				}),
			),
		}),
		async execute(_toolCallId, params, signal, _onUpdate, ctx) {
			return hostRequest(ctx, "dispatch_subagents", params, signal);
		},
	});

	pi.registerTool({
		name: "poll_subagents",
		label: "Poll Sub-agent Batch",
		promptSnippet: "Poll progress of a sub-agent batch",
		description:
			"Poll a dispatch_subagents batch by batch_id. Idempotent and safe to call repeatedly; returns the same snapshot shape as dispatch_subagents / wait_subagents, or { error: 'batch not found' } for an unknown id.",
		parameters: Type.Object({
			batch_id: Type.String({ description: "Batch id returned by dispatch_subagents." }),
		}),
		async execute(_toolCallId, params, signal, _onUpdate, ctx) {
			return hostRequest(ctx, "poll_subagents", params, signal);
		},
	});

	pi.registerTool({
		name: "wait_subagents",
		label: "Wait Sub-agent Batch",
		promptSnippet: "Wait until a sub-agent batch finishes",
		description:
			"Block until a dispatch_subagents batch reaches a terminal state ('completed', 'partial', 'failed' or 'cancelled'). Same result shape as poll_subagents; on a batch that is already terminal it returns immediately. On timeout returns { error: 'timeout waiting for batch', batch_id, status, summary }.",
		parameters: Type.Object({
			batch_id: Type.String({ description: "Batch id returned by dispatch_subagents." }),
			timeout_ms: Type.Optional(
				Type.Number({
					description:
						"Max time to wait in milliseconds (default subagent.batch_timeout_ms, 300000 = 5 min).",
				}),
			),
		}),
		async execute(_toolCallId, params, signal, _onUpdate, ctx) {
			return hostRequest(ctx, "wait_subagents", params, signal);
		},
	});

	pi.registerTool({
		name: "list_batches",
		label: "List Sub-agent Batches",
		promptSnippet: "List this session's sub-agent dispatch batches (newest first)",
		description:
			"List dispatch batches for the current parent session, newest first. Returns { batches: [{ batch_id, status, summary, items }] }, empty when there are none. Use it to recover a batch_id from an earlier turn; poll_subagents / wait_subagents fetch one batch by id.",
		parameters: Type.Object({}),
		async execute(_toolCallId, _params, signal, _onUpdate, ctx) {
			return hostRequest(ctx, "list_batches", {}, signal);
		},
	});

	pi.registerTool({
		name: "stop_subagents",
		label: "Stop Sub-agents",
		promptSnippet: "Stop sub-agent processes (children stay revivable)",
		description:
			"Stop one or more sub-agent RPC processes. Session files are retained: a stopped child becomes 'dormant' and is revivable later via dispatch_subagents({ target, message }) or :PiSubSwitch. Unknown or already-stopped ids are ignored. Returns { ok: true, stopped: n }, where n counts children whose process was actually running.",
		parameters: Type.Object({
			targets: Type.Array(Type.String({ description: "Sub-agent session id (UUID) from list_subagents." }), {
				description: "Children to stop.",
			}),
		}),
		async execute(_toolCallId, params, signal, _onUpdate, ctx) {
			return hostRequest(ctx, "stop_subagents", params, signal);
		},
	});

	pi.registerTool({
		name: "message_subagent",
		label: "Message Sub-agent",
		promptSnippet: "Send a mid-run instruction to a running sub-agent (steer, or queue for when it stops)",
		description:
			"Send one mid-run instruction to a sub-agent that is already running. Use it to correct direction, add a constraint, or answer something a child got wrong — not to start work: a child that is not running is refused with a hint to `dispatch_subagents({ target, message })`, because starting a run keeps its batch accounting, settlement and reporting in one place. `mode` picks the delivery point pi honors: `steer` (default) is delivered after the child's current assistant turn finishes its tool calls and before its next LLM call; `queue` is delivered once the child stops (no more tool calls and no more steers). Returns { ok, target, mode, disposition, downgraded? }, where `disposition` is pi's own answer (`queued` / `handled` / `started`) and means the message was *accepted*, never that it was delivered; a `steer` that had to become a queued follow-up comes back as `mode: 'queue'` with `downgraded: true`, so the correction is known to land later than asked. Refusals are { error, hint? }: an unknown or other-parent target, a target that is not running, `subagent.max_messages_per_run` reached for the current run (default 5), a mode other than `steer` / `queue`, an empty message, or a message over 4000 characters.",
		parameters: Type.Object({
			target: Type.String({
				description:
					"Sub-agent session id (UUID) from list_subagents, belonging to this session's lineage. A display name is not accepted.",
			}),
			message: Type.String({
				description:
					"Instruction for the running child. Plain text, at most 4000 characters. Say what to change, not what the whole task is — the child keeps its context and its brief.",
			}),
			mode: Type.Optional(
				Type.String({
					description:
						"'steer' (default) delivers after the child's current tool calls, before its next LLM call — a mid-run course correction. 'queue' delivers when the child stops. Omitted: subagent.message_default_mode.",
				}),
			),
		}),
		async execute(_toolCallId, params, signal, _onUpdate, ctx) {
			return hostRequest(ctx, "message_subagent", params, signal);
		},
	});
}
