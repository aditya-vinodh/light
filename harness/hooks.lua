-- Lifecycle hooks (run in a fresh sandbox each turn).

local CONV_KINDS = {
  user_msg = true,
  model_msg = true,
  agent_msg = true,
  question = true,
  question_answer = true,
  schedule_wake = true,
}

function before_turn(state)
  -- state: { agent_id, messages_count, user_text }
end

function after_turn(state)
  -- state: { agent_id, messages_count, user_text, reply_text, usage, tool_rounds }
  host.log(string.format(
    "after_turn [%s]: %d msgs | in=%d (cached=%d), out=%d",
    state.agent_id,
    state.messages_count,
    state.usage.total_input_tokens,
    state.usage.total_cached_tokens,
    state.usage.total_output_tokens
  ))

  -- Automatic Ring 1 rolling compaction keyed by event ID: whenever 50+ conversation
  -- messages accumulate past the last checkpoint, fold older turns into a concise
  -- checkpoint summary in host.kv without losing messages to tool_call/tool_result noise.
  local ckpt = host.kv.get("compaction")
  local last_id = (type(ckpt) == "table" and tonumber(ckpt.up_to_event_id)) or 0
  local keep_recent = 24
  local trigger_count = 50

  local rows = host.events.read({
    agent_id = state.agent_id,
    after_id = last_id > 0 and last_id or nil,
    limit = 400,
    newest_first = false,
  })
  if type(rows) ~= "table" then return end

  local conv = {}
  for i = 1, #rows do
    local r = rows[i]
    if CONV_KINDS[r.kind] then
      conv[#conv + 1] = r
    end
  end

  if #conv >= trigger_count then
    local cutoff = #conv - keep_recent
    local lines = {}
    for i = 1, cutoff do
      local r = conv[i]
      lines[#lines + 1] = string.format("[#%d %s/%s] %s", r.id, r.kind, r.role, tostring(r.content):sub(1, 500))
    end
    if #lines > 0 then
      local prev = (type(ckpt) == "table" and type(ckpt.summary) == "string") and ckpt.summary or "(none)"
      local prompt = "Previous summary:\n" .. prev .. "\n\nNewer messages to fold in:\n" .. table.concat(lines, "\n")
      local res, err = host.llm.call({
        model = "gemini-4-hydrogen",
        thinking_level = "low",
        system = "Write a concise factual summary preserving user preferences, decisions, open tasks, and important file/blob references. Keep under 250 words.",
        prompt = prompt,
      })
      if res and type(res.text) == "string" and #res.text > 0 then
        local up_to_id = conv[cutoff].id
        host.kv.set("compaction", {
          summary = res.text,
          up_to_event_id = up_to_id,
        })
        host.log("Compacted conversation checkpoint up to event #" .. tostring(up_to_id))
      elseif err then
        host.log("Compaction skipped: " .. tostring(err))
      end
    end
  end
end
