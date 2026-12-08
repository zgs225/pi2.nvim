# Offline title-quality eval (`make title-eval`)

Samples real sessions from `~/.pi/agent/sessions`, regenerates a title for each
one **with the prompt/basis code currently in `extensions/title-core.ts`**, and
compares six metrics against the audited baseline of the old (40-character era)
implementation. Any metric that gets worse fails the run.

This is the second of two layers (`doc/sessions.md#auto-session-titles`):
`make test-ts` proves the pure functions behave, `make title-eval` proves the
*prompt* still produces names at least as good as the ones the audit measured.

## Why it is not in CI

It calls a real provider account, one model request per fixture (60 by default),
so it costs money, needs credentials, and is not reproducible across days — the
model, not the code, decides part of the outcome. Same reasoning (and the same
Makefile comment style) as `e2e-bg-delivery`. The repo's CI gates stay hermetic:
`make test-ts` is the cheap half.

## Files

| file | role |
|---|---|
| `fixtures.ts` | session library → `/tmp/pi-title-eval/fixtures.jsonl` (stratified sample: several sessions per project, redacted) |
| `probe.ts` | a pi extension: reads fixtures inside `pi -p`, regenerates each title, appends `results.jsonl` |
| `report.ts` | six metrics vs the baseline, markdown table, blind-review samples, exit code |
| `run.ts` | runs the three steps in order and forwards the exit code |

Nothing here writes to the session library, and `probe.ts` never runs unless
`PI_TITLE_EVAL_FIXTURES` is set, so it is inert if someone loads it.

## Running

```bash
make title-eval                              # 60 fixtures, full gate (exit 1 on a regression)
node scripts/title_eval/run.ts --limit 6     # small run while iterating
node scripts/title_eval/run.ts --limit 6 --keep   # ...and keep results.jsonl
node scripts/title_eval/run.ts --report-only      # re-score existing results, always exit 0
```

Useful options (all passed through by `run.ts`):

| option | meaning |
|---|---|
| `--limit N\|full` | fixtures to sample (default 60; `full` = the whole audit sample) |
| `--mode first\|refine` | which prompt mode to regenerate with (default `refine`, i.e. with the assistant tail) |
| `--model provider/modelId` | title model; unset = the session's own model |
| `--samples N` | blind-review rows in the report (default 15, `0` disables) |
| `--refresh` | resample fixtures even though the cache exists |
| `--keep` | keep `results.jsonl` after a passing run |
| `--report-only` | score existing results and always exit 0 |

Environment: `PI_AGENT_DIR` (library root, default `~/.pi/agent`),
`PI_TITLE_EVAL_DIR` (artifact root, default `/tmp/pi-title-eval`),
`PI_TITLE_EVAL_MODEL`, `PI_TITLE_EVAL_TIMEOUT_MS` (per fixture, default 30000),
`PI_BIN` (default `pi`).

`--report-only` needs the results of an earlier run, so on a fresh machine run
the gate once (with `--keep`) before using it.

## Artifacts and caching

Everything lives under `PI_TITLE_EVAL_DIR` (`/tmp/pi-title-eval`): `fixtures.jsonl`,
`fixtures.meta.json`, `results.jsonl`, `run.log` (the `pi -p` stderr/stdout).

* **fixtures are reused** when the file exists — sampling reads thousands of
  session files, the prompt does not change those, and a fixture set is the
  basis for comparing two prompt versions on the *same* material. The cache is
  keyed on `--limit` / `--sessions-dir` (`fixtures.meta.json`), so a cached
  60-fixture file is resampled rather than scored as a `--limit 6` run. Pass
  `--refresh` (or delete the files) to resample for another reason; the sample is
  otherwise stable across runs, which is what makes a before/after diff
  meaningful.
* **results are regenerated every run** (`results.jsonl` is truncated first) and
  deleted after a passing run unless `--keep`. A failing run always keeps them
  for diagnosis.

## The six metrics

Baselines describe the **old** (40-character era) implementation and are
reproduced in `doc/sessions.md#auto-session-titles`; `report.ts` holds the same
constants with their provenance. They describe the **old** code, so passing
means "not worse than what we had"; the stricter targets (≤10% over-width,
≤2% language mismatch) are the ones the design set for itself.

| metric | definition | baseline |
|---|---|---|
| `ellipsisRate` | generated title ends in `…` | 0.236 |
| `overWidthRate` | `displayWidth(title) > 32` (the `title.max_width` default) | 0.379 |
| `nearDupRate` | share of sessions that share a character-bigram Dice ≥ 0.80 pair with another session of the **same project** (denominator = sessions in projects with ≥2 samples) | 0.077 |
| `languageMismatchRate` | user excerpt contains CJK while the title does not, or vice versa | 0.065 |
| `leakRate` | title contains ``` ``` ```, starts with `#`, contains `语言：` / `标题：`, or contains C0/C1 controls / `｜` | 0.0045 |
| `emptyRate` | no title (`generated` null/empty, i.e. generation failed) | 0.073 |

A metric **REGRESSES** when `current > baseline × 1.05` (a 5% relative
tolerance for sample noise) and the baseline is non-zero → exit 1.

`nearDupRate` needs **two samples from the same project** to compare, so the
sampler aims for `PER_PROJECT_TARGET = 3` sessions per covered project (fewer
projects, several sessions each) rather than one session from every directory.
If a run still ends up with no project contributing two samples, the report
prints that metric as `n/a` with an explicit warning instead of a vacuous `PASS`
— a green gate that never looked at anything is the failure mode this guards.

`--samples N` prints a table of `project | generated | existing name` from a
deterministically shuffled copy, so two reviewers see the same list for the same
run. Judging those rows is the human half of the gate (the design's "好 ≥ 70%"
rubric).

## What a run guarantees

* the session library is **only read**;
* `pi` runs with `--no-session`, so no session file is created — nothing is
  written under `~/.pi` (`--no-tools --no-mcp --no-skills --no-context-files`
  keeps the request to what the title feature actually sends);
* the probe builds its basis with the same code the product uses
  (`stripUserPreamble` → `buildBasis` → `buildPrompt` → `finalizeTitle`) and
  calls the model exactly like `extensions/title.ts` (`streamSimple` + injected
  auth, `temperature: 0`, `maxTokens: 64`, `reasoning: "off"`);
* a single fixture failure records `generated: null` + `error` and the run
  continues; a run that produced fewer rows than fixtures exits 2 (incomplete,
  not a verdict).

## Verifying the gate itself without a provider

`report.ts` is pure: point it at fabricated files.

```bash
mkdir -p /tmp/pi-title-eval-fake
# 20 fixtures + 20 results, e.g. five `null` titles, some em dash/leak/over-width
node scripts/title_eval/report.ts \
  --fixtures /tmp/pi-title-eval-fake/fixtures.jsonl \
  --results  /tmp/pi-title-eval-fake/results.jsonl
echo $?   # 1 — the fabricated regression is caught
```

`fixtures.ts` can be inspected on its own (`node scripts/title_eval/fixtures.ts
--limit 3 --out /tmp/x.jsonl`) without any provider; the output rows are
`{ id, project, userText, assistantTail, toolLines, avoidNames, existingName }`.

## Exit codes

| code | meaning |
|---|---|
| 0 | every metric within (baseline × 1.05) |
| 1 | at least one metric regressed |
| 2 | the eval could not run: no `pi` binary/model, unreadable library, no/incomplete results |
