function list_tools()
  return {
    {
      name = "memory_write",
      description = "Create or overwrite a markdown/text file in your long-term workspace memory.",
      parameters = {
        type = "object",
        properties = {
          path = { type = "string", description = "Relative path, e.g. 'notes/user.md'." },
          content = { type = "string", description = "Full file content." },
        },
        required = { "path", "content" },
      },
    },
    {
      name = "memory_read",
      description = "Read a file from workspace memory with line numbers.",
      parameters = {
        type = "object",
        properties = {
          path = { type = "string", description = "Relative path to read." },
          start_line = { type = "integer", description = "Optional 1-based start line." },
          end_line = { type = "integer", description = "Optional 1-based end line." },
        },
        required = { "path" },
      },
    },
    {
      name = "memory_list",
      description = "List all files stored in workspace memory.",
      parameters = { type = "object" },
    },
    {
      name = "memory_search",
      description = "Full-text search across all workspace memory files.",
      parameters = {
        type = "object",
        properties = {
          query = { type = "string", description = "Search query." },
          limit = { type = "integer", description = "Max hits (default 20)." },
        },
        required = { "query" },
      },
    },
    {
      name = "session_search",
      description = "Full-text search across past conversation/event history (including pre-compaction and other agents).",
      parameters = {
        type = "object",
        properties = {
          query = { type = "string", description = "Search query." },
          agent_id = { type = "string", description = "Optional agent_id filter (omit to search all agents)." },
          limit = { type = "integer", description = "Max hits (default 20)." },
        },
        required = { "query" },
      },
    },
    {
      name = "session_read",
      description = "Read events from an agent's session log with optional ID/date/kind filters.",
      parameters = {
        type = "object",
        properties = {
          agent_id = { type = "string", description = "Agent ID (defaults to your own agent_id)." },
          after_id = { type = "integer", description = "Only events with id > after_id." },
          before_id = { type = "integer", description = "Only events with id < before_id." },
          since = { type = "integer", description = "Min unix timestamp (inclusive)." },
          until_ts = { type = "integer", description = "Max unix timestamp (inclusive)." },
          kind = { type = "string", description = "Filter by kind: user_msg, model_msg, tool_call, tool_result." },
          limit = { type = "integer", description = "Max rows (default 50)." },
          newest_first = { type = "boolean", description = "True to read newest events first." },
        },
      },
    },
    {
      name = "read_file",
      description = "Inspect an attached or created file by blob_id. Reads text/code/CSV/JSON files in line ranges, or loads images, PDFs, Office docs, audio, and video natively for visual/multimodal inspection.",
      parameters = {
        type = "object",
        properties = {
          blob_id = { type = "string", description = "The 64-char sha256 blob_id from an [Attached: ... blob:<id>] reference." },
          start_line = { type = "integer", description = "Optional 1-based start line for text files (default 1)." },
          end_line = { type = "integer", description = "Optional 1-based end line for text files (default start_line + 199)." },
          force = { type = "boolean", description = "Set true to override soft size warnings on large media/documents." },
        },
        required = { "blob_id" },
      },
    },
    {
      name = "create_agent",
      description = "Create a new peer agent (visible in the user's sidebar) or background worker subagent (hidden from sidebar, visible in /inspect) with its own isolated harness and workspace.",
      parameters = {
        type = "object",
        properties = {
          name = { type = "string", description = "Short display name (1 to 48 chars)." },
          kind = { type = "string", enum = { "worker", "peer" }, description = "'worker' for a background helper (default) or 'peer' for a sidebar teammate." },
          system_md = { type = "string", description = "Optional custom instructions/persona for the new agent's system.md." },
        },
        required = { "name" },
      },
    },
    {
      name = "list_agents",
      description = "List existing peer and worker agents, their IDs, kind, parent_id, and status.",
      parameters = {
        type = "object",
        properties = {
          kind = { type = "string", enum = { "peer", "worker" }, description = "Optional filter by agent kind." },
        },
      },
    },
    {
      name = "message_agent",
      description = "Send an internal message (and optional blob_id attachments) to another peer or worker agent, waking it asynchronously in parallel.",
      parameters = {
        type = "object",
        properties = {
          target_agent_id = { type = "string", description = "ID of the recipient agent (e.g. 'main' or 'worker-...')." },
          text = { type = "string", description = "Message or task instructions to deliver." },
          attachments = { type = "array", items = { type = "string" }, description = "Optional blob_ids to share zero-copy with the recipient." },
        },
        required = { "target_agent_id", "text" },
      },
    },
    {
      name = "peek_agent",
      description = "Inspect another agent's recent event log without waking it.",
      parameters = {
        type = "object",
        properties = {
          target_agent_id = { type = "string", description = "Agent ID to inspect." },
          limit = { type = "integer", description = "Max recent events to return (default 20)." },
        },
        required = { "target_agent_id" },
      },
    },
    {
      name = "archive_agent",
      description = "Archive/retire a finished worker subagent.",
      parameters = {
        type = "object",
        properties = {
          target_agent_id = { type = "string", description = "Worker agent ID to archive." },
        },
        required = { "target_agent_id" },
      },
    },
    {
      name = "schedule_wake",
      description = "Schedule yourself to wake up later (one-shot delay/timestamp, recurring interval, or 5-field local cron).",
      parameters = {
        type = "object",
        properties = {
          reason = { type = "string", description = "Why you are waking up (shown to you when the timer fires)." },
          in_seconds = { type = "integer", description = "One-shot delay in seconds (>= 5)." },
          run_at = { type = "integer", description = "One-shot Unix timestamp (seconds)." },
          interval_seconds = { type = "integer", description = "Recurring interval in seconds (>= 30)." },
          cron = { type = "string", description = "Recurring 5-field local cron expression, e.g. '0 9 * * 1-5'." },
          payload = { type = "string", description = "Optional extra context or JSON note." },
        },
        required = { "reason" },
      },
    },
    {
      name = "list_schedules",
      description = "List your active scheduled wakes.",
      parameters = { type = "object" },
    },
    {
      name = "cancel_schedule",
      description = "Cancel one of your active scheduled wakes by ID.",
      parameters = {
        type = "object",
        properties = {
          id = { type = "string", description = "Schedule ID (e.g. 'sched-...')." },
        },
        required = { "id" },
      },
    },
  }
