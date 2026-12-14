"""G17 for the GUI layer (issue #141 C1/C2) — a driver that opens a chat must isolate it.

`test-isolation` (G17/G18) reads `tests/**/*.lua` and `scripts/e2e/**/*.lua` only,
because that is where the isolation recipe was first spelled out. The GUI drivers
are shells, and they were never in scope, so the whole layer drifted:

  * `.agents/skills/develop/scripts/gui_launch.sh` launches nvim with
    `nvim --listen "$SOCK"` and *zero* `PI_CODING_AGENT_DIR` / `XDG_*` /
    `mktemp`: the chat it opens resolves the user's real storage.
  * the run scripts written for the #136 verification set only *half* the
    isolation — one line of `require("pi.prompt_history")._set_base_dir("/tmp/…/pidata")`,
    no `PI_CODING_AGENT_DIR`, no per-round reset, and not one of them called
    `gui_cleanup.sh`.
  * the cost, measured on this machine: the user's real
    `~/.local/share/nvim/pi/history/33249345256a2bc7.draft` held the test's
    `@lua/pi/` text, and reusing the `pidata` dir across two rounds produced
    `[FAIL] T4 prompt starts empty got='false'` and
    `[FAIL] T5a prompt cleared got='/' want=''` — a stale draft, not a product bug.

So this rule is the same predicate as G17 with the subject changed: **any
automation, including a GUI driver**, and it adds the two things a shell driver
needs and a Lua spec gets for free — a per-round reset of the isolation dir, and
per-pid cleanup instead of `pkill -f`.

The four invariants (all `error`)
---------------------------------
1. **Isolation before the chat opens.** A file that opens a chat must carry
   *both* `PI_CODING_AGENT_DIR` (the agent/session store) and `_set_base_dir`
   (the prompt-history store), or delegate the boot to `gui_boot.sh` — which is
   the single implementation of the recipe, and is itself a subject file, so its
   body is scanned by the same rule. Both halves must be the **effective forms**, not
   the words: `export PI_CODING_AGENT_DIR=…` (or `vim.env.PI_CODING_AGENT_DIR = …`)
   and a `_set_base_dir(…)` call. A file that only *echoes*
   `"PI_CODING_AGENT_DIR must be set"` and `"_set_base_dir …"` isolates nothing, and
   a substring match credited exactly that. A file that only polls readiness
   (`exists(":Pi")`, `nvim --server … --remote-expr '…'` with no pi command) does
   not open a chat and is not required to isolate: launching an empty editor is
   not the hazard. Neither do `focus_chat_prompt` or `startinsert`: they act on a
   chat that already exists and cannot create the session/history stores, so the
   harness's own focus helper is a library call, not a driver opening a session
   (flagging it was the one false positive this rule must not have).
2. **Reset every round.** A file that mentions a per-run state dir — `pidata`,
   `history_dir`, or the `_set_base_dir` call itself — must have a reset line at or
   above the first mention, and the reset must **name the dir it clears**: when the
   first-use line carries a concrete token (`pidata`, `history_dir`), only an
   `rm -rf` / `mktemp -d` line containing that same token counts. An unrelated
   `TMP=$(mktemp -d)` at the top of a driver is a temp dir for something else and
   clears no prompt history; accepting it read as a reset while the round still
   started on the previous round's draft. "At or above" and not strictly "above"
   because `rm -rf "$RUN/pidata"` is both the mention and the reset; a rule that
   demanded an earlier line would fire on the compliant shape and be the false
   positive that gets the gate deleted. When the first mention is only
   `_set_base_dir` (a call whose path is a variable), any reset line at or above it
   counts — there is no token to bind to, and demanding one would be guessing.
3. **Clean up by pid, never `pkill -f`.** A file that opens a chat must name
   `gui_cleanup` (or delegate to `gui_boot.sh`), and *any* `pkill -f` / `pgrep -f`
   (a short flag cluster carrying `f`, or `--full`) in such a file is a finding —
   G16: the pattern is part of the calling shell's own cmdline, so it kills the
   shell that is cleaning up and every later step silently never runs. The
   sanctioned `gui_cleanup.sh` files themselves stay quiet: they do not open a
   chat, and per-pid cleanup is the fix, not the defect.
4. **Delegation means *running* the boot.** `gui_boot.sh` counts only as a command
   the file executes: the match must start a command — beginning of a code line,
   or after `;` / `&&` / `||` / `|`, optionally behind `if` / `if !` — and must
   not be an `echo`/`printf`/`cat` operand. `echo "bash $RUN/gui_boot.sh"` prints the
   boot command and boots nothing, and crediting it exempted a driver that opened
   the chat itself. `if ! source "$HARNESS_DIR/gui_boot.sh"; then` (the run
   template's shape) still counts.

Subject
-------
`.agents/skills/develop/scripts/*.sh`, `.agents/skills/develop/scripts/macos/*.sh`
and `scripts/e2e/*gui*.lua` (globbed, not walked — nothing matches today, and an
absent file must not be an error; the `bad-e2e-gui` fixture is what proves the
third glob is scanned, since no real file exercises it). This is deliberately
**not** a walk of `scripts/checks/fixtures/**`: those fixtures are the
intentionally-bad trees this rule must fire on.

Matching is line-oriented but comment-blind: a line whose first non-blank
characters are `#` (shell) or `--` (Lua in a heredoc) is skipped, so a run script
documenting "do NOT use `pkill -f` here" is not the defect it warns about, and a
`# export PI_CODING_AGENT_DIR=…` that someone commented out does not count as
isolation. A heredoc body is *code* — that is where these drivers keep their Lua
— so it is scanned.

Opener detection is two passes, because a driver can assemble and run the command
on different lines. The first pass is line-local (executor and literal on the same
line) and gives the precise message. The second is file-level: an executor
(`vim.cmd`, `execute(`, `--remote-expr`, `--remote-send`) on one code line and a
`Pi`/`PiToggleChat` literal on *another*, quoted (`"Pi"`, `':Pi'`) or in a Lua
long bracket (`[[Pi]]`, `[==[:PiToggleChat]==]`). `local cmd = "Pi"` followed by
`pcall(vim.cmd, cmd)`, and `vim.cmd([[Pi]])`, are ordinary Lua and both create a
chat; a line-local matcher reported both clean. Readiness-poll lines (`exists(`, no
`vim.cmd`) are excluded from both sides, so a poll can neither be the executor nor
supply the literal.

What this rule cannot catch (deliberate non-catches)
----------------------------------------------------
* **Order.** `PI_CODING_AGENT_DIR` must be exported *before* the editor starts;
  the rule sees that both halves are present in the file, not that the export
  precedes the launch. Deciding order per line is possible, but the export
  travels through `gui_boot.sh`/`gui_launch.sh` in the shapes this tree uses, and
  a second line-order rule would fire on the compliant forwarders.
* An isolation dir that is set and then *not* used (a driver that exports
  `PI_CODING_AGENT_DIR` to the real path) is not detectable as text at all.
* A chat opened from a file outside the three subject globs — e.g. a one-off
  `/tmp/run_*.sh` — is out of scope by construction; that is the reason the run
  template lives in the repo (`.agents/skills/develop/scripts/`) rather than in
  someone's scratch dir.
* `gui_boot.sh` is only held to the same invariants as everything else: if it
  opens the chat and does not isolate/reset/clean up, it is reported like any
  other driver. The rule has no special case for it — a special case is how the
  single implementation of the recipe would silently rot.
* A boot path assembled into a variable first (`BOOT="$dir/gui_boot.sh"; bash "$BOOT"`)
  is not read as delegation, and neither is a boot run through command
  substitution (`$(bash "$dir/gui_boot.sh")`), because delegation is matched as a
  command (`source` / `bash` / `sh` / `exec` / `.`) followed by the `gui_boot.sh`
  path on the same line. The drivers in this tree spell the path in the command,
  and a rule that resolved variables would be a shell interpreter.
* Invariant 2 still reads *mentions* textually: `echo "_set_base_dir is the history
  store"` is a mention and demands a reset. The parent's fix bound the reset to the
  dir token, not the mention to a call form; a mention inside a message is rare in
  a driver and costs one misplaced finding, while requiring the call form there
  would let `_set_base_dir` inside a heredoc string that is never executed hide a
  real reuse.
* The file-level opener fallback is deliberately coarse: a message line that quotes
  `":Pi …"` (a `gui_boot_fail` text, say) supplies the literal for *any* executor
  line in the file. The finding then demands the isolation the file should have
  had anyway, which is why the coarse direction is the safe one — but a file that
  only prints a `:Pi` message and never runs one is a false positive this rule
  cannot distinguish without executing the text.
* The `#`-comment skip is textual: a `#` inside a quoted string at the *start*
  of a line (a one-line heredoc payload) would be skipped too. No driver in this
  tree has that shape, and the alternative (a shell lexer) is a parser this gate
  does not need.

Anti-silent-pass (G25)
----------------------
`CheckError` when `.agents/skills/develop/scripts/` is absent: without it the
rule cannot tell a plugin tree from any other tree. One `severity="warn"` finding
when the directories exist but no subject file does: a GUI layer with nothing to
scan is not a compliant GUI layer.

Measured on this tree
---------------------
10 shell drivers (7 under `.agents/skills/develop/scripts/` + 3 under `scripts/macos/`
— `gui_boot.sh`, `gui_cleanup.sh`, `gui_fixtures.sh`, `gui_harness.sh`,
`gui_harness_selftest.sh`, `gui_launch.sh`, `gui_run_template.sh`, and the macOS
harness/cleanup/launch) and 0 `scripts/e2e/*gui*.lua`. The tree is **clean**. Each
zero is the shape working, not a blind matcher:

* `gui_boot.sh` opens the chat (`pcall(vim.cmd, "Pi")`) and carries all three
  halves — `export PI_CODING_AGENT_DIR="$RUN/agent"`, the
  `ph._set_base_dir("$RUN/pidata")` call, `rm -rf "$RUN/pidata"` on the line that is
  also its first mention of the dir, a `gui_cleanup.sh` trap, no `pkill -f`.
* `gui_run_template.sh` delegates through `if ! source "$HARNESS_DIR/gui_boot.sh"; then`
  and is exempt for that reason — the anchored delegation match is what keeps the
  finding off a driver that really boots.
* `gui_cleanup.sh` (both platforms) is full of `pgrep -f` but never opens a chat —
  per-pid cleanup is the fix, not the defect — and `gui_launch.sh` never opens one
  either, so its `pkill -f`/`pgrep -f` mentions are outside invariant 3, whose scope
  is "a file that opens a chat".
* The macOS harness's `focus_prompt` (`focus_chat_prompt` + `startinsert`) is a
  focus helper on an existing chat, not an opener, so it stays quiet too.
* Nothing fires on prose, on a readiness poll (`exists(":Pi")`), or on the `rm -rf`
  that is also the first mention of the dir it clears (the `good` fixture and
  `bad-pkill` both exercise that shape).

Nine fixtures, covering every direction the rule can move in:
`bad-open-chat` = 2 (same-line opener, no isolation, no cleanup), `bad-split-opener`
= 2 (executor and literal on different lines — the file-level fallback),
`bad-echo-boot` = 2 (`echo "bash $RUN/gui_boot.sh"` is not delegation),
`bad-no-reset` = 1 (no reset at all), `bad-unrelated-reset` = 1 (`mktemp -d` for
another dir does not clear `pidata`), `bad-pkill` = 1 (the G16 line),
`bad-e2e-gui` = 2 (the `scripts/e2e/*gui*.lua` subject, which has no real file to
prove it), `good` = 0 (a real opener, exempt because it sources `gui_boot.sh`, with
`rm -rf "$RUN/pidata"` above the first use and `gui_cleanup` at the end),
`no-scripts` = `CheckError`. Deleting the `source …/gui_boot.sh` line from `good` is
the mutation check: it turns into the isolation finding (the file still names
`gui_cleanup`, so that half stays quiet), so the zero is the delegation, not a
matcher that never runs.
"""

