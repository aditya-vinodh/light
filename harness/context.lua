function build(state)
  local msgs = state.messages
  local max_messages = 40

  -- Include rolling compaction checkpoint from host.kv when available (dry-run safe)
  local ckpt = nil
  if host and host.kv and host.kv.get then
    local val = host.kv.get("compaction")
    if type(val) == "table" and type(val.summary) == "string" and #val.summary > 0 then
      ckpt = val
    end
  end

  local out = {}
  local tail = {}

  if ckpt and type(ckpt.up_to_event_id) == "number" and ckpt.up_to_event_id > 0 then
    for i = 1, #msgs do
      if type(msgs[i].id) ~= "number" or msgs[i].id > ckpt.up_to_event_id then
        tail[#tail + 1] = msgs[i]
      end
    end
    if #tail > max_messages then
      local trimmed = {}
      for i = #tail - max_messages + 1, #tail do
        trimmed[#trimmed + 1] = tail[i]
      end
      tail = trimmed
    end
    out[1] = {
      role = "user",
      text = "[Earlier conversation summary]\n" .. ckpt.summary,
    }
  elseif ckpt and type(ckpt.up_to_count) == "number" and ckpt.up_to_count > 0 and ckpt.up_to_count < #msgs then
    local start_idx = math.max(ckpt.up_to_count + 1, #msgs - max_messages + 1)
    out[1] = {
      role = "user",
      text = "[Earlier conversation summary]\n" .. ckpt.summary,
    }
    for i = start_idx, #msgs do
      tail[#tail + 1] = msgs[i]
    end
  else
    local start_idx = (#msgs > max_messages) and (#msgs - max_messages + 1) or 1
    for i = start_idx, #msgs do
      tail[#tail + 1] = msgs[i]
    end
  end

  for i = 1, #tail do
    out[#out + 1] = tail[i]
  end

  host.log("Building context with " .. #out .. " message(s)")
  return {
    model = "gemini-4-hydrogen",
    thinking_level = "low",
    system = state.system_md,
    messages = out,
  }
end
