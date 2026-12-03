# Light: Design System & UI Guidelines

This document is the canonical visual and interaction specification for **Light** (`/` calm chat app and `/inspect` X-Ray console).

---

## 1. Core Principles

* **Calm, human, and flat:** No noisy chrome, no decorative shadows on message bubbles, no marketing fluff, and no internal labels ("Tier 1", "Tier 2") exposed to users.
* **Plain human-like text in `/`:** Chat bubbles contain concise, plain text only (preserving line breaks). No markdown formatting, no code blocks, no bullet formatting, and **never any em dashes** (in UI copy or agent replies).
* **Product vs. Agent naming:** **Light** is the product name (shown quietly at the top of the left sidebar). Users name their own agents (e.g., Nova, Atlas, Milo), create new ones, and rename them anytime.
* **Two clear surfaces:**
  * **`/`**: Calm messaging app with a minimal left agent sidebar, centered conversation stream, interactive cards, and a floating bottom composer.
  * **`/inspect`**: Surgical developer console sharing the same palette and fonts (SQLite event log, live 4-file harness editor, sandbox-validated Save, 1-click LKG Rollback, Safe Mode toggle).
* **Instant native interactions:** **No transitions on hover or selection states.** Hover and selection feedback must be immediate (0 ms), like native macOS/iOS controls. Only deliberate status animations (the wave dots and `Typing` shimmer) animate, and both respect `prefers-reduced-motion: reduce`.

---

## 2. Color Tokens (Auto Light & Dark via `color-scheme: light dark`)

Declare `<meta name="color-scheme" content="light dark">` in `<head>` and `color-scheme: light dark;` on `:root` (using CSS `light-dark()` with `@media (prefers-color-scheme: dark)` fallback).

| Token | Light Mode | Dark Mode | Usage |
| :--- | :--- | :--- | :--- |
| `--bg-canvas` | `#FFFFFF` | `#121214` | Main chat canvas (neutral dark gray) |
| `--bg-left-sidebar` | `#F6F7F9` | `#0B0B0D` | Left agent sidebar (slightly darker than main canvas in both modes) |
| `--bg-left-hover` / `--bg-left-selected` | `rgba(15,23,42,0.06)` / `0.085` | `rgba(255,255,255,0.075)` / `0.11` | Hover and selected row fills inside the left sidebar |
| `--bg-sidebar` | `#FFFFFF` | `#121214` | Right side panel (matches main canvas, separated by whisper hairline) |
| `--bg-surface` | `#FFFFFF` | `#1A1A1D` | Non-message cards, composer shell, inspect panels |
| `--bg-surface-muted` | `#F0F2F5` | `#262629` | Agent message bubbles (lighter gray), hover rows, keycap boxes, secondary buttons |
| `--bg-code` | `#F7F8FA` | `#1E1E21` | Code/editor surface in `/inspect` |
| `--bg-glass` | `rgba(255, 255, 255, 0.88)` | `rgba(18, 18, 20, 0.86)` | Frosted sticky header (`backdrop-filter: blur(14px)`) |
| `--text-primary` | `#141923` | `#ECECEF` | Primary text, card headings, Approval title |
| `--text-secondary` | `#526072` | `#A1A1AA` | Subtitles, nav items, secondary button text |
| `--text-muted` | `#7B8898` | `#787882` | Centered timestamps, placeholders, lock icon, `Typing` base |
| `--border` | `rgba(15, 23, 42, 0.055)` | `rgba(255, 255, 255, 0.07)` | Whisper hairlines (sidebar divider, floating pill, `+` attach button) |
| `--border-strong` | `rgba(15, 23, 42, 0.09)` | `rgba(255, 255, 255, 0.085)` | Subtle border on cards and floating composer |
| `--border-hover` | `rgba(15, 23, 42, 0.15)` | `rgba(255, 255, 255, 0.14)` | Subtle composer border tint on hover/focus |
| `--accent` | **`#1A73E8`** | **`#8AB4F8`** | Google Blue primary accent, wave dots, active text/links |
| `--accent-soft` | `rgba(26, 115, 232, 0.11)` | `rgba(138, 180, 248, 0.15)` | Selected sidebar agent row, `/inspect` active tabs |
| `--user-bg` | **`#1A73E8`** | **`#1A73E8`** | User message bubbles, primary buttons, selected `A`/`B`/`C`/`D` keycaps |
| `--user-text` | `#FFFFFF` | `#FFFFFF` | Text on Google Blue surfaces |
| `--card-shadow` | `0 1px 4px rgba(15,23,42,0.03), 0 1px 1px rgba(15,23,42,0.02)` | `0 1px 6px rgba(0,0,0,0.22)` | Whisper-subtle elevation on cards & composer only (never bubbles) |
| `--ok` / `--err` | `#1E8E3E` / `#D93025` | `#81C995` / `#F28B82` | Save/validation & error states in `/inspect` |