from __future__ import annotations

import re
from pathlib import Path

from ..framework import Check, CheckError, Finding, Fixture

SCRIPTS_DIR = ".agents/skills/develop/scripts"
MACOS_NAME = "macos"
E2E_DIR = "scripts/e2e"
E2E_GLOB = "*gui*.lua"

# A quoted `Pi`/`PiToggleChat` next to an executor is the shape that opens a chat.
# `focus_chat_prompt`/`startinsert` operate on an existing chat and cannot create
# a session, so they are not openers (a focus helper is not a driver).
EXECUTOR_RE = re.compile(r"vim\.cmd|execute\(|--remote-(?:expr|send)")
# The pi command itself, quoted or in a Lua long bracket: "Pi", ':Pi', "PiToggleChat",
# ":Pi<CR>", [[Pi]], [==[PiToggleChat]==].
PI_LITERAL_RE = re.compile(r"""["']\s*:?(?:Pi|PiToggleChat)\b""" r"""|\[(=*)\[\s*:?(?:Pi|PiToggleChat)\s*\]\1\]""")

# The boot entry point, as a command the file really *runs*. Anchored to a command
# position — line start, or just after `;` / `&&` / `||` / `|` — optionally behind
# `if` / `if !`, because `echo "bash $RUN/gui_boot.sh"` names the script without
# running it (`if ! source "$HARNESS_DIR/gui_boot.sh"; then` is the run template).
BOOT_EXEC_RE = re.compile(r"(?:^|[;|&])\s*(?:if\s+!?\s+)?(?:source|bash|sh|exec|\.)\s+[^\n;|&]*?\bgui_boot\.sh\b")
CLEANUP_NAME = "gui_cleanup"

