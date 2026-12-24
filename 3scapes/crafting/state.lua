-- The crafting record: a flat projection of protocol.lua's per-sub-package
-- mirrors, matching crafting_daemon.c's own Craft.* payload shapes 1:1 so
-- pages never have to know about GMCP framing.

local M = {}

local REALMS = { "Chaos", "Fantasy", "Science" }
local REALM_KEYS = { "chaos", "fantasy", "science" }

local function num(v, dflt)
  local n = tonumber(v)
  if n then return n end
  return dflt or 0
end

-- Skills and Recipes split one logical push across several GMCP frames using
-- distinctly-named top-level keys instead of the driver's page/pages
-- envelope (see protocol.lua's header comment): "skills", "skills_1",
-- "skills_2", ... or "known_chaos", "known_chaos_1", ... Collect every
-- key sharing `base` (as an exact prefix before the "_<n>" suffix) in index
-- order, base itself first.
local function collect_chunks(mirror, base)
  local ordered = { { key = base, idx = -1 } }
  for k in pairs(mirror) do
    local prefix, n = k:match("^(.-)_(%d+)$")
    if prefix == base then
      ordered[#ordered + 1] = { key = k, idx = tonumber(n) }
    end
  end
  table.sort(ordered, function(a, b) return a.idx < b.idx end)
  return ordered
end

local function collect_rows(m, base)
  local out = {}
  for _, c in ipairs(collect_chunks(m, base)) do
    local part = m[c.key]
    if type(part) == "table" then
      for i = 1, #part do out[#out + 1] = part[i] end
    end
  end
  return out
end

local rec

function M.reset()
  rec = {
    realms = {}, standing = {},
    soul_tier = 0, soul_cap_building = 0, storage_tier = 0, storage_cap = 0,
    bonus_speed = 0, bonus_logistics = 0, bonus_soul_cap = 0, bonus_soul_gain = 0,

    -- tokens/materials/soul_tiers/buildings/refineries are all arrays of
    -- flat records now, not mappings keyed by a dynamic name -- the latter
    -- was confirmed to vanish entirely over GMCP (see crafting_daemon's
    -- gmcp.h _cgmcp_push_state comment).
    tokens = {}, souls = 0, soul_cap = 0, soul_tiers = {},
    materials = {},
    stock_used = 0, stock_cap = 0,

    skills = {},
    skill_reference = {}, building_reference = {},

    buildings = {}, refineries = {}, build_plans = {}, upgrade_tiers = {}, building_types = {},
    building_help = {}, refinery_skills = {},

    builds = {}, pending_builds = {}, masterwork = {}, queues = {}, queue_total = 0, queue_cap = 0, ready = {},
    repeat_rules = {}, dismantler = {}, dismantler_slots = 0, dismantler_queued = 0,
    dismantler_eta = 0, dismantler_quality = 0,

    recipes_known = {}, recipes_catalogue = {},

    orders = {}, material_orders = {}, exchanges = {}, auctions = {},
    -- Recipe scroll auctions are their own book server-side; scroll_outbox
    -- is the list of recipe names this player has waiting to collect.
    scroll_auctions = {}, scroll_orders = {}, scroll_outbox = {},

    last_update = 0,
  }
  for _, rk in ipairs(REALM_KEYS) do
    rec.recipes_known[rk] = {}
    rec.recipes_catalogue[rk] = {}
  end
end

M.reset()

function M.get() return rec end
function M.has_data() return rec.last_update > 0 end

local function apply_info(m)
  for _, name in ipairs(REALMS) do
    local r = m.realms and m.realms[name] or {}
    rec.realms[name] = { level = num(r.level), bonus = num(r.bonus),
      xp = num(r.xp), license = num(r.license) }
    local s = m.standing and m.standing[name] or {}
    rec.standing[name] = { drop_rank = num(s.drop_rank),
      drop_extra = num(s.drop_extra), drop_bump = num(s.drop_bump) }
  end
  local soul = m.soul or {}
  rec.soul_tier = num(soul.tier)
  rec.soul_cap_building = num(soul.cap)
  local storage = m.storage or {}
  rec.storage_tier = num(storage.tier)
  rec.storage_cap = num(storage.cap)
  local b = m.bonuses or {}
  rec.bonus_speed = num(b.speed)
  rec.bonus_logistics = num(b.logistics)
  rec.bonus_soul_cap = num(b.soul_cap)
  rec.bonus_soul_gain = num(b.soul_gain)
  rec.upgrade_tiers = {}
  if type(m.upgrade_tiers) ~= "table" then return end
  for _, row in ipairs(m.upgrade_tiers) do
    if type(row) == "string" then
      local tier, cost, duration = row:match("^(%d+)|(%d+)|(%d+)$")
      if tier then
        rec.upgrade_tiers[tonumber(tier)] = { cost = tonumber(cost), duration = tonumber(duration) }
      end
    end
  end
end

-- Tokens arrive as 3 separate small per-realm keys ("tokens_chaos",
-- "tokens_fantasy", "tokens_science"), not one combined array -- a single
-- 15-element "tokens" array riding in the same frame as souls/stock/
-- soul_tiers was confirmed to silently lose realms/tiers even well under
-- GMCP's 128-element cap (see crafting_daemon's gmcp.h _cgmcp_push_state
-- comment). Concatenated back into one flat list here so pages/inventory.lua
-- doesn't need to know about the wire split.
local function collect_tokens(m)
  local out = {}
  local k
  for _, k in ipairs({ "tokens_chaos", "tokens_fantasy", "tokens_science" }) do
    local part = m[k]
    if type(part) == "table" then
      local i
      for i = 1, #part do out[#out + 1] = part[i] end
    end
  end
  return out
end

local function apply_state(m)
  rec.tokens = collect_tokens(m)
  rec.souls = num(m.souls)
  rec.soul_cap = num(m.soul_cap)
  rec.soul_tiers = m.soul_tiers or {}
  -- materials is chunked ("materials", "materials_1", ...), same convention
  -- as Recipes' known/catalogue arrays: a single array over 128 elements is
  -- silently refused whole by GMCP validation (see crafting_daemon's gmcp.h
  -- _cgmcp_push_state comment), and this game has ~90-110 distinct materials.
  rec.materials = collect_rows(m, "materials")
  rec.stock_used = num(m.stock_used)
  rec.stock_cap = num(m.stock_cap)
end

local function apply_skills(m)
  local skills = {}
  for _, c in ipairs(collect_chunks(m, "skills")) do
    local part = m[c.key]
    if type(part) == "table" then
      for name, r in pairs(part) do skills[name] = r end
    end
  end
  rec.skills = skills
end

-- Server fields are "bldgs"/"refineries", chunked ("bldgs", "bldgs_1", ...)
-- like materials/recipes/skills -- collect_rows() already unions those
-- generically. Each row is a plain "|"-delimited STRING, not a mapping
-- record -- confirmed live (server-side debug trace: every chunk reported a
-- successful send; client's raw Buildings mirror never once contained an
-- "owned" key at all, not even garbled under another name) that a 2-key
-- mapping record ({name=.., tier=..}) was the one array-of-mappings shape in
-- this whole plugin that never survived delivery, no matter how it was
-- chunked/paced/isolated -- every other working array-of-mappings here
-- carries more fields (Jobs' queues: 8, catalogue: 4, materials: 6). Same
-- fix this file already applies to nested arrays-of-mappings elsewhere
-- (Jobs' "items", Recipes' "materials"): flatten to strings instead of
-- inventing another structural variant. Parsed back into the {name,tier}/
-- {building,tier,material,percent} shape here so buildings.lua and the
-- refinery-allocation display need no changes.
--
-- The field name itself was renamed "owned" -> "bldgs" on top of all that:
-- even fully isolated one-chunk-per-round-trip (materials' own staging
-- proved that pacing works), a key literally spelled "owned" never once
-- survived delivery, while "refineries" sent the exact same way always did
-- -- pointing at the key text itself as reserved/mishandled by the
-- transport, not shape, chunking, or pacing (see gmcp.h's
-- _cgmcp_push_buildings_step comment).
local function parse_owned_row(s)
  local name, tier = s:match("^(.*)|(%-?%d+)$")
  if not name then return nil end
  return { name = name, tier = tonumber(tier) }
end

local function parse_build_plan(row)
  if type(row) ~= "string" then return nil end
  local pattern = "^([^|]+)|([^|]+)|([^|]*)|([^|]*)|(%d+)|([^|]*)|(%d+)$"
  local name, realm, prerequisite, skill, cost, token, duration = row:match(pattern)
  if not name then return nil end
  return { name = name, realm = realm, prerequisite = prerequisite, skill = skill,
    cost = tonumber(cost), token = token, duration = tonumber(duration) }
end

-- Refinery rows carry the WHOLE chain now, one row per stage, not just the
-- stages that happen to have an allocation:
--   building | stage | material | percent | bldg_tier | max_tier | min_rank
-- bldg_tier 0 means not built; a stage is locked when stage > max_tier, a rule
-- the server computes so the two sides cannot disagree about it.
--
-- The four-field form is still accepted so a client running against a server
-- that has not picked up the wider payload yet degrades to what it used to
-- show (allocations only) instead of rendering an empty tab.
-- query_progression_min_rank()'s ladder, mirrored from the daemon. It is keyed
-- only by stage index and never varies, so the rank is derived here rather than
-- repeated on all sixty wire rows.
local STAGE_MIN_RANK = { 1, 12, 23, 34, 45, 56, 67, 78, 89, 100 }

-- Split on the delimiter and dispatch on FIELD COUNT, rather than trying one
-- anchored pattern after another.
--
-- The pattern-chain version was actively dangerous: the four-field fallback
-- (`^(.-)|(%d+)|(.-)|(%d+)$`) matches a SEVEN-field row perfectly well, because
-- `.-` spans delimiters -- "Distilling Font|1|Fantasy Essence|0|0|0|1" came out
-- as material "Fantasy Essence|0|0|0" with percent 1. So a client running
-- against a server whose payload width had not been updated in lockstep
-- silently rendered mangled material names and invented allocations, rather
-- than failing visibly. Counting fields makes every width unambiguous.
--
--   7  building|stage|material|percent|bldg_tier|max_tier|min_rank
--   6  building|stage|material|percent|bldg_tier|max_tier   (rank derived)
--   4  building|stage|material|percent                      (allocations only)
local function parse_refinery_row(s)
  -- Explicit scan rather than gmatch: a star-quantified character class emits
  -- spurious empty matches, and an EMPTY FIELD is meaningful here (a material
  -- with no name still occupies its slot), so the split has to preserve them
  -- exactly to keep the field count trustworthy.
  local str = tostring(s)
  local fields, from = {}, 1
  while true do
    local i = str:find("|", from, true)
    if not i then
      fields[#fields + 1] = str:sub(from)
      break
    end
    fields[#fields + 1] = str:sub(from, i - 1)
    from = i + 1
  end

  local n = #fields
  if n ~= 4 and n ~= 6 and n ~= 7 then return nil end

  local building = fields[1]
  local stage = tonumber(fields[2])
  local material = fields[3]
  local percent = tonumber(fields[4])
  if building == nil or building == "" or stage == nil or percent == nil then
    return nil
  end

  local row = { building = building, tier = stage, material = material,
                percent = percent }
  if n >= 6 then
    row.bldg_tier = tonumber(fields[5])
    row.max_tier = tonumber(fields[6])
    -- Prefer the server's rank when it sends one; otherwise derive it from the
    -- fixed ladder, which is keyed only by stage index and never varies.
    row.min_rank = (n == 7 and tonumber(fields[7])) or STAGE_MIN_RANK[stage] or 100
  end
  return row
end

local function apply_buildings(m)
  rec.building_types = {}
  for _, row in ipairs(collect_rows(m, "building_types")) do
    local name, kind = tostring(row):match("^([^|]+)|([%w_%-]+)$")
    if name then rec.building_types[name] = kind end
  end
  rec.building_help = {}
  for _, row in ipairs(collect_rows(m, "building_help")) do
    local name, kind, description = tostring(row):match("^([^|]+)|([^|]*)|(.*)$")
    if name then rec.building_help[name] = { kind = kind, description = description } end
  end
  rec.refinery_skills = {}
  for _, row in ipairs(collect_rows(m, "refinery_skills")) do
    local name, skill = tostring(row):match("^([^|]+)|([^|]*)$")
    if name then rec.refinery_skills[name] = skill end
  end
  rec.build_plans = {}
  for _, row in ipairs(collect_rows(m, "buildplans")) do
    local plan = parse_build_plan(row)
    if plan then rec.build_plans[#rec.build_plans + 1] = plan end
  end
  local owned_rows = {}
  for _, s in ipairs(collect_rows(m, "bldgs")) do
    local row = parse_owned_row(s)
    if row then owned_rows[#owned_rows + 1] = row end
  end
  rec.buildings = owned_rows

  local ref_rows = {}
  for _, s in ipairs(collect_rows(m, "refineries")) do
    local row = parse_refinery_row(s)
    if row then ref_rows[#ref_rows + 1] = row end
  end
  rec.refineries = ref_rows
end

local function apply_jobs(m)
  rec.jobs_received = true
  rec.builds = m.builds or {}
  rec.pending_builds = m.pending_builds or {}
  rec.masterwork = m.masterwork or {}
  rec.queues = m.queues or {}
  rec.queue_total = num(m.queue_total)
  rec.queue_cap = num(m.queue_cap)
  rec.ready = m.ready or {}
  rec.dismantler = type(m.dismantler) == "table" and m.dismantler or {}
  rec.dismantler_slots = num(m.dismantler_slots)
  rec.dismantler_queued = num(m.dismantler_queued)
  rec.dismantler_eta = num(m.dismantler_eta)
  rec.dismantler_quality = num(m.dismantler_quality)
  local rows = type(m.automation) == "table" and m.automation or {}
  rec.automation = type(rows[1]) == "table" and rows[1] or nil
  rec.jobs_clock = rec.automation and rec.automation.idle == 1 and lera.time() or nil
  rec.repeat_rules = {}
  for i = 2, #rows do
    local rule = rows[i]
    if type(rule) == "table" and type(rule.building) == "string" then
      rec.repeat_rules[#rec.repeat_rules + 1] = rule
    end
  end
end


local function apply_recipes(m)
  for _, rk in ipairs(REALM_KEYS) do
    rec.recipes_known[rk] = collect_rows(m, "known_" .. rk)
    rec.recipes_catalogue[rk] = collect_rows(m, "catalogue_" .. rk)
  end
end

-- The mud cuts each market list into keys that fit one GMCP frame
-- ("material_orders", "material_orders_1", ...); a list that shrinks sends its
-- old keys empty. Join them like the recipe chunks.
local function apply_market(m)
  rec.orders = collect_rows(m, "orders")
  rec.material_orders = collect_rows(m, "material_orders")
  rec.exchanges = collect_rows(m, "exchanges")
  rec.auctions = collect_rows(m, "auctions")
  rec.scroll_auctions = collect_rows(m, "scroll_auctions")
  rec.scroll_orders = collect_rows(m, "scroll_orders")
  rec.scroll_outbox = m.scroll_outbox or {}
end

local function reference_text(rows)
  local text = {}
  for _, row in ipairs(rows or {}) do
    local slug, segment = tostring(row):match("^([^|]+)|(.*)$")
    if slug then text[slug] = (text[slug] or "") .. segment end
  end
  return text
end

local function apply_reference(m)
  if type(m.skills) == "table" then rec.skill_reference = reference_text(m.skills) end
  if type(m.buildings) == "table" then rec.building_reference = reference_text(m.buildings) end
end

local function apply_refining(m)
  rec.refining = {}
  rec.refining_clock = tonumber(m.clock) or 0
  for _, row in ipairs(m.stations or {}) do
    if type(row) == "table" and type(row.building) == "string" then
      rec.refining[row.building] = row
    end
  end
end

local APPLY = {
  Reference = apply_reference,
  Info = apply_info, State = apply_state, Skills = apply_skills,
  Buildings = apply_buildings, Jobs = apply_jobs, Recipes = apply_recipes,
  Market = apply_market, Refining = apply_refining,
  Gear = function(m) rec.gear = m end,
  Gearquote = function(m) rec.gear_quote = m end,
}

function M.apply(sub, mirror)
  local fn = APPLY[sub]
  if not fn then return false end
  fn(mirror)
  rec.last_update = lera.time()
  return true
end

function M.snapshot()
  local function deep(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, iv in pairs(v) do out[k] = deep(iv) end
    return out
  end
  return deep(rec)
end

return M