---

## 3. Typography (0 ms Native System Fonts)

* **UI & Chat (`--font-sans`):** `-apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", system-ui, sans-serif`
* **Inspect / Code (`--font-mono`):** `"SF Mono", ui-monospace, Menlo, Consolas, monospace` (never used in `/` chat cards or shortcut letters)
* **Type Scale:**
  * Card headings: `15px`, semibold (`600`), primary text color
  * Active agent header: `15.5px`, semibold (`600`)
  * Chat messages & composer input: `14.5px`, regular (`400`), `1.5` line-height
  * Card options & Approval body: `14px`, regular (`400`)
  * Shortcut letters (`A`, `B`, `C`, `D`): `12px`, semibold (`600`), system sans
  * Buttons (`Done`, `Approve`, `Deny`): `13px`
  * Centered timestamps: `11.5px`, regular (`400`), muted color

---

## 4. Geometry: Concentric Corner Radii & Squircles

Every nested rounded surface follows **Apple's Concentric Corner Radius Rule**:

$$R_{\text{outer}} = R_{\text{inner}} + \text{gap}$$

| Element | Standard Fallback (`border-radius`) | Progressive Squircle (`@supports (corner-shape: squircle)`) | Notes |
| :--- | :--- | :--- | :--- |
| Keycap badge (`A`, `B`, `C`, `D`, `24×24px`) | `7px` + `clip-path: path("M 12 0 C 21 0 24 3 24 12 C 24 21 21 24 12 24 C 3 24 0 21 0 12 C 0 3 3 0 12 0 Z")` | `clip-path: none; corner-shape: squircle; border-radius: 50%;` (`12px` effective) | Crisp iOS squircle in every browser |
| Option hover row (`padding: 6px 8px`) | `13px` (`7 + 6`) | `corner-shape: squircle; border-radius: 18px;` (`12 + 6`) | Instant gray hover strictly inside card margin |
| White non-message card (`padding: 16px 10px`) | `23px` (`13 + 10`) | `corner-shape: squircle; border-radius: 28px;` (`18 + 10`) | `16px` top/bottom, `10px + 8px = 18px` optical left/right text rail |
| Composer shell (`padding: 6px`) | `22px` (`16 + 6`) | `22px` (`16 + 6`) | Circular `32×32px` buttons (`16px` radius) on both left and right |
| Message bubbles | `20px` | `20px` | Flat, borderless, compact `8px 16px` padding |
| Action buttons (`Approve`, `Deny`, `Done`, `+ New`) | `9999px` (full pill) | `9999px` (full pill) | Clean uniform pill geometry |

**Vertical alignment rule inside cards:** Every card uses `padding: 16px 10px`, and both headings/body blocks (`px: 8px`) and option rows (`padding: 6px 8px`) share the exact same `18px` left and right vertical rail.

---

## 5. Component Specifications (`/`)