AGENT_DIR = "PI_CODING_AGENT_DIR"
# Isolation is an ASSIGNMENT, not a mention: `echo "PI_CODING_AGENT_DIR must be set"`
# writes no environment, `export PI_CODING_AGENT_DIR="$RUN/agent"` and
# `vim.env.PI_CODING_AGENT_DIR = ...` do.
AGENT_DIR_ASSIGN_RE = re.compile(rf"(?:\bexport\s+|\bvim\.env\.)?\b{AGENT_DIR}\s*=")
HISTORY_REDIRECT = "_set_base_dir"
# A CALL, not a mention: `echo "_set_base_dir somewhere"` isolates nothing.
HISTORY_CALL_RE = re.compile(rf"{HISTORY_REDIRECT}\s*\(")
# A concrete per-run state dir, and the call that points the history store at one.
STATE_TOKENS = ("pidata", "history_dir")
STATE_MENTIONS = (*STATE_TOKENS, HISTORY_REDIRECT)
RESET_RES = (re.compile(r"\brm\s+-rf\b"), re.compile(r"\bmktemp\s+-d\b"))

# `pkill`/`pgrep` with a full-cmdline match: `-f`, `-af`, `-lf`, `--full`.
COMMAND_RE = re.compile(r"\b(pkill|pgrep)\b")
SHORT_FULL_RE = re.compile(r"^-[A-Za-z]*f[A-Za-z]*$")
LONG_FULL = "--full"
# Where an argument list ends: the next shell operator. Inside them one command.
SEPARATORS = frozenset(";|&)`")


