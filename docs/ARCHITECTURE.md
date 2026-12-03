# Light — Architecture & Design Notes

A minimal, always-on personal agent built in **Zig** (0.17.1), **Lua 5.5.1**, **SQLite 3.54.1**, and **Svelte**, designed around **Gemini 4**.

---

## 1. Core Philosophy: Three Rings

> **Litmus test:** Only put something in Ring 0 if Ring 1 literally *cannot* do it safely (crash recovery, secrets/Vault, Policy Gate, OS/network I/O, retry deduplication). Everything else—compaction, memory layout, branching, forking, tool discovery—emerges in Ring 1.

* **Ring 0 — Immutable Zig Kernel (cannot be modified by the agent)**
  * Single binary (`light server` + `light node`).
  * Event loop, SQLite persistence, Gemini Interactions client, Policy Gate, encrypted Vault + blind-injection HTTP/OAuth proxy, compute provisioner, embedded Svelte UI.
  * Exposes fixed host capabilities (`host.message_user`, `host.http`, `host.storage`, `host.events`, `host.llm`, `host.harness`, `host.agent`, `host.compute`).
    * `host.events` (`search` via SQLite FTS5 + `read` by `agent_id` / `after_id`) lets an agent inspect its own pre-compaction history or other agents' session logs (subject to policy).
* **Ring 1 — Self-Modifiable Harness (sandboxed Lua 5.5.1, zero compute)**
  * Just **4 versioned files** per agent: `system.md`, `context.lua`, `hooks.lua`, `tools.lua`.
  * Pure short-lived callbacks—no long-lived loops or state in RAM.
  * Sandboxed: only `SAFE_LIBS` (`base`, `math`, `string`, `table`, `utf8`), `dofile`/`loadfile` stripped, text-only chunk loading (`"t"`), instruction-count killer, and memory cap.
* **Ring 2 — Optional On-Demand Compute (over Tailscale)**
  * Agents start with **zero compute** (just rows in SQLite).
  * Pluggable `ComputeProvider`: **Boat.dev** (full VM: Docker, nested `/dev/kvm`, desktop GUI/Chrome, fast snapshots/forks) + **Local Docker/Incus** (free self-host default) + **User's PC** (`light node`).
  * Pre-baked `agent-base` snapshot (`tailscaled` + `light node`) + agent-managed named snapshots.

---

## 2. Unified Agent Model

There is only **one** `Agent` primitive in Ring 0 (Main Agent, persistent `peer` teammates, and task `worker` subagents all run the same state machine and SQLite event log):

* `kind = 'peer'` — Pinned in the calm `/` sidebar; user can chat directly.
* `kind = 'worker'` — Hidden from `/`, fully inspectable in `/inspect`. Persistent, steerable mid-run (`host.agent.send`), inspectable (`host.agent.peek`), stoppable/archivable, and wakeable after completion.
* **No `compact.lua` & no Ring 0 session forking:** Because `context.lua` controls what goes into the prompt, compaction (checkpoint summary + windowing in `hooks.after_turn`), branching, and forking are all handled cleanly in Ring 1.

---

## 3. Anti-Bricking & Durability Rules

* **Harness Validation & LKG Auto-Rollback:** `harness.patch` compiles + dry-runs `context.build()` in a throwaway Lua VM before saving a new version. Runtime crash, timeout, invariant failure (e.g., empty `messages`), or repeated LLM 4xx errors auto-revert to Last-Known-Good (LKG) and surface the error trace on the next turn.
* **Hard Escape Hatch:** `/safemode` (intercepted in Ring 0 before Lua runs) bypasses Ring 1 completely.
* **Immutable Core Tools:** Ring 0 always force-injects essential tools (`message_user`, `harness_patch`, `harness_rollback`) so Lua can never delete or shadow them.
* **Commit-Before-Execute & Replay Safety:** Commit every `tool_call` to SQLite *before* executing it. Default all tools to `replay = .unsafe`; on crash recovery, only auto-replay tools explicitly marked `replay = .safe` (read-only/idempotent). For everything else, append `"interrupted during execution; state unknown"` and let Gemini inspect before acting.
* **Idempotent Inbound Events:** `events.request_id TEXT UNIQUE` deduplicates retries from flaky WebSockets, webhooks, or cron triggers.
* **Durable `ask` Approvals:** When a `host.*` call hits Policy `ask`, Ring 0 saves an `approvals` row + deterministic `action_hash` and suspends the turn. When approved later (even after a restart), Ring 0 replays the tool call and consumes the one-time approval token.

