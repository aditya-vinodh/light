async function requestJson(url, options = {}) {
  const res = await fetch(url, {
    headers: { 'Content-Type': 'application/json', ...(options.headers || {}) },
    ...options,
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) {
    throw new Error(data.error || data.message || `Request failed (${res.status})`);
  }
  return data;
}

export function fetchAgents() {
  return requestJson('/api/agents');
}

export function markAgentRead(agentId, eventId = null) {
  const payload = { agent_id: agentId };
  if (eventId != null) payload.event_id = eventId;
  return requestJson('/api/agents/read', {
    method: 'POST',
    body: JSON.stringify(payload),
  });
}

export function fetchInspectAgents(agentId = null) {
  const q = new URLSearchParams();
  if (agentId && agentId !== '*') q.set('agent_id', agentId);
  const qs = q.toString();
  return requestJson(`/api/inspect/agents${qs ? `?${qs}` : ''}`);
}

export function createAgent(name, sectionId = '') {
  return requestJson('/api/agents', {
    method: 'POST',
    body: JSON.stringify({ name, section_id: sectionId }),
  });
}

export function updateAgent(id, fields) {
  return requestJson('/api/agents', {
    method: 'PATCH',
    body: JSON.stringify({ id, ...fields }),
  });
}

export function deleteAgent(id) {
  const q = new URLSearchParams({ id });
  return requestJson(`/api/agents?${q.toString()}`, {
    method: 'DELETE',
  });
}

export function reorderAgents(payload) {
  return requestJson('/api/agents/reorder', {
    method: 'POST',
    body: JSON.stringify(payload),
  });
}

export function createSection(name) {
  return requestJson('/api/sections', {
    method: 'POST',
    body: JSON.stringify({ name }),
  });
}

export function renameSection(id, name) {
  return requestJson('/api/sections', {
    method: 'PATCH',
    body: JSON.stringify({ id, name }),
  });
}

export function deleteSection(id) {
  const q = new URLSearchParams({ id });
  return requestJson(`/api/sections?${q.toString()}`, {
    method: 'DELETE',
  });
}

export function fetchMessages(agentId, opts = {}) {
  const q = new URLSearchParams({ agent_id: agentId });
  if (opts.beforeId != null) q.set('before_id', String(opts.beforeId));
  if (opts.afterId != null) q.set('after_id', String(opts.afterId));
  if (opts.aroundId != null) q.set('around_id', String(opts.aroundId));
  if (opts.reactionsFrom != null) q.set('reactions_from', String(opts.reactionsFrom));
  if (opts.limit != null) q.set('limit', String(opts.limit));
  return requestJson(`/api/messages?${q.toString()}`);
}

export function fetchReactions(agentId, minId, maxId) {
  const q = new URLSearchParams({
    agent_id: agentId,
    min_id: String(minId),
    max_id: String(maxId),
  });
  return requestJson(`/api/reactions?${q.toString()}`);
}

export function searchAll(query, { signal } = {}) {
  const q = new URLSearchParams({ q: query });
  return requestJson(`/api/search?${q.toString()}`, { signal });
}

export async function uploadBlob(file) {
  const q = new URLSearchParams({ name: file.name || 'file' });
  if (file.type) q.set('mime', file.type);
  const res = await fetch(`/api/blobs?${q.toString()}`, {
    method: 'POST',
    headers: { 'Content-Type': file.type || 'application/octet-stream' },
    body: file,
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) {
    throw new Error(data.error || data.message || `Upload failed (${res.status})`);
  }
  return data;
}

export function blobUrl(blobId, download = false) {
  return `/api/blobs/${encodeURIComponent(blobId)}${download ? '?download=1' : ''}`;
}

export function formatFileSize(bytes) {
  const n = Number(bytes) || 0;
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
  return `${(n / (1024 * 1024)).toFixed(1)} MB`;
}

export function sendChat(agentId, message, requestId, opts = {}) {
  const payload = {
    agent_id: agentId,
    message,
    request_id: requestId,
  };
  if (opts.replyToId != null) payload.reply_to_id = opts.replyToId;
  if (opts.quotes && opts.quotes.length > 0) payload.quotes = opts.quotes;
  if (opts.attachments && opts.attachments.length > 0) payload.attachments = opts.attachments;
  return requestJson('/api/chat', {
    method: 'POST',
    body: JSON.stringify(payload),
  });
}

export function toggleReaction(agentId, eventId, emoji) {
  return requestJson('/api/messages/react', {
    method: 'POST',
    body: JSON.stringify({
      agent_id: agentId,
      event_id: eventId,
      emoji,
    }),
  });
}

export function answerQuestion(agentId, questionId, selected = [], otherText = '') {
  return requestJson('/api/questions/answer', {
    method: 'POST',
    body: JSON.stringify({
      agent_id: agentId,
      question_id: questionId,
      selected,
      other_text: otherText,
    }),
  });
}

export function retryChat(agentId) {
  return requestJson('/api/chat/retry', {
    method: 'POST',
    body: JSON.stringify({
      agent_id: agentId,
    }),
  });
}

export function fetchInspectEvents(opts = {}, { signal } = {}) {
  const q = new URLSearchParams();
  if (opts.agentId && opts.agentId !== '*') q.set('agent_id', opts.agentId);
  if (opts.kind && opts.kind !== 'all') q.set('kind', opts.kind);
  if (opts.q) q.set('q', opts.q);
  if (opts.beforeId != null) q.set('before_id', String(opts.beforeId));
  if (opts.afterId != null) q.set('after_id', String(opts.afterId));
  if (opts.limit != null) q.set('limit', String(opts.limit));
  return requestJson(`/api/inspect/events?${q.toString()}`, { signal });
}

export function fetchInspectEventDetail(id, { signal } = {}) {
  return requestJson(`/api/inspect/events/${encodeURIComponent(id)}`, { signal });
}

export function fetchHarnessFile(file, agentId = 'main') {
  const q = new URLSearchParams({ file, agent_id: agentId });
  return requestJson(`/api/inspect/harness?${q.toString()}`);
}

export function fetchHarnessVersions(agentId, file, limit = 50) {
  const q = new URLSearchParams({ agent_id: agentId, file, limit: String(limit) });
  return requestJson(`/api/inspect/harness/versions?${q.toString()}`);
}

export function fetchHarnessVersionDetail(id) {
  return requestJson(`/api/inspect/harness/versions/${encodeURIComponent(id)}`);
}

export async function saveHarnessFile(agentId, file, content) {
  const res = await fetch('/api/inspect/harness', {
    method: 'PUT',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ agent_id: agentId, file, content }),
  });
  const data = await res.json().catch(() => ({}));
  return { ok: Boolean(data.ok), message: data.message || data.error || '' };
}

