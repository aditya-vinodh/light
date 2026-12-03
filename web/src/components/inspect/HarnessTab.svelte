<script>
  import {
    fetchHarnessFile,
    fetchHarnessVersions,
    fetchHarnessVersionDetail,
    saveHarnessFile,
    rollbackHarnessFile,
    formatFileSize,
    formatInspectDateTime,
  } from '../../lib/api.js';

  let { agentId = 'main', stateVersion = 0 } = $props();

  const FILES = ['system.md', 'context.lua', 'tools.lua', 'hooks.lua'];

  let activeFile = $state('system.md');
  let editorContent = $state('');
  let savedContent = $state('');
  let loading = $state(false);
  let saving = $state(false);
  let rollingBack = $state(false);
  let feedback = $state(null); // { ok: boolean, text: string }

  let historyOpen = $state(false);
  let versions = $state([]);
  let loadingVersions = $state(false);
  let previewVer = $state(null);
  let loadingPreview = $state(false);

  let isDirty = $derived(editorContent !== savedContent);
  let lineCount = $derived(editorContent ? editorContent.split('\n').length : 0);
  let byteCount = $derived(new TextEncoder().encode(editorContent).length);

  let fileSeq = 0;
  async function loadFile(aid, file) {
    const seq = ++fileSeq;
    loading = true;
    feedback = null;
    previewVer = null;
    try {
      const data = await fetchHarnessFile(file, aid);
      if (seq !== fileSeq) return;
      editorContent = data.content ?? '';
      savedContent = editorContent;
    } catch (err) {
      if (seq !== fileSeq) return;
      feedback = { ok: false, text: err.message };
    } finally {
      if (seq === fileSeq) loading = false;
    }
  }

  let verSeq = 0;
  async function loadVersions(aid, file) {
    const seq = ++verSeq;
    loadingVersions = true;
    try {
      const data = await fetchHarnessVersions(aid, file, 60);
      if (seq !== verSeq) return;
      versions = data.versions || [];
    } catch {
      if (seq === verSeq) versions = [];
    } finally {
      if (seq === verSeq) loadingVersions = false;
    }
  }

  $effect(() => {
    loadFile(agentId, activeFile);
  });

  $effect(() => {
    void stateVersion;
    if (historyOpen) {
      loadVersions(agentId, activeFile);
    }
  });

  async function inspectVersion(id) {
    loadingPreview = true;
    try {
      previewVer = await fetchHarnessVersionDetail(id);
    } catch (err) {
      feedback = { ok: false, text: err.message };
    } finally {
      loadingPreview = false;
    }
  }

  function applyVersionToEditor() {
    if (!previewVer) return;
    editorContent = previewVer.content ?? '';
    feedback = { ok: true, text: `Loaded version #${previewVer.id} into editor (unsaved).` };
  }

  async function handleSave() {
    if (saving || loading) return;
    saving = true;
    feedback = null;
    try {
      const res = await saveHarnessFile(agentId, activeFile, editorContent);
      feedback = { ok: res.ok, text: res.message || (res.ok ? 'Saved.' : 'Validation failed.') };
      if (res.ok) {
        savedContent = editorContent;
        if (historyOpen) loadVersions(agentId, activeFile);
      }
    } catch (err) {
      feedback = { ok: false, text: err.message };
    } finally {
      saving = false;
    }
  }

  async function handleRollback() {
    if (rollingBack || loading) return;
    rollingBack = true;
    feedback = null;
    try {
      await rollbackHarnessFile(agentId, activeFile);
      await loadFile(agentId, activeFile);
      if (historyOpen) loadVersions(agentId, activeFile);
      feedback = { ok: true, text: `Rolled back ${activeFile} to LKG.` };
    } catch (err) {
      feedback = { ok: false, text: err.message || 'No LKG snapshot found.' };
    } finally {
      rollingBack = false;
    }
  }

  function handleKeydown(e) {
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 's') {
      e.preventDefault();
      handleSave();
      return;
    }
    if (e.key === 'Tab') {
      e.preventDefault();
      const el = e.currentTarget;
      const start = el.selectionStart;
      const end = el.selectionEnd;
      editorContent = editorContent.slice(0, start) + '  ' + editorContent.slice(end);
      requestAnimationFrame(() => {
        el.selectionStart = el.selectionEnd = start + 2;
      });
    }
  }
</script>

