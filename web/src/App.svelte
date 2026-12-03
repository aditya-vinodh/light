<script>
  import ChatView from './components/ChatView.svelte';
  import InspectView from './components/InspectView.svelte';
  import {
    fetchAgents,
    createAgent,
    updateAgent,
    deleteAgent,
    reorderAgents,
    createSection,
    renameSection,
    deleteSection,
    setSafeMode,
    subscribeState,
  } from './lib/api.js';

  const BOOT_CACHE_KEY = 'light.bootstrap.v1';

  function readBootCache() {
    try {
      const raw = localStorage.getItem(BOOT_CACHE_KEY);
      if (!raw) return null;
      const parsed = JSON.parse(raw);
      if (!parsed || typeof parsed !== 'object') return null;
      const cachedAgents = Array.isArray(parsed.agents) ? parsed.agents : [];
      const cachedSections = Array.isArray(parsed.sections) ? parsed.sections : [];
      const cachedActive = typeof parsed.activeAgentId === 'string' && parsed.activeAgentId ? parsed.activeAgentId : null;
      return { agents: cachedAgents, sections: cachedSections, activeAgentId: cachedActive };
    } catch {
      return null;
    }
  }

  function writeBootCache(agentList, sectionList, currentAgentId) {
    try {
      if (!Array.isArray(agentList) || agentList.length === 0) return;
      const slimAgents = agentList.map((a) => ({
        id: a.id,
        name: a.name,
        avatar: a.avatar || '',
        pinned: Boolean(a.pinned),
        section_id: a.section_id || '',
        sort_order: a.sort_order ?? 0,
        last_message: a.last_message || '',
        kind: a.kind || 'peer',
        status: a.status || 'idle',
        parent_id: a.parent_id ?? null,
        archived: Boolean(a.archived),
        unread_count: 0,
      }));
      localStorage.setItem(
        BOOT_CACHE_KEY,
        JSON.stringify({
          agents: slimAgents,
          sections: Array.isArray(sectionList) ? sectionList : [],
          activeAgentId: currentAgentId || slimAgents[0].id,
        }),
      );
    } catch {
      // ignore storage quota/privacy errors
    }
  }

  function currentRoute() {
    return window.location.pathname.startsWith('/inspect') ? 'inspect' : 'chat';
  }

  const boot = readBootCache();

  let route = $state(currentRoute());
  let agents = $state(boot?.agents || []);
  let sections = $state(boot?.sections || []);
  let activeAgentId = $state(
    boot?.activeAgentId && boot.agents.some((a) => a.id === boot.activeAgentId)
      ? boot.activeAgentId
      : (boot?.agents?.[0]?.id || 'main'),
  );
  let workingAgents = $state({}); // { [agent_id]: 'working' | 'typing' }
  let safeMode = $state(false);
  let lastError = $state(null);
  let lastErrorAgentId = $state(null);
  let sseConnected = $state(false);
  let stateVersion = $state(0);

  function toWorkingMap(list, fallbackId, fallbackPhase) {
    const map = {};
    if (Array.isArray(list)) {
      for (const item of list) {
        if (item?.agent_id) map[item.agent_id] = item.phase || 'working';
      }
      return map;
    }
    if (fallbackId && fallbackPhase && fallbackPhase !== 'idle') {
      map[fallbackId] = fallbackPhase;
    }
    return map;
  }

  function navigate(next) {
    const path = next === 'inspect' ? '/inspect' : '/';
    if (window.location.pathname !== path) {
      window.history.pushState({}, '', path);
    }
    route = next;
  }

  async function refreshAgents() {
    try {
      const data = await fetchAgents();
      agents = data.agents || [];
      sections = data.sections || [];
      if (!sseConnected) {
        workingAgents = toWorkingMap(data.working_agents, data.working_agent_id, data.working_phase);
        safeMode = Boolean(data.safe_mode);
      }
      if (agents.length > 0 && !agents.some((a) => a.id === activeAgentId)) {
        activeAgentId = agents[0].id;
      }
      writeBootCache(agents, sections, activeAgentId);
    } catch {
      // Server may be restarting; SSE will trigger refresh once reconnected
    }
  }

  $effect(() => {
    if (route === 'inspect') return;
    const totalUnread = agents.reduce(
      (sum, a) => sum + (a.id !== activeAgentId ? Number(a.unread_count || 0) : 0),
      0,
    );
    document.title = totalUnread > 0 ? `(${totalUnread}) Light` : 'Light';
  });

  $effect(() => {
    refreshAgents();

    const onPopState = () => {
      route = currentRoute();
    };
    window.addEventListener('popstate', onPopState);

    const unsubscribe = subscribeState({
      onOpen: () => {
        sseConnected = true;
      },
      onError: () => {
        sseConnected = false;
      },
      onState: (snap) => {
        sseConnected = true;
        workingAgents = toWorkingMap(snap.working_agents, snap.working_agent_id, snap.working_phase);
        safeMode = Boolean(snap.safe_mode);
        lastError = snap.last_error ?? null;
        lastErrorAgentId = snap.last_error_agent_id ?? null;
        if (snap.version !== stateVersion) {
          stateVersion = snap.version;
          refreshAgents();
        }
      },
    });

    return () => {
      window.removeEventListener('popstate', onPopState);
      unsubscribe();
    };
  });

  async function handleCreateAgent(name, sectionId = '') {
    const created = await createAgent(name, sectionId);
    await refreshAgents();
    if (created.id) {
      activeAgentId = created.id;
    }
  }

  async function handleUpdateAgent(id, fields) {
    await updateAgent(id, fields);
    await refreshAgents();
  }

  async function handleDeleteAgent(id) {
    const fallback = agents.find((a) => a.id !== id)?.id || 'main';
    await deleteAgent(id);
    if (activeAgentId === id) {
      activeAgentId = fallback;
    }
    await refreshAgents();
  }

  async function handleReorder(payload) {
    await reorderAgents(payload);
    await refreshAgents();
  }

  async function handleCreateSection(name) {
    await createSection(name);
    await refreshAgents();
  }

  async function handleRenameSection(id, name) {
    await renameSection(id, name);
    await refreshAgents();
  }

  async function handleDeleteSection(id) {
    await deleteSection(id);
    await refreshAgents();
  }

  async function handleToggleSafeMode(enabled) {
    safeMode = enabled;
    await setSafeMode(enabled);
  }
</script>

{#if route === 'inspect'}
  <InspectView
    {agents}
    initialAgentId={activeAgentId}
    {workingAgents}
    {safeMode}
    {sseConnected}
    {stateVersion}
    onToggleSafeMode={handleToggleSafeMode}
    onBackToChat={() => navigate('chat')}
  />
{:else}
  <ChatView
    {agents}
    {sections}
    {activeAgentId}
    {workingAgents}
    {safeMode}
    serverError={lastErrorAgentId === activeAgentId ? lastError : ''}
    {stateVersion}
    onSelectAgent={(id) => {
      activeAgentId = id;
      writeBootCache(agents, sections, id);
    }}
    onCreateAgent={handleCreateAgent}
    onUpdateAgent={handleUpdateAgent}
    onDeleteAgent={handleDeleteAgent}
    onReorder={handleReorder}
    onCreateSection={handleCreateSection}
    onRenameSection={handleRenameSection}
    onDeleteSection={handleDeleteSection}
    onToggleSafeMode={handleToggleSafeMode}
    onOpenInspect={() => navigate('inspect')}
  />
{/if}
