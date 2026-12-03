<script>
  import {
    fetchKvEntries,
    fetchKvEntry,
    saveKvEntry,
    deleteKvEntry,
    formatFileSize,
    formatInspectDateTime,
  } from '../../lib/api.js';

  let { agentId = 'main', stateVersion = 0 } = $props();

  let entries = $state([]);
  let prefixDraft = $state('');
  let prefixFilter = $state('');
  let loading = $state(false);

  let selectedKey = $state('');
  let editorVal = $state('');
  let savedVal = $state('');
  let loadingVal = $state(false);
  let saving = $state(false);
  let confirmingDelete = $state(false);
  let feedback = $state(null);

  let creating = $state(false);
  let newKey = $state('');

  let isDirty = $derived(selectedKey !== '' && editorVal !== savedVal);

  let prefixTimer = null;
  function handlePrefixInput(e) {
    prefixDraft = e.currentTarget.value;
    clearTimeout(prefixTimer);
    prefixTimer = setTimeout(() => {
      prefixFilter = prefixDraft.trim();
    }, 160);
  }

  let listSeq = 0;
  async function loadEntries() {
    const seq = ++listSeq;
    loading = true;
    try {
      const data = await fetchKvEntries(agentId, prefixFilter);
      if (seq !== listSeq) return;
      entries = data.entries || [];
      if (!selectedKey && entries.length > 0) {
        openKey(entries[0].key);
      }
    } catch (err) {
      if (seq === listSeq) feedback = { ok: false, text: err.message };
    } finally {
      if (seq === listSeq) loading = false;
    }
  }

  let valSeq = 0;
  async function openKey(key) {
    selectedKey = key;
    confirmingDelete = false;
    feedback = null;
    const seq = ++valSeq;
    loadingVal = true;
    try {
      const data = await fetchKvEntry(agentId, key);
      if (seq !== valSeq) return;
      let pretty = data.value_json ?? '';
      try {
        pretty = JSON.stringify(JSON.parse(pretty), null, 2);
      } catch {
        // leave raw
      }
      editorVal = pretty;
      savedVal = pretty;
    } catch (err) {
      if (seq === valSeq) feedback = { ok: false, text: err.message };
    } finally {
      if (seq === valSeq) loadingVal = false;
    }
  }

  let lastAgentId = null;
  $effect(() => {
    const aid = agentId;
    void prefixFilter;
    void stateVersion;
    if (lastAgentId !== null && lastAgentId !== aid) {
      valSeq += 1;
      selectedKey = '';
      editorVal = '';
      savedVal = '';
      confirmingDelete = false;
      feedback = null;
    }
    lastAgentId = aid;
    loadEntries();
  });

  function formatJson() {
    try {
      editorVal = JSON.stringify(JSON.parse(editorVal), null, 2);
      feedback = null;
    } catch (err) {
      feedback = { ok: false, text: `Invalid JSON: ${err.message}` };
    }
  }

  async function handleSave() {
    if (!selectedKey || saving) return;
    let parsed;
    try {
      parsed = JSON.parse(editorVal);
    } catch (err) {
      feedback = { ok: false, text: `Invalid JSON: ${err.message}` };
      return;
    }
    saving = true;
    feedback = null;
    try {
      const compact = JSON.stringify(parsed);
      await saveKvEntry(agentId, selectedKey, compact);
      savedVal = editorVal;
      feedback = { ok: true, text: `Saved key "${selectedKey}".` };
      loadEntries();
    } catch (err) {
      feedback = { ok: false, text: err.message };
    } finally {
      saving = false;
    }
  }

  async function handleDelete() {
    if (!selectedKey) return;
    const target = selectedKey;
    try {
      await deleteKvEntry(agentId, target);
      selectedKey = '';
      editorVal = '';
      savedVal = '';
      confirmingDelete = false;
      feedback = { ok: true, text: `Deleted key "${target}".` };
      loadEntries();
    } catch (err) {
      feedback = { ok: false, text: err.message };
    }
  }

  async function handleCreateSubmit(e) {
    e.preventDefault();
    const k = newKey.trim();
    if (!k) return;
    try {
      await saveKvEntry(agentId, k, '{}');
      newKey = '';
      creating = false;
      await loadEntries();
      await openKey(k);
    } catch (err) {
      feedback = { ok: false, text: err.message };
    }
  }

  function handleEditorKeydown(e) {
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 's') {
      e.preventDefault();
      handleSave();
    }
  }
</script>