<div class="har-root">
  <div class="har-bar">
    <div class="har-tabs" role="tablist" aria-label="Harness files">
      {#each FILES as file (file)}
        <button
          type="button"
          role="tab"
          aria-selected={activeFile === file}
          class="dbg-chip mono"
          class:active={activeFile === file}
          onclick={() => (activeFile = file)}
        >
          {file}{#if activeFile === file && isDirty} *{/if}
        </button>
      {/each}
    </div>

    <div class="har-actions">
      <span class="har-stat mono">{lineCount} lines · {formatFileSize(byteCount)}</span>
      <button
        type="button"
        class="dbg-btn"
        class:active={historyOpen}
        aria-pressed={historyOpen}
        onclick={() => (historyOpen = !historyOpen)}
      >
        History
      </button>
      <button
        type="button"
        class="dbg-btn"
        disabled={rollingBack || loading}
        onclick={handleRollback}
      >
        Rollback LKG
      </button>
      <button
        type="button"
        class="dbg-btn primary"
        disabled={saving || loading || !isDirty}
        onclick={handleSave}
      >
        {saving ? 'Saving...' : 'Save'}
      </button>
    </div>
  </div>

  {#if feedback}
    <div
      class="har-feedback mono"
      class:ok={feedback.ok}
      class:err={!feedback.ok}
      role="status"
      aria-live="polite"
    >
      {feedback.text}
    </div>
  {/if}

  <div class="har-body">
    <div class="har-editor-pane">
      <label for="inspect-harness-editor" class="sr-only">Edit {activeFile} for {agentId}</label>
      <textarea
        id="inspect-harness-editor"
        bind:value={editorContent}
        spellcheck="false"
        class="har-textarea mono"
        disabled={loading}
        onkeydown={handleKeydown}
      ></textarea>
    </div>

    {#if historyOpen}
      <aside class="har-history" aria-label="Harness version history">
        <div class="har-hist-head mono">
          <span>Versions ({versions.length})</span>
          <button type="button" class="dbg-btn xs" onclick={() => loadVersions(agentId, activeFile)}>
            Refresh
          </button>
        </div>

        <div class="har-ver-list">
          {#if loadingVersions}
            <div class="har-empty mono">Loading versions...</div>
          {:else if versions.length === 0}
            <div class="har-empty mono">No saved versions yet.</div>
          {:else}
            {#each versions as ver (ver.id)}
              <button
                type="button"
                class="har-ver-row mono"
                class:selected={previewVer?.id === ver.id}
                onclick={() => inspectVersion(ver.id)}
              >
                <span class="ver-id">#{ver.id}</span>
                {#if ver.is_lkg}
                  <span class="ver-lkg">LKG</span>
                {/if}
                <span class="ver-size">{formatFileSize(ver.content_bytes)}</span>
                <span class="ver-time">{formatInspectDateTime(ver.created_at)}</span>
              </button>
            {/each}
          {/if}
        </div>

        {#if previewVer || loadingPreview}
          <div class="har-ver-preview">
            <div class="har-hist-head mono">
              <span>{loadingPreview ? 'Loading...' : `Snapshot #${previewVer.id}`}</span>
              {#if previewVer}
                <button type="button" class="dbg-btn xs primary" onclick={applyVersionToEditor}>
                  Load into editor
                </button>
              {/if}
            </div>
            {#if previewVer}
              <pre class="har-ver-code mono">{previewVer.content}</pre>
            {/if}
          </div>
        {/if}
      </aside>
    {/if}
  </div>
</div>

<style>
  .har-root {
    display: flex;
    flex-direction: column;
    height: 100%;
    min-height: 0;
  }

  .har-bar {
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

  .har-tabs,
  .har-actions {
    display: flex;
    align-items: center;
    gap: 6px;
  }

  .har-stat {
    font-size: 11.5px;
    color: var(--text-muted);
    margin-right: 4px;
  }

  .har-feedback {
    padding: 5px 10px;
    font-size: 12px;
    border-bottom: 1px solid var(--border);
    flex-shrink: 0;
  }

  .har-feedback.ok {
    background: var(--ok-soft);
    color: var(--ok);
  }

  .har-feedback.err {
    background: var(--err-soft);
    color: var(--err);
  }

  .har-body {
    flex: 1;
    min-height: 0;
    display: flex;
    overflow: hidden;
  }

  .har-editor-pane {
    flex: 1;
    min-width: 0;
    min-height: 0;
    display: flex;
  }

  .har-textarea {
    flex: 1;
    width: 100%;
    height: 100%;
    padding: 12px 14px;
    border: none;
    outline: none;
    resize: none;
    background: var(--bg-code);
    color: var(--text-primary);
    font-size: 12.5px;
    line-height: 1.55;
    tab-size: 2;
  }

  .har-history {
    width: 340px;
    flex-shrink: 0;
    border-left: 1px solid var(--border);
    background: var(--bg-surface);
    display: flex;
    flex-direction: column;
    min-height: 0;
  }

  .har-hist-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    padding: 6px 10px;
    font-size: 11.5px;
    font-weight: 600;
    color: var(--text-secondary);
    background: var(--bg-code);
    border-bottom: 1px solid var(--border);
    flex-shrink: 0;
  }

  .har-ver-list {
    max-height: 45%;
    overflow-y: auto;
    border-bottom: 1px solid var(--border);
    font-variant-numeric: tabular-nums;
  }

  .har-ver-row {
    width: 100%;
    display: flex;
    align-items: center;
    gap: 6px;
    padding: 6px 10px;
    font-size: 11.5px;
    border-bottom: 1px solid var(--border);
    text-align: left;
    color: var(--text-primary);
  }

  .har-ver-row:hover {
    background: var(--bg-left-hover);
  }

  .har-ver-row.selected {
    background: var(--accent-soft);
  }

  .ver-id {
    font-weight: 600;
  }

  .ver-lkg {
    padding: 0 5px;
    border-radius: 3px;
    background: var(--ok-soft);
    color: var(--ok);
    font-size: 10px;
    font-weight: 700;
  }

  .ver-size {
    color: var(--text-muted);
    margin-left: auto;
  }

  .ver-time {
    color: var(--text-muted);
  }

  .har-ver-preview {
    flex: 1;
    min-height: 0;
    display: flex;
    flex-direction: column;
  }

  .har-ver-code {
    flex: 1;
    margin: 0;
    padding: 10px;
    overflow: auto;
    font-size: 11.5px;
    line-height: 1.5;
    background: var(--bg-code);
    color: var(--text-secondary);
    white-space: pre-wrap;
    word-break: break-word;
  }

  .har-empty {
    padding: 16px 10px;
    text-align: center;
    font-size: 12px;
    color: var(--text-muted);
  }
</style>