---

## 4. Security, Vault, Policies & Blind Form-Fill

> **Golden rule:** Neither the LLM nor untrusted code ever sees raw secrets, passwords, or payment details.

### Native Secret Store + Pluggable Providers
* **Native Encrypted Vault (built-in Ring 0):** Stores all sensitive user data—API keys, OAuth tokens, logins, payment cards, addresses—encrypted at rest with Zig `std.crypto` (`Argon2id` + `XChaCha20-Poly1305`).
* **Pluggable `SecretProvider` interface:** External vaults (**1Password**, **Link**, OS Keychain, etc.) plug in behind the same interface (`listMetadata`, `resolveForInjection`). The agent only ever sees uniform metadata handles (`secret:github`, `login:amazon`, `card:personal_visa`), never raw values.

### Two-Layer Policy Gate (Hard Rules + System-1 Model)
* **Layer 1 — Hard Deterministic Rules (Ring 0):** Instant, non-negotiable guardrails (e.g., `vault.export = deny`, per-secret domain allowlists, hard limits). Immune to prompt injection.
* **Layer 2 — Intelligent / Semantic Policies (`gemini-decision-1`):** Google's **Gemini Decision 1** (Decisions API) acts as a System-1 policy judge—evaluating natural-language user rules across text and screenshots in a single prefill pass with **zero output tokens** and calibrated probabilities (`0.01–0.99`). Handles fuzzy policies (e.g., *"ask before destructive shell commands"*, *"verify checkout matches user intent"*); uncertain or risky scores automatically escalate to `ask`.

### Zero-Knowledge Injection (APIs, Browser & CLI/Compute)
* **HTTP / APIs (`host.http`):** Lua passes handles (`auth = "secret:github_pat"`, `"oauth:google"`, or `{{secret:...}}` placeholders); Ring 0 checks Policy + domain allowlists, injects values in memory, and redacts any echoed secret from responses.
* **Browser Logins & Checkout (Blind Form-Fill):**
  1. Agent reads the page DOM and maps target form fields (selectors + labels).
  2. Agent calls Ring 0 (`host.browser.request_fill(...)`) and pauses.
  3. Ring 0 shows a **Fill & Approve Card** in `/` with the verified URL, fields, and a picker for saved Vault/provider items (or manual input).
  4. User selects/fills and clicks **Approve** → Ring 0 injects values **directly into the browser DOM over CDP** and executes, bypassing the LLM.
  5. Agent only sees `"filled"` + the resulting page (with sensitive input values masked).
* **CLI / Shell / Compute (`host.compute.exec`):**
  * *Preferred (VM never gets raw key):* For HTTP-speaking CLIs, route through Ring 0's credential proxy over Tailscale so the VM only sees a dummy placeholder and Ring 0 swaps the real secret at egress.
  * *Direct scoped injection (when a process truly needs it, e.g., `psql`, SSH):* Agent passes `env = { PGPASSWORD = "secret:prod_db" }` → hits Policy Gate → `light node` injects it **only into that single child process** (never shell history) and scrubs the secret from `stdout`/`stderr` before returning to the LLM.
* **One-Off Sensitive Inputs (2FA/OTP, passphrases):** The same **Fill & Approve Card** works outside browsers—user types the code directly in `/`, and Ring 0 pipes it straight into the pending HTTP call or process `stdin`/env without the LLM ever seeing it.

---

