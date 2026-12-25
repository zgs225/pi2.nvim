/**
 * Extension-wiring tests for `extensions/goal.ts` (default export).
 *
 * Hermetic: a stubbed `ExtensionAPI`/`ExtensionContext`, a temp runtime
 * config file (rewritten live — `readConfig()` re-reads per event) and no pi
 * process, provider, network or real session. The single sequential test
 * walks the scope-isolation lifecycle end to end because the extension keeps
 * its goal in module state: start -> replace (superseded boundary + stale
 * turn filter) -> clear (boundary) -> disabled `session_start` clears the
 * in-memory goal.
 *
 * Run with `node --test extensions/goal.test.ts`.
 */

import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

import goalExtension from "./goal.ts";

interface SentMessage {
	message: Record<string, unknown>;
	options: Record<string, unknown> | undefined;
}

function createHarness(dir: string) {
	const handlers = new Map<string, Array<(event: never, ctx: unknown) => unknown>>();
	const sent: SentMessage[] = [];
	const entries: Array<{ customType: string; data: unknown }> = [];
	const notifications: string[] = [];
	const statuses: Array<[string, string | undefined]> = [];
	const branch: unknown[] = [];

	const configFile = join(dir, "goal-config.json");
	const writeConfig = (enabled: boolean): void => {
		writeFileSync(configFile, JSON.stringify({ enabled }), "utf8");
	};
	writeConfig(true);
	process.env.PI_NVIM_GOAL_FILE = configFile;

	const pi = {
		on: (name: string, handler: (event: never, ctx: unknown) => unknown) => {
			const list = handlers.get(name) ?? [];
			list.push(handler);
			handlers.set(name, list);
		},
		sendMessage: (message: Record<string, unknown>, options?: Record<string, unknown>) => {
			sent.push({ message, options });
		},
		appendEntry: (customType: string, data: unknown) => {
			entries.push({ customType, data });
		},
		registerCommand: (_name: string, command: { handler: (args: string, ctx: unknown) => Promise<void> }) => {
			handlers.set("__goal_command__", [command.handler as unknown as (event: never, ctx: unknown) => unknown]);
		},
	} as never;

	const ctx = {
		hasUI: true,
		ui: {
			notify: (message: string) => {
				notifications.push(message);
			},
			setStatus: (key: string, value: string | undefined) => {
				statuses.push([key, value]);
			},
			confirm: async () => true,
		},
		isIdle: () => true,
		hasPendingMessages: () => false,
		sessionManager: {
			getBranch: () => branch,
			getCwd: () => dir,
		},
	} as never;

	const handler = (name: string) => {
		const found = handlers.get(name);
		assert.ok(found && found.length === 1, `handler registered: ${name}`);
		return found[0];
	};
	const runCommand = async (args: string): Promise<void> => {
		await handler("__goal_command__")(args as never, ctx);
	};
	const goalTurns = (): SentMessage[] => sent.filter((s) => s.message.customType === "pi2_goal_turn");
	const boundaries = (): SentMessage[] => sent.filter((s) => s.message.customType === "pi2_goal_superseded");
	const lastGoalId = (): string => {
		const turns = goalTurns();
		assert.ok(turns.length > 0, "a goal turn was sent");
		const details = turns[turns.length - 1].message.details as { goal_id: string };
		return details.goal_id;
	};
	const contextMessages = (messages: unknown[]): unknown[] => {
		const result = handler("context_with_system")({ messages } as never, ctx) as
			| { messages: unknown[] }
			| undefined;
		return result === undefined ? messages : result.messages;
	};
	const turnMessage = (goalId: string): Record<string, unknown> => ({
		role: "custom",
		customType: "pi2_goal_turn",
		content: "[pi2-goal] automated goal turn",
		display: true,
		details: { goal_id: goalId, turn: 1, max_turns: 100 },
		timestamp: 1,
	});

	return { pi, ctx, handlers, sent, entries, notifications, statuses, branch, writeConfig, handler, runCommand, goalTurns, boundaries, lastGoalId, contextMessages, turnMessage };
}

test("extension wiring: replace/clear boundaries, stale-turn filter and disabled memory clear", async () => {
	const dir = mkdtempSync(join(tmpdir(), "pi2-goal-wiring-"));
	try {
		const h = createHarness(dir);
		goalExtension(h.pi);

		// Fresh session: rehydrate on an empty branch writes the null digest.
		await h.handler("session_start")({ reason: "new" } as never, h.ctx);
		assert.ok(
			h.entries.some(
				(e) => e.customType === "pi2_goal_digest" && (e.data as { goal: unknown }).goal === null,
			),
			"empty branch folds to a null digest",
		);

		// Start the first goal: a pi2_goal_turn goes out, no boundary yet.
		await h.runCommand("ship the first thing");
		const firstId = h.lastGoalId();
		assert.match(firstId, /^[0-9a-f]{8}$/);
		assert.equal(h.boundaries().length, 0, "first start has nothing to supersede");

		// Context filter: an alien goal turn is dropped, the current one kept.
		const alien = h.turnMessage("deadbeef");
		const current = h.turnMessage(firstId);
		const user = { role: "user", content: "keep going" };
		const filtered = h.contextMessages([alien, current, user]);
		assert.deepEqual(filtered, [current, user]);

		// Replace it: confirm dialog passes (stub), a nextTurn boundary is
		// persisted naming both ids, and the new goal's turn goes out.
		await h.runCommand("ship a different thing");
		const secondId = h.lastGoalId();
		assert.notEqual(secondId, firstId);
		assert.equal(h.boundaries().length, 1, "replacement persists exactly one boundary");
		const replaced = h.boundaries()[0];
		assert.equal(replaced.message.display, false);
		assert.deepEqual(replaced.message.details, { previous_goal_id: firstId, goal_id: secondId });
		assert.equal(replaced.options?.triggerTurn, false, "the boundary never starts a turn by itself");
		assert.equal(replaced.options?.deliverAs, "nextTurn");
		assert.match(String(replaced.message.content), /belong to that ended goal/);

		// The replaced goal's turns are now stale in context; the new one's stay.
		const afterReplace = h.contextMessages([h.turnMessage(firstId), h.turnMessage(secondId), user]);
		assert.deepEqual(afterReplace, [h.turnMessage(secondId), user]);

		// Clear: another boundary, this time with no successor goal.
		await h.runCommand("clear");
		assert.equal(h.boundaries().length, 2);
		assert.deepEqual(h.boundaries()[1].message.details, { previous_goal_id: secondId, goal_id: null });

		// Start a third goal, then disable the extension mid-session.
		await h.runCommand("ship a third thing");
		const thirdId = h.lastGoalId();
		h.writeConfig(false);
		await h.runCommand("status");
		assert.ok(
			h.notifications.some((n) => n.includes("Goal extension is disabled")),
			"disabled extension refuses /goal with an explanation",
		);

		// A session_start while disabled must drop the in-memory goal (epoch
		// bump included), so re-enabling cannot resurrect it mid-process.
		await h.handler("session_start")({ reason: "new" } as never, h.ctx);
		h.writeConfig(true);
		await h.runCommand("status");
		assert.ok(
			h.notifications.some((n) => n === "No goal in this session."),
			"the disabled window cleared the in-memory goal",
		);

		// With no current goal the context filter drops every goal turn.
		const whileDisabled = h.contextMessages([h.turnMessage(thirdId), user]);
		assert.deepEqual(whileDisabled, [user]);
	} finally {
		delete process.env.PI_NVIM_GOAL_FILE;
		rmSync(dir, { recursive: true, force: true });
	}
});
