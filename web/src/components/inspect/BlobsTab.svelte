<script>
  import {
    fetchInspectBlobs,
    fetchBlobText,
    blobUrl,
    formatFileSize,
    formatInspectDateTime,
    formatRelativeTime,
  } from '../../lib/api.js';

  let { stateVersion = 0 } = $props();

  const PAGE_SIZE = 60;

  let blobs = $state([]);
  let totalCount = $state(0);
  let hasMore = $state(false);
  let offset = $state(0);
  let searchDraft = $state('');
  let searchQuery = $state('');
  let loading = $state(false);

  let selected = $state(null);
  let textPreview = $state('');
  let textError = $state('');
  let loadingText = $state(false);
  let copiedId = $state('');

  let searchTimer = null;
  function handleSearchInput(e) {
    searchDraft = e.currentTarget.value;
    clearTimeout(searchTimer);
    searchTimer = setTimeout(() => {
      offset = 0;
      searchQuery = searchDraft.trim();
    }, 180);
  }

  let seqCounter = 0;
  async function loadBlobs(resetOffset = false) {
    if (resetOffset) offset = 0;
    const seq = ++seqCounter;
    loading = true;
    try {
      const data = await fetchInspectBlobs({ q: searchQuery, limit: PAGE_SIZE, offset });
      if (seq !== seqCounter) return;
      blobs = data.blobs || [];
      totalCount = Number(data.total_count || 0);
      hasMore = Boolean(data.has_more);
      if (selected && !blobs.some((b) => b.blob_id === selected.blob_id)) {
        if (blobs.length > 0) {
          selectBlob(blobs[0]);
        } else {
          textSeq += 1;
          selected = null;
          textPreview = '';
          textError = '';
        }
      } else if (!selected && blobs.length > 0) {
        selectBlob(blobs[0]);
      }
    } catch {
      if (seq === seqCounter) blobs = [];
    } finally {
      if (seq === seqCounter) loading = false;
    }
  }

  $effect(() => {
    void searchQuery;
    void offset;
    void stateVersion;
    loadBlobs();
  });

  function isImage(mime) {
    return (mime || '').startsWith('image/');
  }

  function isAudio(mime) {
    return (mime || '').startsWith('audio/');
  }

  function isVideo(mime) {
    return (mime || '').startsWith('video/');
  }

  function isLikelyText(mime) {
    const m = mime || '';
    return (
      m.startsWith('text/') ||
      m.includes('json') ||
      m.includes('xml') ||
      m.includes('javascript') ||
      m.includes('yaml') ||
      m.includes('csv')
    );
  }

  let textSeq = 0;
  async function selectBlob(b) {
    selected = b;
    textPreview = '';
    textError = '';
    if (!b || !isLikelyText(b.mime)) return;

    const seq = ++textSeq;
    loadingText = true;
    try {
      const data = await fetchBlobText(b.blob_id, 1, 250);
      if (seq !== textSeq) return;
      textPreview = data.text ?? '';
    } catch (err) {
      if (seq === textSeq) textError = err.message || 'Not a UTF-8 text blob';
    } finally {
      if (seq === textSeq) loadingText = false;
    }
  }

  async function copyBlobId(id) {
    try {
      await navigator.clipboard.writeText(id);
      copiedId = id;
      setTimeout(() => {
        if (copiedId === id) copiedId = '';
      }, 1200);
    } catch {
      // ignore
    }
  }
</script>

