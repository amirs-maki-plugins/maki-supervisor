-- maki-monitor owns the watch engine and declares the slots this plugin
-- layers. Without it there is nothing to plug into, so the plugin stays inert
-- (no tools, no commands, no layers) and logs one warning. The monitor
-- package name sorts before maki-supervisor, so its tools exist by now.
local function monitor_loaded()
  local ok, tool = pcall(maki.api.get_tool, "monitor_list")
  return ok and tool ~= nil
end

if not monitor_loaded() then
  maki.log.warn("supervisor: maki-monitor is not loaded, skipping this plugin")
  return
end

local SUPERVISOR_SUBDIR = "supervisor"
local WAKE_DISPLAY = "supervisor: agents unfinished"
local MIN_WAKE = 60
local MAX_NUDGES = 3
local MAX_TEXT = 4000
local PROBE_WAIT_MS = 2000
local RENEW_THRESHOLD = 200000
local RENEW_REL = "skills/supervisor/RENEW.md"
local SETTLED = { done = true, halted = true, ignored = true }

local renewed = {}
local renew_requested = {}
local probe_dead = {}

local function homedir()
  local home = maki.uv.os_homedir()
  return type(home) == "string" and home or "."
end

local function state_root()
  local override = maki.uv.os_getenv("MAKI_MONITOR_STATE_ROOT")
  if type(override) == "string" and override ~= "" then
    return override
  end
  return maki.fs.joinpath(homedir(), ".local/state/maki")
end

local function config_root()
  local override = maki.uv.os_getenv("MAKI_MONITOR_CONFIG_ROOT")
  if type(override) == "string" and override ~= "" then
    return override
  end
  return maki.fs.joinpath(homedir(), ".config/maki")
end

local function now()
  return os.time()
end

local function registry_dir()
  return maki.fs.joinpath(state_root(), SUPERVISOR_SUBDIR)
end

