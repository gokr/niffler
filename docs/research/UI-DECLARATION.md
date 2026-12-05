# Declared UI surfaces — a proposal

> Status: **proposal, not implemented.** The precondition work (`/plugins`,
> `/skills`, `/doctor` declarations removed; the builtin-ownership rule pinned
> in niffler-tui's `tui/builtin_owner_test.go`) is done. §§1–4 exist to state
> the problem this solves; §5 is the actual proposal; §6 is what would have to
> be true before it ships.

## 1. The problem, stated exactly

Niffler already has the mechanism people expect when they ask "can't plugins
declare their UI?" — [WIRE.md §"Slash commands"](../WIRE.md) lets a component
publish `{name, description, tool, params}`, core merges the table, and every
client renders it. That is why a plugin's commands appear in `niffler-tui`
with no client code: the `synthetic` plugin registers `/synthetic`,
`/synthetic-models` and `/synthetic-search` from its own source, and the TUI
knows nothing about synthetic.

What the mechanism cannot express is **interaction**. Its whole invocation
contract is:

> parse the command line against `params` (positional values in order;
> `name=value` named; bool flags bare), then issue a regular
> `svc.<component>.call` to `tool` with the resulting arguments object

That is a command line and a result, rendered as text. It has no vocabulary for
"show a selectable list", "open a form", "ask before running", or "render
these rows as a table" — so a command that needs any of those cannot be
declared, and the client has to host it as a hardcoded built-in.

`/plugin` is the worked example. Browsing installed packages, per-package
update/remove rows, and a browsable catalog with a confirm step cannot be
written as `{name, tool, params}` — so it lives in `niffler-tui` as a builtin
with a hand-written handler, calls the same five tools, and has to be
maintained there.

## 2. Why this is not merely cosmetic

A builtin is the one surface that **outlives the thing it talks to**. Its
handler is compiled into the client binary, so:

- if the component is removed, the command stays and calls a tool that is gone;
- if the component's result shape changes, the client's rendering does not
  know, and shows a stale table where the data used to be;
- if the harness root is stripped down (`--minimal`), the builtin is still
  listed while its target is not registered.

The declarative surface has none of these failure modes, by construction: it
is republished from the component on every `reg.publish`, so it comes and goes
with it. That asymmetry — declared surfaces are safe to be wrong, builtins are
not — is the argument for pushing as much as possible into declarations.

## 3. The rule we now hold, and why it is deliberately narrow

Pinned in `niffler-tui`: `tui/builtin_owner_test.go`,
`TestBuiltinsOnlyNameShippedComponents`.

> A builtin may bind to a tool of a component Niffler **ships**
> (`manifest.yaml`), or to `core` (the harness root, which has no manifest
> entry and is present by definition), or name **no tool at all** (a pure UI
> command). It may not bind to an external plugin's tool.

The rule is written as a *licence to name a tool*, not "no plugin knowledge
anywhere", because the client legitimately knows about the base product: it is
shipped beside those components, versions in step, and `/worktree`, `/roots`,
`/plugin` and friends are the reason someone runs this client.

External plugins are different: a human installs and removes them, so their
surface must arrive and depart with them. The violation is concrete and the
test fails on it — verified by injecting a `/synthetic-probe` builtin bound to
`synthetic.synthetic_chat`, which the rule rejects.

## 4. What is *not* a violation (rejected alternatives)

- **"The client may not name any component tool at all."** Would delete
  `/plugin`, `/doctor`, `/skills` and every base-component interaction, moving
  real UI logic out of the only place that can host it, into nothing.
- **"A builtin may shadow any declaration with the same name."** Already true
  (WIRE.md: built-ins win) and not the problem — it is why `/plugins` /
  `/plugin` coexisted: only an **identical** name is shadowed, so a near-miss
  spelling reads as a separate feature. This is the trap that produced the
  duplicate surfaces §7 of the changelog records.
- **"Let the plugin ship code the client executes."** Forbidden by WIRE.md's
  own framing ("a UI renders it with its own widgets and never executes
  component-supplied code") and by the language-agnostic-core invariant in
  AGENTS.md. A plugin may be Nim, Go or TypeScript; a declaration must be pure
  data.

## 5. Proposal: `x-harness.ui` on the tool schema

One new pure-data extension, in the same place every other client-facing
capability hint already lives (`x-harness.hidden`, `.onDemand`, `.hint`,
`.effect`, `.writes`, …). It describes **how to render a call to this tool**,
never what code to run:

```json
"x-harness": {
  "ui": "table"                          // render the result as a table
}
```

```json
"x-harness": {
  "ui": "form"                           // build a form from the params
}
```

```json
"x-harness": {
  "ui": {"picker": {"tool": "plugin_installed",
                    "row":  {"title": "name", "detail": "version"},
                    "actions": [{"op": "plugin_update", "arg": "package"},
                                {"op": "plugin_remove", "arg": "package"}]}}
}
```

The three shapes cover the observed cases:

| shape | renders | covers |
|---|---|---|
| `table` | the result's declared columns as a table | `/synthetic-usage`, `/doctor`'s report, any list |
| `form` | one input per declared `param` (enum → selector, bool → toggle, `source.tool` → completion) | `/synthetic-chat`, `/skills-install` |
| `picker` | rows from a list tool, each action a call on the row | `/plugin`, `/skills` |

A `picker` is the load-bearing one: it is what makes an *interactive* plugin
surface declarable, and it stays data — a tool that returns rows, named
actions, and an argument name. The client decides the widgets.

Crucially, **a builtin stops being necessary, not the builtins themselves**:
`/plugin` would become a generic `picker` renderer driven by the plugins
component's declaration, and would then work identically for any package that
declares the same shape.

### 5.1 Where it is honoured

Only by clients that can render it. A UI that understands no `ui` hint renders
the result as text — today's behaviour — so this is additive: no component
must adopt it, and no client must implement it. `niffler-tui` is the first
candidate; the web UI could follow without a wire change.

### 5.2 Validation (core, at registration)

Following the existing rule that core validates declarations and skips bad
entries with a warning rather than failing the component:

- `ui` is a string in `{table, form}` or an object with exactly one of
  `picker`;
- a `picker.tool` must be a registered tool of the **same** component;
- every `picker.actions[].op` must name a registered tool of the same
  component, and each `arg` must be a parameter that tool declares;
- `picker.row` keys are display-only strings — never evaluated.

Anything else is rejected with a warning, so a malformed hint degrades to the
text rendering instead of breaking the command.

## 6. What must be true before this ships

1. **Two real adopters, not one.** The proposal is only worth its wire surface
   if both a base component and an external plugin use it. `/plugin` (base)
   and the `synthetic` plugin (external, in `gokr/niffler-synthetic`) are the
   natural pair; a shape that only fits one is the wrong shape.
2. **The `picker` action loop must be safe by default.** Actions that mutate
   (update, remove) cross an approval boundary. The hint cannot carry
   `approval: true` — the gate already lives on the tool (`x-harness.approval`)
   and must not be declared twice. The client must therefore treat every
   picker action as a normal tool call through the same gate, and the design
   must say so explicitly, since "a table row that uninstalls things" is
   exactly where a shortcut would be tempting.
3. **A degradation test.** A client that ignores `ui` must produce byte-
   identical output to today for the same call — the same discipline the
   `x-harness.hint` fallback uses.
4. **AGENTS.md's language-agnostic test must pass**: adding `ui` support to a
   new language's component must require zero client edits. If a plugin author
   has to touch niffler-tui to get a table, the abstraction failed.

## 7. Migration, in the order the prerequisites now allow

1. `/plugins`, `/skills`, `/doctor` declarations removed — **done**; each had
   a builtin that shadowed or replaced it, so the declarations were invisible
   dead weight.
2. Pin the builtin-ownership rule — **done**, with a mutation test.
3. `x-harness.ui` in core's validator + WIRE.md spec — not started.
4. `table` and `form` renderers in `niffler-tui`, additive and off by default.
5. Port `/plugin` to a `picker` declaration in the plugins component; when
   that works, the builtin is deleted and the client stops knowing about
   plugins at all.
6. `synthetic` declares its own surfaces; verify in a client that has no
   synthetic code, which is the acceptance test for the whole idea.