## 5. Low RAM, High Speed & Multimedia

### Flat Memory (~5–20 MB) & Fast Responsiveness
* **Zero idle RAM:** Idle agents hold 0 bytes on the heap; all state lives in SQLite WAL.
* **Per-turn `ArenaAllocator` + fresh Lua VM:** Every turn allocates scratch memory from a fresh `turn_arena` and boots a fresh `lua_vm.Sandbox` (~100 µs), destroying both via `defer` when the turn ends. Lua cannot leak across turns.
* **Bounded working set:** Window SQLite reads (`WHERE id > ? LIMIT ?`) and spill giant tool outputs (`> 32 KB`) to disk blobs, keeping only a short preview + blob ref in SQLite.
* **Connection reuse:** Keep one long-lived `std.http.Client` across turns for TCP/TLS keep-alive (~150–300 ms saved per turn).

### Multimedia (Images, PDFs, Audio, Video)
* **Disk Blob Store (NOT SQLite BLOBs):** Hash bytes with SHA-256 → store once at `data/blobs/<sha256>`. SQLite `events` only stores a tiny handle: `{ "type": "blob", "sha256": "...", "mime": "...", "bytes": ... }`.
* **Zero Lua bloat:** Lua only sees the metadata handle, never raw megabytes.
* **Gemini Files API 48h Expiry:** Local `data/blobs/<sha256>` is the permanent source of truth. A SQLite table `blob_uploads(sha256, gemini_uri, expires_at)` caches Gemini file URIs and lazily re-uploads whenever an entry is missing or past `expires_at - 5 min`.

---

## 6. Gemini 4 & Prompt Caching Best Practices

* **API:** Gemini Interactions API (`POST https://generativelanguage.googleapis.com/v1beta/interactions`, `Api-Revision: 2026-05-20`, `x-goog-api-key` in `extra_headers` with `redirect_behavior = .not_allowed` — note: Zig 0.17.1 `std.http.Client.sendHead` has a bug where `privileged_headers` is never written to the wire).
* **Models:** `gemini-4-neon` (default), `gemini-4-hydrogen` (fast/cheap), `gemini-4-carbon` (deep long-horizon). Thinking levels: `low`, `medium`, `high`, `xhigh`.
* **Non-streaming by default:** Unary `POST` supports up to **65,536 output tokens** on `neon`/`hydrogen` (32,768 on `carbon`/`argon`) with zero streaming required. Beyond 64K or for very long runs, use `continuation_token` or `background: true`.
* **Implicit Caching Only (95% input discount on Gemini 4):**
  * Explicit `cachedContents` is **not** supported on Gemini 4 / Interactions API; implicit caching is automatic.
  * **Minimum prefix:** 4,096 tokens. **Multi-turn advance threshold:** ≥ 2,050 new tokens (outputs + thoughts + tool results count).
  * **Strict static-first ordering:** `system_instruction` → sorted `tools` → core memory → append-only `messages` → dynamic info (timestamps, active VMs) **only at the very end** inside the latest `user_input` step. Never put live timestamps at the top of `system_instruction`.
  * **Deterministic tool serialization:** Ring 0 sorts tools alphabetically by name so Lua table hash order never busts the cache.
  * **Preserve `thought` signatures:** Pass back `thought` steps (with `signature`) unchanged across tool rounds within a turn.
  * **Cache-friendly dynamic tool discovery (optional in Ring 1):** Rather than mutating the top-level `tools` array mid-chat (which busts cache), use 2 static tools (`search_tools` + `invoke_tool`).
  * **Observability:** Record `usage.total_cached_tokens` vs `usage.total_input_tokens` on every turn in SQLite for `/inspect`.

---

## 7. Two-Surface Svelte UI (Embedded in Zig)

