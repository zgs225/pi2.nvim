/**
 * Minimal diff-review permission extension for pi + pi2.nvim.
 * Intercepts every `edit` and `write` tool call and routes it through
 * pi2.nvim's diff review UI via ctx.ui.select.
 */
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"

// Track which tool calls the user approved so we can flip the
// blocked-isError flag back in a message_end handler.
const approvedToolCalls = new Set<string>()

type ReviewNote = {
    path: string
    side: "current" | "proposed"
    /** 1-indexed inclusive range. */
    lineStart: number
    lineEnd: number
    lines: string[]
    note: string
}

function formatNotes(notes?: ReviewNote[]) {
    if (!notes?.length) return ""
    return "\n\nReview notes:\n" + notes.map((n) => {
        const range = n.lineStart === n.lineEnd ? `${n.lineStart}` : `${n.lineStart}-${n.lineEnd}`
        return `- ${n.side}:${range} ${JSON.stringify(n.lines)}\n  ${n.note}`
    }).join("\n")
}

export default function (pi: ExtensionAPI) {
    pi.on("tool_call", async (event, ctx) => {
        if (event.toolName !== "edit" && event.toolName !== "write") {
            return undefined // other tools run without review
        }

        if (!ctx.hasUI) {
            return {
                block: true,
                reason: `[rejected] No UI available to review ${event.toolName}`,
            }
        }

        const path = (event.input as { path?: string }).path
        if (!path) return undefined

        // Build the payload pi2.nvim recognizes as a diff review request.
        const title = JSON.stringify({
            prompt: `${event.toolName}: ${path}`,
            toolName: event.toolName,
            toolInput: event.input,
        })
        const choice = await ctx.ui.select(title, ["Accept", "Reject"])

        // pi TUI path: plain "Accept" — let the tool run normally.
        if (choice === "Accept") {
            return undefined
        }

        // pi2.nvim path: structured JSON response.
        if (choice?.startsWith("{")) {
            const parsed = JSON.parse(choice)

            if (parsed.result === "Accepted") {
                // pi2.nvim already wrote the file — block the tool so
                // pi's dispatcher doesn't double-write.
                approvedToolCalls.add(event.toolCallId)
                return {
                    block: true,
                    reason: `[accepted] User approved the edit. Changes applied to ${path} as proposed.` + formatNotes(parsed.notes),
                }
            }

            if (parsed.result === "AcceptModified") {
                // pi2.nvim wrote a user-modified version of the file.
                approvedToolCalls.add(event.toolCallId)
                return {
                    block: true,
                    reason:
                        `[accepted] User approved with modifications. ${path} was updated with user's version, which differs from what you proposed.` +
                        formatNotes(parsed.notes) +
                        `\n\nCurrent content of ${path}:\n` +
                        "```\n" + parsed.content + "\n```",
                }
            }

            if (parsed.result === "Rejected") {
                // Rejected with review notes: keep the file unchanged, but let
                // the turn continue so the agent can address the feedback.
                return {
                    block: true,
                    reason: `[rejected] User rejected the edit to ${path}. File unchanged.` + formatNotes(parsed.notes),
                }
            }
        }

        // Rejected without review notes, cancelled, or unknown response: stop the turn.
        ctx.abort()
        return {
            block: true,
            reason: `[rejected] User rejected the edit to ${path}. File unchanged.`,
        }
    })

    // Blocked tool results come back as isError=true. Flip that back
    // for approved calls so the agent doesn't treat accepted edits as
    // failures.
    pi.on("message_end", async (event) => {
        const msg = event.message as { role?: string; toolCallId?: string; isError?: boolean }
        if (msg.role !== "toolResult") return
        if (typeof msg.toolCallId !== "string") return
        if (approvedToolCalls.delete(msg.toolCallId)) {
            msg.isError = false
        }
    })
}
