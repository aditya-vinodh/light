<script>
  import {
    fetchWorkspaceFiles,
    fetchWorkspaceFile,
    saveWorkspaceFile,
    deleteWorkspaceFile,
    formatFileSize,
    formatInspectDateTime,
  } from '../../lib/api.js';

  let { agentId = 'main', stateVersion = 0 } = $props();

  let files = $state([]);
  let hits = $state([]);
  let searchDraft = $state('');
  let searchQuery = $state('');
  let loadingList = $state(false);

  let selectedPath = $state('');
  let editorContent = $state('');
  let savedContent = $state('');
  let loadingFile = $state(false);
  let saving = $state(false);
  let confirmingDelete = $state(false);
  let feedback = $state(null);

  let creating = $state(false);
  let newPath = $state('');

  let isDirty = $derived(selectedPath !== '' && editorContent !== savedContent);
  let privateFiles = $derived(files.filter((f) => f.scope === 'private'));
  let sharedFiles = $derived(files.filter((f) => f.scope === 'shared'));

  let searchTimer = null;
  function handleSearchInput(e) {
    searchDraft = e.currentTarget.value;
    clearTimeout(searchTimer);
    searchTimer = setTimeout(() => {
      searchQuery = searchDraft.trim();
    }, 180);
  }

  let listSeq = 0;
  async function loadList() {
    const seq = ++listSeq;
    loadingList = true;
    try {
      const data = await fetchWorkspaceFiles(agentId, searchQuery);
      if (seq !== listSeq) return;
      files = data.files || [];
      hits = data.hits || [];
      if (selectedPath && !files.some((f) => f.path === selectedPath) && !isDirty) {
        selectedPath = '';
        editorContent = '';
        savedContent = '';
      }
      if (!selectedPath && files.length > 0) {
        openFile(files[0].path);
      }
    } catch (err) {
      if (seq === listSeq) feedback = { ok: false, text: err.message };
    } finally {
      if (seq === listSeq) loadingList = false;
    }
  }

  let fileSeq = 0;
  async function openFile(path) {
    if (!path) return;
    selectedPath = path;
    confirmingDelete = false;
    feedback = null;
    const seq = ++fileSeq;
    loadingFile = true;
    try {
      const data = await fetchWorkspaceFile(agentId, path);
      if (seq !== fileSeq) return;
      editorContent = data.content ?? '';
      savedContent = editorContent;
    } catch (err) {
      if (seq !== fileSeq) return;
      editorContent = '';
      savedContent = '';
      feedback = { ok: false, text: err.message };
    } finally {
      if (seq === fileSeq) loadingFile = false;
    }
  }

  let lastAgentId = null;
  $effect(() => {
    const aid = agentId;
    void searchQuery;
    void stateVersion;
    if (lastAgentId !== null && lastAgentId !== aid) {
      fileSeq += 1;
      selectedPath = '';
      editorContent = '';
      savedContent = '';
      confirmingDelete = false;
      feedback = null;
    }
    lastAgentId = aid;
    loadList();
  });

  async function handleSave() {
    if (!selectedPath || saving) return;
    saving = true;
    feedback = null;
    try {
      await saveWorkspaceFile(agentId, selectedPath, editorContent);
      savedContent = editorContent;
      feedback = { ok: true, text: `Saved ${selectedPath} (re-indexed FTS).` };
      loadList();
    } catch (err) {
      feedback = { ok: false, text: err.message };
    } finally {
      saving = false;
    }
  }

  async function handleDelete() {
    if (!selectedPath) return;
    const target = selectedPath;
    try {
      await deleteWorkspaceFile(agentId, target);
      selectedPath = '';
      editorContent = '';
      savedContent = '';
      confirmingDelete = false;
      feedback = { ok: true, text: `Deleted ${target}.` };
      loadList();
    } catch (err) {
      feedback = { ok: false, text: err.message };
    }
  }

  async function handleCreateSubmit(e) {
    e.preventDefault();
    const p = newPath.trim();
    if (!p) return;
    try {
      await saveWorkspaceFile(agentId, p, '');
      newPath = '';
      creating = false;
      await loadList();
      await openFile(p);
      feedback = { ok: true, text: `Created ${p}.` };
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

<div class="mem-root">
  <div class="mem-sidebar">
    <div class="mem-side-bar">
      <label for="inspect-mem-search" class="sr-only">Search workspace files</label>
      <input
        id="inspect-mem-search"
        type="search"
        class="dbg-input mem-search"
        value={searchDraft}
        placeholder="Search memory FTS..."
        oninput={handleSearchInput}
      />
      <button type="button" class="dbg-btn xs" onclick={() => (creating = !creating)}>
        + New
      </button>
    </div>

    {#if creating}
      <form class="mem-new-form" onsubmit={handleCreateSubmit}>
        <label for="inspect-mem-newpath" class="sr-only">New workspace file path</label>
        <input
          id="inspect-mem-newpath"
          type="text"
          class="dbg-input mono"
          bind:value={newPath}
          placeholder="notes.md or shared/doc.md"
        />
        <button type="submit" class="dbg-btn xs primary">Create</button>
      </form>
    {/if}

    <div class="mem-tree">
      {#if searchQuery && hits.length > 0}
        <div class="mem-group-label mono">FTS Matches ({hits.length})</div>
        {#each hits as hit (hit.path)}
          {@const cleanPath = hit.path.startsWith(`${agentId}/`) ? hit.path.slice(agentId.length + 1) : hit.path}
          <button
            type="button"
            class="mem-hit mono"
            class:selected={selectedPath === cleanPath}
            onclick={() => openFile(cleanPath)}
          >
            <span class="mem-hit-path">{cleanPath}</span>
            <span class="mem-hit-snip">{hit.snippet}</span>
          </button>
        {/each}
      {/if}

      <div class="mem-group-label mono">Private ({privateFiles.length})</div>
      {#if loadingList && files.length === 0}
        <div class="mem-empty mono">Loading...</div>
      {:else if privateFiles.length === 0}
        <div class="mem-empty mono">No private files.</div>
      {:else}
        {#each privateFiles as f (f.path)}
          <button
            type="button"
            class="mem-file-row mono"
            class:selected={selectedPath === f.path}
            onclick={() => openFile(f.path)}
          >
            <span class="truncate" title={f.path}>{f.path}</span>
            <span class="mem-size">{formatFileSize(f.size)}</span>
          </button>
        {/each}
      {/if}

      <div class="mem-group-label mono">Shared ({sharedFiles.length})</div>
      {#if sharedFiles.length === 0}
        <div class="mem-empty mono">No shared/ files.</div>
      {:else}
        {#each sharedFiles as f (f.path)}
          <button
            type="button"
            class="mem-file-row mono"
            class:selected={selectedPath === f.path}
            onclick={() => openFile(f.path)}
          >
            <span class="truncate" title={f.path}>{f.path}</span>
            <span class="mem-size">{formatFileSize(f.size)}</span>
          </button>
        {/each}
      {/if}
    </div>
  </div>

  <div class="mem-editor-pane">
    {#if !selectedPath}
      <div class="mem-empty mono">Select or create a workspace file.</div>
    {:else}
      {@const meta = files.find((f) => f.path === selectedPath)}
      <div class="mem-ed-bar">
        <div class="mem-ed-title mono">
          <strong>{selectedPath}{isDirty ? ' *' : ''}</strong>
          {#if meta}
            <span class="mem-muted">{formatFileSize(meta.size)} · {formatInspectDateTime(meta.mtime)}</span>
          {/if}
        </div>
        <div class="mem-ed-actions">
          {#if confirmingDelete}
            <button type="button" class="dbg-btn xs danger" onclick={handleDelete}>Confirm Delete</button>
            <button type="button" class="dbg-btn xs" onclick={() => (confirmingDelete = false)}>Cancel</button>
          {:else}
            <button type="button" class="dbg-btn xs" onclick={() => (confirmingDelete = true)}>Delete</button>
          {/if}
          <button
            type="button"
            class="dbg-btn xs primary"
            disabled={saving || loadingFile || !isDirty}
            onclick={handleSave}
          >
            {saving ? 'Saving...' : 'Save'}
          </button>
        </div>
      </div>

      {#if feedback}
        <div
          class="mem-feedback mono"
          class:ok={feedback.ok}
          class:err={!feedback.ok}
          role="status"
          aria-live="polite"
        >
          {feedback.text}
        </div>
      {/if}

      <label for="inspect-mem-editor" class="sr-only">Edit {selectedPath}</label>
      <textarea
        id="inspect-mem-editor"
        bind:value={editorContent}
        spellcheck="false"
        class="mem-textarea mono"
        disabled={loadingFile}
        onkeydown={handleEditorKeydown}
      ></textarea>
    {/if}
  </div>
</div>

<style>
  .mem-root {
    display: flex;
    height: 100%;
    min-height: 0;
  }

  .mem-sidebar {
    width: 280px;
    flex-shrink: 0;
    border-right: 1px solid var(--border);
    background: var(--bg-surface);
    display: flex;
    flex-direction: column;
    min-height: 0;
  }

  .mem-side-bar {
    display: flex;
    align-items: center;
    gap: 6px;
    padding: 6px 8px;
    border-bottom: 1px solid var(--border);
    flex-shrink: 0;
  }

  .mem-search {
    flex: 1;
    min-width: 0;
  }

  .mem-new-form {
    display: flex;
    gap: 4px;
    padding: 6px 8px;
    border-bottom: 1px solid var(--border);
    background: var(--bg-code);
    flex-shrink: 0;
  }

  .mem-new-form input {
    flex: 1;
    min-width: 0;
  }

  .mem-tree {
    flex: 1;
    overflow-y: auto;
    font-variant-numeric: tabular-nums;
  }

  .mem-group-label {
    padding: 6px 10px 4px;
    font-size: 10.5px;
    font-weight: 700;
    text-transform: uppercase;
    letter-spacing: 0.04em;
    color: var(--text-muted);
    background: var(--bg-code);
    border-bottom: 1px solid var(--border);
  }

  .mem-file-row {
    width: 100%;
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 5px 10px;
    font-size: 12px;
    color: var(--text-primary);
    border-bottom: 1px solid var(--border);
    text-align: left;
  }

  .mem-file-row:hover,
  .mem-hit:hover {
    background: var(--bg-left-hover);
  }

  .mem-file-row.selected,
  .mem-hit.selected {
    background: var(--accent-soft);
  }

  .mem-size {
    color: var(--text-muted);
    font-size: 11px;
    flex-shrink: 0;
  }

  .mem-hit {
    width: 100%;
    display: flex;
    flex-direction: column;
    gap: 2px;
    padding: 6px 10px;
    text-align: left;
    border-bottom: 1px solid var(--border);
    font-size: 11.5px;
  }

  .mem-hit-path {
    color: var(--accent);
    font-weight: 600;
  }

  .mem-hit-snip {
    color: var(--text-secondary);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .mem-editor-pane {
    flex: 1;
    min-width: 0;
    min-height: 0;
    display: flex;
    flex-direction: column;
  }

  .mem-ed-bar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 6px 10px;
    border-bottom: 1px solid var(--border);
    background: var(--bg-surface);
    flex-shrink: 0;
  }

  .mem-ed-title {
    display: flex;
    align-items: center;
    gap: 8px;
    font-size: 12px;
    min-width: 0;
  }

  .mem-muted {
    color: var(--text-muted);
    font-size: 11.5px;
  }

  .mem-ed-actions {
    display: flex;
    align-items: center;
    gap: 6px;
  }

  .mem-feedback {
    padding: 5px 10px;
    font-size: 12px;
    border-bottom: 1px solid var(--border);
    flex-shrink: 0;
  }

  .mem-feedback.ok {
    background: var(--ok-soft);
    color: var(--ok);
  }

  .mem-feedback.err {
    background: var(--err-soft);
    color: var(--err);
  }

  .mem-textarea {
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

  .mem-empty {
    padding: 18px 10px;
    text-align: center;
    font-size: 12px;
    color: var(--text-muted);
  }

  .truncate {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
</style>