<div class="kv-root">
  <div class="kv-list-pane">
    <div class="kv-bar">
      <label for="inspect-kv-prefix" class="sr-only">Filter KV keys by prefix</label>
      <input
        id="inspect-kv-prefix"
        type="search"
        class="dbg-input kv-prefix"
        value={prefixDraft}
        placeholder="Filter prefix (e.g. memory:)..."
        oninput={handlePrefixInput}
      />
      <button type="button" class="dbg-btn xs" onclick={() => (creating = !creating)}>+ Key</button>
      <button type="button" class="dbg-btn xs" onclick={loadEntries}>Reload</button>
    </div>

    {#if creating}
      <form class="kv-new-form" onsubmit={handleCreateSubmit}>
        <label for="inspect-kv-newkey" class="sr-only">New KV key name</label>
        <input
          id="inspect-kv-newkey"
          type="text"
          class="dbg-input mono"
          bind:value={newKey}
          placeholder="namespace:key"
        />
        <button type="submit" class="dbg-btn xs primary">Create</button>
      </form>
    {/if}

    <div class="kv-table-wrap">
      {#if loading && entries.length === 0}
        <div class="kv-empty mono">Loading KV entries...</div>
      {:else if entries.length === 0}
        <div class="kv-empty mono">No KV entries for {agentId}.</div>
      {:else}
        <table class="dbg-table mono">
          <caption class="sr-only">Agent KV store entries</caption>
          <thead>
            <tr>
              <th scope="col">Key</th>
              <th scope="col">Preview</th>
              <th scope="col" class="num">Size</th>
              <th scope="col">Updated</th>
            </tr>
          </thead>
          <tbody>
            {#each entries as entry (entry.key)}
              <tr
                class:selected={selectedKey === entry.key}
                onclick={() => openKey(entry.key)}
              >
                <td class="kv-key-cell">
                  <button
                    type="button"
                    class="row-select-btn mono"
                    onclick={() => openKey(entry.key)}
                  >
                    {entry.key}
                  </button>
                </td>
                <td class="kv-prev-cell" title={entry.preview}>{entry.preview}</td>
                <td class="num muted">{formatFileSize(entry.value_bytes)}</td>
                <td class="muted nowrap">{formatInspectDateTime(entry.updated_at)}</td>
              </tr>
            {/each}
          </tbody>
        </table>
      {/if}
    </div>
  </div>

  <div class="kv-editor-pane">
    {#if !selectedKey}
      <div class="kv-empty mono">Select a KV key to inspect or edit JSON.</div>
    {:else}
      <div class="kv-bar">
        <strong class="mono kv-title">{selectedKey}{isDirty ? ' *' : ''}</strong>
        <div class="kv-actions">
          <button type="button" class="dbg-btn xs" onclick={formatJson}>Format</button>
          {#if confirmingDelete}
            <button type="button" class="dbg-btn xs danger" onclick={handleDelete}>Confirm Delete</button>
            <button type="button" class="dbg-btn xs" onclick={() => (confirmingDelete = false)}>Cancel</button>
          {:else}
            <button type="button" class="dbg-btn xs" onclick={() => (confirmingDelete = true)}>Delete</button>
          {/if}
          <button
            type="button"
            class="dbg-btn xs primary"
            disabled={saving || loadingVal || !isDirty}
            onclick={handleSave}
          >
            {saving ? 'Saving...' : 'Save'}
          </button>
        </div>
      </div>

      {#if feedback}
        <div
          class="kv-feedback mono"
          class:ok={feedback.ok}
          class:err={!feedback.ok}
          role="status"
          aria-live="polite"
        >
          {feedback.text}
        </div>
      {/if}

      <label for="inspect-kv-editor" class="sr-only">JSON value for {selectedKey}</label>
      <textarea
        id="inspect-kv-editor"
        bind:value={editorVal}
        spellcheck="false"
        class="kv-textarea mono"
        disabled={loadingVal}
        onkeydown={handleEditorKeydown}
      ></textarea>
    {/if}
  </div>
</div>

<style>
  .kv-root {
    display: flex;
    height: 100%;
    min-height: 0;
  }

  .kv-list-pane {
    flex: 1.15;
    min-width: 320px;
    border-right: 1px solid var(--border);
    display: flex;
    flex-direction: column;
    min-height: 0;
  }

  .kv-editor-pane {
    flex: 1;
    min-width: 280px;
    display: flex;
    flex-direction: column;
    min-height: 0;
    background: var(--bg-surface);
  }

  .kv-bar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 6px;
    padding: 6px 10px;
    border-bottom: 1px solid var(--border);
    background: var(--bg-surface);
    flex-shrink: 0;
  }

  .kv-prefix {
    flex: 1;
    min-width: 0;
  }

  .kv-new-form {
    display: flex;
    gap: 6px;
    padding: 6px 10px;
    border-bottom: 1px solid var(--border);
    background: var(--bg-code);
  }

  .kv-new-form input {
    flex: 1;
  }

  .kv-table-wrap {
    flex: 1;
    overflow: auto;
    font-variant-numeric: tabular-nums;
  }

  .kv-key-cell {
    font-weight: 600;
    max-width: 190px;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .kv-prev-cell {
    max-width: 260px;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    color: var(--text-secondary);
  }

  .row-select-btn {
    color: inherit;
    text-align: left;
    font-size: inherit;
    font-weight: inherit;
    padding: 0;
  }

  .kv-title {
    font-size: 12px;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .kv-actions {
    display: flex;
    align-items: center;
    gap: 5px;
    flex-shrink: 0;
  }

  .kv-feedback {
    padding: 5px 10px;
    font-size: 12px;
    border-bottom: 1px solid var(--border);
  }

  .kv-feedback.ok {
    background: var(--ok-soft);
    color: var(--ok);
  }

  .kv-feedback.err {
    background: var(--err-soft);
    color: var(--err);
  }

  .kv-textarea {
    flex: 1;
    width: 100%;
    border: none;
    outline: none;
    resize: none;
    padding: 12px 14px;
    background: var(--bg-code);
    color: var(--text-primary);
    font-size: 12.5px;
    line-height: 1.55;
  }

  .kv-empty {
    padding: 24px 12px;
    text-align: center;
    font-size: 12px;
    color: var(--text-muted);
  }

  @media (max-width: 960px) {
    .kv-root {
      flex-direction: column;
    }

    .kv-list-pane {
      border-right: none;
      border-bottom: 1px solid var(--border);
      max-height: 50%;
    }
  }
</style>
