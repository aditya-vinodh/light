<script>
  import {
    fetchInspectEvents,
    fetchInspectEventDetail,
    blobUrl,
    formatFileSize,
    formatInspectTime,
    formatInspectDateTime,
    formatDurationMs,
    formatCompactNumber,
  } from '../../lib/api.js';

  let {
    agentId = '*',
    agentNames = {},
    stateVersion = 0,
  } = $props();

  const ROW_HEIGHT = 30;
  const OVERSCAN = 14;
  const PAGE_SIZE = 120;
  const MAX_RENDER_CHARS = 65536;
  const DETAIL_CACHE_LIMIT = 100;

  const KIND_OPTIONS = [
    { id: 'all', label: 'All' },
    { id: 'user_msg', label: 'user' },
    { id: 'model_msg', label: 'model' },
    { id: 'tool_call', label: 'tool_call' },
    { id: 'tool_result', label: 'tool_res' },
    { id: 'turn_usage', label: 'usage' },
    { id: 'agent_msg', label: 'agent_msg' },
    { id: 'schedule_wake', label: 'sched' },
    { id: 'question', label: 'question' },
    { id: 'turn_error', label: 'error' },
  ];

  let kindFilter = $state('all');
  let searchDraft = $state('');
  let searchQuery = $state('');
  let liveTail = $state(true);

  let rows = $state([]);
  let hasMore = $state(false);
  let loadingInitial = $state(false);
  let loadingOlder = $state(false);
  let listError = $state('');
  let newUnseenCount = $state(0);

  let selectedId = $state(null);
  let selectedDetail = $state(null);
  let loadingDetail = $state(false);
  let detailError = $state('');
  let formatMode = $state('pretty'); // 'pretty' | 'raw'
  let expandFull = $state(false);
  let copyLabel = $state('Copy');

  // Virtualizer state
  let listScrollEl = $state(null);
  let searchInputEl = $state(null);
  let scrollTop = $state(0);
  let viewportHeight = $state(500);

  // Resizable split state (detail pane width in px)
  let detailWidth = $state(readSavedSplit());
  let draggingSplit = $state(false);

  // Plain Map LRU cache for event details (not reactive)
  const detailCache = new Map();

  function readSavedSplit() {
    try {
      const v = Number(localStorage.getItem('light.inspect.detailWidth'));
      if (v >= 280 && v <= 900) return v;
    } catch {
      // ignore storage errors
    }
    return 460;
  }

  function cacheDetail(id, detail) {
    if (detailCache.has(id)) detailCache.delete(id);
    detailCache.set(id, detail);
    if (detailCache.size > DETAIL_CACHE_LIMIT) {
      const oldest = detailCache.keys().next().value;
      detailCache.delete(oldest);
    }
  }

  // Debounce search input -> searchQuery
  let searchTimer = null;
  function handleSearchInput(e) {
    searchDraft = e.currentTarget.value;
    clearTimeout(searchTimer);
    searchTimer = setTimeout(() => {
      searchQuery = searchDraft.trim();
    }, 180);
  }

  function clearSearch() {
    clearTimeout(searchTimer);
    searchDraft = '';
    searchQuery = '';
  }

  // Virtualized slice computation
  let totalHeight = $derived(rows.length * ROW_HEIGHT);
  let startIdx = $derived(Math.max(0, Math.floor(scrollTop / ROW_HEIGHT) - OVERSCAN));
  let visibleCount = $derived(Math.ceil(viewportHeight / ROW_HEIGHT) + OVERSCAN * 2);
  let endIdx = $derived(Math.min(rows.length, startIdx + visibleCount));
  let visibleRows = $derived(rows.slice(startIdx, endIdx));
  let offsetTop = $derived(startIdx * ROW_HEIGHT);

  let showAgentCol = $derived(agentId === '*');

  // Load initial page whenever scope/filter/search changes
  let loadSeq = 0;
  let activeAbort = null;
  let lastSeenVersion = -1;

  async function loadFirstPage() {
    const seq = ++loadSeq;
    activeAbort?.abort();
    const ctrl = new AbortController();
    activeAbort = ctrl;

    loadingInitial = true;
    listError = '';
    newUnseenCount = 0;
    try {
      const data = await fetchInspectEvents(
        {
          agentId,
          kind: kindFilter,
          q: searchQuery,
          limit: PAGE_SIZE,
        },
        { signal: ctrl.signal },
      );
      if (seq !== loadSeq) return;
      rows = data.events || [];
      hasMore = Boolean(data.has_more);
      if (listScrollEl) listScrollEl.scrollTop = 0;
      scrollTop = 0;
      if (rows.length > 0 && !rows.some((r) => r.id === selectedId)) {
        selectRow(rows[0].id);
      } else if (rows.length === 0) {
        selectedId = null;
        selectedDetail = null;
      }
    } catch (err) {
      if (err?.name === 'AbortError' || seq !== loadSeq) return;
      listError = err.message || 'Failed to load events';
    } finally {
      if (seq === loadSeq) loadingInitial = false;
    }
  }

  $effect(() => {
    // Track filter inputs
    void agentId;
    void kindFilter;
    void searchQuery;
    lastSeenVersion = stateVersion;
    loadFirstPage();
  });

  // Incremental live tail: fetch only rows newer than rows[0].id when stateVersion bumps
  $effect(() => {
    const v = stateVersion;
    if (v === lastSeenVersion) return;
    lastSeenVersion = v;
    if (!liveTail) return;
    if (loadingInitial) return;

    const newestId = rows.length > 0 ? rows[0].id : null;
    if (newestId == null) {
      loadFirstPage();
      return;
    }

    const seq = loadSeq;
    fetchInspectEvents({
      agentId,
      kind: kindFilter,
      q: searchQuery,
      afterId: newestId,
      limit: PAGE_SIZE,
    })
      .then((data) => {
        if (seq !== loadSeq) return;
        const incoming = data.events || [];
        if (incoming.length === 0) return;

        // Deduplicate against current rows
        const existing = new Set(rows.map((r) => r.id));
        const fresh = incoming.filter((r) => !existing.has(r.id));
        if (fresh.length === 0) return;

        const prevScroll = listScrollEl ? listScrollEl.scrollTop : 0;
        const atTop = prevScroll <= ROW_HEIGHT;
        rows = [...fresh, ...rows];

        if (!atTop && listScrollEl) {
          // Preserve exact viewport position while reading older rows
          const shift = fresh.length * ROW_HEIGHT;
          requestAnimationFrame(() => {
            if (listScrollEl) {
              listScrollEl.scrollTop = prevScroll + shift;
              scrollTop = listScrollEl.scrollTop;
            }
          });
          newUnseenCount += fresh.length;
        } else {
          newUnseenCount = 0;
        }
      })
      .catch(() => {});
  });

  async function loadOlder() {
    if (loadingOlder || loadingInitial || !hasMore || rows.length === 0) return;
    const oldestId = rows[rows.length - 1].id;
    const seq = loadSeq;
    loadingOlder = true;
    try {
      const data = await fetchInspectEvents({
        agentId,
        kind: kindFilter,
        q: searchQuery,
        beforeId: oldestId,
        limit: PAGE_SIZE,
      });
      if (seq !== loadSeq) return;
      const incoming = data.events || [];
      if (incoming.length > 0) {
        const existing = new Set(rows.map((r) => r.id));
        const unique = incoming.filter((r) => !existing.has(r.id));
        rows = [...rows, ...unique];
      }
      hasMore = Boolean(data.has_more);
    } catch (err) {
      if (seq === loadSeq) listError = err.message || 'Failed to load older events';
    } finally {
      if (seq === loadSeq) loadingOlder = false;
    }
  }

  let detailSeq = 0;
  let detailAbort = null;

  async function selectRow(id) {
    selectedId = id;
    expandFull = false;
    copyLabel = 'Copy';
    detailError = '';

    if (detailCache.has(id)) {
      selectedDetail = detailCache.get(id);
      loadingDetail = false;
      return;
    }

    const seq = ++detailSeq;
    detailAbort?.abort();
    const ctrl = new AbortController();
    detailAbort = ctrl;
    loadingDetail = true;

    try {
      const data = await fetchInspectEventDetail(id, { signal: ctrl.signal });
      if (seq !== detailSeq) return;
      cacheDetail(id, data);
      selectedDetail = data;
    } catch (err) {
      if (err?.name === 'AbortError' || seq !== detailSeq) return;
      detailError = err.message || 'Failed to load event detail';
    } finally {
      if (seq === detailSeq) loadingDetail = false;
    }
  }

  function jumpToEvent(id) {
    if (!id) return;
    selectRow(id);
    const idx = rows.findIndex((r) => r.id === id);
    if (idx >= 0 && listScrollEl) {
      const targetY = idx * ROW_HEIGHT - viewportHeight / 3;
      listScrollEl.scrollTop = Math.max(0, targetY);
      scrollTop = listScrollEl.scrollTop;
    }
  }

  function handleListScroll(e) {
    const el = e.currentTarget;
    scrollTop = el.scrollTop;
    if (el.scrollTop <= ROW_HEIGHT && newUnseenCount > 0) {
      newUnseenCount = 0;
    }
    const distBottom = el.scrollHeight - el.scrollTop - el.clientHeight;
    if (distBottom < 360 && hasMore && !loadingOlder && !loadingInitial) {
      loadOlder();
    }
  }

  function jumpToTop() {
    if (listScrollEl) {
      listScrollEl.scrollTop = 0;
      scrollTop = 0;
    }
    newUnseenCount = 0;
  }

  // Track virtualizer viewport height via ResizeObserver
  $effect(() => {
    const el = listScrollEl;
    if (!el) return;
    viewportHeight = el.clientHeight || 500;
    const ro = new ResizeObserver((entries) => {
      for (const entry of entries) {
        viewportHeight = entry.contentRect.height || 500;
      }
    });
    ro.observe(el);
    return () => ro.disconnect();
  });

  // Keyboard navigation: `/` focuses search, ArrowUp/ArrowDown steps rows
  function handleKeydown(e) {
    const tag = e.target?.tagName?.toLowerCase();
    const editing = tag === 'input' || tag === 'textarea' || e.target?.isContentEditable;
    if (e.key === '/' && !editing && !e.metaKey && !e.ctrlKey) {
      e.preventDefault();
      searchInputEl?.focus();
      searchInputEl?.select();
      return;
    }
    if (editing) return;
    if (rows.length === 0) return;

    if (e.key === 'ArrowDown' || e.key === 'j') {
      e.preventDefault();
      const idx = rows.findIndex((r) => r.id === selectedId);
      const next = Math.min(rows.length - 1, idx < 0 ? 0 : idx + 1);
      selectRow(rows[next].id);
      ensureRowVisible(next);
    } else if (e.key === 'ArrowUp' || e.key === 'k') {
      e.preventDefault();
      const idx = rows.findIndex((r) => r.id === selectedId);
      const prev = Math.max(0, idx < 0 ? 0 : idx - 1);
      selectRow(rows[prev].id);
      ensureRowVisible(prev);
    }
  }

  function ensureRowVisible(idx) {
    if (!listScrollEl) return;
    const top = idx * ROW_HEIGHT;
    const bottom = top + ROW_HEIGHT;
    if (top < listScrollEl.scrollTop) {
      listScrollEl.scrollTop = top;
    } else if (bottom > listScrollEl.scrollTop + listScrollEl.clientHeight) {
      listScrollEl.scrollTop = bottom - listScrollEl.clientHeight;
    }
    scrollTop = listScrollEl.scrollTop;
  }

  // Resizable split drag
  function startSplitDrag(e) {
    e.preventDefault();
    draggingSplit = true;
    const startX = e.clientX;
    const startW = detailWidth;
    const onMove = (ev) => {
      const delta = startX - ev.clientX;
      detailWidth = Math.max(280, Math.min(860, Math.round(startW + delta)));
    };
    const onUp = () => {
      draggingSplit = false;
      window.removeEventListener('pointermove', onMove);
      window.removeEventListener('pointerup', onUp);
      try {
        localStorage.setItem('light.inspect.detailWidth', String(detailWidth));
      } catch {
        // ignore
      }
    };
    window.addEventListener('pointermove', onMove);
    window.addEventListener('pointerup', onUp);
  }

  function formatRowPreview(row) {
    const raw = (row.preview || '').replace(/\s+/g, ' ').trim();
    if (!raw) return '(empty)';

    if (row.kind === 'tool_call') {
      const m = raw.match(/"name"\s*:\s*"([^"]+)"/);
      const argsIdx = raw.indexOf('"arguments"');
      if (m) {
        const argSnippet = argsIdx >= 0 ? raw.slice(argsIdx + 12, argsIdx + 120) : '';
        return `${m[1]}  ${argSnippet}`;
      }
    }
    if (row.kind === 'turn_usage') {
      try {
        const u = JSON.parse(row.preview);
        const pct = u.input_tokens > 0 ? Math.round((u.cached_tokens / u.input_tokens) * 100) : 0;
        return `${u.model || 'model'} · ${formatDurationMs(u.duration_ms)} · ${pct}% cache · in ${formatCompactNumber(u.input_tokens)} / out ${formatCompactNumber(u.output_tokens)} (${u.rounds || 1}r)`;
      } catch {
        return raw;
      }
    }
    if (row.kind === 'schedule_wake') {
      try {
        const s = JSON.parse(row.preview);
        return s.reason || raw;
      } catch {
        return raw;
      }
    }
    if (row.kind === 'agent_msg') {
      try {
        const a = JSON.parse(row.preview);
        const from = a.from_name || a.from || 'agent';
        return `${from}: ${a.text || ''}`;
      } catch {
        return raw;
      }
    }
    if (row.kind === 'question') {
      try {
        const q = JSON.parse(row.preview);
        return q.question || raw;
      } catch {
        return raw;
      }
    }
    if (row.kind === 'model_reaction' || row.kind === 'user_reaction') {
      try {
        const r = JSON.parse(row.preview);
        const who = row.kind === 'model_reaction' ? 'model' : 'user';
        return `${who} ${r.action || 'react'} ${r.emoji || ''} on #${r.event_id ?? '?'}`;
      } catch {
        return raw;
      }
    }
    return raw;
  }

  function kindTag(kind) {
    switch (kind) {
      case 'user_msg': return { text: 'user', tone: 'blue' };
      case 'model_msg': return { text: 'model', tone: 'blue' };
      case 'tool_call': return { text: 'call', tone: 'amber' };
      case 'tool_result': return { text: 'result', tone: 'green' };
      case 'turn_usage': return { text: 'usage', tone: 'muted' };
      case 'agent_msg': return { text: 'agent', tone: 'purple' };
      case 'schedule_wake': return { text: 'sched', tone: 'amber' };
      case 'question': return { text: 'ask', tone: 'purple' };
      case 'question_answer': return { text: 'ans', tone: 'blue' };
      case 'model_reaction': return { text: 'react', tone: 'purple' };
      case 'user_reaction': return { text: 'react', tone: 'blue' };
      case 'turn_error': return { text: 'error', tone: 'red' };
      case 'agent_sleep': return { text: 'sleep', tone: 'muted' };
      default: return { text: kind, tone: 'muted' };
    }
  }

  // Detail payload formatting with large-payload protection
  let parsedDetail = $derived.by(() => {
    const d = selectedDetail;
    if (!d) return { text: '', isJson: false, truncated: false, totalChars: 0, usage: null };
    const raw = d.content || '';
    const totalChars = raw.length;

    let usage = null;
    if (d.kind === 'turn_usage') {
      try {
        usage = JSON.parse(raw);
      } catch {
        usage = null;
      }
    }

    if (formatMode === 'pretty' && totalChars <= 262144) {
      const trimmed = raw.trim();
      if ((trimmed.startsWith('{') && trimmed.endsWith('}')) || (trimmed.startsWith('[') && trimmed.endsWith(']'))) {
        try {
          const pretty = JSON.stringify(JSON.parse(trimmed), null, 2);
          const truncated = !expandFull && pretty.length > MAX_RENDER_CHARS;
          return {
            text: truncated ? pretty.slice(0, MAX_RENDER_CHARS) : pretty,
            isJson: true,
            truncated,
            totalChars: pretty.length,
            usage,
          };
        } catch {
          // Not valid JSON; fall through to raw
        }
      }
    }

    const truncated = !expandFull && raw.length > MAX_RENDER_CHARS;
    return {
      text: truncated ? raw.slice(0, MAX_RENDER_CHARS) : raw,
      isJson: false,
      truncated,
      totalChars,
      usage,
    };
  });

  async function copyPayload() {
    if (!selectedDetail) return;
    try {
      const txt = formatMode === 'pretty' && parsedDetail.isJson && !parsedDetail.truncated
        ? parsedDetail.text
        : (selectedDetail.content || '');
      await navigator.clipboard.writeText(txt);
      copyLabel = 'Copied';
      setTimeout(() => (copyLabel = 'Copy'), 1200);
    } catch {
      copyLabel = 'Failed';
    }
  }