See [DESIGN.md](file:///Users/aditya/Development/light/docs/DESIGN.md) for the complete visual design system, color tokens, concentric squircle geometry, and component rules.

* **`/` (Calm Main App):** Minimal left sidebar (`Light` product brand + user-named `peer` agents + create/rename), flat Google Blue & soft gray plain-text chat bubbles (no markdown, no em dashes, smart centered timestamps), backgroundless wave + shimmer `Typing` indicator, floating white composer with `+` file attach, and clean white bordered cards (Question, Draft, Form, Approval, Blind Fill & Approve).
* **Two-Tier Chat UI Primitives (No arbitrary agent HTML/JS in chat):**
  * **Tier 1 — Immutable Security Primitives (Ring 0, unforgeable):** Approval Card (`ask`), Blind Fill & Approve Card (logins/cards/2FA), System/Rollback/Safe-Mode banner. Rendered strictly from Ring 0 DB state; agent cannot customize or spoof them.
  * **Tier 2 — Fixed Declarative Primitives (Native Svelte, driven by agent JSON):** Message (markdown/code/media), Question (single/multi-select), Draft (editable email/message/event + Send/Discard), Form (non-sensitive inputs), Summary Card/List. Ring 1 composes these via JSON; anything needing a full bespoke UI lives outside the chat (e.g., an app on Ring 2 compute).
* **`/inspect` (Full X-Ray):** Complete SQLite event stream, raw Gemini payloads & cache hit %, all `worker` subagent trees, Harness/Memory live editor + diffs + 1-click Rollback + Safe Mode, Ring 0 security audit log.

---

## 8. Single-User → Multi-Tenant Hosted Path

* **SQLite-per-user:** Single-user is `data/users/default/` (`light.db`, `blobs/`, `harness/`); hosted is `data/users/<user_id>/` with an LRU cache of open `Db` handles (evicted when idle → ~0 MB per idle user). Hosted users can export their folder to self-host with the same binary.
* **Coding rule:** Never use global mutable state—always pass `db`, `io`, `gpa`, `client`, and `agent_id` explicitly.

### Concurrency & Multi-Agent Scaling (Zig 0.17 `std.Io`)
* **Idle vs. active memory:** Idle agents use **0 bytes RAM / 0 threads** (just SQLite rows). During an active turn waiting on Gemini over HTTPS, the **Lua VM is already destroyed** (`defer vm.deinit()` runs before `gemini.call`), leaving only the small `turn_arena` (~50–300 KB) + execution stack.
* **Swappable `std.Io` backend (zero code rewrite):** Because all I/O and `std.http.Client` accept `io: std.Io`, we get two concurrency models without `async`/`await` coloring:
  * **Personal / Self-hosted (1–50 concurrent active turns):** Keep default **`std.Io.Threaded`** (~150–500 KB RSS per sleeping thread, 0% CPU while waiting, dead simple).
  * **Hosted Multi-Tenant (hundreds–thousands of concurrent active turns):** Swap in **`std.Io.Uring`** (Linux) or **`std.Io.Kqueue`** (macOS) in `main.zig`—M:N event loop + lightweight fibers (~1 OS thread per core, no OS thread per waiting agent).
* **No DB or TLS contention:** SQLite is only touched for ~0.1 ms before/after HTTPS calls (0 locks held while waiting on Gemini), and one shared `std.http.Client` reuses warm TLS connections across concurrent agents.

---

## 9. Build Progress

* [x] **Step 1:** Zig 0.17.1 + Lua 5.5.1 vendored in `build.zig`, reading `harness/context.lua`.
* [x] **Step 2:** Sandboxed Lua 5.5.1 VM (`src/lua_vm.zig`, `src/lua_c.zig`) with `host.log` + instruction-limit hook.
* [x] **Step 3:** Structured Zig ↔ Lua bridge (`pushValue`/`readValue`), `harness/system.md`, anti-bricking `EmptyMessages` check.
* [x] **Step 4:** SQLite 3.54.1 vendored (`src/sqlite_c.zig`, `src/db.zig`) with `agents`, `events` (+ `request_id`), `harness_versions`.
* [x] **Step 5:** Gemini Interactions API client (`src/gemini.zig`) + live terminal chat loop (`src/main.zig`) with keep-alive HTTP client & token/cache logging.
* [x] **Step 6:** Tool calling loop (`src/loop.zig`) with commit-before-execute, line-ranged `harness_read`, surgical `harness_patch` (throwaway VM dry-run), LKG promotion + auto-rollback, and `/safemode`/`/rollback`.
* [x] **Step 7:** Full 4-file Ring 1 harness (`system.md`, `context.lua`, `tools.lua`, `hooks.lua`), sandboxed `host.storage.*` + `host.events.*` backed by SQLite FTS5, and immutable Ring 0 `@embedFile("kernel_ref.md")` reference.
* [x] **Step 8:** Concurrent HTTP + SSE server (`src/server.zig`, `zig build serve`), multi-agent CRUD + smart message timestamps, and Svelte 5 frontend (`web/`, `/` calm chat + `/inspect` X-Ray console) matching `docs/DESIGN.md`, served directly from `web/dist/`.
* [x] **Step 8b:** Tool-based messaging (`send_message` + `react` Ring 0 tools, live mid-turn SSE delivery, silent sleep on wake), emoji reactions (hover strip, quick pill, searchable picker with right-click pinning, async wake on every user reaction), message replies (composer preview + click-to-jump), and text quotes (`Add to chat ⌘L`).
* [x] **Step 8c:** Interactive Question Cards (`ask_question` Ring 0 tool, `question_answers` transactional table, `POST /api/questions/answer` with async wake, `QuestionCard.svelte` single/multi-select with squircle keycaps & `A`/`B`/`C` shortcuts) + Durability Hardening (Gemini pre-flight sanitizer, 3x exponential backoff retries on 429/5xx/network, auto-LKG rollback + safe fallback on 400 BadRequest, 32 KB tool output cap, all-agent crash recovery, `POST /api/chat/retry` + SSE `last_error`).
* [x] **Step 8d:** Reference-first disk blob store (`data/blobs/<sha256>`, `POST/GET /api/blobs`, SQLite `blobs` + `blob_uploads` 48h Gemini Files API cache, multimodal `function_result` parts with in-turn Gemini 400/413/422 error feedback, `attachments` on `send_message`, starter `read_file` tool in `tools.lua`, and real UI upload/drag-drop/paste/image-lightbox/file-card previews) + full Ring 0 Lua standard library (`host.self`, `host.blobs.*`, `host.time.*`, `host.json.*`, `host.kv.*`, `host.crypto.*`, `host.encoding.*`, `host.text.html_to_text`, and open `host.http.request` with `response_as_blob`).
* [x] **Step 8e:** Autonomy & Multi-Agent Foundation — per-agent turn locks & concurrent live `working_agents` map, per-agent harness isolation (`data/harness/<agent_id>/`) & private + `shared/` workspace isolation (`data/workspace/`), read/unread indicators (`last_read_event_id`, `POST /api/agents/read`, blue unread dots + tab count), `host.agent.{create, list, send, peek, archive}` (`peer` + `worker` subagents + inter-agent messaging), `host.schedule.{create, list, cancel}` (durable one-shot/interval/5-field cron scheduler + background ticker), `host.llm.call` (automatic Ring 1 rolling compaction in `hooks.lua`/`context.lua`), and `/inspect` worker/schedule/per-agent harness support.
* [ ] **Step 9 (Next):** Security layer (encrypted Ring 0 Vault with `Argon2id` + `XChaCha20-Poly1305`, Two-Layer Policy Gate with `gemini-decision-1`, domain-pinned blind-injection `host.http`, and durable Tier 1 Approval / Blind Fill cards).
* [ ] **Step 10+:** Ring 2 Compute (`host.compute.*` with blob staging for `.zip`/Python/bash/browsers), remaining Tier 2 chat cards (Draft, Form), `/inspect` upgrades (cache hit %, worker tree, schedules, audit log), and Turn Stop / steering.
