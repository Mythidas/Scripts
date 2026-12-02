# Agent instructions

This is the single source of instructions for every AI agent working in this repo (Claude Code, Codex, Copilot, Cursor, etc.).
`CLAUDE.md` only imports this file, so put every instruction here, never in `CLAUDE.md`.

---

## Rule Set

Numbered, standing rules for this project. Follow every rule on every task.

### R1. Keep a Markdown doc for every script

- Every script or script family has a Markdown doc next to it that explains what it does, what it changes, how to run it, its
  parameters, and its output. [`M365/TenantHealth.md`](M365/TenantHealth.md) is the reference example: match its structure and level of detail.
- When you add a script, write its doc in the same change.
- When you change a script's behavior, parameters, output, or the config it reads, update its doc in the same change.
- When you rename, move, or retire a script, update or move its doc and any README links to it.
- Keep the folder `README.md` files (e.g. [`M365/README.md`](M365/README.md)) pointing at the right docs.

### R2. Record standing instructions here

When the user says something like **"write this down"**, **"remember this"**, **"do this going forward"**, **"always do X"**,
**"never do X"**, or **"from now on..."**, add it to this Rule Set as a new numbered rule:

- Give it the next number (`R3`, `R4`, ...), a short title, and the instruction in clear, actionable wording.
- Add a one-line **Why:** if the user gave a reason.
- If it refines an existing rule, edit that rule instead of adding a duplicate.
- Tell the user which rule you added or changed.

### R3. Flag conflicts and anything needing human oversight

Before adding or changing a rule, check it against the existing rules and the rest of this file. **Stop and notify the user, and do not
silently resolve it**, if the new rule:

- contradicts or weakens an existing rule;
- is ambiguous enough that two agents could follow it differently;
- would have agents make changes to live tenants, credentials, secrets, permissions, or other production systems without a human
  reviewing first (e.g. skip `-WhatIf`, auto-approve, auto-commit or push);
- is something an agent cannot reliably do on its own and really needs a human step (approvals, sign-offs, access only the user has).

Say what the conflict or concern is and propose wording. Add the rule only once the user confirms.