</script>

<svelte:window onkeydown={handleKeydown} />

<div class="ev-root" class:dragging={draggingSplit}>
  <div class="ev-toolbar">
    <div class="ev-kinds" role="group" aria-label="Filter by event kind">
      {#each KIND_OPTIONS as opt (opt.id)}
        <button
          type="button"
          class="dbg-chip"
          class:active={kindFilter === opt.id}
          aria-pressed={kindFilter === opt.id}
          onclick={() => (kindFilter = opt.id)}
        >
          {opt.label}
        </button>
      {/each}
    </div>

    <div class="ev-controls">
      <div class="ev-search-wrap">
        <label for="inspect-ev-search" class="sr-only">Search events</label>
        <input
          id="inspect-ev-search"
          bind:this={searchInputEl}
          type="search"
          class="dbg-input ev-search"
          value={searchDraft}
          placeholder="Search FTS (/)"
          oninput={handleSearchInput}
          onkeydown={(e) => {
            if (e.key === 'Escape') {
              clearSearch();
              e.currentTarget.blur();
            }
          }}
        />
        {#if searchDraft}
          <button type="button" class="ev-search-clear" aria-label="Clear search" onclick={clearSearch}>&times;</button>
        {/if}
      </div>

      <button
        type="button"
        class="dbg-btn"
        class:live-on={liveTail}
        aria-pressed={liveTail}
        onclick={() => (liveTail = !liveTail)}
        title="Automatically prepend new incoming events"
      >
        <span class="live-dot" class:on={liveTail} aria-hidden="true"></span>
        {liveTail ? 'Live' : 'Paused'}
      </button>

      <button
        type="button"
        class="dbg-btn"
        onclick={loadFirstPage}
        disabled={loadingInitial}
      >
        Reload
      </button>
    </div>
  </div>

  <div class="ev-body">
    <!-- Master list pane -->
    <div class="ev-list-pane">
      <div class="ev-col-head mono" aria-hidden="true">
        <span class="c-id">ID</span>
        <span class="c-time">Time</span>
        {#if showAgentCol}
          <span class="c-agent">Agent</span>
        {/if}
        <span class="c-kind">Kind</span>
        <span class="c-prev">Summary</span>
        <span class="c-size">Size</span>
      </div>

      {#if newUnseenCount > 0}
        <button type="button" class="ev-new-banner mono" onclick={jumpToTop}>
          ↑ {newUnseenCount} new event{newUnseenCount === 1 ? '' : 's'}
        </button>
      {/if}

      {#if listError}
        <div class="ev-banner err" role="alert">{listError}</div>
      {/if}

      <div
        bind:this={listScrollEl}
        class="ev-scroll"
        role="listbox"
        aria-label="Event log"
        onscroll={handleListScroll}
      >
        {#if loadingInitial && rows.length === 0}
          <div class="ev-empty mono">Loading events...</div>
        {:else if rows.length === 0}
          <div class="ev-empty mono">No matching events.</div>
        {:else}
          <div class="ev-virtual-spacer" style={`height:${totalHeight}px;`}>
            <div class="ev-virtual-slice" style={`transform:translateY(${offsetTop}px);`}>
              {#each visibleRows as row (row.id)}
                {@const tag = kindTag(row.kind)}
                <button
                  type="button"
                  role="option"
                  aria-selected={selectedId === row.id}
                  class="ev-row mono"
                  class:selected={selectedId === row.id}
                  class:is-error={row.kind === 'turn_error'}
                  style={`height:${ROW_HEIGHT}px;`}
                  onclick={() => selectRow(row.id)}
                >
                  <span class="c-id">#{row.id}</span>
                  <span class="c-time">{formatInspectTime(row.created_at)}</span>
                  {#if showAgentCol}
                    <span class="c-agent" title={row.agent_id}>{agentNames[row.agent_id] || row.agent_id}</span>
                  {/if}
                  <span class={`c-kind k-tag t-${tag.tone}`} title={row.kind}>{tag.text}</span>
                  <span class="c-prev">
                    {#if row.has_attachments}
                      <span class="att-flag" title="Has attachments">[file]</span>
                    {/if}
                    {formatRowPreview(row)}
                  </span>
                  <span class="c-size">{formatFileSize(row.content_bytes)}</span>
                </button>
              {/each}
            </div>
          </div>

          <div class="ev-footer mono">
            <span>{rows.length} loaded{hasMore ? '+' : ''}</span>
            {#if hasMore}
              <button type="button" class="dbg-btn xs" disabled={loadingOlder} onclick={loadOlder}>
                {loadingOlder ? 'Loading...' : `Load older (${PAGE_SIZE})`}
              </button>
            {:else}
              <span class="muted">End of log</span>
            {/if}
          </div>
        {/if}
      </div>
    </div>

    <!-- Resizable divider -->
    <div
      class="ev-resizer"
      role="separator"
      aria-orientation="vertical"
      aria-label="Resize detail pane"
      onpointerdown={startSplitDrag}
    ></div>

    <!-- Detail inspector pane -->
    <section class="ev-detail-pane" style={`width:${detailWidth}px;`} aria-label="Event details">
      {#if !selectedId}
        <div class="ev-empty mono">Select an event to inspect payload.</div>
      {:else if loadingDetail && (!selectedDetail || selectedDetail.id !== selectedId)}
        <div class="ev-empty mono">Loading #{selectedId}...</div>
      {:else if detailError}
        <div class="ev-banner err" role="alert">{detailError}</div>
      {:else if selectedDetail}
        {@const d = selectedDetail}
        {@const tag = kindTag(d.kind)}
        <div class="det-head">
          <div class="det-head-left mono">
            <span class="det-id">#{d.id}</span>
            <span class={`k-tag t-${tag.tone}`}>{d.kind}</span>
            {#if d.role}
              <span class="det-muted">{d.role}</span>
            {/if}
            <span class="det-muted">{formatFileSize(d.content_bytes)}</span>
          </div>
          <div class="det-head-actions">
            <button
              type="button"
              class="dbg-btn xs"
              class:active={formatMode === 'pretty'}
              aria-pressed={formatMode === 'pretty'}
              onclick={() => (formatMode = formatMode === 'pretty' ? 'raw' : 'pretty')}
            >
              {formatMode === 'pretty' ? 'Pretty' : 'Raw'}
            </button>
            <button type="button" class="dbg-btn xs" onclick={copyPayload}>
              {copyLabel}
            </button>
          </div>
        </div>

        <div class="det-meta mono">
          <div class="det-kv"><span>agent</span><span>{agentNames[d.agent_id] || d.agent_id} ({d.agent_id})</span></div>
          <div class="det-kv"><span>time</span><span>{formatInspectDateTime(d.created_at)}</span></div>
          {#if d.reply_to_id}
            <div class="det-kv">
              <span>reply_to</span>
              <button type="button" class="det-link mono" onclick={() => jumpToEvent(d.reply_to_id)}>
                #{d.reply_to_id}
              </button>
            </div>
          {/if}
          {#if d.request_id}
            <div class="det-kv"><span>req_id</span><span class="truncate">{d.request_id}</span></div>
          {/if}
        </div>

        {#if parsedDetail.usage}
          {@const u = parsedDetail.usage}
          <div class="usage-grid mono">
            <div class="usage-cell"><span>Model</span><strong>{u.model || '-'}</strong></div>
            <div class="usage-cell"><span>Latency</span><strong>{formatDurationMs(u.duration_ms)}</strong></div>
            <div class="usage-cell"><span>Cache Hit</span><strong>{u.cache_hit_pct ?? 0}%</strong></div>
            <div class="usage-cell"><span>Input</span><strong>{formatCompactNumber(u.input_tokens)}</strong></div>
            <div class="usage-cell"><span>Cached</span><strong>{formatCompactNumber(u.cached_tokens)}</strong></div>
            <div class="usage-cell"><span>Output</span><strong>{formatCompactNumber(u.output_tokens)}</strong></div>
          </div>
        {/if}

        {#if d.attachments && d.attachments.length > 0}
          <div class="det-section">
            <div class="det-sec-title mono">Attachments ({d.attachments.length})</div>
            <div class="det-att-list">
              {#each d.attachments as att (att.blob_id)}
                <div class="det-att-item mono">
                  <span class="truncate" title={att.name}>{att.name}</span>
                  <span class="det-muted">{att.mime} · {formatFileSize(att.size)}</span>
                  <a class="det-link" href={blobUrl(att.blob_id, true)} download={att.name}>Download</a>
                </div>
              {/each}
            </div>
          </div>
        {/if}

        {#if d.quotes && d.quotes.length > 0}
          <div class="det-section">
            <div class="det-sec-title mono">Quotes ({d.quotes.length})</div>
            {#each d.quotes as q, i (i)}
              <div class="det-quote mono">
                {#if q.event_id}
                  <button type="button" class="det-link mono" onclick={() => jumpToEvent(q.event_id)}>#{q.event_id}</button>
                {/if}
                <span>{q.text}</span>
              </div>
            {/each}
          </div>
        {/if}

        <div class="det-payload-wrap">
          <pre class="det-payload mono">{parsedDetail.text}</pre>
          {#if parsedDetail.truncated}
            <div class="det-trunc-bar mono">
              <span>Showing first {formatFileSize(MAX_RENDER_CHARS)} of {formatFileSize(parsedDetail.totalChars)}</span>
              <button type="button" class="dbg-btn xs" onclick={() => (expandFull = true)}>
                Render full payload
              </button>
            </div>
          {/if}
        </div>
      {/if}
    </section>
  </div>
</div>

<style>
  .ev-root {
    display: flex;
    flex-direction: column;
    height: 100%;
    min-height: 0;
  }

  .ev-root.dragging {
    user-select: none;
    cursor: col-resize;
  }

  .ev-toolbar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 6px 10px;
    border-bottom: 1px solid var(--border);
    background: var(--bg-surface);
    flex-wrap: wrap;
    flex-shrink: 0;
  }

  .ev-kinds {
    display: flex;
    align-items: center;
    gap: 3px;
    flex-wrap: wrap;
  }

  .ev-controls {
    display: flex;
    align-items: center;
    gap: 6px;
  }

  .ev-search-wrap {
    position: relative;
    display: flex;
    align-items: center;
  }

  .ev-search {
    width: 190px;
    padding-right: 22px;
  }

  .ev-search-clear {
    position: absolute;
    right: 4px;
    width: 18px;
    height: 18px;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    color: var(--text-muted);
    font-size: 14px;
    border-radius: 3px;
  }

  .ev-search-clear:hover {
    color: var(--text-primary);
    background: var(--bg-surface-muted);
  }

  .live-dot {
    width: 6px;
    height: 6px;
    border-radius: 9999px;
    background: var(--text-muted);
    flex-shrink: 0;
  }

  .live-dot.on {
    background: var(--ok);
  }

  .dbg-btn.live-on {
    border-color: color-mix(in srgb, var(--ok) 45%, var(--border-strong));
    color: var(--ok);
  }

  .ev-body {
    flex: 1;
    min-height: 0;
    display: flex;
    overflow: hidden;
  }

  .ev-list-pane {
    flex: 1;
    min-width: 280px;
    min-height: 0;
    display: flex;
    flex-direction: column;
    position: relative;
  }

  .ev-col-head {
    display: flex;
    align-items: center;
    gap: 8px;
    height: 26px;
    padding: 0 10px;
    font-size: 11px;
    font-weight: 600;
    text-transform: uppercase;
    letter-spacing: 0.03em;
    color: var(--text-muted);
    background: var(--bg-code);
    border-bottom: 1px solid var(--border);
    flex-shrink: 0;
  }

  .ev-new-banner {
    position: absolute;
    top: 32px;
    left: 50%;
    transform: translateX(-50%);
    z-index: 10;
    padding: 3px 10px;
    border-radius: 4px;
    background: var(--accent);
    color: var(--user-text);
    font-size: 11.5px;
    font-weight: 600;
    box-shadow: var(--card-shadow);
  }

  .ev-banner.err {
    padding: 6px 10px;
    font-size: 12px;
    background: var(--err-soft);
    color: var(--err);
    border-bottom: 1px solid var(--border);
  }

  .ev-scroll {
    flex: 1;
    min-height: 0;
    overflow-y: auto;
    overflow-x: hidden;
    font-variant-numeric: tabular-nums;
  }

  .ev-virtual-spacer {
    position: relative;
    width: 100%;
  }

  .ev-virtual-slice {
    position: absolute;
    top: 0;
    left: 0;
    right: 0;
    will-change: transform;
  }

  .ev-row {
    display: flex;
    align-items: center;
    gap: 8px;
    width: 100%;
    padding: 0 10px;
    text-align: left;
    font-size: 12px;
    border-bottom: 1px solid var(--border);
    color: var(--text-primary);
    background: transparent;
  }

  .ev-row:hover {
    background: var(--bg-left-hover);
  }

  .ev-row.selected {
    background: var(--accent-soft);
  }

  .ev-row.is-error {
    background: color-mix(in srgb, var(--err) 7%, transparent);
  }

  .ev-row.is-error.selected {
    background: color-mix(in srgb, var(--err) 16%, transparent);
  }

  .ev-row:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: -2px;
  }

  .c-id {
    width: 56px;
    flex-shrink: 0;
    color: var(--text-muted);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .c-time {
    width: 64px;
    flex-shrink: 0;
    color: var(--text-muted);
  }

  .c-agent {
    width: 84px;
    flex-shrink: 0;
    color: var(--text-secondary);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .c-kind {
    width: 60px;
    flex-shrink: 0;
    text-align: center;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .c-prev {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    color: var(--text-primary);
  }

  .c-size {
    width: 60px;
    flex-shrink: 0;
    text-align: right;
    color: var(--text-muted);
    font-size: 11px;
  }

  .att-flag {
    color: var(--accent);
    margin-right: 4px;
    font-weight: 600;
  }

  .k-tag {
    display: inline-block;
    padding: 1px 5px;
    border-radius: 3px;
    font-size: 10.5px;
    font-weight: 600;
    line-height: 1.4;
  }

  .k-tag.t-blue {
    background: var(--accent-soft);
    color: var(--accent);
  }

  .k-tag.t-green {
    background: var(--ok-soft);
    color: var(--ok);
  }

  .k-tag.t-amber {
    background: var(--ring0-bg);
    color: var(--ring0-text);
  }

  .k-tag.t-red {
    background: var(--err-soft);
    color: var(--err);
  }

  .k-tag.t-purple {
    background: color-mix(in srgb, #a855f7 15%, transparent);
    color: light-dark(#7e22ce, #d8b4fe);
  }

  .k-tag.t-muted {
    background: var(--bg-surface-muted);
    color: var(--text-secondary);
  }

  .ev-footer {
    display: flex;
    align-items: center;
    justify-content: space-between;
    padding: 8px 10px;
    font-size: 11.5px;
    color: var(--text-muted);
    border-top: 1px solid var(--border);
    background: var(--bg-code);
  }

  .ev-empty {
    padding: 28px 14px;
    text-align: center;
    font-size: 12px;
    color: var(--text-muted);
  }

  .ev-resizer {
    width: 5px;
    flex-shrink: 0;
    cursor: col-resize;
    background: var(--border);
    transition: background-color 120ms ease;
  }

  .ev-resizer:hover {
    background: var(--accent);
  }

  .ev-detail-pane {
    flex-shrink: 0;
    min-width: 280px;
    max-width: 65vw;
    min-height: 0;
    display: flex;
    flex-direction: column;
    background: var(--bg-surface);
  }

  .det-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 6px 10px;
    border-bottom: 1px solid var(--border);
    background: var(--bg-code);
    flex-shrink: 0;
  }

  .det-head-left {
    display: flex;
    align-items: center;
    gap: 6px;
    font-size: 12px;
    min-width: 0;
  }

  .det-id {
    font-weight: 700;
    color: var(--text-primary);
  }

  .det-muted {
    color: var(--text-muted);
    font-size: 11.5px;
  }

  .det-head-actions {
    display: flex;
    align-items: center;
    gap: 4px;
  }

  .det-meta {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: 3px 12px;
    padding: 6px 10px;
    font-size: 11.5px;
    border-bottom: 1px solid var(--border);
    background: var(--bg-surface);
    flex-shrink: 0;
  }

  .det-kv {
    display: flex;
    align-items: center;
    gap: 6px;
    min-width: 0;
  }

  .det-kv > span:first-child {
    color: var(--text-muted);
    flex-shrink: 0;
  }

  .det-link {
    color: var(--accent);
    text-decoration: underline;
    font-size: 11.5px;
    padding: 0;
  }

  .usage-grid {
    display: grid;
    grid-template-columns: repeat(3, minmax(0, 1fr));
    gap: 1px;
    background: var(--border);
    border-bottom: 1px solid var(--border);
    flex-shrink: 0;
  }

  .usage-cell {
    background: var(--bg-code);
    padding: 6px 8px;
    display: flex;
    flex-direction: column;
    gap: 2px;
    font-size: 11px;
  }

  .usage-cell span {
    color: var(--text-muted);
  }

  .usage-cell strong {
    font-size: 12.5px;
    color: var(--text-primary);
  }

  .det-section {
    padding: 6px 10px;
    border-bottom: 1px solid var(--border);
    flex-shrink: 0;
  }

  .det-sec-title {
    font-size: 11px;
    font-weight: 600;
    color: var(--text-muted);
    margin-bottom: 4px;
    text-transform: uppercase;
  }

  .det-att-list {
    display: flex;
    flex-direction: column;
    gap: 4px;
  }

  .det-att-item {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    font-size: 11.5px;
    padding: 3px 6px;
    background: var(--bg-code);
    border: 1px solid var(--border);
    border-radius: 4px;
  }

  .det-quote {
    display: flex;
    gap: 6px;
    font-size: 11.5px;
    color: var(--text-secondary);
    padding: 2px 0;
  }

  .det-payload-wrap {
    flex: 1;
    min-height: 0;
    display: flex;
    flex-direction: column;
    overflow: hidden;
  }

  .det-payload {
    flex: 1;
    margin: 0;
    padding: 10px 12px;
    overflow: auto;
    font-size: 12px;
    line-height: 1.5;
    white-space: pre-wrap;
    word-break: break-word;
    background: var(--bg-code);
    color: var(--text-primary);
  }

  .det-trunc-bar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 6px 10px;
    font-size: 11.5px;
    background: var(--ring0-bg);
    color: var(--ring0-text);
    border-top: 1px solid var(--ring0-border);
    flex-shrink: 0;
  }

  .truncate {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  @media (max-width: 960px) {
    .ev-body {
      flex-direction: column;
    }

    .ev-resizer {
      display: none;
    }

    .ev-detail-pane {
      width: 100% !important;
      max-width: 100%;
      height: 45%;
      border-top: 1px solid var(--border);
    }
  }
</style>