class GuiIsolation(Check):
    name = "gui-isolation"
    summary = (
        "a GUI driver that opens a chat isolates the run, resets its state dir every round, "
        "and cleans up by pid (G17 for the shell layer, G16)"
    )
    requires = ("python3",)

    def run(self, root: Path) -> list[Finding]:
        scripts = root / SCRIPTS_DIR
        if not scripts.is_dir():
            # Without the script tree the rule cannot tell a plugin tree from any other tree.
            raise CheckError(f"no {SCRIPTS_DIR}/ directory under {root} — wrong tree?")

        files = sorted(scripts.glob("*.sh"))
        macos = scripts / MACOS_NAME
        if macos.is_dir():
            files.extend(sorted(macos.glob("*.sh")))
        e2e = root / E2E_DIR
        if e2e.is_dir():
            # Absent today, and absence is not a finding: the layer is small enough
            # that a `*gui*.lua` driver may simply not exist yet.
            files.extend(sorted(e2e.glob(E2E_GLOB)))

        if not files:
            # Anti-silent-pass (G25): nothing scanned is not "isolated".
            return [
                self.finding(
                    f"no shell driver under {SCRIPTS_DIR}/ and no {E2E_DIR}/{E2E_GLOB} — nothing to scan for "
                    "GUI isolation (G17)",
                    SCRIPTS_DIR,
                    severity="warn",
                )
            ]

        findings: list[Finding] = []
        for path in files:
            rel = path.relative_to(root).as_posix()
            try:
                text = path.read_text(encoding="utf-8", errors="replace")
            except OSError as exc:
                raise CheckError(f"cannot read {rel}: {exc}") from exc
            findings.extend(_check_file(self, rel, text))
        return findings

    def fixtures(self) -> list[Fixture]:
        return [
            self.fixture(
                "bad-open-chat",
                2,
                "'pcall(vim.cmd, \"Pi\")' in a heredoc with no PI_CODING_AGENT_DIR, no `_set_base_dir` and no "
                "`gui_cleanup`: the isolation finding and the cleanup finding, on the file that opens the chat",
            ),
            self.fixture(
                "bad-no-reset",
                1,
                "both halves of the isolation are present, but `$RUN/pidata` is used with no `rm -rf` / "
                "`mktemp -d` above it: the second round inherits the first round's draft",
            ),
            self.fixture(
                "bad-pkill",
                1,
                "a compliant driver (isolation, reset above the first use, `gui_cleanup` named) that reaches for "
                '`pkill -f "nvim.*$SOCK"` instead: only the G16 finding fires',
            ),
            self.fixture(
                "good",
                0,
                'the sanctioned shape: `rm -rf "$RUN/pidata"` above the first use, `source "$dir/gui_boot.sh"` '
                "so the boot (and its isolation) is delegated, `gui_cleanup` at the end — and an embedded "
                "`startinsert` heredoc that is not an opener (it needs an existing chat)",
            ),
            self.fixture(
                "bad-e2e-gui",
                2,
                "a `scripts/e2e/*gui*.lua` driver is a subject too: the tree has no such file today, so this is the "
                "only proof that the glob is scanned (isolation + cleanup, from the Lua driver, not the quiet "
                "shell file beside it)",
            ),
            self.fixture(
                "bad-split-opener",
                2,
                '`PI_CMD="PiToggleChat"` on one line and `--remote-expr "luaeval(\'vim.cmd(...)\'")` on the next: '
                "neither line holds both halves, so only the file-level opener fallback catches the chat it opens "
                "(isolation + cleanup)",
            ),
            self.fixture(
                "bad-echo-boot",
                2,
                "`echo \"bash $RUN/gui_boot.sh\"` above a real `--remote-send ':Pi<CR>'`: the echo merely prints the "
                "boot command, so delegation must not be credited and the file owes both the isolation and the "
                "cleanup",
            ),
            self.fixture(
                "bad-unrelated-reset",
                1,
                "the only reset is `TMP=$(mktemp -d)` for an unrelated temp dir, above "
                '`_set_base_dir("…/pidata")`: a reset that does not name `pidata` cannot clear it',
            ),
            self.fixture(
                "no-scripts",
                0,
                "no .agents/skills/develop/scripts/ directory at all: the subject tree is missing, so the rule "
                "refuses the input with a CheckError (exit 2) instead of reporting a clean tree",
                expect_error=True,
            ),
        ]