export function rollbackHarnessFile(agentId, file) {
  return requestJson('/api/inspect/rollback', {
    method: 'POST',
    body: JSON.stringify({ agent_id: agentId, file }),
  });
}

export function fetchWorkspaceFiles(agentId, query = '') {
  const q = new URLSearchParams({ agent_id: agentId });
  if (query) q.set('q', query);
  return requestJson(`/api/inspect/workspace?${q.toString()}`);
}

export function fetchWorkspaceFile(agentId, path) {
  const q = new URLSearchParams({ agent_id: agentId, path });
  return requestJson(`/api/inspect/workspace/file?${q.toString()}`);
}

export function saveWorkspaceFile(agentId, path, content) {
  return requestJson('/api/inspect/workspace/file', {
    method: 'PUT',
    body: JSON.stringify({ agent_id: agentId, path, content }),
  });
}

export function deleteWorkspaceFile(agentId, path) {
  const q = new URLSearchParams({ agent_id: agentId, path });
  return requestJson(`/api/inspect/workspace/file?${q.toString()}`, {
    method: 'DELETE',
  });
}

export function fetchKvEntries(agentId, prefix = '') {
  const q = new URLSearchParams({ agent_id: agentId });
  if (prefix) q.set('prefix', prefix);
  return requestJson(`/api/inspect/kv?${q.toString()}`);
}

export function fetchKvEntry(agentId, key) {
  const q = new URLSearchParams({ agent_id: agentId, key });
  return requestJson(`/api/inspect/kv/entry?${q.toString()}`);
}

export function saveKvEntry(agentId, key, valueJson) {
  return requestJson('/api/inspect/kv/entry', {
    method: 'PUT',
    body: JSON.stringify({ agent_id: agentId, key, value_json: valueJson }),
  });
}

export function deleteKvEntry(agentId, key) {
  const q = new URLSearchParams({ agent_id: agentId, key });
  return requestJson(`/api/inspect/kv/entry?${q.toString()}`, {
    method: 'DELETE',
  });
}

export function fetchInspectBlobs({ q = '', limit = 60, offset = 0 } = {}) {
  const params = new URLSearchParams({ limit: String(limit), offset: String(offset) });
  if (q) params.set('q', q);
  return requestJson(`/api/inspect/blobs?${params.toString()}`);
}