### Sidebar, Floating Agent Pill & Animated Avatars
* **Headless UI layer (`bits-ui`):** All menus, right-click context menus (with nested `Move to` submenus), dialogs, and tooltips use `bits-ui` (native Svelte 5 runes & snippets, WAI-ARIA, keyboard navigation, focus trapping, and collision-aware Floating UI positioning), styled cleanly with Light's concentric squircle tokens.
* **Left sidebar (always visible; drag-resizable `210px` to `420px`, snaps into a `72px` icon-only rail when dragged narrower than `150px` or on double-clicking the divider; darker tint `--bg-left-sidebar`):**
  * **No `"Light"` heading and no toggle-hide button:** Top bar sits on the exact `y = 12px` to `50px` (`38px`) horizontal ruler line with circular `38×38px` Search and `+` (`DropdownMenu` -> `Dialog` for New agent / New section) buttons.
  * **Headless Command Menu (`Cmd+K` / Search button):** Searches agents (instant 0 ms), conversations (FTS5 prefix search across all agents, `2+` chars, `220ms` debounce + `AbortController` + per-open cache), workspace files, and quick actions (harness files stay in `/inspect` only). Selecting a conversation hit opens that agent centered on the matched message (`around_id`), briefly highlights the bubble, and smoothly paginates older (`before_id`) or newer (`after_id`) messages as you scroll in either direction.
  * **Minimized `72px` icon rail:** Shows centered animated agent avatars separated by subtle section dividers with `bits-ui` tooltips on hover, a compact Inspect icon at the bottom, and full drag-and-drop + right-click context menu support.
  * **Pinned agents grid:** Multiple pinned agents appear at the top as centered squircle tiles (`44px` matte 3D avatar + name underneath), reorderable via drag-and-drop or pinned/unpinned by dragging in/out or via right-click context menu.
  * **Grouped sections + `Unassigned`:** Custom sections (`13.5px` headers with hover-only right chevron) collapse/expand smoothly (`grid-template-rows: 0fr/1fr`, persisted), drag cleanly to reorder groups, and open a right-click `ContextMenu` to **Rename** (zero layout shift inline edit) or **Delete section**. Agent rows are 2-line (`34px` matte 3D avatar, agent name, single-line last-message preview, tiny blue dot when working; no ellipsis `···` buttons).
  * **Bottom utility bar:** Quiet `Inspect` link only (Safe Mode lives in `/inspect` and `Cmd+K`, and draws a `3px` amber viewport frame around `/` whenever active).
* **No full-width top header bar in `/`:** Instead, a centered **floating pill** (`38px` tall, `9999px` radius, `--bg-surface`, whisper `--border`, `--card-shadow`, `180ms ease` hover to `--bg-surface-muted`) floats over a gentle top canvas fade (`linear-gradient(to bottom, var(--bg-canvas) 48%, transparent)`) on the exact `y = 12px` to `50px` ruler line matching single-line message bubbles (`38px`) and the sidebar circular buttons (`38px`).
  * Shows the agent's animated avatar (`24px`) + name.
  * Clicking the pill smoothly slides open the **right side panel** (collapsible & drag-resizable `260px` to `440px`, default `312px`, `220ms cubic-bezier(0.22, 1, 0.36, 1)` slide, matching canvas background) with a `38×38px` close button aligned to the top ruler, a `72px` hero avatar, direct caret-on-click inline name editing (`field-sizing: content`), and a concentric avatar picker card (`Shapes` + 10 matte 3D color swatches, `Upload` custom square-cropped image, and `Reset`).