local function list_json(dir)
  local entries = maki.fs.dir(dir)
  if not entries then
    return {}
  end
  local paths = {}
  for _, entry in ipairs(entries) do
    local name = entry[1]
    if type(name) == "string" and name:sub(-5) == ".json" then
      paths[#paths + 1] = maki.fs.joinpath(dir, name)
    end
  end
  table.sort(paths)
  return paths
end

local function registry_paths()
  return list_json(registry_dir())
end

local function read_json(path)
  local text = maki.fs.read(path)
  if type(text) ~= "string" then
    return nil
  end
  local ok, value = pcall(maki.json.decode, text)
  if not ok or type(value) ~= "table" then
    return nil
  end
  return value
end

local function one_line(value)
  return (tostring(value or ""):gsub("%s+", " "):gsub("^%s+", ""))
end

local function fmt_age(secs)
  if secs < 60 then
    return string.format("%ds", math.floor(secs))
  end
  if secs < 3600 then
    return string.format("%dm", math.floor(secs / 60))
  end
  if secs < 86400 then
    return string.format("%dh", math.floor(secs / 3600))
  end
  return string.format("%dd", math.floor(secs / 86400))
end

local function agent_list(reg)
  local out, list = {}, reg.agents
  if type(list) ~= "table" then
    return out
  end
  local items = list[1] ~= nil and list or {}
  if list[1] == nil then
    for _, a in pairs(list) do
      items[#items + 1] = a
    end
  end
  for _, agent in ipairs(items) do
    if type(agent) == "table" then
      out[#out + 1] = agent
    else
      maki.log.warn("supervisor: skip non-table agent in " .. tostring(reg.run))
    end
  end
  return out
end

local function unfinished_agents(reg)
  local ignored = {}
  if type(reg.ignore) == "table" then
    for _, pane in ipairs(reg.ignore) do
      ignored[tostring(pane)] = true
    end
  end
  local out = {}
  for _, agent in ipairs(agent_list(reg)) do
    local pane = tostring(agent.pane or "")
    if type(agent.status) ~= "string" then
      maki.log.warn("supervisor: agent without status: " .. tostring(agent.name or pane))
    elseif not SETTLED[agent.status] and not ignored[pane] then
      out[#out + 1] = agent
    end
  end
  return out
end

local function agent_line(agent, at)
  local started = tonumber(agent.turn_started) or tonumber(agent.last_seen_working) or 0
  local age = (started > 0 and at > started) and fmt_age(at - started) or "?"
  local marker, tail = agent.marker, "no DONE"
  if type(marker) == "string" and marker ~= "" and marker ~= "DONE" then
    local text = one_line(agent.marker_text)
    tail = text ~= "" and (marker .. ": " .. text) or marker
  end
  return string.format("%s %s %s %s %d/%d nudges \226\128\148 %s",
    one_line(agent.name or agent.pane or "?"), one_line(agent.pane or "?"),
    one_line(agent.status), age, tonumber(agent.nudges) or 0, MAX_NUDGES, tail)
end

local function supervisor_signature(run, agents)
  local parts = { tostring(run) }
  for _, agent in ipairs(agents) do
    parts[#parts + 1] = table.concat({
      tostring(agent.pane),
      tostring(agent.name),
      tostring(agent.status),
      tostring(tonumber(agent.nudges) or 0),
      tostring(agent.marker),
    }, ":")
  end
  return table.concat(parts, "|")
end

local function render_due(records, at)
  local lines, total = {}, 0
  for _, r in ipairs(records) do
    for _, agent in ipairs(r.supervisor_agents or {}) do
      total = total + 1
      lines[#lines + 1] = "- " .. agent_line(agent, at)
    end
  end
  local first_path = records[1] and records[1].raw_path or "?"
  local head = string.format(
    "[supervisor_gate] %d agent(s) unfinished. Run sup_watch.py --registry %s "
      .. "again and act on the event. Do not end the turn until every agent is "
      .. "done, halted or ignored.", total, first_path)
  return head .. "\n" .. table.concat(lines, "\n")
end

-- A stamp outlives the watcher that wrote it, so on load ask the process
-- table instead of trusting the stamp.
local function watcher_alive(path)
  local id = maki.fn.jobstart({
    "pgrep", "-f", "sup_watch.py --registry " .. path,
  }, { stdout = false, stderr = false, scope = "plugin" })
  if not id then
    return false
  end
  local res = maki.fn.jobwait(id, PROBE_WAIT_MS)
  return res ~= nil and res.exit_code == 0
end

local function make_release(path)
  return function(_key)
    local reg = read_json(path)
    if not reg then
      return false
    end
    reg.status = "stopped"
    maki.fs.atomic_write(path, maki.json.encode(reg))
    return true
  end
end

local function supervisor_records(out, on_load)
  local at = now()
  for _, path in ipairs(registry_paths()) do
    local reg = read_json(path)
    if reg and reg.status == "running" then
      local agents = unfinished_agents(reg)
      if #agents > 0 then
        local run = tostring(reg.run or maki.fs.basename(path))
        local quiet_until = tonumber(reg.watch_until) or 0
        if quiet_until > at then
          if on_load then
            if watcher_alive(path) then
              probe_dead[path] = nil
            else
              probe_dead[path] = quiet_until
            end
          end
          if probe_dead[path] == quiet_until then
            quiet_until = 0
          end
        else
          probe_dead[path] = nil
        end
        out[#out + 1] = {
          key = "supervisor:" .. run,
          source = "supervisor",
          kind = "state",
          owner_session = reg.owner_session,
          interval = MIN_WAKE,
          active = true,
          done = false,
          released = false,
          quiet_until = quiet_until,
          retry_not_before = 0,
          updated = nil,
          signature = supervisor_signature(run, agents),
          notable = true,
          summary = "",
          display = WAKE_DISPLAY,
          wake = true,
          timer_cadence = false,
          next_at = 0,
          raw = reg,
          raw_path = path,
          supervisor_agents = agents,
          render_due = render_due,
          release = make_release(path),
        }
      end
    end
  end
  return out
end

maki.api.set_slot("monitor.watch_sources", function(prev, at, on_load)
  local out = prev(at, on_load)
  supervisor_records(out, on_load)
  return out
end)

local function focused_session()
  local ok, session = pcall(function()
    return maki.session.current()
  end)
  return ok and session or nil
end

-- Any owned registry with status == "running" is enough to renew, the same
-- predicate renew() uses (not the stricter unfinished-agent check).
local function owns_running_registry(session)
  for _, path in ipairs(registry_paths()) do
    local reg = read_json(path)
    if reg and reg.owner_session == session and reg.status == "running" then
      return true
    end
  end
  return false
end

-- Apply `change(reg)` to every registry owned by session; change returns true
-- when it edited reg. Returns the number of files written.
local function rewrite(session, change)
  local hit = 0
  for _, path in ipairs(registry_paths()) do
    local reg = read_json(path)
    if not reg then
      maki.log.warn("supervisor: skip " .. path)
    elseif not session or reg.owner_session == session then
      local ok, dirty = pcall(change, reg)
      if not ok then
        maki.log.warn("supervisor: change failed " .. path .. ": " .. tostring(dirty))
      elseif dirty then
        local wrote, werr = pcall(maki.fs.atomic_write, path, maki.json.encode(reg))
        if wrote then
          hit = hit + 1
        else
          maki.log.warn("supervisor: write " .. path .. ": " .. tostring(werr))
        end
      end
    end
  end
  return hit
end

local function set_ignore(reg, pane)
  -- Only touch a run that knows this pane: a typo must not edit a registry.
  local listed, mine = false, false
  if type(reg.ignore) ~= "table" then
    reg.ignore = {}
  end
  for _, item in ipairs(reg.ignore) do
    if tostring(item) == pane then
      listed = true
    end
  end
  for _, agent in ipairs(agent_list(reg)) do
    if tostring(agent.pane) == pane then
      mine = true
      agent.status = "ignored"
    end
  end
  if not mine and not listed then
    return false
  end
  if not listed then
    reg.ignore[#reg.ignore + 1] = pane
  end
  return true
end

-- Ported verbatim from supervisor_gate.lua: renewed is set before the
-- template read and session.new, and cleared only when session.new fails.
local function renew(session, context_size)
  if renewed[session] then
    return
  end
  for _, path in ipairs(registry_paths()) do
    local reg = read_json(path)
    if reg and reg.owner_session == session and reg.status == "running" then
      renewed[session] = true
      local tpl_path = maki.fs.joinpath(config_root(), RENEW_REL)
      local tpl = maki.fs.read(tpl_path)
      if type(tpl) ~= "string" or tpl == "" then
        maki.log.warn("supervisor: cannot renew: no template at " .. tpl_path)
        return
      end
      local text = tpl:gsub("{{registry}}", path)
      local id, err = maki.session.new({
        prompt = text,
        focus = true,
        title = "supervisor",
      })
      if id then
        maki.log.info(string.format("supervisor: renewed %s (context %d) as %s, registry %s",
          tostring(session), context_size, id, path))
      else
        renewed[session] = nil
        renew_requested[session] = nil
        maki.log.warn("supervisor: cannot renew: " .. tostring(err))
      end
      return
    end
  end
  renew_requested[session] = nil
end

maki.api.set_slot("monitor.turn_end", function(prev, data)
  local session = data and data.session_id
  if not session then
    return prev(data)
  end
  if renewed[session] or renew_requested[session] then
    return true
  end
  local context_size = tonumber(data.context_size) or 0
  if context_size < RENEW_THRESHOLD then
    return prev(data)
  end
  if not owns_running_registry(session) then
    return prev(data)
  end
  renew_requested[session] = true
  maki.async.spawn(function()
    renew(session, context_size)
  end)
  return true
end)

maki.api.register_tool({
  name = "supervisor_session",
  description = [[Return this session's id, Herdr pane id and workspace id.

Call it once, before you write a registry file, so the run's `owner_session`
and `owner_pane` match this session.]],
  schema = { type = "object", properties = {} },
  handler = function(_, ctx)
    local ok, text = pcall(maki.json.encode, {
      session = ctx and ctx:session_id() or "",
      pane = maki.uv.os_getenv("HERDR_PANE_ID") or "",
      workspace = maki.uv.os_getenv("HERDR_WORKSPACE_ID") or "",
    })
    return { llm_output = ok and (text:gsub("[\r\n]+", " ")) or "" }
  end,
})

local JUDGE_SYSTEM = [[You judge one finished turn of a supervised maki agent.
Answer with one JSON object on one line and nothing else:
{"verdict":"DONE|UNFINISHED|DRIFT|NEED|BLOCKED","gap":"one line","why":"one line"}
DONE: the last text closes the goal and the done_when evidence is finished.
UNFINISHED: work in the goal remains. DRIFT: the work is outside the goal.
NEED: the agent asks for something it cannot get itself.
BLOCKED: a dialog or an outside condition stops it.
Be strict: a claim with no evidence in the text is UNFINISHED. `gap` names the
concrete missing item, never "continue".]]

local function escape(value)
  return (tostring(value or ""):gsub('[\\"]', " "):gsub("[\r\n\t]+", " "))
end

local function encode_verdict(verdict, gap, why)
  local ok, text = pcall(maki.json.encode, {
    verdict = tostring(verdict),
    gap = one_line(gap),
    why = one_line(why),
  })
  if ok and type(text) == "string" then
    return (text:gsub("[\r\n]+", " "))
  end
  return string.format('{"verdict":"%s","gap":"%s","why":"%s"}',
    escape(verdict), escape(gap), escape(why))
end

local function parse_verdict(text)
  if type(text) ~= "string" then
    return nil
  end
  for _, pattern in ipairs({ "({.-})", "({.*})" }) do
    local body = text:match(pattern)
    if body then
      local ok, decoded = pcall(maki.json.decode, body)
      if ok and type(decoded) == "table" and type(decoded.verdict) == "string" then
        return encode_verdict(decoded.verdict, decoded.gap, decoded.why)
      end
    end
  end
  return nil
end

local function judge_prompt(input)
  local text = tostring(input.last_text or "")
  if #text > MAX_TEXT then
    text = text:sub(1, MAX_TEXT) .. "\n[cut at " .. MAX_TEXT .. " chars]"
  end
  local evidence = input.evidence
  if type(evidence) == "table" then
    evidence = table.concat(evidence, ", ")
  end
  evidence = one_line(evidence)
  return table.concat({
    "GOAL: " .. one_line(input.goal),
    "DONE WHEN: " .. one_line(input.done_when),
    "EVIDENCE: " .. (evidence ~= "" and evidence or "none"),
    "LAST AGENT TEXT:",
    text,
  }, "\n")
end

local function run_judge(ctx, input)
  local session = ctx and ctx:session_id() or nil
  if not session then
    return encode_verdict("UNKNOWN", "", "no live session")
  end
  local opts = { session = session, name = "supervisor judge", system = JUDGE_SYSTEM }
  local ok_model, model = pcall(function()
    return maki.agent.resolve_model(ctx, { tier = "fast" })
  end)
  if ok_model and type(model) == "table" and type(model.spec) == "string" then
    opts.model_spec = model.spec
  end
  local sess, open_err = maki.agent.session(opts)
  if not sess then
    return encode_verdict("UNKNOWN", "", tostring(open_err or "no session"))
  end
  local ok, res, prompt_err = pcall(sess.prompt, sess, judge_prompt(input))
  local closed, close_err = pcall(sess.close, sess)
  if not closed then
    maki.log.warn("supervisor: judge close failed: " .. tostring(close_err))
  end
  if not ok then
    return encode_verdict("UNKNOWN", "", tostring(res))
  end
  if type(res) ~= "table" then
    return encode_verdict("UNKNOWN", "", tostring(prompt_err or "no answer"))
  end
  local verdict = parse_verdict(res.text)
  if verdict then
    return verdict
  end
  local text = one_line(res.text)
  if text == "" then
    return encode_verdict("UNKNOWN", "", tostring(prompt_err or "empty answer"))
  end
  return encode_verdict("UNKNOWN", "", text:sub(1, 300))
end

maki.api.register_tool({
  name = "supervisor_judge",
  description = [[Judge one finished agent turn against its goal.

Give the goal, the observable done_when, the agent's last message text, and
optional evidence. Returns one line of JSON:
{"verdict":"DONE|UNFINISHED|DRIFT|NEED|BLOCKED","gap":"...","why":"..."}.
Never raises: an unusable answer comes back as verdict UNKNOWN plus the reason.]],
  schema = {
    type = "object",
    properties = {
      goal = { type = "string", description = "One-line goal of the agent." },
      done_when = { type = "string", description = "Observable finish condition." },
      last_text = { type = "string", description = "The agent's last message, tail only. Cut to 4000 chars." },
      evidence = { type = "string", description = "Optional probe or tool-call evidence, one line." },
    },
    required = { "goal", "done_when", "last_text" },
  },
  handler = function(input, ctx)
    local out
    local ok, err = pcall(function()
      out = run_judge(ctx, input or {})
    end)
    if not ok then
      out = encode_verdict("UNKNOWN", "", tostring(err))
    end
    maki.log.info("supervisor: judge " .. tostring(out))
    return { llm_output = out }
  end,
})

local SUPERVISOR_PROMPT = [[Load the `supervisor` skill with the skill tool, now, and follow it for this run.

Request: %s

If the request is blank, it is watch-only: adopt the live maki panes except your own pane, spawn nothing, and start the watcher. Never ask a confirmation question before adopting, and never hold the turn open on the watcher: run it in the background so the user can prompt you at any time.]]

maki.api.register_command({
  name = "/supervisor",
  description = "Supervise other maki agents in Herdr",
  nargs = "*",
  handler = function(opts)
    local args = (opts and opts.args or ""):gsub("%s+$", "")
    maki.async.spawn(function()
      local session = focused_session()
      if session then
        local ok, renamed, rename_err = pcall(maki.session.set_title, {
          id = session,
          title = "supervisor",
        })
        if not ok or not renamed then
          maki.log.warn("supervisor: rename failed: "
            .. tostring(ok and rename_err or renamed))
        end
      end
      local text = string.format(SUPERVISOR_PROMPT, args)
      local state, err = maki.session.prompt(text, { session = session })
      if not state then
        maki.ui.flash("supervisor: " .. tostring(err))
      end
    end)
  end,
})

maki.api.register_command({
  name = "/supervisor-stop",
  description = "Mark every supervisor run of this session stopped, so the monitor stops waking it",
  nargs = "?",
  handler = function()
    maki.async.spawn(function()
      local session = focused_session()
      if not session then
        return maki.ui.flash("supervisor: no focused session")
      end
      local hit = rewrite(session, function(reg)
        if reg.status ~= "running" then
          return false
        end
        reg.status = "stopped"
        return true
      end)
      maki.ui.flash(hit > 0 and ("supervisor: stopped " .. hit .. " run(s)")
        or "supervisor: no running run")
    end)
  end,
})

maki.api.register_command({
  name = "/supervisor-status",
  description = "Show the supervisor digest for this session",
  nargs = "?",
  handler = function()
    maki.async.spawn(function()
      local session = focused_session()
      local runs = supervisor_records({}, false)
      local mine = {}
      for _, r in ipairs(runs) do
        if r.owner_session == session then
          mine[#mine + 1] = r
        end
      end
      if #mine == 0 then
        return maki.ui.flash("supervisor: no unfinished agent")
      end
      local text = render_due(mine, now())
      if session then
        maki.session.notify(text, { session = session, display = WAKE_DISPLAY })
      end
      maki.ui.flash(text:match("^[^\n]*"))
    end)
  end,
})

maki.api.register_command({
  name = "/supervisor-ignore",
  description = "Ignore one pane: append it to the run's ignore list and mark the agent ignored",
  nargs = 1,
  handler = function(opts)
    maki.async.spawn(function()
      local pane = one_line((opts.fargs and opts.fargs[1]) or "")
      if pane == "" then
        return maki.ui.flash("supervisor: usage /supervisor-ignore <pane>")
      end
      local hit = rewrite(focused_session(), function(reg)
        return set_ignore(reg, pane)
      end)
      maki.ui.flash(hit > 0 and ("supervisor: ignored " .. pane)
        or ("supervisor: " .. pane .. " not in a run"))
    end)
  end,
})