export function fetchBlobText(blobId, startLine = 1, endLine = 250) {
  const q = new URLSearchParams({ start_line: String(startLine), end_line: String(endLine) });
  return requestJson(`/api/inspect/blobs/${encodeURIComponent(blobId)}/text?${q.toString()}`);
}

export function cancelSchedule(id) {
  return requestJson('/api/inspect/schedules/cancel', {
    method: 'POST',
    body: JSON.stringify({ id }),
  });
}

export function setSafeMode(enabled) {
  return requestJson('/api/safemode', {
    method: 'POST',
    body: JSON.stringify({ enabled }),
  });
}

export function subscribeState({ onState, onOpen, onError }) {
  const es = new EventSource('/api/events');
  es.addEventListener('open', () => onOpen?.());
  es.addEventListener('error', () => onError?.());
  es.addEventListener('state', (event) => {
    try {
      const payload = JSON.parse(event.data);
      onState?.(payload);
    } catch {
      // Ignore malformed chunk
    }
  });
  return () => es.close();
}

const timeFmt = new Intl.DateTimeFormat(undefined, {
  hour: 'numeric',
  minute: '2-digit',
});

const weekdayFmt = new Intl.DateTimeFormat(undefined, {
  weekday: 'short',
});

const dateFmt = new Intl.DateTimeFormat(undefined, {
  month: 'short',
  day: 'numeric',
});

const clockFmt = new Intl.DateTimeFormat(undefined, {
  hour: '2-digit',
  minute: '2-digit',
  second: '2-digit',
  hour12: false,
});

function dayKey(date) {
  return `${date.getFullYear()}-${date.getMonth()}-${date.getDate()}`;
}

export function shouldShowTimestamp(prevUnix, currUnix) {
  if (prevUnix == null) return true;
  if (currUnix - prevUnix >= 15 * 60) return true;
  const prev = new Date(prevUnix * 1000);
  const curr = new Date(currUnix * 1000);
  return dayKey(prev) !== dayKey(curr);
}

export function formatChatTimestamp(unixSeconds) {
  const date = new Date(unixSeconds * 1000);
  const now = new Date();
  const timeStr = timeFmt.format(date);

  const startOfToday = new Date(now.getFullYear(), now.getMonth(), now.getDate());
  const startOfMsg = new Date(date.getFullYear(), date.getMonth(), date.getDate());
  const diffDays = Math.round((startOfToday - startOfMsg) / 86_400_000);

  if (diffDays === 0) return `Today ${timeStr}`;
  if (diffDays === 1) return `Yesterday ${timeStr}`;
  if (diffDays > 1 && diffDays < 7) return `${weekdayFmt.format(date)} ${timeStr}`;
  return `${dateFmt.format(date)}, ${timeStr}`;
}

export function formatInspectTime(unixSeconds) {
  return clockFmt.format(new Date(unixSeconds * 1000));
}

export function formatInspectDateTime(unixSeconds) {
  if (!unixSeconds) return '-';
  const d = new Date(unixSeconds * 1000);
  const mm = String(d.getMonth() + 1).padStart(2, '0');
  const dd = String(d.getDate()).padStart(2, '0');
  return `${mm}-${dd} ${clockFmt.format(d)}`;
}

export function formatRelativeTime(unixSeconds, nowMs = Date.now()) {
  if (!unixSeconds) return '-';
  const diff = Math.round(unixSeconds - nowMs / 1000);
  const abs = Math.abs(diff);
  const suffix = diff >= 0 ? 'from now' : 'ago';
  if (abs < 60) return diff >= 0 ? `in ${abs}s` : `${abs}s ago`;
  if (abs < 3600) return diff >= 0 ? `in ${Math.round(abs / 60)}m` : `${Math.round(abs / 60)}m ago`;
  if (abs < 86400) return diff >= 0 ? `in ${(abs / 3600).toFixed(1)}h` : `${(abs / 3600).toFixed(1)}h ago`;
  return `${Math.round(abs / 86400)}d ${suffix}`;
}

export function formatDurationMs(ms) {
  const n = Number(ms) || 0;
  if (n < 1000) return `${Math.round(n)}ms`;
  return `${(n / 1000).toFixed(2)}s`;
}

export function formatCompactNumber(n) {
  const v = Number(n) || 0;
  if (v < 1000) return String(v);
  if (v < 1_000_000) return `${(v / 1000).toFixed(1)}k`;
  return `${(v / 1_000_000).toFixed(2)}M`;
}
