-- guard.lua: whether a client may make this change. PowerDNS's API knows one key and no owner; a zone says whose it is
-- in its account, <client>/<its own word>. A client changes the zones of its own account alone, makes none for
-- another, and none that is in another's zone, or has one in it: the server would answer from the inner one.
-- What is not understood is refused. txn.may is "yes", or "away" (PowerDNS does not say), or the request goes no further
-- (haproxy.cfg).

local API = "http://localhost/api/v1/servers/localhost/zones"

local function get(path)
  local r = core.httpclient():get({
    url = API .. path, dst = "unix@/powerdns/run/api.sock", timeout = 5000,
    headers = { ["x-api-key"] = { os.getenv("POWERDNS_KEY") } } })
  if not r or r.status ~= 200 and r.status ~= 404 then error("away", 0) end
  return r.status, r.body or ""
end

-- Each value of a string field in PowerDNS's JSON or a client's. A quote inside a value is \" there, so what this finds
-- is a field's name and never a part of a value
local function all(json, field)
  local out = {}
  for v in json:gmatch('"' .. field .. '"%s*:%s*"([^"]*)"') do out[#out + 1] = v end
  return out
end

local function count(text, what)
  return select(2, text:gsub(what, ""))
end

local function within(name, over)
  return ("." .. name):sub(-(#over + 1)) == "." .. over
end

local function own(account, client)
  return account ~= nil and account:sub(1, #client + 1) == client .. "/"
end

local function make(txn, client)
  local body = txn.sf:req_body() or ""
  if tostring(#body) ~= txn.sf:req_fhdr("content-length") then return false end
  -- no escapes, no records, and each field once: what is read here is then what PowerDNS reads
  if body:find("\\", 1, true) or body:find('"rrsets"', 1, true) or body:find('"id"', 1, true) then return false end
  if count(body, '"name"') ~= 1 or count(body, '"account"') ~= 1 then return false end
  local name, account = all(body, "name")[1], all(body, "account")[1]
  if not own(account, client) or not name or not name:match("^[a-z0-9_.-]+%.$") then return false end
  local status, zones = get("")
  local names, accounts = all(zones, "name"), all(zones, "account")
  if status ~= 200 or #names ~= #accounts then return false end
  for i, other in ipairs(names) do
    if (within(name, other) or within(other, name)) and not own(accounts[i], client) then return false end
  end
  return true
end

local function change(txn, client)
  local status, zone = get("/" .. txn.sf:path():match("[^/]+$"))
  -- one that is not there is PowerDNS's to say
  return status == 404 or own(all(zone, "account")[1], client)
end

core.register_action("guard", { "http-req" }, function(txn)
  local client = txn:get_var("txn.client")
  local ok, may = pcall(txn.sf:method() == "POST" and make or change, txn, client)
  if not ok and may ~= "away" then core.Alert("guard: " .. tostring(may)) end
  txn:set_var("txn.may", ok and may and "yes" or not ok and may == "away" and "away" or "no")
end)
