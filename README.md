# Light

A minimal, always-on personal agent runtime built in **Zig**, **Lua 5.5**, **SQLite**, and **Svelte 5**, designed around **Gemini 4**.

Light compiles into a single self-contained native binary (Lua 5.5.1 and SQLite 3.54.1 with FTS5 are vendored directly in `build.zig`). Idle agents use zero RAM and zero threads, while active agents can inspect and evolve their own behavior safely inside a sandboxed 4-file Lua harness.

---

## Architecture

Most personal agent setups run into the same three traps:

1. **Heavy runtime overhead.** Giving every agent its own long-lived container or Node/Python process burns gigabytes of RAM just to sit idle waiting for a message or a morning cron job.
2. **Hardcoded harnesses that fight the model.** Frameworks bake opinions about compaction, memory structure, tool routing, and multi-agent delegation deep into the runtime. When you want an agent to work differently (or adapt itself over time), you end up fighting the framework.
3. **Unsafe self-modification.** On the other hand, if you just let an agent edit its own source code directly, one bad edit bricks the runtime or exposes your API keys and credentials.

Light separates these concerns into **three concentric rings**, guided by a simple rule: *only put something in Ring 0 if Ring 1 literally cannot do it safely.*

### Ring 0: Immutable Zig Kernel
Ring 0 is the small, compiled Zig binary that the agent can never edit. It owns everything that has to stay rock-solid no matter what the agent does: SQLite WAL persistence, FTS5 indexing, the streaming Gemini Interactions client, crash recovery, content-addressed blob storage, durable scheduling, the HTTP/SSE server, and (next on the roadmap) the encrypted secret vault and policy gate.

Because idle agents are just rows in SQLite, they use **0 bytes of RAM and 0 threads** until an event wakes them. When a turn runs, Ring 0 allocates scratch memory from a per-turn arena, boots a fresh Lua VM in ~100 microseconds, and tears both down the moment the turn ends.

### Ring 1: Self-Modifiable Lua 5.5 Harness
Everything that shapes how an agent thinks, remembers, and acts lives in **4 versioned text files** per agent:

* `system.md` for persona and instructions
* `context.lua` to decide what goes into the prompt (windowing, compaction summaries, model and thinking level)
* `tools.lua` to declare and implement custom tools using Ring 0's `host.*` primitives
* `hooks.lua` for lifecycle callbacks (`before_turn`, `after_turn`), like rolling conversation compaction

Instead of Ring 0 hardcoding compaction, branching, or custom workflows, they emerge in Ring 1 as tiny, readable Lua scripts that either you or the agent can evolve live.

To keep self-modification from ever bricking an agent, every Lua call runs in a strict sandbox (1,000,000 instruction limit, 16 MB heap cap, text-only `load()`, and no `os`/`io`/`package`/`debug`). Edits made through `harness_patch` are dry-run validated in a throwaway VM before saving, any runtime crash automatically rolls back to the Last-Known-Good (LKG) version, core tools like `send_message` and `harness_rollback` cannot be shadowed, and `/safemode` bypasses Ring 1 completely.

### Ring 2: On-Demand Compute *(Planned)*
Agents start with zero compute. When an agent genuinely needs a shell, Python, Docker, or a real browser, Ring 0 will provision an isolated VM/container (or connect to a `light node` on your own machine) on demand rather than keeping heavyweight compute running 24/7.

### One Agent Primitive
In Ring 0, there is no separate subsystem for "main assistant", "teammate", and "background subagent". Every agent runs the exact same loop and SQLite event log with its own isolated harness and private workspace (plus a `shared/` folder for collaboration). The only distinction is visibility: `peer` agents show up in the `/` sidebar for direct chat, while `worker` agents run quietly in the background and can be inspected in `/inspect`.

For deeper technical notes (prompt caching layout, blind secret injection design, and scaling plans), see [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md). For the visual design system, see [docs/DESIGN.md](docs/DESIGN.md).

---

## Quick Start

### Prerequisites

* **Zig** `0.17.1`
* **Node.js** + **pnpm** (to build the Svelte frontend)
* A **Gemini API key** (`GEMINI_API_KEY`)

### 1. Build the Web Frontend

```bash
cd web
pnpm install
pnpm build
cd ..
```

### 2. Run the Server

```bash
export GEMINI_API_KEY="your-api-key"
zig build serve
```

Open **http://127.0.0.1:8080** for the chat app and **http://127.0.0.1:8080/inspect** for the X-Ray console.

### Frontend Hot-Reload (Development)

Run the Zig backend in one terminal (`zig build serve`) and Vite in another:

```bash
cd web && pnpm dev
```

Vite serves on **http://localhost:5173** and proxies `/api` requests to `http://127.0.0.1:8080`.

### Terminal REPL

```bash
export GEMINI_API_KEY="your-api-key"
zig build run
```

Supports `/safemode`, `/rollback`, and `exit`.

### Run Tests

```bash
zig build test
```

---

## Roadmap

* **Done:** Zig kernel, vendored Lua 5.5 + SQLite FTS5, streaming Gemini 4 client, per-agent self-modifiable harnesses, reference-first multimodal blob store, multi-agent `peer`/`worker` orchestration, durable cron/interval scheduler, and `/` + `/inspect` Svelte 5 UI.
* **Next:** Encrypted Ring 0 Vault (`Argon2id` + `XChaCha20-Poly1305`), Two-Layer Policy Gate (hard deterministic rules + `gemini-decision-1`), domain-pinned blind secret injection, and Tier 1 Approval / Blind Form-Fill cards.
* **Later:** Ring 2 on-demand compute (`host.compute.*`), additional Tier 2 chat cards (Draft, Form), and mid-turn stop/steering controls.
