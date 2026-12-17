-- Runs smartdns/dnsdist.conf (paths already rewritten by the caller) against stand-ins for dnsdist's own API, so the
-- Domain list logic can be tested without dnsdist, Podman or a network. Used by test/exit-identity.sh.
--   lua dnsdist-harness.lua <conf>      commands on stdin, one per line:
--     reload      run the reload.domainlist action, print the published proxy map and the log lines it produced
--     query <name>  run the classification every query goes through and print "query <name> listed|unlisted"
--                   (the name exactly as typed, as dnsdist's qname:toString() would give it)
--     sh <cmd>    run a shell command (to change the folders or the list of running Exits between steps)
--   The first output block is the initial load. Blocks look like:  "== <step>", "log: ...", "map: ...".
local conf = assert(arg[1], "usage: dnsdist-harness.lua <conf>")
local logs = {}
local function logger(level) return function(msg) table.insert(logs, level .. " " .. tostring(msg)) end end
infolog, warnlog, errlog = logger("INFO"), logger("WARN"), logger("ERROR")

-- Anything the Domain list does not use is an inert object that accepts every call and field.
local inert = {}
setmetatable(inert, {__index = function() return inert end, __call = function() return inert end})
setmetatable(_G, {__index = function() return inert end})

local actions = {}
function addAction(rule, action) table.insert(actions, {rule = rule, action = action}) end
function QNameRule(q) return {qname = q} end
function QTypeRule() return {} end
function AndRule(rules) return rules end
function LuaAction(fn) return {fn = fn} end
function newDNSName(name)
  if type(name) ~= "string" or name == "" or name:find("..", 1, true) then error("invalid DNS name") end
  return {name = name}
end
function newSuffixMatchNode() return {add = function() end, check = function() return false end} end

assert(loadfile(conf))()

local function reloadAction()
  for _, a in ipairs(actions) do
    if type(a.rule) == "table" and a.rule[1] and a.rule[1].qname == "reload.domainlist.sniexit.local" then return a.action.fn end
  end
  error("no reload action registered")
end

-- The query classification: the action registered for AllRule() that is a Lua function (the last AllRule action is
-- the Upstream pool action, which is not).
local function classifyAction()
  for _, a in ipairs(actions) do
    if rawequal(a.rule, inert) and type(a.action) == "table" and type(a.action.fn) == "function" then return a.action.fn end
  end
  error("no classification action registered")
end

local function dump(step, mapFile)
  print("== " .. step)
  for _, l in ipairs(logs) do print("log: " .. l) end
  logs = {}
  local f = io.open(mapFile)
  if f then
    local first = true
    for line in f:lines() do
      if first then first = false else print("map: " .. line) end   -- first line is the content marker
    end
    f:close()
  else
    print("map: (none)")
  end
end

local mapFile = assert(arg[2], "map file")
dump("load", mapFile)
for line in io.lines() do
  if line == "reload" then
    local a, b = reloadAction()({})
    print("== reload -> " .. tostring(b))
    logs = logs
    dump("reload result", mapFile)
  elseif line:sub(1, 6) == "query " then
    local qname, tag = line:sub(7), nil
    classifyAction()({qname = {toString = function() return qname end}, remoteaddr = {toString = function() return "192.0.2.1" end},
                      setTag = function(_, _, value) tag = value end})
    print("query " .. qname .. " " .. (tag and "listed" or "unlisted"))
  elseif line:sub(1, 3) == "sh " then
    assert(os.execute(line:sub(4)))
  end
end
