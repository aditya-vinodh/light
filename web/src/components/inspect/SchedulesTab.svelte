<script>
  import {
    cancelSchedule,
    formatInspectDateTime,
    formatRelativeTime,
  } from '../../lib/api.js';

  let {
    schedules = [],
    agentId = '*',
    agentNames = {},
    onMutated,
  } = $props();

  let showDisabled = $state(false);
  let cancellingId = $state('');
  let feedback = $state(null);
  let nowMs = $state(Date.now());

  // Tick every 10s for relative countdown freshness
  $effect(() => {
    const id = setInterval(() => {
      nowMs = Date.now();
    }, 10000);
    return () => clearInterval(id);
  });

  let filtered = $derived(
    schedules.filter((s) => {
      if (agentId !== '*' && s.agent_id !== agentId) return false;
      if (!showDisabled && !s.enabled) return false;
      return true;
    }),
  );

  async function handleCancel(id) {
    cancellingId = id;
    feedback = null;
    try {
      await cancelSchedule(id);
      feedback = { ok: true, text: `Cancelled schedule ${id}.` };
      onMutated?.();
    } catch (err) {
      feedback = { ok: false, text: err.message };
    } finally {
      cancellingId = '';
    }
  }

  function scheduleExpr(s) {
    if (s.kind === 'cron') return `cron: ${s.cron_expr}`;
    if (s.kind === 'interval') return `every ${s.interval_sec}s`;
    return 'once';
  }
</script>

<div class="sch-root">
  <div class="sch-bar">
    <span class="mono sch-count">
      {filtered.length} schedule{filtered.length === 1 ? '' : 's'}
      {agentId === '*' ? '(all agents)' : `(${agentNames[agentId] || agentId})`}
    </span>
    <div class="sch-actions">
      <button
        type="button"
        class="dbg-chip"
        class:active={showDisabled}
        aria-pressed={showDisabled}
        onclick={() => (showDisabled = !showDisabled)}
      >
        Show disabled
      </button>
    </div>
  </div>

  {#if feedback}
    <div
      class="sch-feedback mono"
      class:ok={feedback.ok}
      class:err={!feedback.ok}
      role="status"
      aria-live="polite"
    >
      {feedback.text}
    </div>
  {/if}

  <div class="sch-table-wrap">
    {#if filtered.length === 0}
      <div class="sch-empty mono">No active schedules in this scope.</div>
    {:else}
      <table class="dbg-table mono">
        <caption class="sr-only">Scheduled wakes</caption>
        <thead>
          <tr>
            <th scope="col">Status</th>
            <th scope="col">Agent</th>
            <th scope="col">Schedule</th>
            <th scope="col">Reason / Payload</th>
            <th scope="col">Next Run</th>
            <th scope="col">Last Run</th>
            <th scope="col">ID</th>
            <th scope="col" class="num">Action</th>
          </tr>
        </thead>
        <tbody>
          {#each filtered as s (s.id)}
            <tr class:dim={!s.enabled}>
              <td>
                <span class="sch-pill" class:on={s.enabled}>
                  {s.enabled ? 'active' : 'off'}
                </span>
              </td>
              <td class="nowrap">{agentNames[s.agent_id] || s.agent_id}</td>
              <td class="nowrap">{scheduleExpr(s)}</td>
              <td class="sch-reason">
                <div>{s.reason}</div>
                {#if s.payload}
                  <div class="sch-payload">{s.payload}</div>
                {/if}
              </td>
              <td class="nowrap">
                {#if s.enabled}
                  <div>{formatInspectDateTime(s.next_run_at)}</div>
                  <div class="muted">{formatRelativeTime(s.next_run_at, nowMs)}</div>
                {:else}
                  <span class="muted">-</span>
                {/if}
              </td>
              <td class="nowrap muted">
                {s.last_run_at ? formatInspectDateTime(s.last_run_at) : 'never'}
              </td>
              <td class="muted nowrap" title={s.id}>{s.id.slice(0, 12)}</td>
              <td class="num">
                {#if s.enabled}
                  <button
                    type="button"
                    class="dbg-btn xs danger"
                    disabled={cancellingId === s.id}
                    onclick={() => handleCancel(s.id)}
                  >
                    {cancellingId === s.id ? '...' : 'Cancel'}
                  </button>
                {/if}
              </td>
            </tr>
          {/each}
        </tbody>
      </table>
    {/if}
  </div>
</div>

<style>
  .sch-root {
    display: flex;
    flex-direction: column;
    height: 100%;
    min-height: 0;
  }

  .sch-bar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 6px 10px;
    border-bottom: 1px solid var(--border);
    background: var(--bg-surface);
    flex-shrink: 0;
  }

  .sch-count {
    font-size: 12px;
    color: var(--text-secondary);
  }

  .sch-actions {
    display: flex;
    align-items: center;
    gap: 6px;
  }

  .sch-feedback {
    padding: 5px 10px;
    font-size: 12px;
    border-bottom: 1px solid var(--border);
  }

  .sch-feedback.ok {
    background: var(--ok-soft);
    color: var(--ok);
  }

  .sch-feedback.err {
    background: var(--err-soft);
    color: var(--err);
  }

  .sch-table-wrap {
    flex: 1;
    overflow: auto;
    font-variant-numeric: tabular-nums;
  }

  .sch-pill {
    display: inline-block;
    padding: 1px 6px;
    border-radius: 3px;
    font-size: 10.5px;
    font-weight: 600;
    background: var(--bg-surface-muted);
    color: var(--text-muted);
  }

  .sch-pill.on {
    background: var(--ok-soft);
    color: var(--ok);
  }

  .sch-reason {
    max-width: 340px;
    white-space: normal;
    word-break: break-word;
  }

  .sch-payload {
    margin-top: 2px;
    font-size: 11px;
    color: var(--text-muted);
  }

  tr.dim {
    opacity: 0.6;
  }

  .sch-empty {
    padding: 28px 12px;
    text-align: center;
    font-size: 12px;
    color: var(--text-muted);
  }
</style>