* **Soft Matte 3D avatars (Light's signature style):** Sculptural 3D silhouettes rendered in pure SVG with broad velvety top-left diffuse shading, gentle lower ambient bounce, a whisper-soft rim bevel (no harsh plastic specular streaks), and expressive round eyes with gentle catchlights. 8 organic silhouettes (Lantern, Orb, Dewdrop, Pebble, Cloud, Bloom, Wisp, Crystal) x 10 palettes = 80 combinations. Idle spirits gently breathe, blink on staggered timers, and glance softly; active/working spirits float, tilt, brighten gently, and look around (all respecting `prefers-reduced-motion: reduce`). Custom uploaded images render inside a matching squircle frame.

### Message Bubbles
* **User (right-aligned):** Flat Google Blue (`#1A73E8`), white text, max-width `76%`, `8px 16px` padding, `20px` radius, no border, no shadow.
* **Agent (left-aligned):** Flat soft gray (`#F0F2F5` / `#262629`), primary text, max-width `76%`, `8px 16px` padding, `20px` radius, no border, no shadow. Plain text only (`white-space: pre-wrap`).

### Centered Smart Timestamps
* Never shown on every message. Displayed centered in normal (`400`) muted `11.5px` text **only** when:
  1. It is the first message in the conversation, or
  2. At least **15 minutes** (or a calendar day boundary) elapsed since the previous message.
* Formatted via native `Intl.DateTimeFormat`: `Today 2:10 AM`, `Yesterday 4:12 PM`, `Tue 9:30 AM` (within 7 days), or `Nov 24, 3:15 PM` (older). Individual bubbles expose their exact timestamp on hover via `title`.

### Non-Message Cards (Question, Approval, Draft, Form)
* All non-message cards use a **white background** (`--bg-surface`), subtle neutral border (`--border-strong`), whisper shadow (`--card-shadow`), `max-width: 480px`, and bold `15px` title.
* **Question Card (Single-Select & Multi-Select):**
  * Full-width stacked options with `A`, `B`, `C`, ... squircle keycaps (`24×24px`) in system sans (no monospace, no trailing circle or checkmarks).
  * Each option uses **one uniform font weight (`400`) and color** (never split into bold label + lighter description inside an option).
  * Default row is transparent with a soft gray squircle keycap; instant soft gray row on hover (0 ms, no transition); **when selected, only the squircle keycap turns solid Google Blue with a white letter** (do not paint the full row blue).
  * Last lettered option (e.g., `D`) is an inline `"Something else..."` text input inside the same list (not a separate bar below).
  * Keyboard shortcuts `A`, `B`, `C`, `D` work directly when not typing in an input.
  * **Single-select:** No `Done` button and no `"Selected: ..."` status line (clicking an option or pressing Enter in `Something else...` submits immediately).
  * **Multi-select:** Shows `"Select all that apply"` muted subtitle and a right-aligned Google Blue `Done` pill button on the next row.
* **Approval Card (and future Blind Fill & Approve Card):**
  * Same clean white card styling, subtle neutral border, and dark bold title (`Approval required`) as Question cards (no yellow/amber background or border).
  * Subtle muted lock icon positioned on the **top-right** of the header row.
  * Plain-language explanation + Google Blue `Approve` pill and soft gray `Deny` pill.

### Typing Indicator
* **No background bubble:** Positioned cleanly left-aligned with generous space above (`16px`) and tight space below right above the composer (`4px` to `6px`).
* Three small `6px` Google Blue dots in a smooth vertical wave (`-3.5px` lift, `1.25s` staggered) + capitalized `Typing` text (`13px`, medium) with a left-to-right shimmer sweep (`1.8s` linear infinite).

### Floating Bottom Composer
* **No top divider line:** Floats over a gentle bottom canvas fade (`linear-gradient(to top, var(--bg-canvas) 68%, transparent)`).
* Compact white pill-concentric shell (`22px` radius, `6px` padding, subtle border, whisper shadow).
* **Left:** Circular `32×32px` `+` attach button with soft gray background and whisper `var(--border)` outline (shows removable file chips above the input when files are attached).
* **Center:** Auto-growing textarea (`field-sizing: content`, `1.4lh` to `6lh`), IME-safe Enter to send (`isComposing || keyCode === 229`), Shift+Enter for newline.
* **Right:** Circular `32×32px` Google Blue `↑` send button.
