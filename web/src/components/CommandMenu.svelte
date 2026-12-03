<script>
  import { tick } from 'svelte';
  import { Dialog, Command } from 'bits-ui';
  import AgentAvatar from './AgentAvatar.svelte';
  import { searchAll, formatChatTimestamp } from '../lib/api.js';

  let {
    open = $bindable(false),
    agents = [],
    workingAgents = {},
    safeMode = false,
    onSelectAgent,
    onSelectMessage,
    onNewAgent,
    onNewSection,
    onToggleSafeMode,
    onOpenInspect,
  } = $props();

  let query = $state('');
  let searching = $state(false);
  let msgHits = $state([]);
  let fileHits = $state([]);
  let inputEl = $state(null);

  let agentById = $derived(new Map(agents.map((a) => [a.id, a])));
  let trimmed = $derived(query.trim());
  let lowerQuery = $derived(trimmed.toLowerCase());

  let matchedAgents = $derived.by(() => {
    if (!lowerQuery) return agents;
    return agents.filter(
      (a) =>
        a.name.toLowerCase().includes(lowerQuery) ||
        (a.last_message || '').toLowerCase().includes(lowerQuery),
    );
  });

  const quickActions = [
    { id: 'new-agent', label: 'New agent', keywords: 'create add agent bot' },
    { id: 'new-section', label: 'New section', keywords: 'create group folder section' },
    { id: 'inspect', label: 'Open Inspect', keywords: 'inspect console logs debug sql' },
    { id: 'safemode', label: 'Toggle Safe Mode', keywords: 'safe mode bypass lua' },
  ];

  let matchedActions = $derived.by(() => {
    if (!lowerQuery) return [];
    return quickActions.filter(
      (a) =>
        a.label.toLowerCase().includes(lowerQuery) ||
        a.keywords.includes(lowerQuery),
    );
  });

  let hasAnyResult = $derived(
    matchedAgents.length > 0 ||
      msgHits.length > 0 ||
      fileHits.length > 0 ||
      matchedActions.length > 0,
  );

  // Safe FTS5 snippet parser (splits `>>>match<<<` without innerHTML)
  function parseSnippet(raw = '') {
    const clean = raw.replace(/\s+/g, ' ').trim();
    const parts = [];
    let i = 0;
    while (i < clean.length) {
      const start = clean.indexOf('>>>', i);
      if (start === -1) {
        parts.push({ text: clean.slice(i), hit: false });
        break;
      }
      if (start > i) parts.push({ text: clean.slice(i, start), hit: false });
      const end = clean.indexOf('<<<', start + 3);
      if (end === -1) {
        parts.push({ text: clean.slice(start + 3), hit: true });
        break;
      }
      parts.push({ text: clean.slice(start + 3, end), hit: true });
      i = end + 3;
    }
    return parts;
  }

  const queryCache = new Map();

  $effect(() => {
    if (open) {
      queryCache.clear();
      query = '';
      msgHits = [];
      fileHits = [];
      searching = false;
      tick().then(() => inputEl?.focus());
    } else {
      queryCache.clear();
    }
  });

  let searchSeq = 0;
  $effect(() => {
    if (!open) return;
    const q = trimmed;
    if (q.length < 2) {
      msgHits = [];
      fileHits = [];
      searching = false;
      return;
    }

    const cacheKey = q.toLowerCase();
    if (queryCache.has(cacheKey)) {
      const cached = queryCache.get(cacheKey);
      msgHits = cached.messages;
      fileHits = cached.files;
      searching = false;
      return;
    }

    const seq = ++searchSeq;
    const controller = new AbortController();
    searching = true;
    const timer = setTimeout(() => {
      searchAll(q, { signal: controller.signal })
        .then((data) => {
          if (seq !== searchSeq) return;
          const result = {
            messages: data.messages || [],
            files: data.files || [],
          };
          queryCache.set(cacheKey, result);
          msgHits = result.messages;
          fileHits = result.files;
          searching = false;
        })
        .catch((err) => {
          if (err?.name === 'AbortError' || seq !== searchSeq) return;
          searching = false;
        });
    }, 220);

    return () => {
      clearTimeout(timer);
      controller.abort();
    };
  });

  function chooseAgent(id) {
    open = false;
    onSelectAgent?.(id);
  }

  function chooseMessage(agentId, messageId) {
    open = false;
    onSelectMessage?.(agentId, messageId);
  }

  function runAction(id) {
    open = false;
    if (id === 'new-agent') onNewAgent?.();
    else if (id === 'new-section') onNewSection?.();
    else if (id === 'inspect') onOpenInspect?.();
    else if (id === 'safemode') onToggleSafeMode?.(!safeMode);
  }

  function chooseFile(hit) {
    open = false;
    if (navigator.clipboard?.writeText) {
      navigator.clipboard.writeText(hit.path).catch(() => {});
    }
  }
</script>

