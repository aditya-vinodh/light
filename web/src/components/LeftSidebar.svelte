<script>
  import { tick } from 'svelte';
  import { cubicOut } from 'svelte/easing';
  import { ContextMenu, DropdownMenu, Dialog, Select, Tooltip } from 'bits-ui';
  import AgentAvatar from './AgentAvatar.svelte';

  function tooltipPop(_node, { duration = 150, x = -6, start = 0.96 } = {}) {
    return {
      duration,
      easing: cubicOut,
      css: (t, u) => {
        const s = start + (1 - start) * t;
        return `opacity:${t};transform:translate3d(${(x * u).toFixed(2)}px,0,0) scale(${s.toFixed(4)});`;
      },
    };
  }

  let {
    agents = [],
    sections = [],
    activeAgentId = 'main',
    workingAgents = {},
    minimized = false,
    onSelectAgent,
    onInspectAgent,
    onOpenSearch,
    onCreateAgent,
    onUpdateAgent,
    onDeleteAgent,
    onReorder,
    onCreateSection,
    onRenameSection,
    onDeleteSection,
    onOpenInspect,
  } = $props();

  // Headless Dialog state for creating an agent or section
  let dialogOpen = $state(false);
  let dialogMode = $state('agent'); // 'agent' | 'section'
  let createName = $state('');
  let createSectionId = $state('');
  let submittingCreate = $state(false);

  // Drag-and-drop state
  let dragKind = $state(null); // null | 'agent' | 'section'
  let dragId = $state(null);
  let dropTarget = $state(null);

  // Collapsible sections (persisted) + context-menu rename
  function loadCollapsedSet() {
    try {
      const raw = JSON.parse(localStorage.getItem('light.collapsedSections') || '[]');
      if (Array.isArray(raw)) return new Set(raw);
    } catch {
      // Ignore storage errors
    }
    return new Set();
  }

  let collapsedSections = $state(loadCollapsedSet());
  let renamingSectionId = $state(null);
  let renameSectionValue = $state('');
  let renameSectionInputEl = $state(null);

  let dialogInputEl = $state(null);

  // Delete agent confirmation dialog
  let deleteDialogOpen = $state(false);
  let agentToDelete = $state(null);
  let deletingAgent = $state(false);

  export function requestDeleteAgent(agent) {
    if (!agent || agents.length <= 1) return;
    agentToDelete = agent;
    deleteDialogOpen = true;
  }

  async function confirmDeleteAgent() {
    if (!agentToDelete || deletingAgent) return;
    deletingAgent = true;
    try {
      await onDeleteAgent?.(agentToDelete.id);
      deleteDialogOpen = false;
      agentToDelete = null;
    } finally {
      deletingAgent = false;
    }
  }

  function toggleSectionCollapsed(secKey) {
    const next = new Set(collapsedSections);
    if (next.has(secKey)) next.delete(secKey);
    else next.add(secKey);
    collapsedSections = next;
    try {
      localStorage.setItem('light.collapsedSections', JSON.stringify([...next]));
    } catch {
      // Ignore storage errors
    }
  }

  async function startRenameSection(sec) {
    renamingSectionId = sec.id;
    renameSectionValue = sec.name;
    await tick();
    renameSectionInputEl?.focus();
    renameSectionInputEl?.select();
  }

  async function commitRenameSection(sec) {
    if (renamingSectionId !== sec.id) return;
    const clean = renameSectionValue.trim();
    renamingSectionId = null;
    if (clean && clean !== sec.name) {
      await onRenameSection(sec.id, clean);
    }
  }

  let pinnedAgents = $derived(agents.filter((a) => a.pinned));
  let unpinnedAgents = $derived(agents.filter((a) => !a.pinned));
  let validSectionIds = $derived(new Set(sections.map((s) => s.id)));

  function agentsInSection(sectionId) {
    return unpinnedAgents.filter((a) => a.section_id === sectionId);
  }

  let unassignedAgents = $derived(
    unpinnedAgents.filter((a) => !a.section_id || !validSectionIds.has(a.section_id)),
  );

  let createSectionLabel = $derived(
    sections.find((s) => s.id === createSectionId)?.name || 'Unassigned',
  );

  export async function openCreateDialog(mode) {
    dialogMode = mode;
    createName = '';
    createSectionId = '';
    dialogOpen = true;
    await tick();
    dialogInputEl?.focus();
  }

  async function submitCreate(e) {
    e.preventDefault();
    const clean = createName.trim();
    if (!clean || submittingCreate) return;
    submittingCreate = true;
    try {
      if (dialogMode === 'agent') {
        await onCreateAgent(clean, createSectionId);
      } else {
        await onCreateSection(clean);
      }
      dialogOpen = false;
      createName = '';
      createSectionId = '';
    } finally {
      submittingCreate = false;
    }
  }

  function cleanPreview(text) {
    if (!text) return 'No messages yet';
    return text.replace(/\s+/g, ' ').trim();
  }

  function isAgentWorking(agentId) {
    return Boolean(workingAgents[agentId]);
  }

  function isAgentUnread(agent) {
    return agent.id !== activeAgentId && Number(agent.unread_count || 0) > 0;
  }

  // --- Drag & Drop Reordering ---
  function startAgentDrag(e, agentId) {
    dragKind = 'agent';
    dragId = agentId;
    e.dataTransfer.effectAllowed = 'move';
    e.dataTransfer.setData('text/plain', `agent:${agentId}`);
  }

  function startSectionDrag(e, sectionId) {
    dragKind = 'section';
    dragId = sectionId;
    e.dataTransfer.effectAllowed = 'move';
    e.dataTransfer.setData('text/plain', `section:${sectionId}`);
  }

  function clearDrag() {
    dragKind = null;
    dragId = null;
    dropTarget = null;
  }

  function onDragOverPinned(e) {
    if (dragKind !== 'agent') return;
    e.preventDefault();
    dropTarget = { kind: 'pinned' };
  }

  function onDragOverAgent(e, agent) {
    if (dragKind !== 'agent' || dragId === agent.id) return;
    e.preventDefault();
    e.stopPropagation();
    const rect = e.currentTarget.getBoundingClientRect();
    const isHorizontal = agent.pinned && !minimized;
    const mid = isHorizontal ? rect.left + rect.width / 2 : rect.top + rect.height / 2;
    const coord = isHorizontal ? e.clientX : e.clientY;
    dropTarget = {
      kind: 'agent',
      id: agent.id,
      position: coord < mid ? 'before' : 'after',
    };
  }

  function onDragOverSection(e, sectionId) {
    if (!dragKind) return;
    if (dragKind === 'section' && dragId === sectionId) return;
    e.preventDefault();
    if (dragKind === 'section') {
      const rect = e.currentTarget.getBoundingClientRect();
      dropTarget = {
        kind: 'section',
        id: sectionId,
        position: e.clientY < rect.top + rect.height / 2 ? 'before' : 'after',
      };
    } else if (dragKind === 'agent') {
      dropTarget = { kind: 'section-drop', id: sectionId };
    }
  }

  async function commitAgentMove(movingId, destPinned, destSectionId, targetId = null, position = 'after') {
    const moving = agents.find((a) => a.id === movingId);
    if (!moving) return;

    const bucket = agents.filter((a) => {
      if (a.id === movingId) return false;
      if (destPinned) return a.pinned;
      if (a.pinned) return false;
      const aSec = validSectionIds.has(a.section_id) ? a.section_id : '';
      return aSec === destSectionId;
    });

    let insertIdx = bucket.length;
    if (targetId) {
      const idx = bucket.findIndex((a) => a.id === targetId);
      if (idx !== -1) {
        insertIdx = position === 'before' ? idx : idx + 1;
      }
    }
    bucket.splice(insertIdx, 0, {
      ...moving,
      pinned: destPinned,
      section_id: destPinned ? moving.section_id : destSectionId,
    });

    const updates = bucket.map((a, index) => ({
      id: a.id,
      pinned: destPinned,
      section_id: destPinned ? a.section_id : destSectionId,
      sort_order: index,
    }));

    await onReorder({ agents: updates });
  }

  async function commitSectionMove(movingSectionId, targetSectionId, position) {
    const rest = sections.filter((s) => s.id !== movingSectionId);
    const moving = sections.find((s) => s.id === movingSectionId);
    if (!moving) return;

    const idx = rest.findIndex((s) => s.id === targetSectionId);
    const insertIdx = idx === -1 ? rest.length : position === 'before' ? idx : idx + 1;
    rest.splice(insertIdx, 0, moving);

    await onReorder({
      sections: rest.map((s, index) => ({ id: s.id, sort_order: index })),
    });
  }

  async function handleDropPinned(e) {
    e.preventDefault();
    if (dragKind !== 'agent' || !dragId) return clearDrag();
    const id = dragId;
    clearDrag();
    await commitAgentMove(id, true, '');
  }

  async function handleDropOnAgent(e, targetAgent) {
    e.preventDefault();
    e.stopPropagation();
    if (dragKind !== 'agent' || !dragId || dragId === targetAgent.id) return clearDrag();
    const id = dragId;
    const pos = dropTarget?.position || 'after';
    const destSection = validSectionIds.has(targetAgent.section_id) ? targetAgent.section_id : '';
    clearDrag();
    await commitAgentMove(id, targetAgent.pinned, destSection, targetAgent.id, pos);
  }

  async function handleDropOnSection(e, sectionId) {
    e.preventDefault();
    e.stopPropagation();
    const kind = dragKind;
    const id = dragId;
    const pos = dropTarget?.position || 'before';
    clearDrag();
    if (!id) return;
    if (kind === 'agent') {
      await commitAgentMove(id, false, sectionId);
    } else if (kind === 'section' && sectionId && id !== sectionId) {
      await commitSectionMove(id, sectionId, pos);
    }
  }