def _check_file(check: Check, rel: str, text: str) -> list[Finding]:
    """All three invariants over one driver."""
    code = [(lineno, line) for lineno, line in enumerate(text.splitlines(), 1) if not _is_comment(line)]
    code_text = "\n".join(line for _, line in code)

    opener = _file_opener(code)
    delegated = any(BOOT_EXEC_RE.search(line) for _, line in code)

    findings: list[Finding] = []

    if opener and not delegated:
        lineno, token, literal_line = opener
        missing = []
        if not AGENT_DIR_ASSIGN_RE.search(code_text):
            missing.append(f'`export {AGENT_DIR}="$RUN/agent"` before the editor starts (the session store)')
        if not HISTORY_CALL_RE.search(code_text):
            missing.append(
                f'`require("pi.prompt_history").{HISTORY_REDIRECT}("$RUN/pidata")` (the prompt-history store)'
            )
        if missing:
            findings.append(
                check.finding(
                    f"{_opener_where(lineno, token, literal_line)} opens a chat without isolating the run — missing "
                    f"{' and '.join(missing)}; or delegate the boot to `gui_boot.sh`, which does both "
                    "(G17: the driver would share the user's real pi data dir)",
                    rel,
                    lineno,
                )
            )

    # Invariant 2 holds for any file that mentions a state dir, chat or not.
    first_use: tuple[int, str] | None = None
    for lineno, line in code:
        mention = next((needle for needle in STATE_MENTIONS if needle in line), None)
        if mention is None:
            continue
        first_use = (lineno, line)
        break
    if first_use is not None:
        lineno, line = first_use
        # A reset only clears the dir it names: `TMP=$(mktemp -d)` for an unrelated
        # temp dir leaves the prompt-history store exactly as the last round left it.
        token = next((known for known in STATE_TOKENS if known in line), None)
        reset = next(
            (
                reset_lineno
                for reset_lineno, reset_line in code
                if reset_lineno <= lineno
                and any(pattern.search(reset_line) for pattern in RESET_RES)
                and (token is None or token in reset_line)
            ),
            None,
        )
        if reset is None:
            what = f"`{token}`" if token else f"`{HISTORY_REDIRECT}`"
            reset_hint = (
                f'`rm -rf "$RUN/{token}"` before the first use, not a `mktemp -d` that names another dir'
                if token
                else "`rm -rf` before the first use"
            )
            findings.append(
                check.finding(
                    f"{what} is first used at line {lineno} with no reset naming it above — a reused isolation dir "
                    f"carries the previous round's draft, so reset it every round (G17: {reset_hint})",
                    rel,
                    lineno,
                )
            )

    if opener and not delegated:
        lineno, token, literal_line = opener
        if CLEANUP_NAME not in code_text:
            findings.append(
                check.finding(
                    f"{_opener_where(lineno, token, literal_line)} opens a chat but the driver never calls "
                    f"`{CLEANUP_NAME}` — kill only the pids this run wrote ($RUN.pids), or delegate the boot to "
                    "`gui_boot.sh`, which does (G16: per-pid cleanup)",
                    rel,
                    lineno,
                )
            )
        for lineno, line in code:
            for hit in _full_cmdline_hits(line):
                findings.append(
                    check.finding(
                        f"`{hit}` matches full command lines, so it also matches the shell running it and kills "
                        f"the cleanup mid-run (G16); use `{CLEANUP_NAME}` (per-pid) instead",
                        rel,
                        lineno,
                    )
                )

    return findings