end

function run_tool(name, args)
  args = args or {}

  if name == "memory_write" then
    local ok, err = host.storage.write(args.path, args.content)
    if not ok then return { output = "write failed: " .. tostring(err), is_error = true } end
    return "Saved " .. args.path

  elseif name == "memory_read" then
    local text, err = host.storage.read(args.path, args.start_line, args.end_line)
    if not text then return { output = "read failed: " .. tostring(err), is_error = true } end
    return text

  elseif name == "memory_list" then
    local files, err = host.storage.list()
    if not files then return { output = "list failed: " .. tostring(err), is_error = true } end
    if #files == 0 then return "(workspace is empty)" end
    return table.concat(files, "\n")

  elseif name == "memory_search" then
    local hits, err = host.storage.search(args.query, args.limit or 20)
    if not hits then return { output = "search failed: " .. tostring(err), is_error = true } end
    if #hits == 0 then return "(no matches)" end
    local lines = {}
    for _, h in ipairs(hits) do
      lines[#lines + 1] = string.format("%s: %s", h.path, h.snippet)
    end
    return table.concat(lines, "\n")

  elseif name == "session_search" then
    local rows, err = host.events.search(args.query, args.agent_id, args.limit or 20)
    if not rows then return { output = "session_search failed: " .. tostring(err), is_error = true } end
    if #rows == 0 then return "(no matching events)" end
    local lines = {}
    for _, r in ipairs(rows) do
      lines[#lines + 1] = string.format("#%d [%s/%s/%s @%d] %s", r.id, r.agent_id, r.kind, r.role, r.created_at, r.content)
    end
    return table.concat(lines, "\n")

  elseif name == "session_read" then
    local self_info = host.self()
    local default_aid = (type(self_info) == "table" and self_info.agent_id) or "main"
    local rows, err = host.events.read({
      agent_id = args.agent_id or default_aid,
      after_id = args.after_id,
      before_id = args.before_id,
      since = args.since,
      ["until"] = args.until_ts,
      kind = args.kind,
      limit = args.limit or 50,
      newest_first = args.newest_first or false,
    })
    if not rows then return { output = "session_read failed: " .. tostring(err), is_error = true } end
    if #rows == 0 then return "(no events)" end
    local lines = {}
    for _, r in ipairs(rows) do
      lines[#lines + 1] = string.format("#%d [%s/%s @%d] %s", r.id, r.kind, r.role, r.created_at, r.content)
    end
    return table.concat(lines, "\n")

  elseif name == "read_file" then
    local blob_id = args.blob_id
    if type(blob_id) ~= "string" or #blob_id == 0 then
      return { output = "Missing required string argument: blob_id", is_error = true }
    end
    local info, err = host.blobs.info(blob_id)
    if not info then
      return { output = "read_file failed: " .. tostring(err), is_error = true }
    end

    local mime = tostring(info.mime or "")
    local size = tonumber(info.size or 0) or 0
    local is_media = (mime:sub(1, 6) == "image/" and mime ~= "image/svg+xml")
      or mime:sub(1, 6) == "audio/"
      or mime:sub(1, 6) == "video/"
      or mime == "application/pdf"
      or mime:find("openxmlformats%-officedocument", 1) ~= nil
      or mime:find("oasis%.opendocument", 1) ~= nil
      or mime == "application/msword"
      or mime == "application/vnd.ms-excel"
      or mime == "application/vnd.ms-powerpoint"

    if is_media then
      local soft_limit = 25 * 1024 * 1024 -- 25 MB warning threshold
      if size > soft_limit and not args.force then
        local mb = string.format("%.1f", size / (1024 * 1024))
        return {
          output = string.format(
            "Warning: '%s' (%s) is %s MB. Call read_file again with force=true to load it anyway, or ask the user for a smaller/lower-resolution file.",
            info.name, mime, mb
          ),
          is_error = true,
        }
      end
      return {
        output = string.format("Loaded %s (%s, %d bytes) for inspection.", info.name, mime, size),
        blobs = { blob_id },
      }
    end

    local text, read_err = host.blobs.read_text(blob_id, args.start_line, args.end_line)
    if text then
      return text
    end
    return {
      output = string.format(
        "Cannot read '%s' (%s, %d bytes) directly: %s. Archives (like .zip) and binary formats require compute to unpack or inspect.",
        info.name, mime, size, tostring(read_err)
      ),
      is_error = true,
    }

  elseif name == "create_agent" then
    local created, err = host.agent.create({
      name = args.name,
      kind = args.kind or "worker",
      system_md = args.system_md,
    })
    if not created then return { output = "create_agent failed: " .. tostring(err), is_error = true } end
    return host.json.encode(created)

  elseif name == "list_agents" then
    local rows, err = host.agent.list(args.kind, false)
    if not rows then return { output = "list_agents failed: " .. tostring(err), is_error = true } end
    if #rows == 0 then return "(no agents)" end
    local lines = {}
    for _, a in ipairs(rows) do
      lines[#lines + 1] = string.format("%s (%s, %s, parent=%s)", a.id, a.name, a.kind, tostring(a.parent_id or "none"))
    end
    return table.concat(lines, "\n")

  elseif name == "message_agent" then
    local res, err = host.agent.send(args.target_agent_id, args.text, {
      attachments = args.attachments,
    })
    if not res then return { output = "message_agent failed: " .. tostring(err), is_error = true } end
    return string.format("Delivered message #%d to %s and woke it.", res.event_id, res.target_agent_id)

  elseif name == "peek_agent" then
    local rows, err = host.agent.peek(args.target_agent_id, args.limit or 20)
    if not rows then return { output = "peek_agent failed: " .. tostring(err), is_error = true } end
    if #rows == 0 then return "(no events)" end
    local lines = {}
    for _, r in ipairs(rows) do
      lines[#lines + 1] = string.format("#%d [%s/%s @%d] %s", r.id, r.kind, r.role, r.created_at, tostring(r.content):sub(1, 300))
    end
    return table.concat(lines, "\n")

  elseif name == "archive_agent" then
    local ok, err = host.agent.archive(args.target_agent_id)
    if err then return { output = "archive_agent failed: " .. tostring(err), is_error = true } end
    return ok and ("Archived worker " .. tostring(args.target_agent_id)) or "Agent not archived (only worker agents can be archived)."

  elseif name == "schedule_wake" then
    local created, err = host.schedule.create({
      reason = args.reason,
      in_seconds = args.in_seconds,
      run_at = args.run_at,
      interval_seconds = args.interval_seconds,
      cron = args.cron,
      payload = args.payload,
    })
    if not created then return { output = "schedule_wake failed: " .. tostring(err), is_error = true } end
    local when = host.time.format(created.next_run_at)
    return string.format("Scheduled %s (%s) for %s (unix=%d): %s", created.id, created.kind, when and when.local_iso or tostring(created.next_run_at), created.next_run_at, created.reason)

  elseif name == "list_schedules" then
    local rows, err = host.schedule.list()
    if not rows then return { output = "list_schedules failed: " .. tostring(err), is_error = true } end
    if #rows == 0 then return "(no active schedules)" end
    local lines = {}
    for _, s in ipairs(rows) do
      local when = host.time.format(s.next_run_at)
      lines[#lines + 1] = string.format("%s [%s] next=%s | %s", s.id, s.kind, when and when.local_iso or tostring(s.next_run_at), s.reason)
    end
    return table.concat(lines, "\n")

  elseif name == "cancel_schedule" then
    local ok, err = host.schedule.cancel(args.id)
    if err then return { output = "cancel_schedule failed: " .. tostring(err), is_error = true } end
    return ok and ("Canceled schedule " .. tostring(args.id)) or "Schedule not found or already inactive."
  end

  return { output = "Unknown Lua tool: " .. tostring(name), is_error = true }
end
