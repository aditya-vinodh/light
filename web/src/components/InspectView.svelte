<script>
  import { untrack } from 'svelte';
  import EventsTab from './inspect/EventsTab.svelte';
  import HarnessTab from './inspect/HarnessTab.svelte';
  import MemoryTab from './inspect/MemoryTab.svelte';
  import KvTab from './inspect/KvTab.svelte';
  import SchedulesTab from './inspect/SchedulesTab.svelte';
  import BlobsTab from './inspect/BlobsTab.svelte';
  import {
    fetchInspectAgents,
    formatCompactNumber,
    formatDurationMs,
  } from '../lib/api.js';

  let {
    agents = [],
    initialAgentId = 'main',
    workingAgents = {},
    safeMode = false,
    sseConnected = false,
    stateVersion = 0,
    onToggleSafeMode,
    onBackToChat,
  } = $props();

  const TABS = [
    { id: 'events', label: 'Events', agentOnly: false },
    { id: 'harness', label: 'Harness', agentOnly: true },
    { id: 'memory', label: 'Memory', agentOnly: true },
    { id: 'kv', label: 'KV', agentOnly: true },
    { id: 'schedules', label: 'Schedules', agentOnly: false },
    { id: 'blobs', label: 'Blobs', agentOnly: false },
  ];

  function readInitialParams() {
    const params = new URLSearchParams(window.location.search);
    const urlAgent = params.get('agent');
    const urlTab = params.get('tab');
    const validTab = TABS.some((t) => t.id === urlTab) ? urlTab : 'events';
    return {
      agent: urlAgent || null,
      tab: validTab,
    };
  }

  const init = readInitialParams();
  const startAgent = untrack(() => initialAgentId || 'main');

  let selectedAgentId = $state(init.agent || startAgent);
  let lastSingleAgentId = $state(
    init.agent && init.agent !== '*' ? init.agent : startAgent,
  );
  let activeTab = $state(init.tab);
  let railOpen = $state(true);
  let showArchived = $state(false);

  let allAgents = $state([]);
  let schedules = $state([]);
  let serverWorking = $state({});
  let stats = $state({
    total_events: 0,
    turn_count: 0,
    total_input_tokens: 0,
    total_cached_tokens: 0,
    total_output_tokens: 0,
    avg_duration_ms: 0,
    agent_counts: [],
  });

  let inspectAgents = $derived(allAgents.length > 0 ? allAgents : agents);

  let agentNames = $derived.by(() => {
    const map = {};
    for (const a of inspectAgents) map[a.id] = a.name;
    return map;
  });

  let agentCountMap = $derived.by(() => {
    const map = {};
    for (const c of stats.agent_counts || []) {
      map[c.agent_id] = Number(c.count || 0);
    }
    return map;
  });

  let totalAllEvents = $derived(
    (stats.agent_counts || []).reduce((sum, c) => sum + Number(c.count || 0), 0),
  );

  let activeScheduleCount = $derived(schedules.filter((s) => s.enabled).length);
  let archivedCount = $derived(inspectAgents.filter((a) => a.archived).length);

  let liveWorking = $derived({ ...serverWorking, ...workingAgents });

  let selectedAgent = $derived(
    selectedAgentId === '*'
      ? null
      : inspectAgents.find((a) => a.id === selectedAgentId) || {
          id: selectedAgentId,
          name: selectedAgentId,
          kind: 'peer',
          archived: false,
        },
  );

  let effectiveSingleAgentId = $derived.by(() => {
    if (selectedAgentId !== '*') return selectedAgentId;
    if (inspectAgents.some((a) => a.id === lastSingleAgentId)) return lastSingleAgentId;
    return inspectAgents[0]?.id || 'main';
  });

  // Build hierarchical agent list: peers first, each followed by its nested workers
  let agentTree = $derived.by(() => {
    const visible = inspectAgents.filter((a) => showArchived || !a.archived);
    const byId = new Set(visible.map((a) => a.id));
    const childrenMap = new Map();
    const roots = [];

    for (const a of visible) {
      if (a.parent_id && byId.has(a.parent_id) && a.parent_id !== a.id) {
        if (!childrenMap.has(a.parent_id)) childrenMap.set(a.parent_id, []);
        childrenMap.get(a.parent_id).push(a);
      } else {
        roots.push(a);
      }
    }

    const flat = [];
    const walk = (node, depth) => {
      flat.push({ agent: node, depth });
      const kids = childrenMap.get(node.id) || [];
      for (const kid of kids) walk(kid, depth + 1);
    };
    for (const r of roots) walk(r, 0);
    return flat;
  });

  let cacheHitPct = $derived(
    stats.total_input_tokens > 0
      ? Math.round((stats.total_cached_tokens / stats.total_input_tokens) * 1000) / 10
      : null,
  );

  // Sync URL query params cleanly without pushing history entries
  $effect(() => {
    const url = new URL(window.location.href);
    url.pathname = '/inspect';
    url.searchParams.set('agent', selectedAgentId);
    url.searchParams.set('tab', activeTab);
    window.history.replaceState({}, '', url.pathname + url.search);
  });

  // Update browser tab title
  $effect(() => {
    const scopeLabel = selectedAgentId === '*' ? 'All' : (selectedAgent?.name || selectedAgentId);
    document.title = `Inspect · ${scopeLabel} | Light`;
  });

  let metaSeq = 0;
  async function loadMeta() {
    const seq = ++metaSeq;
    try {
      const data = await fetchInspectAgents(selectedAgentId);
      if (seq !== metaSeq) return;
      allAgents = data.agents || [];
      schedules = data.schedules || [];
      if (data.stats) stats = data.stats;
      const wm = {};
      for (const item of data.working_agents || []) {
        if (item?.agent_id) wm[item.agent_id] = item.phase || 'working';
      }
      serverWorking = wm;
    } catch {
      // ignore transient errors
    }
  }

  $effect(() => {
    void selectedAgentId;
    void stateVersion;
    loadMeta();
  });

  function pickAgent(id) {
    selectedAgentId = id;
    if (id !== '*') {
      lastSingleAgentId = id;
    } else if (TABS.find((t) => t.id === activeTab)?.agentOnly) {
      activeTab = 'events';
    }
  }

  function pickTab(tabId) {
    const spec = TABS.find((t) => t.id === tabId);
    if (!spec) return;
    if (spec.agentOnly && selectedAgentId === '*') {
      selectedAgentId = effectiveSingleAgentId;
    }
    activeTab = tabId;
  }

  function handleGlobalKeydown(e) {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    const tag = e.target?.tagName?.toLowerCase();
    if (tag === 'input' || tag === 'textarea' || e.target?.isContentEditable) return;
    const idx = Number(e.key) - 1;
    if (idx >= 0 && idx < TABS.length) {
      e.preventDefault();
      pickTab(TABS[idx].id);
    }
  }