def _opener_where(lineno: int, token: str, literal_line: int | None) -> str:
    """Where the chat is opened, for a finding message."""
    if literal_line is None:
        return f"`{token}` at line {lineno}"
    return f"`{token}` (line {literal_line}) run by the executor on line {lineno}"


def _file_opener(code: list[tuple[int, str]]) -> tuple[int, str, int | None] | None:
    """`(executor line, token, literal line)` when the file opens a chat, else None.

    Two passes, because a driver assembles the command in more than one way. The
    first is line-local (executor and literal on the same line) and is what keeps
    the message precise. The second is file-level: an executor on one code line and
    a `Pi` literal on *another*. `local cmd = "Pi"` … `pcall(vim.cmd, cmd)` and
    `vim.cmd([[Pi]])` are both ordinary Lua and both create a chat; a line-local
    matcher sees neither. Readiness polls (`exists(":Pi")`) are excluded from both
    sides, so a driver that only asks whether `:Pi` was registered never counts.
    """
    for lineno, line in code:
        token = _opens_chat(line)
        if token:
            return lineno, token, None

    executors = [(lineno, line) for lineno, line in code if EXECUTOR_RE.search(line) and not _is_readiness_poll(line)]
    if not executors:
        return None
    for lineno, _line in executors:
        for other_lineno, other in code:
            if other_lineno == lineno or _is_readiness_poll(other):
                continue
            match = PI_LITERAL_RE.search(other)
            if match:
                return lineno, match.group(0).strip("\"' "), other_lineno
    return None