<div class="blb-root">
  <div class="blb-list-pane">
    <div class="blb-bar">
      <label for="inspect-blob-search" class="sr-only">Filter blobs</label>
      <input
        id="inspect-blob-search"
        type="search"
        class="dbg-input blb-search"
        value={searchDraft}
        placeholder="Filter name, mime, or sha256..."
        oninput={handleSearchInput}
      />
      <span class="mono muted blb-count">{totalCount} total</span>
      <button type="button" class="dbg-btn xs" onclick={() => loadBlobs()}>Reload</button>
    </div>

    <div class="blb-table-wrap">
      {#if loading && blobs.length === 0}
        <div class="blb-empty mono">Loading blobs...</div>
      {:else if blobs.length === 0}
        <div class="blb-empty mono">No blobs stored.</div>
      {:else}
        <table class="dbg-table mono">
          <caption class="sr-only">Content-addressed blobs</caption>
          <thead>
            <tr>
              <th scope="col">SHA256</th>
              <th scope="col">Name</th>
              <th scope="col">MIME</th>
              <th scope="col" class="num">Size</th>
              <th scope="col">Gemini Cache</th>
              <th scope="col">Created</th>
            </tr>
          </thead>
          <tbody>
            {#each blobs as b (b.blob_id)}
              <tr
                class:selected={selected?.blob_id === b.blob_id}
                onclick={() => selectBlob(b)}
              >
                <td class="muted nowrap">{b.blob_id.slice(0, 10)}</td>
                <td class="blb-name" title={b.name}>
                  <button type="button" class="row-select-btn mono" onclick={() => selectBlob(b)}>
                    {b.name}
                  </button>
                </td>
                <td class="muted nowrap">{b.mime}</td>
                <td class="num nowrap">{formatFileSize(b.size)}</td>
                <td class="nowrap">
                  {#if b.gemini_cached}
                    <span class="cache-pill ok" title={formatInspectDateTime(b.gemini_expires_at)}>
                      cached ({formatRelativeTime(b.gemini_expires_at)})
                    </span>
                  {:else}
                    <span class="muted">local</span>
                  {/if}
                </td>
                <td class="muted nowrap">{formatInspectDateTime(b.created_at)}</td>
              </tr>
            {/each}
          </tbody>
        </table>
      {/if}
    </div>

    {#if totalCount > PAGE_SIZE}
      <div class="blb-pager mono">
        <button
          type="button"
          class="dbg-btn xs"
          disabled={offset === 0}
          onclick={() => (offset = Math.max(0, offset - PAGE_SIZE))}
        >
          Prev
        </button>
        <span>{offset + 1}-{Math.min(totalCount, offset + blobs.length)} of {totalCount}</span>
        <button
          type="button"
          class="dbg-btn xs"
          disabled={!hasMore}
          onclick={() => (offset = offset + PAGE_SIZE)}
        >
          Next
        </button>
      </div>
    {/if}
  </div>

  <aside class="blb-preview-pane" aria-label="Blob inspector">
    {#if !selected}
      <div class="blb-empty mono">Select a blob to inspect.</div>
    {:else}
      <div class="blb-bar">
        <strong class="mono truncate" title={selected.name}>{selected.name}</strong>
        <div class="blb-actions">
          <button
            type="button"
            class="dbg-btn xs"
            onclick={() => copyBlobId(selected.blob_id)}
          >
            {copiedId === selected.blob_id ? 'Copied' : 'Copy ID'}
          </button>
          <a class="dbg-btn xs primary" href={blobUrl(selected.blob_id, true)} download={selected.name}>
            Download
          </a>
        </div>
      </div>

      <div class="blb-meta mono">
        <div><span>sha256</span><span class="break-all">{selected.blob_id}</span></div>
        <div><span>mime</span><span>{selected.mime}</span></div>
        <div><span>size</span><span>{formatFileSize(selected.size)} ({selected.size} B)</span></div>
        <div>
          <span>gemini</span>
          <span>
            {selected.gemini_cached
              ? `cached until ${formatInspectDateTime(selected.gemini_expires_at)}`
              : 'not cached (lazy upload on tool use)'}
          </span>
        </div>
      </div>

      <div class="blb-viewer">
        {#if isImage(selected.mime)}
          <img class="blb-img" src={blobUrl(selected.blob_id, false)} alt={selected.name} />
        {:else if isAudio(selected.mime)}
          <audio controls src={blobUrl(selected.blob_id, false)} class="blb-media"></audio>
        {:else if isVideo(selected.mime)}
          <video controls src={blobUrl(selected.blob_id, false)} class="blb-media">
            <track kind="captions" />
          </video>
        {:else if isLikelyText(selected.mime)}
          {#if loadingText}
            <div class="blb-empty mono">Reading text preview...</div>
          {:else if textError}
            <div class="blb-empty mono">{textError}</div>
          {:else}
            <pre class="blb-text mono">{textPreview}</pre>
          {/if}
        {:else}
          <div class="blb-empty mono">
            Binary file ({selected.mime}). Use Download or inspect via agent tool.
          </div>
        {/if}
      </div>
    {/if}
  </aside>
</div>

<style>
  .blb-root {
    display: flex;
    height: 100%;
    min-height: 0;
  }

  .blb-list-pane {
    flex: 1.3;
    min-width: 360px;
    border-right: 1px solid var(--border);
    display: flex;
    flex-direction: column;
    min-height: 0;
  }

  .blb-preview-pane {
    width: 380px;
    flex-shrink: 0;
    display: flex;
    flex-direction: column;
    min-height: 0;
    background: var(--bg-surface);
  }

  .blb-bar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 6px 10px;
    border-bottom: 1px solid var(--border);
    background: var(--bg-surface);
    flex-shrink: 0;
  }

  .blb-search {
    flex: 1;
    min-width: 0;
  }

  .blb-count {
    font-size: 11.5px;
    flex-shrink: 0;
  }

  .blb-actions {
    display: flex;
    align-items: center;
    gap: 5px;
    flex-shrink: 0;
  }

  .blb-table-wrap {
    flex: 1;
    overflow: auto;
    font-variant-numeric: tabular-nums;
  }

  .blb-name {
    max-width: 220px;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    font-weight: 500;
  }

  .row-select-btn {
    color: inherit;
    text-align: left;
    font-size: inherit;
    font-weight: inherit;
    padding: 0;
  }

  .cache-pill.ok {
    padding: 1px 5px;
    border-radius: 3px;
    background: var(--ok-soft);
    color: var(--ok);
    font-size: 10.5px;
    font-weight: 600;
  }

  .blb-pager {
    display: flex;
    align-items: center;
    justify-content: space-between;
    padding: 6px 10px;
    border-top: 1px solid var(--border);
    background: var(--bg-code);
    font-size: 11.5px;
    color: var(--text-muted);
    flex-shrink: 0;
  }

  .blb-meta {
    display: flex;
    flex-direction: column;
    gap: 4px;
    padding: 8px 10px;
    border-bottom: 1px solid var(--border);
    font-size: 11.5px;
    flex-shrink: 0;
  }

  .blb-meta > div {
    display: flex;
    gap: 8px;
  }

  .blb-meta > div > span:first-child {
    width: 54px;
    flex-shrink: 0;
    color: var(--text-muted);
  }

  .break-all {
    word-break: break-all;
  }

  .blb-viewer {
    flex: 1;
    min-height: 0;
    overflow: auto;
    background: var(--bg-code);
    display: flex;
    flex-direction: column;
  }

  .blb-img {
    max-width: 100%;
    max-height: 100%;
    object-fit: contain;
    margin: auto;
    padding: 12px;
  }

  .blb-media {
    width: calc(100% - 24px);
    margin: 16px auto;
  }

  .blb-text {
    margin: 0;
    padding: 10px 12px;
    font-size: 11.5px;
    line-height: 1.5;
    white-space: pre-wrap;
    word-break: break-word;
    color: var(--text-primary);
  }

  .blb-empty {
    padding: 24px 12px;
    text-align: center;
    font-size: 12px;
    color: var(--text-muted);
  }

  .truncate {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  @media (max-width: 960px) {
    .blb-root {
      flex-direction: column;
    }

    .blb-list-pane {
      border-right: none;
      border-bottom: 1px solid var(--border);
      max-height: 55%;
    }

    .blb-preview-pane {
      width: 100%;
      flex: 1;
    }
  }
</style>
