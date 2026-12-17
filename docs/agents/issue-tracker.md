# Issue tracker: Local Markdown

## Publishing and fetching

Start at `.scratch/README.md` for the queue, pickup rules and legacy ticket mapping.
Only `.scratch/<feature-slug>/issues/` contains implementation tickets; `.scratch/archive/` is historical.
Use the shared checkout's tracker when working in another worktree, since `.scratch/` is Git-ignored.

- Create `.scratch/<feature-slug>/` as needed. Put the spec in `spec.md`.
- Write one file per ticket in `issues/<NN>-<slug>.md`, starting at `01`.
- Record triage state near the top as `Status: <label>` using `triage-labels.md`.
- Append discussion under `## Comments`.
- Fetch by path or by ticket number within the feature.

## Wayfinding

- Use `.scratch/<effort>/map.md` with Notes, Decisions so far, and Fog sections.
- Write each question in `issues/<NN>-<slug>.md`, starting at `01`.
  Set `Type:` to research, prototype, grilling, or task.
- Wayfinding uses its own `Status:` values: open, claimed, resolved.
- List dependencies near the top as `Blocked by: NN, NN`.
  All listed tickets must be resolved before work starts.
- Pick the lowest-numbered open, unblocked ticket. Save `Status: claimed` before starting.
- Append the answer under `## Answer`, set `Status: resolved`, and add a summary
  and link under `## Decisions so far` in the map.