def _is_comment(line: str) -> bool:
    """True for a `#` (shell) or `--` (Lua) comment line."""
    stripped = line.lstrip()
    return stripped.startswith("#") or stripped.startswith("--")


def _opens_chat(line: str) -> str | None:
    """The pi command on `line` that opens the chat, if any.

    A quoted `Pi` counts only next to an executor (`vim.cmd`, `execute(`,
    `--remote-expr`, `--remote-send`), which is what keeps a readiness poll —
    `exists(":Pi")`, or an `nvim --server … --remote-expr` that runs something
    else — out of the set. `focus_chat_prompt`/`startinsert` are deliberately
    not openers: they need a chat that already exists.
    """
    if EXECUTOR_RE.search(line) and not _is_readiness_poll(line):
        match = PI_LITERAL_RE.search(line)
        if match:
            return match.group(0).strip("\"' ")
    return None


def _is_readiness_poll(line: str) -> bool:
    """True for a `--remote-expr 'exists(":Pi")' style poll.

    `exists(":Pi")` asks whether the command was registered; it does not run it.
    Without this exclusion the `--remote-expr` executor plus the quoted `:Pi`
    literal read as a chat launch, which is the one false positive the issue
    names explicitly. `vim.cmd` is never a poll, so it wins.
    """
    return "exists(" in line and "vim.cmd" not in line


def _full_cmdline_hits(line: str) -> list[str]:
    """Every `pkill`/`pgrep` on `line` whose options make it match full cmdlines."""
    hits: list[str] = []
    for match in COMMAND_RE.finditer(line):
        for flag in _option_words(line, match.end()):
            if flag == LONG_FULL or SHORT_FULL_RE.match(flag):
                hits.append(f"{match.group(1)} {flag}")
    return hits


def _option_words(line: str, start: int) -> list[str]:
    """Option words after a command word, up to the first operand or shell operator.

    Options only: the pattern is one place a literal `-f` can legitimately appear
    (`pgrep -f "x -f y"`), and anything after the first non-option word cannot
    turn a process-name match into a cmdline match.
    """
    flags: list[str] = []
    pos = start
    while pos < len(line):
        while pos < len(line) and line[pos].isspace():
            pos += 1
        if pos >= len(line) or line[pos] in SEPARATORS:
            break
        end = pos
        while end < len(line) and not line[end].isspace() and line[end] not in SEPARATORS:
            end += 1
        word = line[pos:end]
        if not word.startswith("-") or word == "-":
            break
        flags.append(word)
        pos = end
    return flags