</script>

<svelte:window onkeydown={handleGlobalKeydown} />

<div class="inspect-workbench">
  <!-- 36px Top Utility Bar -->
  <header class="wb-header">
    <div class="wb-head-left">
      <button type="button" class="dbg-btn" onclick={onBackToChat}>
        &larr; Chat
      </button>
      <button
        type="button"
        class="dbg-btn icon-only"
        aria-label={railOpen ? 'Collapse agent sidebar' : 'Expand agent sidebar'}
        aria-pressed={railOpen}
        onclick={() => (railOpen = !railOpen)}
        title="Toggle sidebar"
      >
        <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true">
          <rect x="3" y="4" width="18" height="16" rx="2" />
          <path d="M9 4v16" />
        </svg>
      </button>

      <h1 class="wb-title mono">
        {#if selectedAgentId === '*'}
          All Agents
        {:else}
          {selectedAgent?.name || selectedAgentId}
          <span class="wb-badge">{selectedAgent?.kind || 'peer'}</span>
          {#if selectedAgent?.archived}
            <span class="wb-badge dim">archived</span>
          {/if}
          {#if liveWorking[selectedAgentId]}
            <span class="wb-badge live">{liveWorking[selectedAgentId]}</span>
          {/if}
        {/if}
      </h1>
    </div>

    <div class="wb-head-right mono">
      <div class="wb-metrics" aria-label="Telemetry summary">
        <span class="wb-metric">
          <strong>{formatCompactNumber(stats.total_events)}</strong> events
        </span>
        {#if stats.turn_count > 0}
          <span class="wb-sep" aria-hidden="true">|</span>
          <span class="wb-metric">
            <strong>{stats.turn_count}</strong> turns
          </span>
          {#if cacheHitPct !== null}
            <span class="wb-sep" aria-hidden="true">|</span>
            <span
              class="wb-metric"
              title={`Cached ${formatCompactNumber(stats.total_cached_tokens)} / ${formatCompactNumber(stats.total_input_tokens)} input tokens (${formatCompactNumber(stats.total_output_tokens)} out)`}
            >
              cache <strong>{cacheHitPct}%</strong>
            </span>
          {/if}
          <span class="wb-sep" aria-hidden="true">|</span>
          <span class="wb-metric">
            avg <strong>{formatDurationMs(stats.avg_duration_ms)}</strong>
          </span>
        {/if}
      </div>

      <span class="wb-sse" class:ok={sseConnected}>
        <span class="sse-dot" aria-hidden="true"></span>
        {sseConnected ? 'SSE' : 'Offline'}
      </span>

      <button
        type="button"
        class="dbg-btn"
        class:safe-on={safeMode}
        aria-pressed={safeMode}
        onclick={() => onToggleSafeMode(!safeMode)}
      >
        Safe: {safeMode ? 'ON' : 'OFF'}
      </button>
    </div>
  </header>

  <div class="wb-body">
    <!-- Compact Left Scope Rail -->
    {#if railOpen}
      <aside class="wb-rail">
        <nav class="wb-nav" aria-label="Inspect scope">
          <div class="rail-section-label mono">Global</div>
          <button
            type="button"
            class="rail-row mono"
            class:selected={selectedAgentId === '*' && activeTab === 'events'}
            onclick={() => {
              selectedAgentId = '*';
              activeTab = 'events';
            }}
          >
            <span class="rail-name">All Events</span>
            <span class="rail-cnt">{formatCompactNumber(totalAllEvents)}</span>
          </button>
          <button
            type="button"
            class="rail-row mono"
            class:selected={activeTab === 'schedules' && selectedAgentId === '*'}
            onclick={() => {
              selectedAgentId = '*';
              activeTab = 'schedules';
            }}
          >
            <span class="rail-name">All Schedules</span>
            <span class="rail-cnt">{activeScheduleCount}</span>
          </button>
          <button
            type="button"
            class="rail-row mono"
            class:selected={activeTab === 'blobs'}
            onclick={() => (activeTab = 'blobs')}
          >
            <span class="rail-name">Blob Store</span>
          </button>

          <div class="rail-section-label mono">
            <span>Agents ({agentTree.length})</span>
          </div>

          <div class="rail-agent-list">
            {#each agentTree as item (item.agent.id)}
              {@const a = item.agent}
              {@const phase = liveWorking[a.id]}
              {@const cnt = agentCountMap[a.id] || 0}
              <button
                type="button"
                class="rail-row mono"
                class:selected={selectedAgentId === a.id && activeTab !== 'blobs'}
                class:archived={a.archived}
                style={`padding-left:${10 + item.depth * 14}px;`}
                title={`${a.name} (${a.id})`}
                onclick={() => pickAgent(a.id)}
              >
                <span
                  class="rail-dot"
                  class:working={phase === 'working'}
                  class:typing={phase === 'typing'}
                  aria-hidden="true"
                ></span>
                {#if item.depth > 0}
                  <span class="rail-branch" aria-hidden="true">└</span>
                {/if}
                <span class="rail-name">{a.name}</span>
                {#if a.kind === 'worker'}
                  <span class="rail-kind">w</span>
                {/if}
                <span class="rail-cnt">{cnt > 0 ? formatCompactNumber(cnt) : '0'}</span>
              </button>
            {/each}
          </div>

          {#if archivedCount > 0}
            <div class="rail-footer">
              <button
                type="button"
                class="dbg-chip full mono"
                class:active={showArchived}
                aria-pressed={showArchived}
                onclick={() => (showArchived = !showArchived)}
              >
                {showArchived ? 'Hide' : 'Show'} archived ({archivedCount})
              </button>
            </div>
          {/if}
        </nav>
      </aside>
    {/if}

    <!-- Main Tabbed Pane -->
    <main class="wb-main">
      <div class="wb-tabbar" role="tablist" aria-label="Debugger views">
        {#each TABS as tab, i (tab.id)}
          <button
            type="button"
            role="tab"
            aria-selected={activeTab === tab.id}
            class="wb-tab mono"
            class:active={activeTab === tab.id}
            onclick={() => pickTab(tab.id)}
          >
            <span class="tab-idx">{i + 1}</span>
            <span>{tab.label}</span>
            {#if tab.id === 'schedules' && activeScheduleCount > 0}
              <span class="tab-pill">{activeScheduleCount}</span>
            {/if}
          </button>
        {/each}
      </div>

      <div class="wb-stage">
        {#if activeTab === 'events'}
          <EventsTab agentId={selectedAgentId} {agentNames} {stateVersion} />
        {:else if activeTab === 'harness'}
          <HarnessTab agentId={effectiveSingleAgentId} {stateVersion} />
        {:else if activeTab === 'memory'}
          <MemoryTab agentId={effectiveSingleAgentId} {stateVersion} />
        {:else if activeTab === 'kv'}
          <KvTab agentId={effectiveSingleAgentId} {stateVersion} />
        {:else if activeTab === 'schedules'}
          <SchedulesTab
            {schedules}
            agentId={selectedAgentId}
            {agentNames}
            onMutated={loadMeta}
          />
        {:else if activeTab === 'blobs'}
          <BlobsTab {stateVersion} />
        {/if}
      </div>
    </main>
  </div>
</div>

<style>
  .inspect-workbench {
    width: 100vw;
    height: 100dvh;
    overflow: hidden;
    display: flex;
    flex-direction: column;
    background: var(--bg-canvas);
    color: var(--text-primary);
    font-size: 12.5px;
  }

  /* 36px Top Utility Bar */
  .wb-header {
    height: 36px;
    flex-shrink: 0;
    padding: 0 10px;
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 10px;
    background: var(--bg-surface);
    border-bottom: 1px solid var(--border);
  }

  .wb-head-left,
  .wb-head-right {
    display: flex;
    align-items: center;
    gap: 8px;
    min-width: 0;
  }

  .wb-title {
    margin: 0;
    font-size: 12.5px;
    font-weight: 600;
    display: inline-flex;
    align-items: center;
    gap: 6px;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }

  .wb-badge {
    font-size: 10.5px;
    font-weight: 600;
    padding: 1px 5px;
    border-radius: 3px;
    background: var(--bg-surface-muted);
    color: var(--text-secondary);
  }

  .wb-badge.dim {
    opacity: 0.7;
  }

  .wb-badge.live {
    background: var(--accent-soft);
    color: var(--accent);
  }

  .wb-metrics {
    display: flex;
    align-items: center;
    gap: 6px;
    font-size: 11.5px;
    color: var(--text-muted);
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }

  .wb-metric strong {
    color: var(--text-primary);
    font-weight: 600;
  }

  .wb-sep {
    opacity: 0.35;
  }

  .wb-sse {
    display: inline-flex;
    align-items: center;
    gap: 5px;
    padding: 2px 7px;
    border-radius: 4px;
    font-size: 11px;
    font-weight: 600;
    background: var(--bg-surface-muted);
    color: var(--text-muted);
  }

  .wb-sse.ok {
    background: var(--ok-soft);
    color: var(--ok);
  }

  .sse-dot {
    width: 6px;
    height: 6px;
    border-radius: 9999px;
    background: currentColor;
  }

  /* Main Body */
  .wb-body {
    flex: 1;
    min-height: 0;
    display: flex;
    overflow: hidden;
  }

  /* Left Scope Rail */
  .wb-rail {
    width: 214px;
    flex-shrink: 0;
    border-right: 1px solid var(--border);
    background: var(--bg-left-sidebar);
    display: flex;
    flex-direction: column;
    min-height: 0;
  }

  .wb-nav {
    flex: 1;
    min-height: 0;
    display: flex;
    flex-direction: column;
    overflow: hidden;
  }

  .rail-section-label {
    padding: 7px 10px 4px;
    font-size: 10px;
    font-weight: 700;
    text-transform: uppercase;
    letter-spacing: 0.05em;
    color: var(--text-muted);
    flex-shrink: 0;
  }

  .rail-agent-list {
    flex: 1;
    min-height: 0;
    overflow-y: auto;
    font-variant-numeric: tabular-nums;
  }

  .rail-row {
    width: 100%;
    height: 28px;
    padding: 0 10px;
    display: flex;
    align-items: center;
    gap: 6px;
    font-size: 12px;
    color: var(--text-primary);
    text-align: left;
    border-radius: 0;
  }

  .rail-row:hover {
    background: var(--bg-left-hover);
  }

  .rail-row.selected {
    background: var(--accent-soft);
    color: var(--accent);
    font-weight: 600;
  }

  .rail-row.archived {
    opacity: 0.6;
  }

  .rail-row:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: -2px;
  }

  .rail-dot {
    width: 6px;
    height: 6px;
    border-radius: 9999px;
    background: var(--border-hover);
    flex-shrink: 0;
  }

  .rail-dot.working {
    background: var(--ring0-accent);
  }

  .rail-dot.typing {
    background: var(--accent);
  }

  .rail-branch {
    color: var(--text-muted);
    font-size: 11px;
    flex-shrink: 0;
  }

  .rail-name {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .rail-kind {
    font-size: 10px;
    padding: 0 4px;
    border-radius: 2px;
    background: var(--bg-surface-muted);
    color: var(--text-muted);
    flex-shrink: 0;
  }

  .rail-cnt {
    font-size: 11px;
    color: var(--text-muted);
    flex-shrink: 0;
  }

  .rail-footer {
    padding: 6px 8px;
    border-top: 1px solid var(--border);
    flex-shrink: 0;
  }

  /* Main Tabbed Stage */
  .wb-main {
    flex: 1;
    min-width: 0;
    min-height: 0;
    display: flex;
    flex-direction: column;
    overflow: hidden;
  }

  .wb-tabbar {
    height: 32px;
    flex-shrink: 0;
    display: flex;
    align-items: stretch;
    gap: 2px;
    padding: 0 8px;
    background: var(--bg-code);
    border-bottom: 1px solid var(--border);
    overflow-x: auto;
  }

  .wb-tab {
    display: inline-flex;
    align-items: center;
    gap: 5px;
    padding: 0 10px;
    font-size: 12px;
    font-weight: 500;
    color: var(--text-secondary);
    border-bottom: 2px solid transparent;
    white-space: nowrap;
  }

  .wb-tab:hover {
    color: var(--text-primary);
    background: var(--bg-left-hover);
  }

  .wb-tab.active {
    color: var(--accent);
    border-bottom-color: var(--accent);
    font-weight: 600;
  }

  .wb-tab:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: -2px;
  }

  .tab-idx {
    font-size: 10px;
    color: var(--text-muted);
    opacity: 0.7;
  }

  .tab-pill {
    font-size: 10px;
    padding: 0 5px;
    border-radius: 3px;
    background: var(--bg-surface-muted);
    color: var(--text-secondary);
  }

  .wb-stage {
    flex: 1;
    min-height: 0;
    overflow: hidden;
  }

  /* Shared Sharp Debugger Primitives (strictly scoped under .inspect-workbench) */
  :global(.inspect-workbench .dbg-btn) {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    gap: 5px;
    height: 24px;
    padding: 0 8px;
    border-radius: 4px;
    border: 1px solid var(--border-strong);
    background: var(--bg-surface);
    color: var(--text-primary);
    font-size: 11.5px;
    font-weight: 500;
    text-decoration: none;
    white-space: nowrap;
    flex-shrink: 0;
  }

  :global(.inspect-workbench .dbg-btn.xs) {
    height: 22px;
    padding: 0 7px;
    font-size: 11px;
  }

  :global(.inspect-workbench .dbg-btn.icon-only) {
    width: 26px;
    padding: 0;
  }

  :global(.inspect-workbench .dbg-btn:hover:not(:disabled)) {
    background: var(--bg-surface-muted);
    border-color: var(--border-hover);
  }

  :global(.inspect-workbench .dbg-btn.active) {
    background: var(--accent-soft);
    border-color: color-mix(in srgb, var(--accent) 45%, var(--border-strong));
    color: var(--accent);
  }

  :global(.inspect-workbench .dbg-btn.primary) {
    background: var(--accent);
    border-color: var(--accent);
    color: var(--user-text);
  }

  :global(.inspect-workbench .dbg-btn.primary:hover:not(:disabled)) {
    filter: brightness(1.06);
  }

  :global(.inspect-workbench .dbg-btn.danger) {
    background: var(--err-soft);
    border-color: color-mix(in srgb, var(--err) 40%, var(--border-strong));
    color: var(--err);
  }

  :global(.inspect-workbench .dbg-btn.danger:hover:not(:disabled)) {
    background: color-mix(in srgb, var(--err) 22%, transparent);
  }

  :global(.inspect-workbench .dbg-btn.safe-on) {
    background: var(--ring0-bg);
    border-color: var(--ring0-border);
    color: var(--ring0-text);
  }

  :global(.inspect-workbench .dbg-btn:focus-visible),
  :global(.inspect-workbench .dbg-chip:focus-visible),
  :global(.inspect-workbench .dbg-input:focus-visible) {
    outline: 2px solid var(--accent);
    outline-offset: 1px;
  }

  :global(.inspect-workbench .dbg-chip) {
    height: 22px;
    padding: 0 7px;
    border-radius: 3px;
    border: 1px solid transparent;
    background: transparent;
    color: var(--text-secondary);
    font-size: 11.5px;
    font-weight: 500;
    white-space: nowrap;
  }

  :global(.inspect-workbench .dbg-chip.full) {
    width: 100%;
  }

  :global(.inspect-workbench .dbg-chip:hover) {
    background: var(--bg-surface-muted);
    color: var(--text-primary);
  }

  :global(.inspect-workbench .dbg-chip.active) {
    background: var(--accent-soft);
    border-color: color-mix(in srgb, var(--accent) 35%, transparent);
    color: var(--accent);
    font-weight: 600;
  }

  :global(.inspect-workbench .dbg-input) {
    height: 24px;
    padding: 0 7px;
    border-radius: 4px;
    border: 1px solid var(--border-strong);
    background: var(--bg-code);
    color: var(--text-primary);
    font-size: 12px;
    outline: none;
  }

  :global(.inspect-workbench .dbg-input:focus) {
    border-color: var(--accent);
  }

  :global(.inspect-workbench .dbg-table) {
    width: 100%;
    border-collapse: collapse;
    font-size: 12px;
  }

  :global(.inspect-workbench .dbg-table th) {
    position: sticky;
    top: 0;
    z-index: 2;
    text-align: left;
    padding: 5px 10px;
    font-size: 10.5px;
    font-weight: 700;
    text-transform: uppercase;
    letter-spacing: 0.04em;
    color: var(--text-muted);
    background: var(--bg-code);
    border-bottom: 1px solid var(--border);
    white-space: nowrap;
  }

  :global(.inspect-workbench .dbg-table td) {
    padding: 5px 10px;
    border-bottom: 1px solid var(--border);
    vertical-align: top;
  }

  :global(.inspect-workbench .dbg-table tbody tr:hover) {
    background: var(--bg-left-hover);
  }

  :global(.inspect-workbench .dbg-table tbody tr.selected) {
    background: var(--accent-soft);
  }

  :global(.inspect-workbench .num) {
    text-align: right;
  }

  :global(.inspect-workbench .muted) {
    color: var(--text-muted);
  }

  :global(.inspect-workbench .nowrap) {
    white-space: nowrap;
  }

  @media (max-width: 820px) {
    .wb-metrics {
      display: none;
    }

    .wb-rail {
      width: 170px;
    }
  }
</style>
