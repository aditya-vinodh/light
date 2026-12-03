<script>
  import { tick, untrack } from 'svelte';
  import AgentAvatar from './AgentAvatar.svelte';
  import LeftSidebar from './LeftSidebar.svelte';
  import CommandMenu from './CommandMenu.svelte';
  import EmojiReactionMenu from './EmojiReactionMenu.svelte';
  import QuestionCard from './QuestionCard.svelte';
  import {
    AVATAR_SHAPES,
    AVATAR_COLORS,
    makePresetAvatar,
    resolveAvatar,
    resizeAvatarFile,
  } from '../lib/avatars.js';
  import { loadPinnedEmojis, savePinnedEmojis } from '../lib/emojis.js';
  import {
    fetchMessages,
    fetchReactions,
    markAgentRead,
    uploadBlob,
    blobUrl,
    formatFileSize,
    sendChat,
    toggleReaction,
    answerQuestion,
    retryChat,
    shouldShowTimestamp,
    formatChatTimestamp,
  } from '../lib/api.js';

  let {
    agents = [],
    sections = [],
    activeAgentId = 'main',
    workingAgents = {},
    safeMode = false,
    serverError = '',
    stateVersion = 0,
    onSelectAgent,
    onCreateAgent,
    onUpdateAgent,
    onDeleteAgent,
    onReorder,
    onCreateSection,
    onRenameSection,
    onDeleteSection,
    onToggleSafeMode,
    onOpenInspect,
  } = $props();

  const PAGE_SIZE = 40;

  function loadStoredWidth(key, fallback, min, max) {
    try {
      const n = Number(localStorage.getItem(key));
      if (Number.isFinite(n) && n >= min && n <= max) return n;
    } catch {
      // Ignore storage errors
    }
    return fallback;
  }

  let messages = $state([]);
  let hasMore = $state(false);
  let hasNewer = $state(false);
  let loadingMessages = $state(true);
  let streamReady = $state(false);
  let loadingOlder = $state(false);
  let loadingNewer = $state(false);
  let highlightedMsgId = $state(null);
  let showScrollBottom = $state(false);
  let hasComposerInput = $state(false);
  let attachments = $state([]); // { localId, name, mime, size, blob_id, previewUrl, uploading }
  let dragDepth = $state(0);
  let lightboxImage = $state(null); // { url, name, downloadUrl } | null
  let replyingTo = $state(null); // { id, role, text } | null
  let pinnedEmojis = $state(loadPinnedEmojis());
  let openActionMsgId = $state(null);
  let copiedMsgId = $state(null);
  let stampedKeys = $state({});
  let selectionQuote = $state(null); // { event_id, text, x, y } | null
  let pendingMessages = $state([]); // optimistic user messages until synced from SQLite
  let chatError = $state('');
  let retrying = $state(false);

  let displayedError = $derived(chatError || serverError || '');

  let latestOpenQuestionId = $derived.by(() => {
    for (let i = messages.length - 1; i >= 0; i--) {
      const m = messages[i];
      if (m.kind === 'question' && m.card && !m.card.answer) {
        return m.id;
      }
    }
    return null;
  });

  const RAIL_WIDTH = 72;

  function loadStoredBool(key, fallback) {
    try {
      const v = localStorage.getItem(key);
      if (v === 'true') return true;
      if (v === 'false') return false;
    } catch {
      // Ignore storage errors
    }
    return fallback;
  }

  // Left sidebar: always visible, drags cleanly into minimized icon-only rail (72px)
  // Right sidebar: collapsible & resizable
  let leftMinimized = $state(
    loadStoredBool('light.leftMinimized', typeof window !== 'undefined' ? window.innerWidth < 768 : false),
  );
  let leftWidth = $state(loadStoredWidth('light.leftWidth', 276, 210, 420));
  let panelOpen = $state(false);
  let rightWidth = $state(loadStoredWidth('light.rightWidth', 312, 260, 440));
  let resizingSide = $state(null); // null | 'left' | 'right'
  let commandOpen = $state(false);
  let sidebarRef = $state(null);

  // Right side panel (Name & Avatar only)
  let renameValue = $state('');
  let avatarTab = $state('shapes'); // 'shapes' | 'upload'
  let savingProfile = $state(false);
  let avatarError = $state('');

  let chatStreamEl = $state(null);
  let fileInputEl = $state(null);
  let avatarUploadEl = $state(null);
  let composerBoxEl = $state(null);
  let composerEl = $state(null);
  let renameInputEl = $state(null);
  let pillTextEl = $state(null);
  let pillTextWidth = $state(null);
  let savedRange = null;
  let copyTimer = null;

  let foundActiveAgent = $derived(agents.find((a) => a.id === activeAgentId) || null);
  let hasActiveAgent = $derived(foundActiveAgent !== null);
  let activeAgent = $derived(
    foundActiveAgent || { id: activeAgentId, name: '', avatar: '' },
  );

  let resolvedActiveAvatar = $derived(resolveAvatar(activeAgent.avatar, activeAgent.id));
  let defaultResolvedAvatar = $derived(resolveAvatar('', activeAgent.id));
  let currentShapeId = $derived(
    resolvedActiveAvatar.kind === 'preset'
      ? resolvedActiveAvatar.shape.id
      : defaultResolvedAvatar.shape.id,
  );
  let currentColorId = $derived(
    resolvedActiveAvatar.kind === 'preset'
      ? resolvedActiveAvatar.color.id
      : defaultResolvedAvatar.color.id,
  );

  let isActiveBusy = $derived(Boolean(workingAgents[activeAgentId]));
  let isTyping = $derived(workingAgents[activeAgentId] === 'typing');
  let isWorking = $derived(isActiveBusy && !isTyping);
  let uploadingAttachments = $derived(attachments.some((a) => a.uploading));
  let readyAttachments = $derived(attachments.filter((a) => !a.uploading && a.blob_id));

  function isRasterImage(mime) {
    return typeof mime === 'string' && mime.startsWith('image/') && mime !== 'image/svg+xml';
  }

  function fileExtLabel(name, mime) {
    const dot = (name || '').lastIndexOf('.');
    if (dot > 0 && dot < name.length - 1) {
      return name.slice(dot + 1, dot + 6).toUpperCase();
    }
    if (mime === 'application/pdf') return 'PDF';
    if (mime?.startsWith('audio/')) return 'AUDIO';
    if (mime?.startsWith('video/')) return 'VIDEO';
    return 'FILE';
  }

  let displayedMessages = $derived.by(() => {
    const activePending = pendingMessages.filter((pm) => {
      if (pm.agentId !== activeAgentId) return false;
      if (pm.serverId != null && messages.some((m) => m.id === pm.serverId)) return false;
      return !messages.some(
        (m) =>
          m.role === 'user' &&
          m.text === pm.text &&
          (m.attachments?.length || 0) === (pm.attachments?.length || 0) &&
          Math.abs(m.created_at - pm.created_at) < 30,
      );
    });
    if (activePending.length === 0) return messages;
    return [
      ...messages,
      ...activePending.map((pm) => ({
        id: `pending-${pm.requestId}`,
        role: 'user',
        text: pm.text,
        created_at: pm.created_at,
        reply_to: pm.reply_to || null,
        quotes: pm.quotes || [],
        attachments: pm.attachments || [],
        reactions: [],
      })),
    ];
  });

  function triggerStamp(msgId, emoji) {
    const key = `${msgId}:${emoji}`;
    stampedKeys = { ...stampedKeys, [key]: true };
    setTimeout(() => {
      if (stampedKeys[key]) {
        const next = { ...stampedKeys };
        delete next[key];
        stampedKeys = next;
      }
    }, 380);
  }

  function reactionsSignature(rxList) {
    if (!rxList || rxList.length === 0) return '';
    return rxList.map((r) => `${r.emoji}:${(r.actors || []).join(',')}`).join('|');
  }

  function applyReactionsMap(rxItems, minId, maxId) {
    if (!Array.isArray(rxItems) || messages.length === 0) return;
    const byId = new Map();
    for (const item of rxItems) {
      byId.set(item.event_id, item.reactions || []);
    }
    let changed = false;
    const next = messages.map((m) => {
      if (typeof m.id !== 'number' || m.id < minId || m.id > maxId) return m;
      const incomingRx = byId.get(m.id) || [];
      if (reactionsSignature(m.reactions) === reactionsSignature(incomingRx)) return m;
      const existingEmojis = new Set((m.reactions || []).map((r) => r.emoji));
      for (const rx of incomingRx) {
        if (!existingEmojis.has(rx.emoji)) {
          triggerStamp(m.id, rx.emoji);
        }
      }
      changed = true;
      return { ...m, reactions: incomingRx };
    });
    if (changed) {
      messages = next;
    }
  }

  function applyAnswersMap(answerItems) {
    if (!Array.isArray(answerItems) || answerItems.length === 0 || messages.length === 0) return;
    const byId = new Map();
    for (const item of answerItems) {
      byId.set(item.question_id, item.answer);
    }
    let changed = false;
    const next = messages.map((m) => {
      if (m.kind !== 'question' || !m.card) return m;
      const incomingAns = byId.get(m.id);
      if (!incomingAns) return m;
      if (m.card.answer) return m;
      changed = true;
      return { ...m, card: { ...m.card, answer: incomingAns } };
    });
    if (changed) {
      messages = next;
    }
  }

  async function handleAnswerQuestion(msg, selected, otherText) {
    if (!msg || typeof msg.id !== 'number' || !msg.card || msg.card.answer) return;
    const targetAgent = activeAgentId;
    const qid = msg.id;
    const optimisticAnswer = {
      selected,
      other_text: otherText || '',
      created_at: Math.floor(Date.now() / 1000),
    };

    messages = messages.map((m) =>
      m.id === qid && m.card ? { ...m, card: { ...m.card, answer: optimisticAnswer } } : m,
    );
    chatError = '';

    try {
      await answerQuestion(targetAgent, qid, selected, otherText);
    } catch (err) {
      chatError = err.message || 'Could not submit answer';
      // Revert optimistic answer if request failed
      messages = messages.map((m) =>
        m.id === qid && m.card ? { ...m, card: { ...m.card, answer: null } } : m,
      );
    }
  }

  async function handleRetryTurn() {
    if (retrying || isActiveBusy) return;
    retrying = true;
    chatError = '';
    try {
      await retryChat(activeAgentId);
    } catch (err) {
      chatError = err.message || 'Could not retry turn';
    } finally {
      retrying = false;
    }
  }

  function isNearBottom(threshold = 120) {
    const el = chatStreamEl;
    if (!el) return true;
    return el.scrollHeight - el.scrollTop - el.clientHeight <= threshold;
  }

  async function scrollToBottom(behavior = 'auto') {
    await tick();
    const el = chatStreamEl;
    if (!el) return;
    showScrollBottom = false;
    if (behavior === 'smooth') {
      el.scrollTo({ top: el.scrollHeight, behavior: 'smooth' });
      return;
    }
    el.scrollTop = el.scrollHeight;
    requestAnimationFrame(() => {
      if (chatStreamEl) {
        chatStreamEl.scrollTop = chatStreamEl.scrollHeight;
        showScrollBottom = false;
      }
    });
  }

  let fetchSeq = 0;
  let loadedAgentId = $state(null);
  let pendingJump = null; // { agentId: string, messageId: number }
  let highlightTimer = null;

  function flashHighlight(msgId) {
    if (highlightTimer) clearTimeout(highlightTimer);
    highlightedMsgId = msgId;
    highlightTimer = setTimeout(() => {
      highlightedMsgId = null;
      highlightTimer = null;
    }, 1800);
  }

  async function scrollToMessage(msgId, behavior = 'auto') {
    await tick();
    const scrollOnce = (mode) => {
      const target = chatStreamEl?.querySelector(`[data-msg-id="${msgId}"]`);
      if (target) {
        target.scrollIntoView({ behavior: mode, block: 'center' });
      }
      if (chatStreamEl) {
        showScrollBottom =
          hasNewer ||
          chatStreamEl.scrollHeight - chatStreamEl.scrollTop - chatStreamEl.clientHeight > 180;
      }
    };
    scrollOnce(behavior);
    if (behavior === 'auto') {
      requestAnimationFrame(() => scrollOnce('auto'));
    }
    flashHighlight(msgId);
  }

  let lastMarkedReadKey = '';
  function maybeMarkRead(agentId, msgList) {
    if (!agentId || hasNewer) return;
    if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return;
    const lastId = msgList && msgList.length > 0 ? msgList[msgList.length - 1].id : null;
    if (typeof lastId !== 'number') return;
    const key = `${agentId}:${lastId}`;
    if (key === lastMarkedReadKey) return;
    lastMarkedReadKey = key;
    markAgentRead(agentId, lastId).catch(() => {});
  }

  async function loadInitialMessages(agentId) {
    const seq = ++fetchSeq;
    loadedAgentId = agentId;
    loadingMessages = true;
    streamReady = false;
    loadingOlder = false;
    loadingNewer = false;
    hasMore = false;
    hasNewer = false;
    showScrollBottom = false;
    messages = [];

    try {
      const data = await fetchMessages(agentId, { limit: PAGE_SIZE });
      if (seq !== fetchSeq || agentId !== activeAgentId) return;
      messages = data.messages || [];
      hasMore = Boolean(data.has_more);
      hasNewer = false;
      chatError = data.last_error || '';
      loadingMessages = false;
      maybeMarkRead(agentId, messages);
      await scrollToBottom('auto');
      requestAnimationFrame(() => {
        if (seq === fetchSeq) streamReady = true;
      });
    } catch (err) {
      if (seq !== fetchSeq) return;
      loadingMessages = false;
      streamReady = true;
      chatError = err.message;
    }
  }

  async function loadAroundMessage(agentId, messageId) {
    const seq = ++fetchSeq;
    loadedAgentId = agentId;
    loadingMessages = true;
    streamReady = false;
    loadingOlder = false;
    loadingNewer = false;
    hasMore = false;
    hasNewer = false;
    messages = [];

    try {
      const data = await fetchMessages(agentId, { aroundId: messageId, limit: PAGE_SIZE });
      if (seq !== fetchSeq || agentId !== activeAgentId) return;
      messages = data.messages || [];
      hasMore = Boolean(data.has_more);
      hasNewer = Boolean(data.has_newer);
      loadingMessages = false;
      await scrollToMessage(messageId, 'auto');
      requestAnimationFrame(() => {
        if (seq === fetchSeq) streamReady = true;
      });
    } catch (err) {
      if (seq !== fetchSeq) return;
      loadingMessages = false;
      streamReady = true;
      chatError = err.message;
    }
  }

  async function jumpToMessage(agentId, messageId) {
    chatError = '';
    if (agentId === activeAgentId) {
      if (messages.some((m) => m.id === messageId)) {
        await scrollToMessage(messageId, 'smooth');
      } else {
        await loadAroundMessage(agentId, messageId);
      }
      return;
    }
    pendingJump = { agentId, messageId };
    onSelectAgent(agentId);
  }

  async function syncNewMessages(agentId, forceScroll = false) {
    if (loadingMessages || agentId !== activeAgentId) return;
    // While viewing a historical window, still sync reactions on visible messages
    if (hasNewer && !forceScroll) {
      if (messages.length > 0) {
        const seq = fetchSeq;
        const firstId = messages[0].id;
        const lastLoadedId = messages[messages.length - 1].id;
        try {
          const data = await fetchReactions(agentId, firstId, lastLoadedId);
          if (seq !== fetchSeq || agentId !== activeAgentId) return;
          applyReactionsMap(data.reactions, firstId, lastLoadedId);
          applyAnswersMap(data.answers);
        } catch {
          // Ignore transient sync errors
        }
      }
      return;
    }
    if (hasNewer && forceScroll) {
      await loadInitialMessages(agentId);
      return;
    }

    const seq = fetchSeq;
    const wasNearBottom = forceScroll || isNearBottom();
    const firstId = messages.length > 0 ? messages[0].id : null;
    const lastId = messages.length > 0 ? messages[messages.length - 1].id : null;

    try {
      const data =
        lastId != null
          ? await fetchMessages(agentId, { afterId: lastId, reactionsFrom: firstId, limit: 100 })
          : await fetchMessages(agentId, { limit: PAGE_SIZE });
      if (seq !== fetchSeq || agentId !== activeAgentId) return;

      const incoming = data.messages || [];
      if (lastId == null) {
        messages = incoming;
        hasMore = Boolean(data.has_more);
        hasNewer = false;
        if (incoming.length > 0 && wasNearBottom) {
          await scrollToBottom('auto');
        }
        return;
      }

      if (firstId != null && Array.isArray(data.reactions)) {
        applyReactionsMap(data.reactions, firstId, lastId);
      }
      if (Array.isArray(data.answers)) {
        applyAnswersMap(data.answers);
      }
      if (data.last_error !== undefined) {
        chatError = data.last_error || '';
      }

      if (incoming.length === 0) return;
      const seen = new Set(messages.map((m) => m.id));
      const fresh = incoming.filter((m) => !seen.has(m.id));
      if (fresh.length === 0) return;

      messages = [...messages, ...fresh];
      maybeMarkRead(agentId, messages);
      if (wasNearBottom) {
        await scrollToBottom('smooth');
      }
    } catch (err) {
      if (seq !== fetchSeq) return;
      chatError = err.message;
    }
  }

  async function loadOlderMessages() {
    if (loadingOlder || loadingMessages || !hasMore || messages.length === 0) return;
    const el = chatStreamEl;
    const agentId = activeAgentId;
    const oldestId = messages[0].id;
    const seq = fetchSeq;
    loadingOlder = true;

    try {
      const data = await fetchMessages(agentId, { beforeId: oldestId, limit: PAGE_SIZE });
      if (seq !== fetchSeq || agentId !== activeAgentId) return;

      const older = data.messages || [];
      hasMore = Boolean(data.has_more);
      if (older.length > 0) {
        const prevHeight = el ? el.scrollHeight : 0;
        const prevTop = el ? el.scrollTop : 0;
        const seen = new Set(messages.map((m) => m.id));
        const uniqueOlder = older.filter((m) => !seen.has(m.id));
        if (uniqueOlder.length > 0) {
          messages = [...uniqueOlder, ...messages];
          await tick();
          if (el) {
            el.scrollTop = prevTop + (el.scrollHeight - prevHeight);
          }
        }
      }
    } catch (err) {
      if (seq !== fetchSeq) return;
      chatError = err.message;
    } finally {
      if (seq === fetchSeq) loadingOlder = false;
    }
  }

  async function loadNewerMessages() {
    if (loadingNewer || loadingMessages || !hasNewer || messages.length === 0) return;
    const agentId = activeAgentId;
    const newestId = messages[messages.length - 1].id;
    const seq = fetchSeq;
    loadingNewer = true;

    try {
      const data = await fetchMessages(agentId, { afterId: newestId, limit: PAGE_SIZE });
      if (seq !== fetchSeq || agentId !== activeAgentId) return;

      const newer = data.messages || [];
      hasNewer = Boolean(data.has_newer);
      if (newer.length > 0) {
        const seen = new Set(messages.map((m) => m.id));
        const uniqueNewer = newer.filter((m) => !seen.has(m.id));
        if (uniqueNewer.length > 0) {
          messages = [...messages, ...uniqueNewer];
        }
      }
    } catch (err) {
      if (seq !== fetchSeq) return;
      chatError = err.message;
    } finally {
      if (seq === fetchSeq) loadingNewer = false;
    }
  }

  function handleStreamScroll() {
    const el = chatStreamEl;
    if (!el) return;
    if (selectionQuote) selectionQuote = null;
    const distFromBottom = el.scrollHeight - el.scrollTop - el.clientHeight;
    showScrollBottom = hasNewer || distFromBottom > 180;
    if (!loadingMessages) {
      if (hasMore && !loadingOlder && el.scrollTop < 240) {
        loadOlderMessages();
      } else if (hasNewer && !loadingNewer && distFromBottom < 240) {
        loadNewerMessages();
      }
    }
  }

  async function handleScrollToBottomClick() {
    if (hasNewer) {
      await loadInitialMessages(activeAgentId);
    } else {
      await scrollToBottom('smooth');
    }
  }

  function clearComposer() {
    if (composerEl) {
      composerEl.innerHTML = '';
    }
    savedRange = null;
    hasComposerInput = false;
  }

  function saveComposerSelection() {
    const sel = window.getSelection();
    if (!sel || sel.rangeCount === 0 || !composerEl) return;
    const range = sel.getRangeAt(0);
    if (composerEl.contains(range.commonAncestorContainer)) {
      savedRange = range.cloneRange();
    }
  }

  function extractComposerPayload() {
    if (!composerEl) return { text: '', quotes: [] };
    let raw = '';
    const extracted = [];

    function walk(node) {
      if (node.nodeType === Node.TEXT_NODE) {
        raw += (node.nodeValue || '').replace(/\u200B/g, '');
        return;
      }
      if (node.nodeType !== Node.ELEMENT_NODE) return;
      const el = /** @type {HTMLElement} */ (node);
      if (el.classList.contains('inline-quote')) {
        const qText = el.dataset.quoteText || '';
        const qIdRaw = el.dataset.eventId;
        const eventId = qIdRaw ? Number(qIdRaw) : null;
        const start = raw.length;
        raw += `"${qText}"`;
        const end = raw.length;
        if (qText) {
          extracted.push({
            event_id: Number.isFinite(eventId) ? eventId : null,
            text: qText,
            start,
            end,
          });
        }
        return;
      }
      if (el.tagName === 'BR') {
        raw += '\n';
        return;
      }
      const isBlock = el.tagName === 'DIV' || el.tagName === 'P';
      if (isBlock && raw.length > 0 && !raw.endsWith('\n')) {
        raw += '\n';
      }
      for (const child of el.childNodes) {
        walk(child);
      }
    }

    for (const child of composerEl.childNodes) {
      walk(child);
    }

    const leadingTrim = raw.length - raw.trimStart().length;
    const text = raw.trim();
    const quotes = extracted
      .map((q) => ({
        event_id: q.event_id,
        text: q.text,
        start: q.start - leadingTrim,
        end: q.end - leadingTrim,
      }))
      .filter((q) => q.start >= 0 && q.end <= text.length);

    return { text, quotes };
  }

  function syncComposerState() {
    if (!composerEl) {
      hasComposerInput = false;
      return;
    }
    const hasChip = composerEl.querySelector('.inline-quote') !== null;
    const rawText = (composerEl.textContent || '').replace(/\u200B/g, '');
    if (!hasChip && rawText.length === 0) {
      // Remove stray <br> left by contenteditable so CSS :empty placeholder shows cleanly
      if (composerEl.innerHTML !== '') composerEl.innerHTML = '';
      hasComposerInput = false;
      return;
    }
    hasComposerInput = hasChip || rawText.trim().length > 0;
  }

  function createInlineQuoteNode(eventId, text) {
    const chip = document.createElement('span');
    chip.className = 'inline-quote';
    chip.contentEditable = 'false';
    chip.dataset.eventId = String(eventId);
    chip.dataset.quoteText = text;

    const ico = document.createElement('span');
    ico.className = 'inline-quote-ico';
    ico.setAttribute('aria-hidden', 'true');
    ico.innerHTML =
      '<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z"/><path d="M8 10h.01M12 10h.01M16 10h.01"/></svg>';

    const label = document.createElement('span');
    label.className = 'inline-quote-label';
    label.textContent = `"${text}"`;

    chip.append(ico, label);
    return chip;
  }

  function insertInlineQuote(eventId, text) {
    if (!composerEl) return;
    if (composerEl.querySelectorAll('.inline-quote').length >= 8) return;

    composerEl.focus();
    const sel = window.getSelection();
    let range;
    if (savedRange && composerEl.contains(savedRange.commonAncestorContainer)) {
      range = savedRange.cloneRange();
    } else if (sel && sel.rangeCount > 0 && composerEl.contains(sel.getRangeAt(0).commonAncestorContainer)) {
      range = sel.getRangeAt(0).cloneRange();
    } else {
      range = document.createRange();
      range.selectNodeContents(composerEl);
      range.collapse(false);
    }

    range.deleteContents();
    const chip = createInlineQuoteNode(eventId, text);
    const spaceAfter = document.createTextNode(' ');
    range.insertNode(spaceAfter);
    range.insertNode(chip);

    // Move caret right after the trailing space so user can keep typing naturally
    const nextRange = document.createRange();
    nextRange.setStartAfter(spaceAfter);
    nextRange.collapse(true);
    sel?.removeAllRanges();
    sel?.addRange(nextRange);
    savedRange = nextRange.cloneRange();
    syncComposerState();
  }

  function handleComposerPaste(e) {
    const items = Array.from(e.clipboardData?.items || []);
    const pastedFiles = items
      .filter((it) => it.kind === 'file')
      .map((it) => it.getAsFile())
      .filter(Boolean);
    if (pastedFiles.length > 0) {
      e.preventDefault();
      enqueueFiles(pastedFiles);
      return;
    }

    e.preventDefault();
    const text = e.clipboardData?.getData('text/plain') || '';
    if (!text || !composerEl) return;
    const sel = window.getSelection();
    if (!sel || sel.rangeCount === 0) return;
    const range = sel.getRangeAt(0);
    range.deleteContents();
    const node = document.createTextNode(text);
    range.insertNode(node);
    range.setStartAfter(node);
    range.collapse(true);
    sel.removeAllRanges();
    sel.addRange(range);
    savedRange = range.cloneRange();
    syncComposerState();
  }

  function splitBubbleSegments(msg) {
    const text = msg.text || '';
    const inlineQuotes = (msg.quotes || [])
      .filter(
        (q) =>
          Number.isInteger(q.start) &&
          Number.isInteger(q.end) &&
          q.start >= 0 &&
          q.end <= text.length &&
          q.end > q.start,
      )
      .sort((a, b) => a.start - b.start);

    if (inlineQuotes.length === 0) {
      return [{ kind: 'text', text }];
    }

    const segs = [];
    let pos = 0;
    for (const q of inlineQuotes) {
      if (q.start < pos) continue;
      if (q.start > pos) {
        segs.push({ kind: 'text', text: text.slice(pos, q.start) });
      }
      segs.push({ kind: 'quote', text: q.text, event_id: q.event_id });
      pos = q.end;
    }
    if (pos < text.length) {
      segs.push({ kind: 'text', text: text.slice(pos) });
    }
    return segs;
  }

  function headerQuotesFor(msg) {
    return (msg.quotes || []).filter((q) => !Number.isInteger(q.start) || !Number.isInteger(q.end));
  }

  $effect(() => {
    const agentId = activeAgentId;
    replyingTo = null;
    selectionQuote = null;
    openActionMsgId = null;
    clearComposer();
    untrack(() => {
      if (attachments.length > 0) {
        for (const item of attachments) {
          if (item.previewUrl) URL.revokeObjectURL(item.previewUrl);
        }
        attachments = [];
      }
    });
    if (pendingJump && pendingJump.agentId === agentId) {
      const targetId = pendingJump.messageId;
      pendingJump = null;
      loadAroundMessage(agentId, targetId);
    } else {
      loadInitialMessages(agentId);
    }
  });

  $effect(() => {
    const _v = stateVersion;
    if (_v === 0 || loadedAgentId !== activeAgentId) return;
    syncNewMessages(activeAgentId);
  });

  $effect(() => {
    renameValue = activeAgent.name;
  });

  // Smoothly animate the floating pill width when switching between "{name}" and "{name} is working..."
  $effect(() => {
    const _label = isWorking ? `${activeAgent.name} is working...` : activeAgent.name;
    const el = pillTextEl;
    if (!el) return;
    const measure = () => {
      pillTextWidth = Math.ceil(el.getBoundingClientRect().width);
    };
    measure();
    if (typeof ResizeObserver === 'undefined') return;
    const ro = new ResizeObserver(measure);
    ro.observe(el);
    return () => ro.disconnect();
  });

  // Keep bottom messages visible whenever composer grows (Reply bar, attachments, multiline typing)
  $effect(() => {
    const box = composerBoxEl;
    if (!box || typeof ResizeObserver === 'undefined') return;
    let prevHeight = box.getBoundingClientRect().height;
    const ro = new ResizeObserver(() => {
      const nextHeight = box.getBoundingClientRect().height;
      const delta = nextHeight - prevHeight;
      prevHeight = nextHeight;
      if (delta > 0 && chatStreamEl && isNearBottom(delta + 100)) {
        chatStreamEl.scrollTop += delta;
      }
    });
    ro.observe(box);
    return () => ro.disconnect();
  });

  function updateSelectionQuote() {
    const sel = window.getSelection();
    if (!sel || sel.isCollapsed || sel.rangeCount === 0) {
      selectionQuote = null;
      return;
    }
    const text = sel.toString().trim();
    if (!text) {
      selectionQuote = null;
      return;
    }
    const anchorEl =
      sel.anchorNode?.nodeType === 1 ? sel.anchorNode : sel.anchorNode?.parentElement;
    const focusEl =
      sel.focusNode?.nodeType === 1 ? sel.focusNode : sel.focusNode?.parentElement;
    const bubbleA = anchorEl?.closest?.('[data-bubble-msg-id]');
    const bubbleB = focusEl?.closest?.('[data-bubble-msg-id]');
    if (!bubbleA || bubbleA !== bubbleB || !chatStreamEl?.contains(bubbleA)) {
      selectionQuote = null;
      return;
    }
    const msgId = Number(bubbleA.getAttribute('data-bubble-msg-id'));
    if (!Number.isFinite(msgId)) {
      selectionQuote = null;
      return;
    }
    const range = sel.getRangeAt(0);
    const rect = range.getBoundingClientRect();
    if (rect.width === 0 && rect.height === 0) {
      selectionQuote = null;
      return;
    }
    const clampedX = Math.max(84, Math.min(window.innerWidth - 84, rect.left + rect.width / 2));
    const clampedY = Math.max(52, rect.top - 10);
    selectionQuote = {
      event_id: msgId,
      text: text.length > 600 ? text.slice(0, 600) : text,
      x: clampedX,
      y: clampedY,
    };
  }

  function addSelectionQuote() {
    if (!selectionQuote) return;
    const { event_id, text } = selectionQuote;
    window.getSelection()?.removeAllRanges();
    selectionQuote = null;
    insertInlineQuote(event_id, text);
  }

  function startReply(msg) {
    if (!msg || typeof msg.id !== 'number') return;
    replyingTo = { id: msg.id, role: msg.role, text: msg.text };
    composerEl?.focus();
  }

  function handlePinEmoji(emoji) {
    const next = [emoji, ...pinnedEmojis.filter((e) => e !== emoji)].slice(0, 5);
    pinnedEmojis = next;
    savePinnedEmojis(next);
  }

  async function handleReact(msg, emoji) {
    if (!msg || typeof msg.id !== 'number' || !emoji) return;
    const targetAgent = activeAgentId;
    const msgId = msg.id;

    // Optimistic toggle for 0ms visual feedback
    let added = false;
    messages = messages.map((m) => {
      if (m.id !== msgId) return m;
      const current = m.reactions ? m.reactions.map((r) => ({ emoji: r.emoji, actors: [...r.actors] })) : [];
      const idx = current.findIndex((r) => r.emoji === emoji);
      if (idx >= 0) {
        const hasUser = current[idx].actors.includes('user');
        if (hasUser) {
          current[idx].actors = current[idx].actors.filter((a) => a !== 'user');
          if (current[idx].actors.length === 0) current.splice(idx, 1);
        } else {
          current[idx].actors.push('user');
          added = true;
        }
      } else {
        current.push({ emoji, actors: ['user'] });
        added = true;
      }
      return { ...m, reactions: current };
    });
    if (added) triggerStamp(msgId, emoji);

    try {
      await toggleReaction(targetAgent, msgId, emoji);
    } catch (err) {
      chatError = err.message || 'Could not update reaction';
      syncNewMessages(targetAgent);
    }
  }

  async function copyMessageText(msg) {
    try {
      await navigator.clipboard.writeText(msg.text);
      copiedMsgId = msg.id;
      if (copyTimer) clearTimeout(copyTimer);
      copyTimer = setTimeout(() => {
        copiedMsgId = null;
        copyTimer = null;
      }, 1400);
    } catch {
      // Ignore clipboard permission errors
    }
  }

  $effect(() => {
    let isPointerSelecting = false;

    const onPointerDown = (e) => {
      if (e.target?.closest?.('.quote-float-pill')) return;
      isPointerSelecting = true;
      selectionQuote = null;
    };

    const onPointerUp = () => {
      if (!isPointerSelecting) return;
      isPointerSelecting = false;
      requestAnimationFrame(() => updateSelectionQuote());
    };

    const onSelChange = () => {
      const sel = window.getSelection();
      if (!sel || sel.isCollapsed) {
        selectionQuote = null;
      }
    };

    const onKeyUp = (e) => {
      if (isPointerSelecting) return;
      if (e.shiftKey || e.key.startsWith('Arrow')) {
        updateSelectionQuote();
      }
    };

    const onGlobalKey = (e) => {
      if (e.key === 'Escape' && lightboxImage) {
        lightboxImage = null;
        return;
      }
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        commandOpen = !commandOpen;
      } else if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'l' && selectionQuote) {
        e.preventDefault();
        addSelectionQuote();
      }
    };

    const onVisibility = () => {
      if (document.visibilityState === 'visible' && !hasNewer) {
        maybeMarkRead(activeAgentId, messages);
      }
    };

    window.addEventListener('pointerdown', onPointerDown);
    window.addEventListener('pointerup', onPointerUp);
    document.addEventListener('selectionchange', onSelChange);
    document.addEventListener('visibilitychange', onVisibility);
    window.addEventListener('keyup', onKeyUp);
    window.addEventListener('keydown', onGlobalKey);
    return () => {
      window.removeEventListener('pointerdown', onPointerDown);
      window.removeEventListener('pointerup', onPointerUp);
      document.removeEventListener('selectionchange', onSelChange);
      document.removeEventListener('visibilitychange', onVisibility);
      window.removeEventListener('keyup', onKeyUp);
      window.removeEventListener('keydown', onGlobalKey);
    };
  });

  $effect(() => {
    if (!panelOpen) return;
    const onKey = (e) => {
      if (e.key === 'Escape') {
        if (document.activeElement === renameInputEl) {
          renameValue = activeAgent.name;
          renameInputEl?.blur();
        } else {
          panelOpen = false;
        }
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  });

  // --- Drag-resizable sidebars (left snaps to 72px icon rail when dragged narrow) ---
  function startResize(side, e) {
    e.preventDefault();
    resizingSide = side;
    const startX = e.clientX;
    const startW = side === 'left' ? (leftMinimized ? RAIL_WIDTH : leftWidth) : rightWidth;

    const onMove = (ev) => {
      const dx = ev.clientX - startX;
      if (side === 'left') {
        const raw = Math.round(startW + dx);
        if (raw < 150) {
          leftMinimized = true;
        } else {
          leftMinimized = false;
          leftWidth = Math.max(210, Math.min(420, raw));
        }
      } else {
        rightWidth = Math.max(260, Math.min(440, Math.round(startW - dx)));
      }
    };

    const onUp = () => {
      resizingSide = null;
      try {
        localStorage.setItem('light.leftWidth', String(leftWidth));
        localStorage.setItem('light.leftMinimized', String(leftMinimized));
        localStorage.setItem('light.rightWidth', String(rightWidth));
      } catch {
        // Ignore storage errors
      }
      window.removeEventListener('pointermove', onMove);
      window.removeEventListener('pointerup', onUp);
    };

    window.addEventListener('pointermove', onMove);
    window.addEventListener('pointerup', onUp);
  }

  function toggleLeftRail() {
    leftMinimized = !leftMinimized;
    try {
      localStorage.setItem('light.leftMinimized', String(leftMinimized));
    } catch {
      // Ignore storage errors
    }
  }

  let attachSeq = 0;

  async function enqueueFiles(fileList) {
    const files = Array.from(fileList || []).filter((f) => f && f.size >= 0);
    if (files.length === 0) return;

    const remainingSlots = Math.max(0, 12 - attachments.length);
    const batch = files.slice(0, remainingSlots);
    if (batch.length === 0) {
      chatError = 'Up to 12 files can be attached per message.';
      return;
    }

    for (const file of batch) {
      const localId = `att-${++attachSeq}`;
      const mime = file.type || 'application/octet-stream';
      const previewUrl = isRasterImage(mime) ? URL.createObjectURL(file) : null;
      const name = file.name && file.name.trim() ? file.name : mime.startsWith('image/') ? 'pasted-image.png' : 'file';

      attachments = [
        ...attachments,
        {
          localId,
          name,
          mime,
          size: file.size || 0,
          blob_id: null,
          previewUrl,
          uploading: true,
        },
      ];

      uploadBlob(file)
        .then((meta) => {
          attachments = attachments.map((item) =>
            item.localId === localId
              ? {
                  ...item,
                  blob_id: meta.blob_id,
                  name: meta.name || item.name,
                  mime: meta.mime || item.mime,
                  size: meta.size ?? item.size,
                  uploading: false,
                }
              : item,
          );
        })
        .catch((err) => {
          chatError = err.message || `Could not upload ${name}`;
          if (previewUrl) URL.revokeObjectURL(previewUrl);
          attachments = attachments.filter((item) => item.localId !== localId);
        });
    }
  }

  function handleDragEnter(e) {
    if (!e.dataTransfer?.types?.includes('Files')) return;
    e.preventDefault();
    dragDepth += 1;
  }

  function handleDragOver(e) {
    if (!e.dataTransfer?.types?.includes('Files')) return;
    e.preventDefault();
    e.dataTransfer.dropEffect = 'copy';
  }

  function handleDragLeave(e) {
    if (!e.dataTransfer?.types?.includes('Files')) return;
    e.preventDefault();
    dragDepth = Math.max(0, dragDepth - 1);
  }

  function handleDrop(e) {
    if (!e.dataTransfer?.files?.length) {
      dragDepth = 0;
      return;
    }
    e.preventDefault();
    dragDepth = 0;
    enqueueFiles(e.dataTransfer.files);
    composerEl?.focus();
  }

  async function handleSend(e) {
    e?.preventDefault();
    if (uploadingAttachments) return;

    const { text: trimmed, quotes: inlineQuotes } = extractComposerPayload();
    const attached = readyAttachments;
    if (!trimmed && attached.length === 0) return;

    const sentQuotes = inlineQuotes.map((q) => ({
      event_id: q.event_id,
      text: q.text,
      start: q.start,
      end: q.end,
    }));
    const sentAttachmentMeta = attached.map((a) => ({
      blob_id: a.blob_id,
      name: a.name,
      mime: a.mime,
      size: a.size,
    }));
    const sentBlobIds = attached.map((a) => a.blob_id);

    const requestId =
      typeof crypto !== 'undefined' && crypto.randomUUID
        ? crypto.randomUUID()
        : `${Date.now()}-${Math.random().toString(16).slice(2)}`;

    const targetAgent = activeAgentId;
    const replyTarget = replyingTo;

    clearComposer();
    for (const item of attachments) {
      if (item.previewUrl) URL.revokeObjectURL(item.previewUrl);
    }
    attachments = [];
    replyingTo = null;
    chatError = '';
    pendingMessages = [
      ...pendingMessages,
      {
        agentId: targetAgent,
        requestId,
        serverId: null,
        text: trimmed,
        created_at: Math.floor(Date.now() / 1000),
        reply_to: replyTarget,
        quotes: sentQuotes,
        attachments: sentAttachmentMeta,
      },
    ];
    scrollToBottom('smooth');
    composerEl?.focus();

    try {
      const res = await sendChat(targetAgent, trimmed, requestId, {
        replyToId: replyTarget?.id ?? null,
        quotes: sentQuotes,
        attachments: sentBlobIds,
      });
      if (res?.id != null) {
        pendingMessages = pendingMessages.map((pm) =>
          pm.requestId === requestId ? { ...pm, serverId: res.id } : pm,
        );
      }
      if (activeAgentId === targetAgent) {
        await syncNewMessages(targetAgent, true);
      }
      pendingMessages = pendingMessages.filter((pm) => pm.requestId !== requestId);
    } catch (err) {
      if (activeAgentId === targetAgent) {
        chatError = err.message || 'Could not send message';
      }
      pendingMessages = pendingMessages.filter((pm) => pm.requestId !== requestId);
    }
  }

  function handleComposerKeydown(e) {
    if (e.isComposing || e.keyCode === 229) return;
    if (e.key === 'Enter' && !e.shiftKey) {
      e.preventDefault();
      handleSend();
      return;
    }
    if (e.key === 'Escape' && !hasComposerInput) {
      if (replyingTo) {
        replyingTo = null;
      }
      return;
    }
    // Guarantee clean atomic deletion of inline quote chips on Backspace / Delete
    if ((e.key === 'Backspace' || e.key === 'Delete') && composerEl) {
      const sel = window.getSelection();
      if (sel && sel.isCollapsed && sel.rangeCount > 0) {
        const range = sel.getRangeAt(0);
        if (e.key === 'Backspace') {
          let prevChip = null;
          if (range.startContainer === composerEl && range.startOffset > 0) {
            const candidate = composerEl.childNodes[range.startOffset - 1];
            if (candidate?.nodeType === 1 && candidate.classList?.contains('inline-quote')) {
              prevChip = candidate;
            }
          } else if (range.startContainer.nodeType === Node.TEXT_NODE && range.startOffset === 0) {
            const candidate = range.startContainer.previousSibling;
            if (candidate?.nodeType === 1 && candidate.classList?.contains('inline-quote')) {
              prevChip = candidate;
            }
          }
          if (prevChip) {
            e.preventDefault();
            prevChip.remove();
            syncComposerState();
            saveComposerSelection();
          }
        } else if (e.key === 'Delete') {
          let nextChip = null;
          if (range.startContainer === composerEl) {
            const candidate = composerEl.childNodes[range.startOffset];
            if (candidate?.nodeType === 1 && candidate.classList?.contains('inline-quote')) {
              nextChip = candidate;
            }
          } else if (
            range.startContainer.nodeType === Node.TEXT_NODE &&
            range.startOffset === (range.startContainer.nodeValue?.length ?? 0)
          ) {
            const candidate = range.startContainer.nextSibling;
            if (candidate?.nodeType === 1 && candidate.classList?.contains('inline-quote')) {
              nextChip = candidate;
            }
          }
          if (nextChip) {
            e.preventDefault();
            nextChip.remove();
            syncComposerState();
            saveComposerSelection();
          }
        }
      }
    }
  }

  function handleFilesSelected(e) {
    const files = Array.from(e.currentTarget.files || []);
    if (files.length > 0) {
      enqueueFiles(files);
    }
    e.currentTarget.value = '';
    composerEl?.focus();
  }

  function removeAttachment(localId) {
    const found = attachments.find((a) => a.localId === localId);
    if (found?.previewUrl) URL.revokeObjectURL(found.previewUrl);
    attachments = attachments.filter((a) => a.localId !== localId);
  }

  function togglePanel() {
    panelOpen = !panelOpen;
    avatarError = '';
    if (panelOpen) {
      renameValue = activeAgent.name;
      avatarTab = resolvedActiveAvatar.kind === 'image' ? 'upload' : 'shapes';
    }
  }

  async function commitRename(e) {
    e?.preventDefault();
    const clean = renameValue.trim();
    if (!clean) {
      renameValue = activeAgent.name;
      return;
    }
    if (clean === activeAgent.name || savingProfile) return;
    savingProfile = true;
    avatarError = '';
    try {
      await onUpdateAgent(activeAgent.id, { name: clean });
    } catch (err) {
      renameValue = activeAgent.name;
      avatarError = err.message;
    } finally {
      savingProfile = false;
    }
  }

  async function selectShape(shapeId) {
    if (savingProfile) return;
    savingProfile = true;
    avatarError = '';
    try {
      await onUpdateAgent(activeAgent.id, {
        avatar: makePresetAvatar(shapeId, currentColorId),
      });
    } catch (err) {
      avatarError = err.message;
    } finally {
      savingProfile = false;
    }
  }

  async function selectColor(colorId) {
    if (savingProfile) return;
    savingProfile = true;
    avatarError = '';
    try {
      await onUpdateAgent(activeAgent.id, {
        avatar: makePresetAvatar(currentShapeId, colorId),
      });
    } catch (err) {
      avatarError = err.message;
    } finally {
      savingProfile = false;
    }
  }

  async function handleAvatarUpload(e) {
    const file = e.currentTarget.files?.[0];
    e.currentTarget.value = '';
    if (!file || savingProfile) return;
    savingProfile = true;
    avatarError = '';
    try {
      const dataUrl = await resizeAvatarFile(file);
      await onUpdateAgent(activeAgent.id, { avatar: dataUrl });
    } catch (err) {
      avatarError = err.message || 'Could not upload avatar.';
    } finally {
      savingProfile = false;
    }
  }

  async function resetAvatar() {
    if (savingProfile) return;
    savingProfile = true;
    avatarError = '';
    try {
      await onUpdateAgent(activeAgent.id, { avatar: '' });
      avatarTab = 'shapes';
    } catch (err) {
      avatarError = err.message;
    } finally {
      savingProfile = false;
    }
  }

  function pickAgent(id) {
    if (id !== activeAgentId) {
      chatError = '';
      avatarError = '';
      onSelectAgent(id);
    }
  }

  function inspectAgentFromMenu(id) {
    if (id !== activeAgentId) {
      onSelectAgent(id);
    }
    panelOpen = true;
    avatarError = '';
  }
</script>

<div
  class="chat-layout"
  class:resizing={resizingSide !== null}
  style={`--left-w:${leftMinimized ? RAIL_WIDTH : leftWidth}px;--right-w:${rightWidth}px;`}
>
  {#if safeMode}
    <div class="safe-frame" aria-hidden="true"></div>
  {/if}

  <!-- Left Resizable Sidebar (never hidden; snaps to 72px icon rail) -->
  <aside
    class="sidebar"
    class:minimized={leftMinimized}
    class:no-anim={resizingSide === 'left'}
    aria-label="Agents"
  >
    <LeftSidebar
      bind:this={sidebarRef}
      {agents}
      {sections}
      {activeAgentId}
      {workingAgents}
      minimized={leftMinimized}
      onSelectAgent={pickAgent}
      onInspectAgent={inspectAgentFromMenu}
      onOpenSearch={() => (commandOpen = true)}
      {onCreateAgent}
      {onUpdateAgent}
      {onDeleteAgent}
      {onReorder}
      {onCreateSection}
      {onRenameSection}
      {onDeleteSection}
      {onOpenInspect}
    />

    <div
      class="resize-handle right-edge"
      class:active={resizingSide === 'left'}
      role="separator"
      aria-orientation="vertical"
      aria-label="Resize left sidebar (double-click to toggle icon rail)"
      title="Drag to resize (double-click to toggle icon rail)"
      onpointerdown={(e) => startResize('left', e)}
      ondblclick={toggleLeftRail}
    ></div>
  </aside>

  <!-- Main Chat Pane -->
  <div
    class="chat-column"
    class:dragging={dragDepth > 0}
    role="region"
    aria-label="Conversation"
    ondragenter={handleDragEnter}
    ondragover={handleDragOver}
    ondragleave={handleDragLeave}
    ondrop={handleDrop}
  >
    {#if dragDepth > 0}
      <div class="drop-overlay" aria-hidden="true">
        <div class="drop-overlay-card">
          <svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round">
            <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4" />
            <polyline points="17 8 12 3 7 8" />
            <line x1="12" y1="3" x2="12" y2="15" />
          </svg>
          <span>Drop files to attach</span>
        </div>
      </div>
    {/if}
    <div class="floating-top">
      {#if hasActiveAgent}
        <button
          type="button"
          class="floating-pill agent-pill"
          class:working={isWorking}
          aria-expanded={panelOpen}
          title="Open agent details"
          onclick={togglePanel}
        >
          <AgentAvatar
            avatar={activeAgent.avatar || ''}
            seed={activeAgent.id}
            size={24}
            working={isWorking}
          />
          <span
            class="pill-text-box"
            style={pillTextWidth != null ? `width:${pillTextWidth}px;` : ''}
          >
            <span
              bind:this={pillTextEl}
              class="pill-agent-name"
              class:shimmer-text={isWorking}
            >
              {isWorking ? `${activeAgent.name} is working...` : activeAgent.name}
            </span>
          </span>
        </button>
      {:else}
        <div class="floating-pill agent-pill agent-pill-skeleton" aria-hidden="true">
          <span class="skel-dot"></span>
          <span class="skel-bar"></span>
        </div>
      {/if}
    </div>

    <main bind:this={chatStreamEl} class="chat-stream" onscroll={handleStreamScroll}>
      <div class="stream-inner" class:ready={streamReady}>
        {#if loadingOlder}
          <div class="older-status">Loading earlier messages...</div>
        {/if}

        {#if hasActiveAgent && !loadingMessages && loadedAgentId === activeAgentId && displayedMessages.length === 0 && !isActiveBusy}
          <div class="empty-state">
            <div class="empty-avatar">
              <AgentAvatar avatar={activeAgent.avatar || ''} seed={activeAgent.id} size={52} />
            </div>
            <p class="empty-title">Start a conversation with {activeAgent.name}</p>
          </div>
        {/if}

        {#each displayedMessages as msg, i (msg.id)}
          {@const prev = i > 0 ? displayedMessages[i - 1] : null}
          {@const isReal = typeof msg.id === 'number'}
          {@const isUser = msg.role === 'user'}
          {@const headerQuotes = headerQuotesFor(msg)}
          {@const segments = splitBubbleSegments(msg)}
          {#if shouldShowTimestamp(prev?.created_at ?? null, msg.created_at)}
            <div class="time-divider" class:first={i === 0}>
              {formatChatTimestamp(msg.created_at)}
            </div>
          {/if}

          <div
            class="msg-row"
            class:user={isUser}
            class:model={!isUser}
            class:actions-open={openActionMsgId === msg.id}
            data-msg-id={msg.id}
          >
            <div class="msg-group" class:user={isUser}>
              {#if msg.reply_to}
                <button
                  type="button"
                  class="msg-reply-ref"
                  title="Jump to replied message"
                  onclick={() => jumpToMessage(activeAgentId, msg.reply_to.id)}
                >
                  <svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                    <path d="M9 14 4 9l5-5" />
                    <path d="M4 9h10.5a5.5 5.5 0 0 1 5.5 5.5a5.5 5.5 0 0 1-5.5 5.5H11" />
                  </svg>
                  <span class="msg-reply-ref-text">{msg.reply_to.text}</span>
                </button>
              {/if}

              {#if headerQuotes.length > 0}
                <div class="msg-quotes" class:user={isUser}>
                  {#each headerQuotes as q, qi (`${msg.id}-q-${qi}`)}
                    {#if q.event_id != null}
                      <button
                        type="button"
                        class="msg-quote-chip"
                        title="Jump to quoted message"
                        onclick={() => jumpToMessage(activeAgentId, q.event_id)}
                      >
                        <svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                          <path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z" />
                        </svg>
                        <span class="msg-quote-text">"{q.text}"</span>
                      </button>
                    {:else}
                      <span class="msg-quote-chip static">
                        <svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                          <path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z" />
                        </svg>
                        <span class="msg-quote-text">"{q.text}"</span>
                      </span>
                    {/if}
                  {/each}
                </div>
              {/if}

              {#if msg.attachments && msg.attachments.length > 0}
                <div class="msg-attachments" class:user={isUser}>
                  {#each msg.attachments as att, ai (`${msg.id}-att-${att.blob_id}-${ai}`)}
                    {#if isRasterImage(att.mime)}
                      <button
                        type="button"
                        class="msg-att-img-btn"
                        title={`View ${att.name}`}
                        onclick={() =>
                          (lightboxImage = {
                            url: blobUrl(att.blob_id, false),
                            downloadUrl: blobUrl(att.blob_id, true),
                            name: att.name,
                          })}
                      >
                        <img
                          class="msg-att-img"
                          src={blobUrl(att.blob_id, false)}
                          alt={att.name}
                          loading="lazy"
                        />
                      </button>
                    {:else}
                      <a
                        class="msg-att-file"
                        href={blobUrl(att.blob_id, true)}
                        download={att.name}
                        title={`Download ${att.name}`}
                      >
                        <span class="msg-att-badge">{fileExtLabel(att.name, att.mime)}</span>
                        <span class="msg-att-meta">
                          <span class="msg-att-name">{att.name}</span>
                          <span class="msg-att-size">{formatFileSize(att.size)}</span>
                        </span>
                        <svg class="msg-att-dl" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                          <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4" />
                          <polyline points="7 10 12 15 17 10" />
                          <line x1="12" y1="15" x2="12" y2="3" />
                        </svg>
                      </a>
                    {/if}
                  {/each}
                </div>
              {/if}

              <div class="msg-bubble-line" class:user={isUser}>
                {#if msg.kind === 'question' && msg.card}
                  <div
                    class="question-card-wrap"
                    class:msg-highlight={highlightedMsgId === msg.id}
                  >
                    <QuestionCard
                      card={msg.card}
                      shortcutsActive={msg.id === latestOpenQuestionId && !commandOpen}
                      onAnswer={(selected, otherText) => handleAnswerQuestion(msg, selected, otherText)}
                    />
                  </div>
                {:else if msg.text || !msg.attachments || msg.attachments.length === 0}
                  <div
                    class={isUser ? 'bubble-user' : 'bubble-model'}
                    class:msg-highlight={highlightedMsgId === msg.id}
                    data-bubble-msg-id={isReal ? msg.id : undefined}
                  >
                    {#each segments as seg, si (`${msg.id}-s-${si}`)}
                      {#if seg.kind === 'text'}
                        {seg.text}
                      {:else if seg.event_id != null}
                        <button
                          type="button"
                          class="bubble-inline-quote"
                          class:on-user={isUser}
                          title="Jump to quoted message"
                          onclick={() => jumpToMessage(activeAgentId, seg.event_id)}
                        >
                          <svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                            <path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z" />
                            <path d="M8 10h.01M12 10h.01M16 10h.01" />
                          </svg>
                          <span class="bubble-inline-quote-text">"{seg.text}"</span>
                        </button>
                      {:else}
                        <span class="bubble-inline-quote static" class:on-user={isUser}>
                          <span class="bubble-inline-quote-text">"{seg.text}"</span>
                        </span>
                      {/if}
                    {/each}
                  </div>
                {/if}

                {#if isReal}
                  <div class="msg-actions" role="toolbar" aria-label="Message actions">
                    <EmojiReactionMenu
                      align={isUser ? 'end' : 'start'}
                      {pinnedEmojis}
                      onReact={(emoji) => handleReact(msg, emoji)}
                      onPinEmoji={handlePinEmoji}
                      onOpenChange={(isOpen) => {
                        openActionMsgId = isOpen ? msg.id : openActionMsgId === msg.id ? null : openActionMsgId;
                      }}
                    />

                    <button
                      type="button"
                      class="msg-action-btn"
                      aria-label="Reply"
                      title="Reply"
                      onclick={() => startReply(msg)}
                    >
                      <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                        <path d="M9 14 4 9l5-5" />
                        <path d="M4 9h10.5a5.5 5.5 0 0 1 5.5 5.5a5.5 5.5 0 0 1-5.5 5.5H11" />
                      </svg>
                    </button>

                    <button
                      type="button"
                      class="msg-action-btn"
                      aria-label={copiedMsgId === msg.id ? 'Copied' : 'Copy'}
                      title={copiedMsgId === msg.id ? 'Copied' : 'Copy'}
                      onclick={() => copyMessageText(msg)}
                    >
                      {#if copiedMsgId === msg.id}
                        <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                          <path d="M20 6 9 17l-5-5" />
                        </svg>
                      {:else}
                        <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.85" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                          <rect x="9" y="9" width="11" height="11" rx="2.2" />
                          <path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1" />
                        </svg>
                      {/if}
                    </button>
                  </div>
                {/if}
              </div>

              {#if msg.reactions && msg.reactions.length > 0}
                <div class="msg-reactions" class:user={isUser}>
                  {#each msg.reactions as rx (rx.emoji)}
                    {@const byUser = rx.actors.includes('user')}
                    {@const count = rx.actors.length}
                    <button
                      type="button"
                      class="rx-badge"
                      class:mine={byUser}
                      class:stamp={Boolean(stampedKeys[`${msg.id}:${rx.emoji}`])}
                      aria-pressed={byUser}
                      title={byUser ? 'Remove reaction' : 'Add reaction'}
                      onmousedown={(e) => e.preventDefault()}
                      onclick={() => handleReact(msg, rx.emoji)}
                    >
                      <span class="rx-badge-emoji">{rx.emoji}</span>
                      {#if count > 1}
                        <span class="rx-badge-count">{count}</span>
                      {/if}
                    </button>
                  {/each}
                </div>
              {/if}
            </div>
          </div>
        {/each}

        {#if loadingNewer}
          <div class="older-status">Loading newer messages...</div>
        {/if}

        {#if displayedError}
          <div class="error-note" role="alert">
            <span>{displayedError}</span>
            <button
              type="button"
              class="retry-btn"
              disabled={retrying || isActiveBusy}
              onclick={handleRetryTurn}
            >
              Retry
            </button>
          </div>
        {/if}

        <!-- Pre-reserved fixed-height typing slot: 0px layout shift when Typing fades in/out -->
        <div class="typing-slot" class:active={isTyping} aria-live="polite">
          <div class="typing-inner" aria-hidden={!isTyping}>
            <span class="typing-dots" aria-hidden="true">
              <span class="wave-dot wave-1"></span>
              <span class="wave-dot wave-2"></span>
              <span class="wave-dot wave-3"></span>
            </span>
            <span class="shimmer-text typing-label">Typing</span>
          </div>
        </div>
      </div>

      <div class="composer-wrap">
        <div class="scroll-bottom-slot">
        <button
          type="button"
          class="scroll-bottom-btn"
          class:visible={showScrollBottom}
          aria-label="Scroll to bottom"
          title="Scroll to bottom"
          tabindex={showScrollBottom ? 0 : -1}
          onclick={handleScrollToBottomClick}
        >
          <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <path d="M12 5v14" />
            <path d="m19 12-7 7-7-7" />
          </svg>
        </button>
      </div>

      <form bind:this={composerBoxEl} class="composer-shell composer-box" onsubmit={handleSend}>
        {#if replyingTo}
          <div class="composer-reply-bar">
            <span class="composer-reply-text">{replyingTo.text}</span>
            <button
              type="button"
              class="composer-reply-close"
              aria-label="Cancel reply"
              onclick={() => (replyingTo = null)}
            >
              <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" aria-hidden="true">
                <path d="M18 6 6 18M6 6l12 12" />
              </svg>
            </button>
          </div>
        {/if}

        {#if attachments.length > 0}
          <div class="attach-chips">
            {#each attachments as file (file.localId)}
              {#if file.previewUrl}
                <div class="attach-thumb" class:uploading={file.uploading} title={file.name}>
                  <img src={file.previewUrl} alt={file.name} />
                  {#if file.uploading}
                    <span class="attach-thumb-status" aria-label="Uploading"></span>
                  {/if}
                  <button
                    type="button"
                    class="attach-thumb-remove"
                    aria-label={`Remove ${file.name}`}
                    onclick={() => removeAttachment(file.localId)}
                  >
                    &times;
                  </button>
                </div>
              {:else}
                <span class="attach-chip" class:uploading={file.uploading}>
                  <span class="attach-chip-ext">{fileExtLabel(file.name, file.mime)}</span>
                  <span class="chip-meta">
                    <span class="chip-name">{file.name}</span>
                    <span class="chip-size">
                      {file.uploading ? 'Uploading...' : formatFileSize(file.size)}
                    </span>
                  </span>
                  <button
                    type="button"
                    class="chip-remove"
                    aria-label={`Remove ${file.name}`}
                    onclick={() => removeAttachment(file.localId)}
                  >
                    &times;
                  </button>
                </span>
              {/if}
            {/each}
          </div>
        {/if}

        <div class="composer-row">
          <input
            bind:this={fileInputEl}
            type="file"
            multiple
            class="sr-only"
            onchange={handleFilesSelected}
          />
          <button
            type="button"
            class="icon-btn"
            aria-label="Attach files"
            title="Attach files"
            onclick={() => fileInputEl?.click()}
          >
            <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" aria-hidden="true">
              <path d="M12 5v14M5 12h14" />
            </svg>
          </button>

          <div
            id="chat-input"
            bind:this={composerEl}
            role="textbox"
            aria-multiline="true"
            aria-label={replyingTo ? 'Reply' : (activeAgent.name ? `Message ${activeAgent.name}` : 'Message')}
            contenteditable="plaintext-only"
            tabindex="0"
            data-placeholder={replyingTo ? 'Reply...' : (activeAgent.name ? `Message ${activeAgent.name}...` : 'Message...')}
            class="composer-field composer-editor"
            oninput={syncComposerState}
            onkeydown={handleComposerKeydown}
            onpaste={handleComposerPaste}
            onblur={saveComposerSelection}
            onkeyup={saveComposerSelection}
            onmouseup={saveComposerSelection}
          ></div>

          <button
            type="submit"
            class="send-btn"
            aria-label="Send message"
            disabled={uploadingAttachments || (!hasComposerInput && readyAttachments.length === 0)}
          >
            <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <path d="M12 19V5" />
              <path d="m5 12 7-7 7 7" />
            </svg>
          </button>
        </div>
      </form>
      </div>
    </main>
  </div>

  <!-- Right Resizable & Collapsible Side Panel -->
  <button
    type="button"
    class="panel-backdrop"
    class:open={panelOpen}
    aria-label="Close agent panel"
    tabindex={panelOpen ? 0 : -1}
    onclick={() => (panelOpen = false)}
  ></button>

  <div
    class="right-panel-slot"
    class:open={panelOpen}
    class:no-anim={resizingSide === 'right'}
    inert={!panelOpen || undefined}
  >
    <aside
      class="right-panel"
      class:open={panelOpen}
      class:no-anim={resizingSide === 'right'}
      aria-label="Agent settings"
      aria-hidden={!panelOpen}
    >
      <div
        class="resize-handle left-edge"
        class:active={resizingSide === 'right'}
        role="separator"
        aria-orientation="vertical"
        aria-label="Resize right panel"
        onpointerdown={(e) => startResize('right', e)}
      ></div>

      <div class="panel-top">
        <button
          type="button"
          class="icon-btn panel-close"
          aria-label="Close panel"
          onclick={() => (panelOpen = false)}
        >
          <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" aria-hidden="true">
            <path d="M18 6 6 18M6 6l12 12" />
          </svg>
        </button>
      </div>

      <div class="panel-body">
        <div class="panel-hero">
          <div class="hero-avatar">
            <AgentAvatar
              avatar={activeAgent.avatar || ''}
              seed={activeAgent.id}
              size={72}
              working={isWorking}
            />
          </div>

          <form
            class="hero-name-form"
            onsubmit={(e) => {
              e.preventDefault();
              renameInputEl?.blur();
            }}
          >
            <label for="panel-agent-name" class="sr-only">Agent name</label>
            <input
              id="panel-agent-name"
              bind:this={renameInputEl}
              bind:value={renameValue}
              type="text"
              size={Math.max(renameValue.length, 1)}
              maxlength="48"
              title="Click to rename"
              class="hero-name-input"
              onblur={commitRename}
              onkeydown={(e) => {
                if (e.key === 'Escape') {
                  e.stopPropagation();
                  renameValue = activeAgent.name;
                  renameInputEl?.blur();
                }
              }}
            />
          </form>
        </div>

        <div class="card-surface avatar-card">
          <div class="avatar-card-head">
            <div class="avatar-tabs" role="tablist" aria-label="Avatar source">
              <button
                type="button"
                role="tab"
                aria-selected={avatarTab === 'shapes'}
                class="avatar-tab"
                class:active={avatarTab === 'shapes'}
                onclick={() => (avatarTab = 'shapes')}
              >
                Shapes
              </button>
              <button
                type="button"
                role="tab"
                aria-selected={avatarTab === 'upload'}
                class="avatar-tab"
                class:active={avatarTab === 'upload'}
                onclick={() => (avatarTab = 'upload')}
              >
                Upload
              </button>
            </div>

            {#if activeAgent.avatar}
              <button
                type="button"
                class="reset-btn"
                disabled={savingProfile}
                onclick={resetAvatar}
              >
                Reset
              </button>
            {/if}
          </div>

          {#if avatarTab === 'shapes'}
            <div class="shape-grid">
              {#each AVATAR_SHAPES as shape (shape.id)}
                {@const selected =
                  resolvedActiveAvatar.kind === 'preset' &&
                  resolvedActiveAvatar.shape.id === shape.id}
                <button
                  type="button"
                  class="shape-choice"
                  data-selected={selected ? 'true' : 'false'}
                  title={shape.label}
                  aria-label={shape.label}
                  disabled={savingProfile}
                  onclick={() => selectShape(shape.id)}
                >
                  <AgentAvatar
                    avatar={makePresetAvatar(shape.id, currentColorId)}
                    seed={shape.id}
                    size={36}
                    working={selected}
                  />
                </button>
              {/each}
            </div>

            <div class="swatch-divider"></div>

            <div class="color-grid" role="radiogroup" aria-label="Avatar color">
              {#each AVATAR_COLORS as color (color.id)}
                {@const selected =
                  resolvedActiveAvatar.kind === 'preset' &&
                  resolvedActiveAvatar.color.id === color.id}
                <button
                  type="button"
                  role="radio"
                  aria-checked={selected}
                  aria-label={color.label}
                  title={color.label}
                  class="color-swatch"
                  data-selected={selected ? 'true' : 'false'}
                  disabled={savingProfile}
                  onclick={() => selectColor(color.id)}
                >
                  <span
                    class="swatch-orb"
                    style={`background: radial-gradient(circle at 35% 30%, ${color.caustic} 0%, ${color.mid} 48%, ${color.deep} 100%);`}
                  ></span>
                </button>
              {/each}
            </div>
          {:else}
            <div class="upload-pane">
              <input
                bind:this={avatarUploadEl}
                type="file"
                accept="image/*"
                class="sr-only"
                onchange={handleAvatarUpload}
              />
              <button
                type="button"
                class="pill-primary"
                disabled={savingProfile}
                onclick={() => avatarUploadEl?.click()}
              >
                {resolvedActiveAvatar.kind === 'image' ? 'Replace image' : 'Choose image'}
              </button>
              <p class="upload-hint">PNG, JPG, WebP, or GIF. Automatically cropped to a square.</p>
            </div>
          {/if}

          {#if avatarError}
            <p class="panel-error" role="alert">{avatarError}</p>
          {/if}
        </div>

        {#if agents.length > 1}
          <div class="panel-danger-zone">
            <button
              type="button"
              class="panel-delete-btn"
              onclick={() => {
                panelOpen = false;
                sidebarRef?.requestDeleteAgent(activeAgent);
              }}
            >
              Delete agent
            </button>
          </div>
        {/if}
      </div>
    </aside>
  </div>

  {#if selectionQuote}
    <button
      type="button"
      class="quote-float-pill"
      style={`left:${selectionQuote.x}px;top:${selectionQuote.y}px;`}
      onmousedown={(e) => e.preventDefault()}
      onclick={addSelectionQuote}
    >
      <span>Add to chat</span>
      <kbd class="quote-float-kbd">⌘L</kbd>
    </button>
  {/if}

  {#if lightboxImage}
    <div
      class="lightbox-backdrop"
      role="dialog"
      aria-modal="true"
      aria-label={lightboxImage.name}
    >
      <button
        type="button"
        class="lightbox-scrim"
        aria-label="Close image preview"
        onclick={() => (lightboxImage = null)}
      ></button>
      <div class="lightbox-card">
        <div class="lightbox-bar">
          <span class="lightbox-title">{lightboxImage.name}</span>
          <div class="lightbox-actions">
            <a class="lightbox-btn" href={lightboxImage.downloadUrl} download={lightboxImage.name}>
              Download
            </a>
            <button
              type="button"
              class="lightbox-btn"
              aria-label="Close"
              onclick={() => (lightboxImage = null)}
            >
              Close
            </button>
          </div>
        </div>
        <img class="lightbox-img" src={lightboxImage.url} alt={lightboxImage.name} />
      </div>
    </div>
  {/if}

  <CommandMenu
    bind:open={commandOpen}
    {agents}
    {workingAgents}
    {safeMode}
    onSelectAgent={pickAgent}
    onSelectMessage={jumpToMessage}
    onNewAgent={() => sidebarRef?.openCreateDialog('agent')}
    onNewSection={() => sidebarRef?.openCreateDialog('section')}
    {onToggleSafeMode}
    {onOpenInspect}
  />
</div>

<style>
  .chat-layout {
    display: flex;
    height: 100dvh;
    overflow: hidden;
    background: var(--bg-canvas);
  }

  .chat-layout.resizing {
    user-select: none;
    cursor: col-resize;
  }

  .safe-frame {
    position: fixed;
    inset: 0;
    z-index: 60;
    pointer-events: none;
    border: 3px solid var(--ring0-accent);
    box-shadow: inset 0 0 18px rgba(227, 160, 72, 0.16);
  }

  .panel-backdrop {
    display: none;
  }

  /* Left Resizable Sidebar (darker tint; snaps to 72px icon rail) */
  .sidebar {
    width: var(--left-w, 276px);
    flex-shrink: 0;
    height: 100dvh;
    position: relative;
    display: flex;
    flex-direction: column;
    background: var(--bg-left-sidebar);
    border-right: 1px solid var(--border);
    transition: width 200ms cubic-bezier(0.22, 1, 0.36, 1);
  }

  .no-anim {
    transition: none !important;
  }

  /* Resize Edge Handles */
  .resize-handle {
    position: absolute;
    top: 0;
    bottom: 0;
    width: 8px;
    z-index: 25;
    cursor: col-resize;
  }

  .resize-handle.right-edge {
    right: -4px;
  }

  .resize-handle.left-edge {
    left: -4px;
  }

  .resize-handle::after {
    content: '';
    position: absolute;
    top: 0;
    bottom: 0;
    left: 3px;
    width: 2px;
    background: transparent;
    transition: background-color 140ms ease;
  }

  .resize-handle:hover::after,
  .resize-handle.active::after {
    background: var(--border-hover);
  }

  /* Main Chat Column */
  .chat-column {
    flex: 1;
    min-width: 0;
    height: 100dvh;
    display: flex;
    flex-direction: column;
    position: relative;
    overflow: hidden;
  }

  .floating-top {
    position: absolute;
    top: 0;
    left: 0;
    right: 0;
    z-index: 20;
    padding: 12px 24px 18px;
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 8px;
    background: linear-gradient(to bottom, var(--bg-canvas) 48%, transparent);
    pointer-events: none;
  }

  .floating-pill {
    pointer-events: auto;
    display: inline-flex;
    align-items: center;
    gap: 8px;
    border-radius: 9999px;
    background: var(--bg-surface);
    border: 1px solid var(--border);
    box-shadow: var(--card-shadow);
    color: var(--text-primary);
    transition: background-color 180ms ease;
  }

  .floating-pill:hover {
    background: var(--bg-surface-muted);
  }

  .agent-pill {
    height: 38px;
    padding: 0 16px 0 8px;
    gap: 8px;
    font-size: 14.5px;
    font-weight: 500;
    line-height: 22px;
    letter-spacing: -0.01em;
    max-width: min(380px, calc(100vw - 120px));
  }

  .agent-pill.working {
    border-color: color-mix(in srgb, var(--accent) 28%, var(--border));
  }

  .agent-pill-skeleton {
    pointer-events: none;
  }

  .skel-dot {
    width: 24px;
    height: 24px;
    border-radius: 9999px;
    background: var(--bg-surface-muted);
    flex-shrink: 0;
  }

  .skel-bar {
    width: 64px;
    height: 12px;
    border-radius: 6px;
    background: var(--bg-surface-muted);
  }

  .pill-text-box {
    display: inline-flex;
    align-items: center;
    overflow: hidden;
    min-width: 0;
    max-width: 100%;
    transition: width 260ms cubic-bezier(0.22, 1, 0.36, 1);
  }

  .pill-agent-name {
    display: inline-block;
    white-space: nowrap;
  }

  .chat-stream {
    flex: 1;
    min-height: 0;
    width: 100%;
    overflow-y: auto;
    scrollbar-gutter: stable both-edges;
    overscroll-behavior-y: contain;
    padding: 0 24px;
    display: flex;
    flex-direction: column;
  }

  .stream-inner {
    flex: 1 0 auto;
    width: 100%;
    max-width: 700px;
    margin-inline: auto;
    padding: 66px 0 8px;
    display: flex;
    flex-direction: column;
    gap: 14px;
    font-size: 14.5px;
    line-height: 1.5;
    opacity: 0;
  }

  .stream-inner.ready {
    opacity: 1;
    transition: opacity 140ms ease-out;
  }

  .older-status {
    text-align: center;
    font-size: 11.5px;
    font-weight: 400;
    color: var(--text-muted);
    padding: 4px 0 8px;
    user-select: none;
  }

  .empty-state {
    margin: auto 0;
    padding: 48px 16px;
    text-align: center;
    display: flex;
    flex-direction: column;
    align-items: center;
  }

  .empty-avatar {
    margin-bottom: 14px;
  }

  .empty-title {
    margin: 0;
    font-size: 15px;
    font-weight: 500;
    color: var(--text-primary);
  }

  .time-divider {
    text-align: center;
    font-size: 11.5px;
    font-weight: 400;
    color: var(--text-muted);
    padding: 12px 0 2px;
    user-select: none;
  }

  .time-divider.first {
    padding-top: 2px;
  }

  .msg-row {
    display: flex;
    width: 100%;
  }

  .msg-row.user {
    justify-content: flex-end;
  }

  .msg-row.model {
    justify-content: flex-start;
  }

  .msg-group {
    display: flex;
    flex-direction: column;
    align-items: flex-start;
    width: 100%;
    min-width: 0;
  }

  .msg-group.user {
    align-items: flex-end;
  }

  .msg-reply-ref {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    max-width: 76%;
    margin-bottom: 4px;
    padding: 4px 10px;
    border-radius: 12px;
    background: var(--bg-surface-muted);
    color: var(--text-secondary);
    font-size: 12.5px;
    line-height: 1.35;
    opacity: 0.85;
    transition: opacity 140ms ease, background-color 140ms ease;
  }

  .msg-reply-ref:hover {
    opacity: 1;
    color: var(--text-primary);
  }

  .msg-reply-ref svg {
    flex-shrink: 0;
    color: var(--text-muted);
  }

  .msg-reply-ref-text {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .msg-quotes {
    display: flex;
    flex-wrap: wrap;
    gap: 5px;
    max-width: 76%;
    margin-bottom: 4px;
  }

  .msg-quotes.user {
    justify-content: flex-end;
  }

  .msg-quote-chip {
    display: inline-flex;
    align-items: center;
    gap: 5px;
    max-width: 100%;
    padding: 4px 10px;
    border-radius: 12px;
    background: var(--bg-surface);
    border: 1px solid var(--border-strong);
    color: var(--text-secondary);
    font-size: 12.5px;
    line-height: 1.35;
    transition: background-color 130ms ease, color 130ms ease;
  }

  .msg-quote-chip:not(.static):hover {
    background: var(--bg-surface-muted);
    color: var(--text-primary);
  }

  .msg-quote-chip svg {
    flex-shrink: 0;
    color: var(--text-muted);
  }

  .msg-quote-text {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .bubble-inline-quote {
    display: inline-flex;
    align-items: center;
    gap: 4px;
    height: 20px;
    max-width: min(320px, 100%);
    vertical-align: top;
    margin: 1px 2px;
    padding: 0 7px;
    border-radius: 7px;
    background: var(--bg-surface);
    border: 1px solid var(--border-strong);
    color: var(--text-primary);
    font-size: 13px;
    line-height: 1;
    transition: background-color 120ms ease, opacity 120ms ease;
  }

  .bubble-inline-quote:not(.static):hover {
    background: var(--bg-canvas);
  }

  .bubble-inline-quote.on-user {
    background: rgba(255, 255, 255, 0.18);
    border-color: rgba(255, 255, 255, 0.28);
    color: var(--user-text);
  }

  .bubble-inline-quote.on-user:not(.static):hover {
    background: rgba(255, 255, 255, 0.26);
  }

  .bubble-inline-quote svg {
    flex-shrink: 0;
    opacity: 0.85;
  }

  .bubble-inline-quote-text {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .msg-bubble-line {
    display: flex;
    align-items: center;
    gap: 6px;
    width: 100%;
    min-width: 0;
  }

  .msg-bubble-line.user {
    flex-direction: row-reverse;
  }

  .question-card-wrap {
    width: 100%;
    max-width: 480px;
    border-radius: 24px;
  }

  .retry-btn {
    height: 26px;
    padding: 0 12px;
    border-radius: 9999px;
    font-size: 12.5px;
    font-weight: 500;
    color: var(--err);
    background: color-mix(in srgb, var(--err) 12%, transparent);
    display: inline-flex;
    align-items: center;
    justify-content: center;
    flex-shrink: 0;
    transition: background-color 180ms ease, color 180ms ease;
  }

  .retry-btn:hover:not(:disabled) {
    background: color-mix(in srgb, var(--err) 24%, transparent);
    color: color-mix(in srgb, var(--err) 82%, var(--text-primary));
  }

  .retry-btn:disabled {
    opacity: 0.5;
    cursor: default;
  }

  .panel-danger-zone {
    width: 100%;
    margin-top: auto;
    padding-top: 16px;
    display: flex;
    justify-content: center;
  }

  .panel-delete-btn {
    width: 100%;
    height: 36px;
    border-radius: 9999px;
    background: var(--err-soft);
    color: var(--err);
    font-size: 13.5px;
    font-weight: 500;
    display: inline-flex;
    align-items: center;
    justify-content: center;
  }

  .panel-delete-btn:hover {
    background: color-mix(in srgb, var(--err) 20%, transparent);
  }

  .msg-actions {
    display: inline-flex;
    align-items: center;
    gap: 2px;
    flex-shrink: 0;
    opacity: 0;
    pointer-events: none;
    transition: opacity 130ms ease;
  }

  .msg-row:hover .msg-actions,
  .msg-row:focus-within .msg-actions,
  .msg-row.actions-open .msg-actions {
    opacity: 1;
    pointer-events: auto;
  }

  .msg-reactions {
    display: flex;
    flex-wrap: wrap;
    gap: 5px;
    margin-top: -5px;
    padding: 0 8px;
    position: relative;
    z-index: 2;
    user-select: none;
    -webkit-user-select: none;
  }

  .msg-reactions.user {
    justify-content: flex-end;
  }

  .rx-badge {
    display: inline-flex;
    align-items: center;
    gap: 4px;
    height: 25px;
    padding: 0 8px;
    border-radius: 9999px;
    background: var(--bg-surface);
    border: 1px solid var(--border-strong);
    box-shadow: 0 1px 3px rgba(0, 0, 0, 0.08), 0 0 0 1.5px var(--bg-canvas);
    font-size: 13px;
    line-height: 1;
    color: var(--text-secondary);
    user-select: none;
    -webkit-user-select: none;
    transform-origin: center;
    transition: transform 120ms ease, border-color 120ms ease, background-color 120ms ease;
  }

  .rx-badge:hover {
    transform: translateY(-1px);
    border-color: var(--border-hover);
  }

  .rx-badge:active {
    transform: scale(0.92);
  }

  .rx-badge.mine {
    background: color-mix(in srgb, var(--accent) 13%, var(--bg-surface));
    border-color: color-mix(in srgb, var(--accent) 36%, var(--border-strong));
    color: var(--accent);
  }

  .rx-badge.mine:hover {
    background: color-mix(in srgb, var(--accent) 18%, var(--bg-surface));
    border-color: color-mix(in srgb, var(--accent) 50%, var(--border-strong));
  }

  .rx-badge.stamp {
    animation: rx-stamp 300ms cubic-bezier(0.22, 1, 0.36, 1);
  }

  @keyframes rx-stamp {
    0% {
      opacity: 0;
      transform: scale(1.75) rotate(-10deg) translateY(-5px);
    }
    55% {
      opacity: 1;
      transform: scale(0.88) rotate(2.5deg) translateY(0);
    }
    80% {
      transform: scale(1.06) rotate(-1deg);
    }
    100% {
      opacity: 1;
      transform: scale(1) rotate(0deg);
    }
  }

  .rx-badge-emoji {
    font-size: 13.5px;
    line-height: 1;
    pointer-events: none;
  }

  .rx-badge-count {
    font-size: 11.5px;
    font-weight: 500;
    pointer-events: none;
  }

  .msg-highlight {
    box-shadow: 0 0 0 2px var(--accent);
  }

  .quote-float-pill {
    position: fixed;
    z-index: 80;
    transform: translate(-50%, -100%);
    display: inline-flex;
    align-items: center;
    gap: 7px;
    height: 32px;
    padding: 0 10px 0 12px;
    border-radius: 10px;
    background: var(--bg-surface);
    color: var(--text-primary);
    border: 1px solid var(--border-strong);
    box-shadow: var(--card-shadow);
    font-size: 13px;
    font-weight: 500;
    white-space: nowrap;
    animation: ui-pop-in 110ms cubic-bezier(0.22, 1, 0.36, 1);
  }

  .quote-float-pill:hover {
    background: var(--bg-surface-muted);
  }

  .quote-float-kbd {
    font-family: var(--font-sans);
    font-size: 11px;
    font-weight: 500;
    color: var(--text-muted);
    background: var(--bg-surface-muted);
    border-radius: 5px;
    padding: 1px 5px;
    line-height: 1.4;
  }

  .error-note {
    align-self: center;
    padding: 5px 5px 5px 15px;
    border-radius: 9999px;
    background: var(--err-soft);
    color: var(--err);
    font-size: 13px;
    line-height: 1.35;
    display: flex;
    align-items: center;
    gap: 10px;
  }

  .typing-slot {
    height: 32px;
    flex-shrink: 0;
    display: flex;
    align-items: center;
    padding: 0 4px;
    pointer-events: none;
  }

  .typing-inner {
    display: inline-flex;
    align-items: center;
    gap: 8px;
    opacity: 0;
    transform: translateY(3px);
    transition: opacity 180ms ease, transform 180ms cubic-bezier(0.22, 1, 0.36, 1);
  }

  .typing-slot.active .typing-inner {
    opacity: 1;
    transform: translateY(0);
  }

  .typing-dots {
    display: inline-flex;
    align-items: center;
    gap: 4px;
  }

  .typing-label {
    font-size: 13px;
    font-weight: 500;
  }

  .composer-wrap {
    position: sticky;
    bottom: 0;
    z-index: 20;
    flex-shrink: 0;
    width: 100%;
    padding: 0 0 16px;
    pointer-events: none;
    /* Solid canvas up to exact bottom corner tangent (16px bottom + 22px radius = 38px),
       100% transparent above so text flows right to the textbox and never peeks below it. */
    background: linear-gradient(
      to top,
      var(--bg-canvas) 0px,
      var(--bg-canvas) 38px,
      transparent 38px
    );
  }

  .scroll-bottom-slot {
    position: absolute;
    left: 50%;
    bottom: calc(100% + 12px);
    transform: translateX(-50%);
    pointer-events: none;
  }

  .scroll-bottom-btn {
    width: 34px;
    height: 34px;
    border-radius: 9999px;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    background: var(--bg-surface);
    color: var(--text-secondary);
    border: 1px solid var(--border-strong);
    box-shadow: var(--card-shadow);
    opacity: 0;
    transform: translateY(6px);
    pointer-events: none;
    transition:
      opacity 160ms ease,
      transform 180ms cubic-bezier(0.22, 1, 0.36, 1),
      background-color 180ms ease;
  }

  .scroll-bottom-btn.visible {
    opacity: 1;
    transform: translateY(0);
    pointer-events: auto;
  }

  .scroll-bottom-btn:hover {
    background: var(--bg-surface-muted);
    color: var(--text-primary);
  }

  .composer-box {
    max-width: 700px;
    margin-inline: auto;
    pointer-events: auto;
  }

  .composer-reply-bar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 10px;
    padding: 8px 10px 8px 12px;
    margin-bottom: 6px;
    border-radius: 14px;
    background: var(--bg-surface-muted);
    color: var(--text-secondary);
    font-size: 13px;
    line-height: 1.35;
  }

  .composer-reply-text {
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .composer-reply-close {
    width: 22px;
    height: 22px;
    border-radius: 9999px;
    color: var(--text-muted);
    display: inline-flex;
    align-items: center;
    justify-content: center;
    flex-shrink: 0;
  }

  .composer-reply-close:hover {
    background: var(--border);
    color: var(--text-primary);
  }

  .attach-chips {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 8px;
    padding: 4px 4px 10px;
  }

  .attach-thumb {
    position: relative;
    width: 56px;
    height: 56px;
    border-radius: 14px;
    overflow: hidden;
    border: 1px solid var(--border-strong);
    background: var(--bg-surface-muted);
    flex-shrink: 0;
  }

  .attach-thumb.uploading img {
    opacity: 0.55;
  }

  .attach-thumb img {
    width: 100%;
    height: 100%;
    object-fit: cover;
    display: block;
  }

  .attach-thumb-status {
    position: absolute;
    inset: 0;
    margin: auto;
    width: 16px;
    height: 16px;
    border-radius: 9999px;
    border: 2px solid rgba(255, 255, 255, 0.35);
    border-top-color: #ffffff;
    animation: att-spin 700ms linear infinite;
  }

  .attach-thumb-remove {
    position: absolute;
    top: 4px;
    right: 4px;
    width: 18px;
    height: 18px;
    border-radius: 9999px;
    background: rgba(15, 23, 42, 0.72);
    color: #ffffff;
    font-size: 12px;
    line-height: 1;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    transition: background-color 140ms ease, transform 140ms ease;
  }

  .attach-thumb-remove:hover {
    background: rgba(15, 23, 42, 0.92);
    transform: scale(1.06);
  }

  .attach-chip {
    display: inline-flex;
    align-items: center;
    gap: 8px;
    height: 44px;
    padding: 4px 10px 4px 6px;
    border-radius: 14px;
    background: var(--bg-surface-muted);
    border: 1px solid var(--border);
    color: var(--text-primary);
    max-width: 240px;
  }

  .attach-chip.uploading {
    opacity: 0.72;
  }

  .attach-chip-ext {
    height: 30px;
    min-width: 34px;
    padding: 0 6px;
    border-radius: 8px;
    background: var(--bg-surface);
    border: 1px solid var(--border-strong);
    color: var(--text-secondary);
    font-size: 10px;
    font-weight: 600;
    letter-spacing: 0.02em;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    flex-shrink: 0;
  }

  .chip-meta {
    display: flex;
    flex-direction: column;
    min-width: 0;
    line-height: 1.25;
  }

  .chip-name {
    font-size: 12.5px;
    font-weight: 500;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .chip-size {
    font-size: 11px;
    color: var(--text-muted);
  }

  .chip-remove {
    width: 20px;
    height: 20px;
    border-radius: 9999px;
    font-size: 14px;
    line-height: 1;
    color: var(--text-muted);
    display: inline-flex;
    align-items: center;
    justify-content: center;
    flex-shrink: 0;
  }

  .chip-remove:hover {
    background: var(--border);
    color: var(--text-primary);
  }

  .msg-attachments {
    display: flex;
    flex-wrap: wrap;
    gap: 8px;
    max-width: 76%;
    margin-bottom: 6px;
  }

  .msg-attachments.user {
    justify-content: flex-end;
  }

  .msg-att-img-btn {
    padding: 0;
    border-radius: 16px;
    overflow: hidden;
    border: 1px solid var(--border-strong);
    background: var(--bg-surface-muted);
    display: block;
    line-height: 0;
    transition: transform 160ms ease, border-color 160ms ease;
  }

  .msg-att-img-btn:hover {
    border-color: var(--border-hover);
    transform: translateY(-1px);
  }

  .msg-att-img {
    display: block;
    max-width: 280px;
    max-height: 260px;
    width: auto;
    height: auto;
    object-fit: cover;
  }

  .msg-att-file {
    display: inline-flex;
    align-items: center;
    gap: 10px;
    padding: 8px 12px 8px 8px;
    border-radius: 14px;
    background: var(--bg-surface);
    border: 1px solid var(--border-strong);
    color: var(--text-primary);
    text-decoration: none;
    max-width: 280px;
    transition: background-color 160ms ease, border-color 160ms ease;
  }

  .msg-att-file:hover {
    background: color-mix(in srgb, var(--bg-surface-muted) 40%, var(--bg-surface));
    border-color: color-mix(in srgb, var(--border-hover) 55%, var(--border-strong));
  }

  .msg-att-badge {
    height: 32px;
    min-width: 36px;
    padding: 0 7px;
    border-radius: 8px;
    background: var(--bg-surface-muted);
    border: 1px solid var(--border);
    color: var(--text-secondary);
    font-size: 10.5px;
    font-weight: 600;
    letter-spacing: 0.02em;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    flex-shrink: 0;
  }

  .msg-att-meta {
    display: flex;
    flex-direction: column;
    min-width: 0;
    line-height: 1.3;
  }

  .msg-att-name {
    font-size: 13px;
    font-weight: 500;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .msg-att-size {
    font-size: 11.5px;
    color: var(--text-muted);
  }

  .msg-att-dl {
    color: var(--text-muted);
    flex-shrink: 0;
    margin-left: 2px;
  }

  .drop-overlay {
    position: absolute;
    inset: 12px;
    z-index: 60;
    border-radius: 22px;
    background: color-mix(in srgb, var(--bg-canvas) 82%, transparent);
    backdrop-filter: blur(6px);
    -webkit-backdrop-filter: blur(6px);
    border: 1.5px dashed var(--accent);
    display: flex;
    align-items: center;
    justify-content: center;
    pointer-events: none;
  }

  .drop-overlay-card {
    display: inline-flex;
    align-items: center;
    gap: 10px;
    padding: 12px 20px;
    border-radius: 9999px;
    background: var(--bg-surface);
    border: 1px solid var(--border-strong);
    box-shadow: var(--card-shadow);
    color: var(--accent);
    font-size: 14px;
    font-weight: 500;
  }

  .lightbox-backdrop {
    position: fixed;
    inset: 0;
    z-index: 120;
    display: flex;
    align-items: center;
    justify-content: center;
    padding: 24px;
  }

  .lightbox-scrim {
    position: absolute;
    inset: 0;
    background: rgba(9, 11, 16, 0.72);
    backdrop-filter: blur(6px);
    -webkit-backdrop-filter: blur(6px);
  }

  .lightbox-card {
    position: relative;
    z-index: 1;
    max-width: min(92vw, 960px);
    max-height: 90vh;
    display: flex;
    flex-direction: column;
    gap: 10px;
    padding: 12px;
    border-radius: 22px;
    background: var(--bg-surface);
    border: 1px solid var(--border-strong);
    box-shadow: var(--card-shadow);
  }

  .lightbox-bar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    padding: 2px 4px;
  }

  .lightbox-title {
    font-size: 13.5px;
    font-weight: 500;
    color: var(--text-primary);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .lightbox-actions {
    display: flex;
    align-items: center;
    gap: 6px;
    flex-shrink: 0;
  }

  .lightbox-btn {
    height: 30px;
    padding: 0 12px;
    border-radius: 9999px;
    background: var(--bg-surface-muted);
    color: var(--text-primary);
    font-size: 12.5px;
    font-weight: 500;
    text-decoration: none;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    transition: background-color 150ms ease;
  }

  .lightbox-btn:hover {
    background: var(--border-strong);
  }

  .lightbox-img {
    display: block;
    max-width: 100%;
    max-height: calc(90vh - 72px);
    border-radius: 12px;
    object-fit: contain;
    background: var(--bg-canvas);
  }

  @keyframes att-spin {
    to {
      transform: rotate(360deg);
    }
  }

  .composer-row {
    display: flex;
    align-items: flex-end;
    gap: 8px;
  }

  /* Right Resizable & Collapsible Side Panel */
  .right-panel-slot {
    width: 0;
    flex-shrink: 0;
    overflow: clip;
    transition: width 220ms cubic-bezier(0.22, 1, 0.36, 1);
  }

  .right-panel-slot.open {
    width: var(--right-w, 312px);
  }

  .right-panel {
    width: var(--right-w, 312px);
    position: relative;
    height: 100dvh;
    display: flex;
    flex-direction: column;
    background: var(--bg-sidebar);
    border-left: 1px solid var(--border);
    overflow-y: auto;
    transform: translateX(100%);
    transition: transform 220ms cubic-bezier(0.22, 1, 0.36, 1);
  }

  .right-panel.open {
    transform: translateX(0);
  }

  .panel-top {
    padding: 12px 14px 4px;
    display: flex;
    justify-content: flex-end;
  }

  .panel-close {
    width: 38px;
    height: 38px;
    background: var(--bg-surface);
    border: 1px solid var(--border);
    box-shadow: var(--card-shadow);
    transition: background-color 180ms ease;
  }

  .panel-close:hover {
    background: var(--bg-surface-muted);
    color: var(--text-primary);
  }

  .panel-body {
    padding: 6px 16px 24px;
    display: flex;
    flex-direction: column;
    gap: 18px;
  }

  .panel-hero {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 10px;
  }

  .hero-avatar {
    display: flex;
    align-items: center;
    justify-content: center;
  }

  .hero-name-form {
    width: 100%;
    display: flex;
    justify-content: center;
  }

  .hero-name-input {
    field-sizing: content;
    width: auto;
    min-width: 2ch;
    max-width: 100%;
    text-align: center;
    font-size: 16.5px;
    font-weight: 600;
    letter-spacing: -0.01em;
    padding: 4px 12px;
    border-radius: 10px;
    border: none;
    background: transparent;
    color: var(--text-primary);
    outline: none;
    cursor: text;
  }

  .hero-name-input:hover,
  .hero-name-input:focus {
    background: var(--bg-surface-muted);
  }

  .avatar-card {
    padding: 14px;
    display: flex;
    flex-direction: column;
    gap: 14px;
  }

  .avatar-card-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
  }

  .avatar-tabs {
    display: flex;
    align-items: center;
    gap: 4px;
  }

  .avatar-tab {
    padding: 4px 10px;
    border-radius: 9999px;
    font-size: 12.5px;
    font-weight: 500;
    color: var(--text-muted);
  }

  .avatar-tab:hover,
  .avatar-tab.active {
    color: var(--text-primary);
    background: var(--bg-surface-muted);
  }

  .reset-btn {
    padding: 4px 8px;
    border-radius: 9999px;
    font-size: 12px;
    color: var(--text-muted);
  }

  .reset-btn:hover {
    color: var(--text-primary);
    background: var(--bg-surface-muted);
  }

  .shape-grid {
    display: grid;
    grid-template-columns: repeat(4, 1fr);
    gap: 6px;
  }

  .shape-choice {
    aspect-ratio: 1;
    border-radius: 13px;
    display: flex;
    align-items: center;
    justify-content: center;
    background: transparent;
    border: 1.5px solid transparent;
  }

  .shape-choice:hover {
    background: var(--bg-surface-muted);
  }

  .shape-choice[data-selected="true"] {
    background: var(--bg-surface-muted);
    border-color: var(--border-hover);
  }

  @supports (corner-shape: squircle) {
    .shape-choice {
      corner-shape: squircle;
      border-radius: 18px;
    }
  }

  .swatch-divider {
    height: 1px;
    background: var(--border);
  }

  .color-grid {
    display: grid;
    grid-template-columns: repeat(5, 1fr);
    gap: 8px;
    justify-items: center;
  }

  .color-swatch {
    width: 30px;
    height: 30px;
    border-radius: 9999px;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    padding: 2px;
    border: 1.5px solid transparent;
  }

  .color-swatch:hover {
    border-color: var(--border-hover);
  }

  .color-swatch[data-selected="true"] {
    border-color: var(--text-primary);
  }

  .swatch-orb {
    width: 22px;
    height: 22px;
    border-radius: 9999px;
    display: block;
    box-shadow: inset 0 1px 1.5px rgba(255, 255, 255, 0.22);
  }

  .upload-pane {
    padding: 18px 8px 10px;
    display: flex;
    flex-direction: column;
    align-items: center;
    text-align: center;
    gap: 10px;
  }

  .upload-hint {
    margin: 0;
    font-size: 12px;
    line-height: 1.45;
    color: var(--text-muted);
  }

  .panel-error {
    margin: 0;
    font-size: 12px;
    color: var(--err);
    text-align: center;
  }

  @media (max-width: 1023px) {
    .right-panel-slot,
    .right-panel-slot.open {
      width: 0;
      overflow: visible;
    }

    .right-panel {
      position: fixed;
      right: 0;
      top: 0;
      z-index: 40;
      width: min(312px, 86vw);
      box-shadow: -8px 0 24px rgba(0, 0, 0, 0.18);
    }

    .right-panel .resize-handle {
      display: none;
    }

    .panel-backdrop {
      display: block;
      position: fixed;
      inset: 0;
      z-index: 30;
      background: rgba(0, 0, 0, 0.25);
      opacity: 0;
      pointer-events: none;
      transition: opacity 220ms ease;
    }

    .panel-backdrop.open {
      opacity: 1;
      pointer-events: auto;
    }
  }

  @media (max-width: 767px) {
    .floating-top,
    .chat-stream {
      padding-inline: 16px;
    }
  }

  @media (prefers-reduced-motion: reduce) {
    .floating-pill,
    .panel-close,
    .scroll-bottom-btn,
    .right-panel-slot,
    .right-panel,
    .panel-backdrop,
    .sidebar,
    .stream-inner.ready {
      transition: none;
    }
  }
</style>