</script>

{#snippet agentContextMenu(agent)}
  <ContextMenu.Portal>
    <ContextMenu.Content class="ui-menu">
      <ContextMenu.Item
        class="ui-menu-item"
        onSelect={() => onUpdateAgent(agent.id, { pinned: !agent.pinned })}
      >
        {agent.pinned ? 'Unpin' : 'Pin to top'}
      </ContextMenu.Item>

      {#if sections.length > 0}
        <ContextMenu.Sub>
          <ContextMenu.SubTrigger class="ui-menu-item">
            <span>Move to</span>
            <svg class="ui-menu-chevron" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <path d="m9 18 6-6-6-6" />
            </svg>
          </ContextMenu.SubTrigger>
          <ContextMenu.Portal>
            <ContextMenu.SubContent class="ui-menu" sideOffset={6}>
              {#each sections as sec (sec.id)}
                <ContextMenu.Item
                  class="ui-menu-item"
                  disabled={!agent.pinned && agent.section_id === sec.id}
                  onSelect={() => onUpdateAgent(agent.id, { pinned: false, section_id: sec.id })}
                >
                  {sec.name}
                </ContextMenu.Item>
              {/each}
              <ContextMenu.Separator class="ui-menu-sep" />
              <ContextMenu.Item
                class="ui-menu-item"
                disabled={!agent.pinned && (!agent.section_id || !validSectionIds.has(agent.section_id))}
                onSelect={() => onUpdateAgent(agent.id, { pinned: false, section_id: '' })}
              >
                Unassigned
              </ContextMenu.Item>
            </ContextMenu.SubContent>
          </ContextMenu.Portal>
        </ContextMenu.Sub>
      {/if}

      <ContextMenu.Separator class="ui-menu-sep" />

      <ContextMenu.Item
        class="ui-menu-item"
        onSelect={() => onInspectAgent(agent.id)}
      >
        Edit name & avatar
      </ContextMenu.Item>

      {#if agents.length > 1}
        <ContextMenu.Item
          class="ui-menu-item danger"
          onSelect={() => requestDeleteAgent(agent)}
        >
          Delete agent
        </ContextMenu.Item>
      {/if}
    </ContextMenu.Content>
  </ContextMenu.Portal>
{/snippet}

{#snippet agentTooltipCard(agent)}
  <Tooltip.Portal>
    <Tooltip.Content forceMount side="right" sideOffset={10} collisionPadding={12}>
      {#snippet child({ wrapperProps, props, open })}
        {#if open}
          <div {...wrapperProps}>
            <div
              {...props}
              class="ui-agent-tooltip"
              in:tooltipPop={{ duration: 160, x: -7, start: 0.96 }}
              out:tooltipPop={{ duration: 110, x: -5, start: 0.97 }}
            >
              <div class="ui-agent-tooltip-head">
                <AgentAvatar
                  avatar={agent.avatar || ''}
                  seed={agent.id}
                  size={18}
                  working={isAgentWorking(agent.id)}
                />
                <span class="ui-agent-tooltip-name">{agent.name}</span>
              </div>
              {#if agent.last_message}
                <p class="ui-agent-tooltip-msg">{agent.last_message}</p>
              {:else}
                <p class="ui-agent-tooltip-msg empty">No messages yet</p>
              {/if}
            </div>
          </div>
        {/if}
      {/snippet}
    </Tooltip.Content>
  </Tooltip.Portal>
{/snippet}

<Tooltip.Provider delayDuration={220}>
  <div class="sidebar-inner" class:minimized>
    {#if !minimized}
      <!-- Top Controls aligned to the exact y=12..50px (38px) ruler line -->
      <div class="sidebar-top">
        <button
          type="button"
          class="top-circle-btn"
          aria-label="Search (Cmd+K)"
          title="Search (Cmd+K)"
          onclick={onOpenSearch}
        >
          <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <circle cx="11" cy="11" r="7" />
            <path d="m20 20-3.5-3.5" />
          </svg>
        </button>

        <DropdownMenu.Root>
          <DropdownMenu.Trigger
            class="top-circle-btn"
            aria-label="New agent or section"
            title="New agent or section"
          >
            <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" aria-hidden="true">
              <path d="M12 5v14M5 12h14" />
            </svg>
          </DropdownMenu.Trigger>
          <DropdownMenu.Portal>
            <DropdownMenu.Content class="ui-menu" sideOffset={8} align="end">
              <DropdownMenu.Item class="ui-menu-item" onSelect={() => openCreateDialog('agent')}>
                New agent
              </DropdownMenu.Item>
              <DropdownMenu.Item class="ui-menu-item" onSelect={() => openCreateDialog('section')}>
                New section
              </DropdownMenu.Item>
            </DropdownMenu.Content>
          </DropdownMenu.Portal>
        </DropdownMenu.Root>
      </div>
    {/if}

    <!-- Minimized Icon-Only Rail -->
    {#if minimized}
      <div class="rail-scroll">
        {#if pinnedAgents.length > 0 || dragKind === 'agent'}
          <div
            class="rail-group"
            class:drop-active={dropTarget?.kind === 'pinned'}
            role="region"
            aria-label="Pinned agents"
            ondragover={onDragOverPinned}
            ondrop={handleDropPinned}
          >
            {#each pinnedAgents as agent (agent.id)}
              <ContextMenu.Root>
                <ContextMenu.Trigger class="ctx-wrap">
                  <Tooltip.Root>
                    <Tooltip.Trigger
                      class="rail-btn"
                      draggable="true"
                      data-selected={agent.id === activeAgentId ? 'true' : 'false'}
                      onclick={() => onSelectAgent(agent.id)}
                      ondragstart={(e) => startAgentDrag(e, agent.id)}
                      ondragover={(e) => onDragOverAgent(e, agent)}
                      ondrop={(e) => handleDropOnAgent(e, agent)}
                      ondragend={clearDrag}
                    >
                      <span class="rail-avatar-wrap">
                        <AgentAvatar
                          avatar={agent.avatar || ''}
                          seed={agent.id}
                          size={34}
                          working={isAgentWorking(agent.id)}
                        />
                        {#if isAgentWorking(agent.id)}
                          <span class="rail-live-dot"></span>
                        {:else if isAgentUnread(agent)}
                          <span class="rail-unread-dot" title="Unread messages"></span>
                        {/if}
                      </span>
                    </Tooltip.Trigger>
                    {@render agentTooltipCard(agent)}
                  </Tooltip.Root>
                </ContextMenu.Trigger>
                {@render agentContextMenu(agent)}
              </ContextMenu.Root>
            {/each}
          </div>
          {#if unpinnedAgents.length > 0}
            <div class="rail-divider"></div>
          {/if}
        {/if}

        {#each sections as sec (sec.id)}
          {@const items = agentsInSection(sec.id)}
          {#if items.length > 0}
            <div
              class="rail-group"
              role="region"
              aria-label={sec.name}
              ondragover={(e) => onDragOverSection(e, sec.id)}
              ondrop={(e) => handleDropOnSection(e, sec.id)}
            >
              {#each items as agent (agent.id)}
                <ContextMenu.Root>
                  <ContextMenu.Trigger class="ctx-wrap">
                    <Tooltip.Root>
                      <Tooltip.Trigger
                        class="rail-btn"
                        draggable="true"
                        data-selected={agent.id === activeAgentId ? 'true' : 'false'}
                        onclick={() => onSelectAgent(agent.id)}
                        ondragstart={(e) => startAgentDrag(e, agent.id)}
                        ondragover={(e) => onDragOverAgent(e, agent)}
                        ondrop={(e) => handleDropOnAgent(e, agent)}
                        ondragend={clearDrag}
                      >
                        <span class="rail-avatar-wrap">
                          <AgentAvatar
                            avatar={agent.avatar || ''}
                            seed={agent.id}
                            size={32}
                            working={isAgentWorking(agent.id)}
                          />
                          {#if isAgentWorking(agent.id)}
                            <span class="rail-live-dot"></span>
                          {:else if isAgentUnread(agent)}
                            <span class="rail-unread-dot" title="Unread messages"></span>
                          {/if}
                        </span>
                      </Tooltip.Trigger>
                      {@render agentTooltipCard(agent)}
                    </Tooltip.Root>
                  </ContextMenu.Trigger>
                  {@render agentContextMenu(agent)}
                </ContextMenu.Root>
              {/each}
            </div>
            <div class="rail-divider"></div>
          {/if}
        {/each}

        {#if unassignedAgents.length > 0}
          <div
            class="rail-group"
            role="region"
            aria-label="Unassigned agents"
            ondragover={(e) => onDragOverSection(e, '')}
            ondrop={(e) => handleDropOnSection(e, '')}
          >
            {#each unassignedAgents as agent (agent.id)}
              <ContextMenu.Root>
                <ContextMenu.Trigger class="ctx-wrap">
                  <Tooltip.Root>
                    <Tooltip.Trigger
                      class="rail-btn"
                      draggable="true"
                      data-selected={agent.id === activeAgentId ? 'true' : 'false'}
                      onclick={() => onSelectAgent(agent.id)}
                      ondragstart={(e) => startAgentDrag(e, agent.id)}
                      ondragover={(e) => onDragOverAgent(e, agent)}
                      ondrop={(e) => handleDropOnAgent(e, agent)}
                      ondragend={clearDrag}
                    >
                      <span class="rail-avatar-wrap">
                        <AgentAvatar
                          avatar={agent.avatar || ''}
                          seed={agent.id}
                          size={32}
                          working={isAgentWorking(agent.id)}
                        />
                        {#if isAgentWorking(agent.id)}
                          <span class="rail-live-dot"></span>
                        {:else if isAgentUnread(agent)}
                          <span class="rail-unread-dot" title="Unread messages"></span>
                        {/if}
                      </span>
                    </Tooltip.Trigger>
                    {@render agentTooltipCard(agent)}
                  </Tooltip.Root>
                </ContextMenu.Trigger>
                {@render agentContextMenu(agent)}
              </ContextMenu.Root>
            {/each}
          </div>
        {/if}
      </div>

      <div class="sidebar-bottom rail-bottom">
        <Tooltip.Root>
          <Tooltip.Trigger
            class="rail-util-btn"
            aria-label="Inspect"
            onclick={onOpenInspect}
          >
            <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <polyline points="16 18 22 12 16 6" />
              <polyline points="8 6 2 12 8 18" />
            </svg>
          </Tooltip.Trigger>
          <Tooltip.Portal>
            <Tooltip.Content forceMount side="right" sideOffset={10}>
              {#snippet child({ wrapperProps, props, open })}
                {#if open}
                  <div {...wrapperProps}>
                    <div
                      {...props}
                      class="ui-tooltip"
                      in:tooltipPop={{ duration: 150, x: -6, start: 0.96 }}
                      out:tooltipPop={{ duration: 100, x: -4, start: 0.97 }}
                    >
                      Inspect
                    </div>
                  </div>
                {/if}
              {/snippet}
            </Tooltip.Content>
          </Tooltip.Portal>
        </Tooltip.Root>
      </div>

    <!-- Expanded Sidebar -->
    {:else}
      <div class="sidebar-scroll">
        <!-- Pinned Agents Area -->
        {#if pinnedAgents.length > 0 || dragKind === 'agent'}
          <div
            class="pinned-zone"
            class:drop-active={dropTarget?.kind === 'pinned'}
            role="region"
            aria-label="Pinned agents"
            ondragover={onDragOverPinned}
            ondrop={handleDropPinned}
          >
            {#if pinnedAgents.length > 0}
              <div class="pinned-grid">
                {#each pinnedAgents as agent (agent.id)}
                  <div
                    class="pinned-item-wrap"
                    class:drop-before={dropTarget?.kind === 'agent' && dropTarget.id === agent.id && dropTarget.position === 'before'}
                    class:drop-after={dropTarget?.kind === 'agent' && dropTarget.id === agent.id && dropTarget.position === 'after'}
                  >
                    <ContextMenu.Root>
                      <ContextMenu.Trigger class="ctx-wrap">
                        <button
                          type="button"
                          draggable="true"
                          class="pinned-tile"
                          class:dragging={dragKind === 'agent' && dragId === agent.id}
                          data-selected={agent.id === activeAgentId ? 'true' : 'false'}
                          onclick={() => onSelectAgent(agent.id)}
                          ondragstart={(e) => startAgentDrag(e, agent.id)}
                          ondragover={(e) => onDragOverAgent(e, agent)}
                          ondrop={(e) => handleDropOnAgent(e, agent)}
                          ondragend={clearDrag}
                        >
                          <span class="pinned-avatar-wrap">
                            <AgentAvatar
                              avatar={agent.avatar || ''}
                              seed={agent.id}
                              size={44}
                              working={isAgentWorking(agent.id)}
                            />
                            {#if isAgentWorking(agent.id)}
                              <span class="pinned-live-dot" title="Working"></span>
                            {:else if isAgentUnread(agent)}
                              <span class="pinned-unread-dot" title="Unread messages"></span>
                            {/if}
                          </span>
                          <span class="pinned-name">{agent.name}</span>
                        </button>
                      </ContextMenu.Trigger>
                      {@render agentContextMenu(agent)}
                    </ContextMenu.Root>
                  </div>
                {/each}
              </div>
            {:else if dragKind === 'agent'}
              <div class="pin-drop-hint">Drop here to pin</div>
            {/if}
          </div>
        {/if}

        <!-- Custom Grouped Sections -->
        {#each sections as sec (sec.id)}
          {@const items = agentsInSection(sec.id)}
          {@const isCollapsed = collapsedSections.has(sec.id)}
          <div
            class="group-section"
            role="region"
            aria-label={sec.name}
            class:sec-drop-before={dropTarget?.kind === 'section' && dropTarget.id === sec.id && dropTarget.position === 'before'}
            class:sec-drop-after={dropTarget?.kind === 'section' && dropTarget.id === sec.id && dropTarget.position === 'after'}
            class:agent-drop-hover={dropTarget?.kind === 'section-drop' && dropTarget.id === sec.id}
            ondragover={(e) => onDragOverSection(e, sec.id)}
            ondrop={(e) => handleDropOnSection(e, sec.id)}
          >
            <ContextMenu.Root>
              <ContextMenu.Trigger class="ctx-wrap">
                {#if renamingSectionId === sec.id}
                  <div class="section-head renaming">
                    <input
                      bind:this={renameSectionInputEl}
                      bind:value={renameSectionValue}
                      type="text"
                      maxlength="48"
                      aria-label={`Rename section ${sec.name}`}
                      class="section-title-input"
                      onblur={() => commitRenameSection(sec)}
                      onkeydown={(e) => {
                        if (e.key === 'Enter') commitRenameSection(sec);
                        if (e.key === 'Escape') renamingSectionId = null;
                      }}
                    />
                  </div>
                {:else}
                  <button
                    type="button"
                    class="section-head-btn"
                    class:dragging={dragKind === 'section' && dragId === sec.id}
                    draggable="true"
                    aria-expanded={!isCollapsed}
                    onclick={() => toggleSectionCollapsed(sec.id)}
                    ondragstart={(e) => startSectionDrag(e, sec.id)}
                    ondragend={clearDrag}
                  >
                    <span class="section-label">{sec.name}</span>
                    <svg
                      class="section-chevron"
                      class:collapsed={isCollapsed}
                      width="13"
                      height="13"
                      viewBox="0 0 24 24"
                      fill="none"
                      stroke="currentColor"
                      stroke-width="2.1"
                      stroke-linecap="round"
                      stroke-linejoin="round"
                      aria-hidden="true"
                    >
                      <path d="m6 9 6 6 6-6" />
                    </svg>
                  </button>
                {/if}
              </ContextMenu.Trigger>
              <ContextMenu.Portal>
                <ContextMenu.Content class="ui-menu">
                  <ContextMenu.Item
                    class="ui-menu-item"
                    onSelect={() => startRenameSection(sec)}
                  >
                    Rename
                  </ContextMenu.Item>
                  <ContextMenu.Separator class="ui-menu-sep" />
                  <ContextMenu.Item
                    class="ui-menu-item danger"
                    onSelect={() => onDeleteSection(sec.id)}
                  >
                    Delete section
                  </ContextMenu.Item>
                </ContextMenu.Content>
              </ContextMenu.Portal>
            </ContextMenu.Root>

            <div class="group-collapse" class:collapsed={isCollapsed} inert={isCollapsed || undefined}>
              <div class="group-collapse-inner">
                <div class="group-list">
                  {#if items.length === 0}
                    <div class="empty-section-hint">Drop agents here</div>
                  {:else}
                    {#each items as agent (agent.id)}
                      <div
                        class="list-item-wrap"
                        class:drop-before={dropTarget?.kind === 'agent' && dropTarget.id === agent.id && dropTarget.position === 'before'}
                        class:drop-after={dropTarget?.kind === 'agent' && dropTarget.id === agent.id && dropTarget.position === 'after'}
                      >
                        <ContextMenu.Root>
                          <ContextMenu.Trigger class="ctx-wrap">
                            <button
                              type="button"
                              draggable="true"
                              class="dir-row"
                              class:dragging={dragKind === 'agent' && dragId === agent.id}
                              data-selected={agent.id === activeAgentId ? 'true' : 'false'}
                              onclick={() => onSelectAgent(agent.id)}
                              ondragstart={(e) => startAgentDrag(e, agent.id)}
                              ondragover={(e) => onDragOverAgent(e, agent)}
                              ondrop={(e) => handleDropOnAgent(e, agent)}
                              ondragend={clearDrag}
                            >
                              <AgentAvatar
                                avatar={agent.avatar || ''}
                                seed={agent.id}
                                size={34}
                                working={isAgentWorking(agent.id)}
                              />
                              <span class="dir-text">
                                <span class="dir-name" class:unread={isAgentUnread(agent)}>{agent.name}</span>
                                <span class="dir-preview">{cleanPreview(agent.last_message)}</span>
                              </span>
                              {#if isAgentWorking(agent.id)}
                                <span class="active-dot" title="Working"></span>
                              {:else if isAgentUnread(agent)}
                                <span class="unread-dot" title="Unread messages"></span>
                              {/if}
                            </button>
                          </ContextMenu.Trigger>
                          {@render agentContextMenu(agent)}
                        </ContextMenu.Root>
                      </div>
                    {/each}
                  {/if}
                </div>
              </div>
            </div>
          </div>
        {/each}

        <!-- Unassigned Agents -->
        {#if unassignedAgents.length > 0 || (sections.length > 0 && dragKind === 'agent')}
          {@const unassignedCollapsed = sections.length > 0 && collapsedSections.has('__unassigned__')}
          <div
            class="group-section"
            role="region"
            aria-label="Unassigned agents"
            class:agent-drop-hover={dropTarget?.kind === 'section-drop' && dropTarget.id === ''}
            ondragover={(e) => onDragOverSection(e, '')}
            ondrop={(e) => handleDropOnSection(e, '')}
          >
            {#if sections.length > 0}
              <button
                type="button"
                class="section-head-btn static"
                aria-expanded={!unassignedCollapsed}
                onclick={() => toggleSectionCollapsed('__unassigned__')}
              >
                <span class="section-label">Unassigned</span>
                <svg
                  class="section-chevron"
                  class:collapsed={unassignedCollapsed}
                  width="13"
                  height="13"
                  viewBox="0 0 24 24"
                  fill="none"
                  stroke="currentColor"
                  stroke-width="2.1"
                  stroke-linecap="round"
                  stroke-linejoin="round"
                  aria-hidden="true"
                >
                  <path d="m6 9 6 6 6-6" />
                </svg>
              </button>
            {/if}

            <div class="group-collapse" class:collapsed={unassignedCollapsed} inert={unassignedCollapsed || undefined}>
              <div class="group-collapse-inner">
                <div class="group-list">
                  {#each unassignedAgents as agent (agent.id)}
                    <div
                      class="list-item-wrap"
                      class:drop-before={dropTarget?.kind === 'agent' && dropTarget.id === agent.id && dropTarget.position === 'before'}
                      class:drop-after={dropTarget?.kind === 'agent' && dropTarget.id === agent.id && dropTarget.position === 'after'}
                    >
                      <ContextMenu.Root>
                        <ContextMenu.Trigger class="ctx-wrap">
                          <button
                            type="button"
                            draggable="true"
                            class="dir-row"
                            class:dragging={dragKind === 'agent' && dragId === agent.id}
                            data-selected={agent.id === activeAgentId ? 'true' : 'false'}
                            onclick={() => onSelectAgent(agent.id)}
                            ondragstart={(e) => startAgentDrag(e, agent.id)}
                            ondragover={(e) => onDragOverAgent(e, agent)}
                            ondrop={(e) => handleDropOnAgent(e, agent)}
                            ondragend={clearDrag}
                          >
                            <AgentAvatar
                              avatar={agent.avatar || ''}
                              seed={agent.id}
                              size={34}
                              working={isAgentWorking(agent.id)}
                            />
                            <span class="dir-text">
                              <span class="dir-name" class:unread={isAgentUnread(agent)}>{agent.name}</span>
                              <span class="dir-preview">{cleanPreview(agent.last_message)}</span>
                            </span>
                            {#if isAgentWorking(agent.id)}
                              <span class="active-dot" title="Working"></span>
                            {:else if isAgentUnread(agent)}
                              <span class="unread-dot" title="Unread messages"></span>
                            {/if}
                          </button>
                        </ContextMenu.Trigger>
                        {@render agentContextMenu(agent)}
                      </ContextMenu.Root>
                    </div>
                  {/each}
                </div>
              </div>
            </div>
          </div>
        {/if}
      </div>

      <div class="sidebar-bottom">
        <button type="button" class="inspect-link" onclick={onOpenInspect}>
          Inspect
        </button>
      </div>
    {/if}
  </div>
</Tooltip.Provider>

<!-- Headless Bits UI Dialog for Creating an Agent or Section -->
<Dialog.Root bind:open={dialogOpen}>
  <Dialog.Portal>
    <Dialog.Overlay class="ui-dialog-overlay" />
    <Dialog.Content class="ui-dialog-content">
      <Dialog.Title class="ui-dialog-title">
        {dialogMode === 'agent' ? 'New agent' : 'New section'}
      </Dialog.Title>

      <form class="dialog-form" onsubmit={submitCreate}>
        <label for="dialog-create-name" class="sr-only">
          {dialogMode === 'agent' ? 'Agent name' : 'Section name'}
        </label>
        <input
          id="dialog-create-name"
          bind:this={dialogInputEl}
          bind:value={createName}
          type="text"
          maxlength="48"
          placeholder={dialogMode === 'agent' ? 'Agent name' : 'Section name'}
          class="dialog-input"
        />

        {#if dialogMode === 'agent' && sections.length > 0}
          <Select.Root type="single" bind:value={createSectionId}>
            <Select.Trigger class="ui-select-trigger" aria-label="Section">
              <span>{createSectionLabel}</span>
              <svg class="ui-menu-chevron" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                <path d="m6 9 6 6 6-6" />
              </svg>
            </Select.Trigger>
            <Select.Portal>
              <Select.Content class="ui-select-content" sideOffset={6}>
                <Select.Viewport>
                  <Select.Item value="" label="Unassigned" class="ui-select-item">
                    {#snippet children({ selected })}
                      <span>Unassigned</span>
                      {#if selected}
                        <svg class="ui-select-check" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                          <path d="M20 6 9 17l-5-5" />
                        </svg>
                      {/if}
                    {/snippet}
                  </Select.Item>
                  {#each sections as sec (sec.id)}
                    <Select.Item value={sec.id} label={sec.name} class="ui-select-item">
                      {#snippet children({ selected })}
                        <span>{sec.name}</span>
                        {#if selected}
                          <svg class="ui-select-check" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                            <path d="M20 6 9 17l-5-5" />
                          </svg>
                        {/if}
                      {/snippet}
                    </Select.Item>
                  {/each}
                </Select.Viewport>
              </Select.Content>
            </Select.Portal>
          </Select.Root>
        {/if}

        <div class="dialog-actions">
          <Dialog.Close class="pill-secondary">Cancel</Dialog.Close>
          <button
            type="submit"
            class="pill-primary"
            disabled={submittingCreate || !createName.trim()}
          >
            Create
          </button>
        </div>
      </form>
    </Dialog.Content>
  </Dialog.Portal>
</Dialog.Root>

<Dialog.Root bind:open={deleteDialogOpen}>
  <Dialog.Portal>
    <Dialog.Overlay class="ui-dialog-overlay" />
    <Dialog.Content class="ui-dialog-content">
      <Dialog.Title class="ui-dialog-title">
        Delete {agentToDelete?.name || 'agent'}?
      </Dialog.Title>

      <div class="dialog-actions delete-actions">
        <Dialog.Close class="pill-secondary">Cancel</Dialog.Close>
        <button
          type="button"
          class="pill-danger"
          disabled={deletingAgent}
          onclick={confirmDeleteAgent}
        >
          Delete
        </button>
      </div>
    </Dialog.Content>
  </Dialog.Portal>
</Dialog.Root>

<style>
  .sidebar-inner {
    height: 100%;
    display: flex;
    flex-direction: column;
    min-width: 0;
  }

  .sidebar-top {
    padding: 12px 14px 8px;
    display: flex;
    align-items: center;
    justify-content: flex-end;
    gap: 8px;
    flex-shrink: 0;
  }

  :global(.top-circle-btn) {
    width: 38px;
    height: 38px;
    border-radius: 9999px;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    background: var(--bg-surface);
    color: var(--text-secondary);
    border: 1px solid var(--border);
    box-shadow: var(--card-shadow);
    cursor: pointer;
    transition: background-color 180ms ease;
  }

  :global(.top-circle-btn:hover),
  :global(.top-circle-btn.active) {
    background: var(--bg-left-hover);
    color: var(--text-primary);
  }

  :global(.ctx-wrap) {
    display: block;
    width: 100%;
  }

  /* Minimized Icon Rail */
  .rail-scroll {
    flex: 1;
    min-height: 0;
    overflow-y: auto;
    padding: 12px 0 14px;
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 8px;
  }

  .rail-group {
    width: 100%;
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 6px;
    padding: 2px 10px;
  }

  .rail-group.drop-active {
    background: var(--accent-soft);
  }

  .rail-divider {
    width: 28px;
    height: 1px;
    background: var(--border-strong);
    flex-shrink: 0;
  }

  :global(.rail-btn) {
    width: 48px;
    height: 48px;
    margin-inline: auto;
    border-radius: 14px;
    display: flex;
    align-items: center;
    justify-content: center;
    background: transparent;
    cursor: pointer;
  }

  @supports (corner-shape: squircle) {
    :global(.rail-btn) {
      corner-shape: squircle;
      border-radius: 20px;
    }
  }

  :global(.rail-btn:hover) {
    background: var(--bg-left-hover);
  }

  :global(.rail-btn[data-selected="true"]) {
    background: var(--bg-left-selected);
  }

  .rail-avatar-wrap {
    position: relative;
    display: inline-flex;
  }

  .rail-live-dot {
    position: absolute;
    right: -2px;
    bottom: -2px;
    width: 8px;
    height: 8px;
    border-radius: 9999px;
    background: var(--accent);
    border: 2px solid var(--bg-left-sidebar);
  }

  .rail-unread-dot {
    position: absolute;
    right: -2px;
    top: -2px;
    width: 9px;
    height: 9px;
    border-radius: 9999px;
    background: var(--accent);
    border: 2px solid var(--bg-left-sidebar);
  }

  .rail-bottom {
    flex-direction: column;
    gap: 6px;
    padding: 10px 0;
    align-items: center;
    justify-content: center;
  }

  :global(.rail-util-btn) {
    width: 36px;
    height: 36px;
    border-radius: 9999px;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    color: var(--text-secondary);
    cursor: pointer;
  }

  :global(.rail-util-btn:hover) {
    background: var(--bg-left-hover);
    color: var(--text-primary);
  }

  :global(.rail-util-btn[data-active="true"]) {
    background: var(--ring0-bg);
    color: var(--ring0-text);
  }

  /* Expanded Directory */
  .sidebar-scroll {
    flex: 1;
    min-height: 0;
    overflow-y: auto;
    padding: 6px 10px 14px;
    display: flex;
    flex-direction: column;
    gap: 14px;
  }

  .pinned-zone {
    border-radius: 16px;
    padding: 4px 2px;
  }

  .pinned-zone.drop-active {
    background: var(--accent-soft);
  }

  .pinned-grid {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(76px, 92px));
    justify-content: center;
    gap: 8px;
  }

  .pinned-item-wrap {
    position: relative;
  }

  .pinned-item-wrap.drop-before::before,
  .pinned-item-wrap.drop-after::after {
    content: '';
    position: absolute;
    top: 8px;
    bottom: 8px;
    width: 2px;
    border-radius: 2px;
    background: var(--accent);
  }

  .pinned-item-wrap.drop-before::before {
    left: -5px;
  }

  .pinned-item-wrap.drop-after::after {
    right: -5px;
  }

  .pinned-tile {
    width: 100%;
    padding: 10px 6px 8px;
    border-radius: 14px;
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 6px;
    background: transparent;
    color: var(--text-primary);
  }

  @supports (corner-shape: squircle) {
    .pinned-tile {
      corner-shape: squircle;
      border-radius: 20px;
    }
  }

  .pinned-tile:hover {
    background: var(--bg-left-hover);
  }

  .pinned-tile[data-selected="true"] {
    background: var(--bg-left-selected);
  }

  .pinned-tile.dragging,
  .dir-row.dragging {
    opacity: 0.45;
  }

  .pinned-avatar-wrap {
    position: relative;
    display: inline-flex;
  }

  .pinned-live-dot {
    position: absolute;
    right: -2px;
    bottom: -1px;
    width: 8px;
    height: 8px;
    border-radius: 9999px;
    background: var(--accent);
    border: 2px solid var(--bg-left-sidebar);
  }

  .pinned-unread-dot {
    position: absolute;
    right: -2px;
    top: -1px;
    width: 9px;
    height: 9px;
    border-radius: 9999px;
    background: var(--accent);
    border: 2px solid var(--bg-left-sidebar);
  }

  .pinned-name {
    font-size: 12px;
    font-weight: 500;
    max-width: 100%;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .pin-drop-hint {
    text-align: center;
    font-size: 12px;
    color: var(--text-muted);
    padding: 12px 8px;
    border-radius: 14px;
    border: 1px dashed var(--border-hover);
  }

  .group-section {
    display: flex;
    flex-direction: column;
    gap: 2px;
    border-radius: 14px;
    position: relative;
  }

  .group-section.agent-drop-hover {
    background: var(--accent-soft);
  }

  .group-section.sec-drop-before::before,
  .group-section.sec-drop-after::after {
    content: '';
    position: absolute;
    left: 6px;
    right: 6px;
    height: 2px;
    border-radius: 2px;
    background: var(--accent);
  }

  .group-section.sec-drop-before::before {
    top: -6px;
  }

  .group-section.sec-drop-after::after {
    bottom: -6px;
  }

  .section-head,
  .section-head-btn {
    width: 100%;
    height: 30px;
    padding: 5px 10px;
    border-radius: 8px;
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
  }

  .section-head.renaming {
    background: var(--bg-left-selected);
  }

  .section-head-btn {
    color: var(--text-muted);
    cursor: pointer;
    user-select: none;
    text-align: left;
  }

  .section-head-btn:hover {
    background: var(--bg-left-hover);
    color: var(--text-primary);
  }

  .section-head-btn.dragging {
    opacity: 0.45;
  }

  .section-chevron {
    flex-shrink: 0;
    opacity: 0;
    transition:
      transform 180ms cubic-bezier(0.22, 1, 0.36, 1),
      opacity 140ms ease;
  }

  .section-head-btn:hover .section-chevron,
  .section-head-btn:focus-visible .section-chevron {
    opacity: 1;
  }

  .section-chevron.collapsed {
    transform: rotate(-90deg);
  }

  .section-label {
    font-size: 13.5px;
    font-weight: 500;
    line-height: 20px;
    color: inherit;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .section-title-input {
    width: 100%;
    height: 20px;
    padding: 0;
    margin: 0;
    border: none;
    outline: none;
    background: transparent;
    color: var(--text-primary);
    font-size: 13.5px;
    font-weight: 500;
    line-height: 20px;
  }

  .group-collapse {
    display: grid;
    grid-template-rows: 1fr;
    opacity: 1;
    transition:
      grid-template-rows 200ms cubic-bezier(0.22, 1, 0.36, 1),
      opacity 160ms ease;
  }

  .group-collapse.collapsed {
    grid-template-rows: 0fr;
    opacity: 0;
  }

  .group-collapse-inner {
    overflow: hidden;
    min-height: 0;
  }

  .group-list {
    display: flex;
    flex-direction: column;
    gap: 2px;
  }

  .empty-section-hint {
    padding: 10px 12px;
    font-size: 12px;
    color: var(--text-muted);
    border-radius: 12px;
    border: 1px dashed var(--border);
    text-align: center;
  }

  .list-item-wrap {
    position: relative;
  }

  .list-item-wrap.drop-before::before,
  .list-item-wrap.drop-after::after {
    content: '';
    position: absolute;
    left: 10px;
    right: 10px;
    height: 2px;
    border-radius: 2px;
    background: var(--accent);
    z-index: 5;
  }

  .list-item-wrap.drop-before::before {
    top: -2px;
  }

  .list-item-wrap.drop-after::after {
    bottom: -2px;
  }

  .dir-row {
    width: 100%;
    padding: 8px 10px;
    border-radius: 13px;
    display: flex;
    align-items: center;
    gap: 11px;
    text-align: left;
    background: transparent;
    color: var(--text-primary);
  }

  @supports (corner-shape: squircle) {
    .dir-row {
      corner-shape: squircle;
      border-radius: 18px;
    }
  }

  .dir-row:hover {
    background: var(--bg-left-hover);
  }

  .dir-row[data-selected="true"] {
    background: var(--bg-left-selected);
  }

  .dir-text {
    flex: 1;
    min-width: 0;
    display: flex;
    flex-direction: column;
    gap: 2px;
  }

  .dir-name {
    font-size: 13.5px;
    font-weight: 500;
    line-height: 1.25;
    color: var(--text-primary);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .dir-preview {
    font-size: 12px;
    line-height: 1.25;
    color: var(--text-muted);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .active-dot {
    width: 6px;
    height: 6px;
    border-radius: 9999px;
    background: var(--accent);
    flex-shrink: 0;
  }

  .unread-dot {
    width: 8px;
    height: 8px;
    border-radius: 9999px;
    background: var(--accent);
    flex-shrink: 0;
  }

  .dir-name.unread {
    font-weight: 600;
    color: var(--text-primary);
  }

  .sidebar-bottom {
    padding: 10px 14px;
    border-top: 1px solid var(--border);
    display: flex;
    align-items: center;
    justify-content: flex-end;
    font-size: 12.5px;
    color: var(--text-secondary);
    flex-shrink: 0;
  }

  .inspect-link {
    padding: 4px 10px;
    border-radius: 9999px;
    font-weight: 500;
    color: var(--text-secondary);
  }

  .inspect-link:hover {
    background: var(--bg-left-hover);
    color: var(--text-primary);
  }

  /* Dialog form layout */
  .dialog-form {
    margin-top: 14px;
    display: flex;
    flex-direction: column;
    gap: 10px;
  }

  .delete-actions {
    margin-top: 20px;
  }

  .dialog-input {
    width: 100%;
    padding: 9px 12px;
    border-radius: 12px;
    border: 1px solid var(--border-strong);
    background: var(--bg-surface-muted);
    color: var(--text-primary);
    font-size: 14px;
    outline: none;
  }

  .dialog-input:focus {
    border-color: var(--border-hover);
  }

  .dialog-actions {
    margin-top: 6px;
    display: flex;
    align-items: center;
    justify-content: flex-end;
    gap: 8px;
  }

  @media (prefers-reduced-motion: reduce) {
    :global(.top-circle-btn),
    .section-chevron,
    .group-collapse {
      transition: none;
    }
  }
</style>