<Dialog.Root bind:open>
  <Dialog.Portal>
    <Dialog.Overlay class="ui-dialog-overlay" />
    <Dialog.Content class="ui-cmd-dialog" aria-label="Search">
      <Command.Root class="ui-cmd-root" shouldFilter={false}>
        <div class="ui-cmd-input-row">
          <svg class="ui-cmd-search-icon" width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <circle cx="11" cy="11" r="7" />
            <path d="m20 20-3.5-3.5" />
          </svg>
          <Command.Input
            bind:ref={inputEl}
            bind:value={query}
            placeholder="Search agents, conversations, files..."
            class="ui-cmd-input"
          />
          <span class="ui-cmd-kbd">Esc</span>
        </div>

        <Command.List class="ui-cmd-list">
          <Command.Viewport>
            {#if matchedAgents.length > 0}
              <Command.Group class="ui-cmd-group">
                <Command.GroupHeading class="ui-cmd-heading">Agents</Command.GroupHeading>
                <Command.GroupItems>
                  {#each matchedAgents as agent (agent.id)}
                    <Command.Item
                      value={`agent:${agent.id}`}
                      class="ui-cmd-item"
                      onSelect={() => chooseAgent(agent.id)}
                    >
                      <AgentAvatar
                        avatar={agent.avatar || ''}
                        seed={agent.id}
                        size={26}
                        working={Boolean(workingAgents[agent.id])}
                      />
                      <span class="ui-cmd-item-main">
                        <span class="ui-cmd-title">{agent.name}</span>
                      </span>
                      {#if workingAgents[agent.id]}
                        <span class="ui-cmd-dot" title="Working"></span>
                      {/if}
                    </Command.Item>
                  {/each}
                </Command.GroupItems>
              </Command.Group>
            {/if}

            {#if msgHits.length > 0}
              <Command.Group class="ui-cmd-group">
                <Command.GroupHeading class="ui-cmd-heading">Conversations</Command.GroupHeading>
                <Command.GroupItems>
                  {#each msgHits as hit (hit.id)}
                    {@const ag = agentById.get(hit.agent_id) || { id: hit.agent_id, name: hit.agent_id, avatar: '' }}
                    <Command.Item
                      value={`msg:${hit.id}`}
                      class="ui-cmd-item"
                      onSelect={() => chooseMessage(hit.agent_id, hit.id)}
                    >
                      <AgentAvatar avatar={ag.avatar || ''} seed={ag.id} size={24} />
                      <span class="ui-cmd-item-main">
                        <span class="ui-cmd-item-top">
                          <span class="ui-cmd-title">{ag.name}</span>
                          <span class="ui-cmd-meta">{formatChatTimestamp(hit.created_at)}</span>
                        </span>
                        <span class="ui-cmd-snippet">
                          {#each parseSnippet(hit.content) as seg, idx (idx)}
                            {#if seg.hit}
                              <mark class="ui-cmd-hit">{seg.text}</mark>
                            {:else}
                              {seg.text}
                            {/if}
                          {/each}
                        </span>
                      </span>
                    </Command.Item>
                  {/each}
                </Command.GroupItems>
              </Command.Group>
            {/if}

            {#if fileHits.length > 0}
              <Command.Group class="ui-cmd-group">
                <Command.GroupHeading class="ui-cmd-heading">Files</Command.GroupHeading>
                <Command.GroupItems>
                  {#each fileHits as file (file.path)}
                    <Command.Item
                      value={`file:${file.path}`}
                      class="ui-cmd-item"
                      onSelect={() => chooseFile(file)}
                    >
                      <span class="ui-cmd-icon-box" aria-hidden="true">
                        <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
                          <path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8Z" />
                          <path d="M14 2v6h6" />
                        </svg>
                      </span>
                      <span class="ui-cmd-item-main">
                        <span class="ui-cmd-title">{file.path}</span>
                        {#if file.snippet}
                          <span class="ui-cmd-snippet">
                            {#each parseSnippet(file.snippet) as seg, idx (idx)}
                              {#if seg.hit}
                                <mark class="ui-cmd-hit">{seg.text}</mark>
                              {:else}
                                {seg.text}
                              {/if}
                            {/each}
                          </span>
                        {/if}
                      </span>
                    </Command.Item>
                  {/each}
                </Command.GroupItems>
              </Command.Group>
            {/if}

            {#if matchedActions.length > 0}
              <Command.Group class="ui-cmd-group">
                <Command.GroupHeading class="ui-cmd-heading">Actions</Command.GroupHeading>
                <Command.GroupItems>
                  {#each matchedActions as act (act.id)}
                    <Command.Item
                      value={`act:${act.id}`}
                      class="ui-cmd-item"
                      onSelect={() => runAction(act.id)}
                    >
                      <span class="ui-cmd-icon-box" aria-hidden="true">
                        <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
                          <path d="M5 12h14" />
                          <path d="m12 5 7 7-7 7" />
                        </svg>
                      </span>
                      <span class="ui-cmd-title">{act.label}</span>
                    </Command.Item>
                  {/each}
                </Command.GroupItems>
              </Command.Group>
            {/if}

            {#if !hasAnyResult && trimmed}
              <div class="ui-cmd-empty">
                {searching ? 'Searching...' : `No results for "${trimmed}"`}
              </div>
            {/if}
          </Command.Viewport>
        </Command.List>
      </Command.Root>
    </Dialog.Content>
  </Dialog.Portal>
</Dialog.Root>
