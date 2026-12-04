-- Party DoTs (issue #25): share DoT estimates with party members who run DoesItDie with "Share DoTs with party" on,
-- so the marker and kill icon count everyone's DoTs on a mob.
--
-- Why messages: Forever hides party members' casts from addons (instant casts fire no UNIT_SPELLCAST_* event at
-- all; cast-time spells fire with spell ID, name and cast GUID secret), and target auras can't be read in combat.
-- So each client sends what its own tracking already knows. Verified with a probe on 1.60.1 (2026-11-15):
-- - SendAddonMessage on PARTY works in combat in the open world (~0.4-0.7 s to arrive).
-- - It returns 3 after a burst of 10 (throttled) and 11 during boss encounters (refused).
-- - Messages over 255 bytes are truncated without an error.
-- - Mob GUIDs are readable in the open world and match across clients; in instances they're secret, and so are
--   UnitIsUnit(target, party1target) and raid marker indexes, so there's no shared mob key there.
-- Hence: open world only, GUID keys only, one message per mob, a token bucket below the throttle.
--
-- Messages (prefix "DoesItDie"):
--   M;1;<guid>;<dots>  my DoTs on that mob, replacing what I sent before; dots = spellID:school:damage:nextTickIn:
--                      ticksLeft:interval, comma-separated; empty = none left
--   H;1;q / H;1;a      hello query (I just turned it on or joined) / answer. Only hellos (one every HELLO_RETRY)
--                      go out until someone answers, so a party without the addon costs next to nothing. Any valid
--                      message from a group member, a query included, makes them a peer.
--   T;1;<guid>         my target changed to that mob (empty: no attackable target). Older versions drop it (unknown
--                      kind), so it needs no new version number.
-- Times travel as seconds from now (GetTime() differs per machine); the receiver anchors them to its own clock on
-- arrival and steps the damage down tick by tick.
--
-- When the GUIDs don't match (CurseForge, jordo0: "a different mob ID per party member", maybe layering), the GUID
-- key finds nothing on the receiver. T messages bridge that: the receiver reads the sender's target itself
-- (UnitGUID("party1target"), its own key for that mob) and, once the sender has kept that target for TARGET_SETTLE
-- seconds with no newer T, maps the sender's GUID to its own key (an alias) if no unit it can see carries the
-- sender's GUID and both are the same kind of creature (NPC ID). `PARTY alias` lines in the log say when it happens.

local _, ns = ...

local PREFIX = "DoesItDie"
local VERSION = 1
local MAX_BYTES = 255
local TICK_SECONDS = 0.2         -- how often the sender looks at its own DoTs
local REFRESH_SECONDS = 6        -- resend a mob's unchanged DoTs this often (covers a lost message)
local BUCKET_SIZE, BUCKET_RATE = 6, 1 -- burst / per second; the client refuses after a burst of 10
local THROTTLE_BACKOFF = 1       -- result 3: wait this long
local REFUSED_PAUSE = 5          -- result 11 (boss encounter) or any other error: pause this long
local ANSWER_GAP = 5             -- answer one sender's hello query at most this often
local HELLO_RETRY = 20           -- ask again this often while no party member has answered
local EXPIRY_TOLERANCE = 1       -- seconds: tick re-anchoring nudges expiries; a recast moves them more
local TICK_TOLERANCE = 0.05      -- a learned tick size within 5% isn't worth a message
local TARGET_SETTLE = 1.5        -- a T message is trusted once its sender has kept that target this long
local ALIAS_UNUSED = 300         -- forget a GUID alias not used for this long

local wipe = wipe or function(t) for k in pairs(t) do t[k] = nil end return t end

local party = { remote = {}, peers = {} }
ns.party = party

local sent = {}          -- guid -> { shape = spellID -> { expiresAt, perTick }, at = GetTime() } as last sent
local pending = {}       -- guid -> true: send this mob's current set when the bucket allows
local answeredAt = {}    -- sender -> GetTime() of my last hello answer
local tokens, tokensAt = BUCKET_SIZE, nil
local pausedUntil = 0
local wasEnabled = false
local helloAt = -math.huge       -- when my last hello query went out
local prefixRegistered = false
local announcedTarget            -- my target's GUID ("" for none) as last sent in a T message; nil: send again
local targets = {}       -- sender -> { guid, at }: their last T, waiting to settle
local aliases = {}       -- sender -> { [their GUID] = { key = my key for that mob, usedAt } }, when the two differ;
                         -- kept after their DoTs end (a recast on the same target sends no new T), dropped after
                         -- ALIAS_UNUSED seconds without use
local targetChangedAt = {} -- sender -> GetTime() of the last UNIT_TARGET for their unit
-- For /did party: what happened, counted since load.
local stats = { sent = 0, received = 0, refused = 0, lastRefusal = nil }

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function isSecret(v)
    if type(issecretvalue) ~= "function" then return false end
    local ok, r = pcall(issecretvalue, v)
    return ok and r == true
end

local function call(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, r, r2 = pcall(fn, ...)
    if ok and not isSecret(r) then return r, r2 end
end

local function trace(msg)
    if ns.trace then ns.trace(msg) end
end

local function enabled()
    return ns.db ~= nil and ns.db.partyDots == true
end

-- A GUID ("Creature-0-6826-..."), the only mob key both clients share. Not plate:nameplateN or target. The
-- pattern also takes Player-, Pet- and Vehicle- GUIDs.
local function isGuid(key)
    return type(key) == "string" and not isSecret(key) and key:match("^%a+%-%d+%-") ~= nil
end

-- A sender's name without the realm: Forever has given both "Name Realm" and "Name-Realm".
local function baseName(name)
    if type(name) ~= "string" or isSecret(name) then return nil end
    return name:match("^[^%-%s]+")
end

local function myName()
    return baseName(call(UnitName, "player"))
end

local function formatNumber(v)
    if v == math.floor(v) then return string.format("%d", v) end
    return (string.format("%.1f", v):gsub("%.0$", ""))
end

local function finite(v)
    return type(v) == "number" and not isSecret(v) and v == v and v ~= math.huge and v ~= -math.huge
end

-- The NPC ID in a creature GUID ("Creature-0-6826-0-16-260157-C332992C58" -> "260157"), or nil.
local function npcID(guid)
    if not isGuid(guid) then return nil end
    return guid:match("^%a+%-%d+%-%d+%-%d+%-%d+%-(%d+)%-")
end

-- My key for the mob behind `unit` (as DoesItDie.lua keys its own DoTs), or nil.
local function myKey(unit)
    if ns.tracking and ns.tracking.unitKey then
        local ok, key = pcall(ns.tracking.unitKey, unit)
        if ok and type(key) == "string" and not isSecret(key) and key ~= "target" then return key end
        return nil
    end
    local guid = call(UnitGUID, unit)
    return isGuid(guid) and guid or nil
end

---------------------------------------------------------------------------
-- Codec
---------------------------------------------------------------------------

-- dots: { spellID, school, damage, nextTickIn, ticksLeft, interval } each. Dots with unreadable fields are skipped;
-- the first dot that doesn't fit in 255 bytes ends the list (shorter ones after it are left out too).
function party.encode(guid, dots)
    local msg = "M;" .. VERSION .. ";" .. guid .. ";"
    local first = true
    for _, d in ipairs(dots) do
        if finite(d.spellID) and finite(d.school) and finite(d.damage) and finite(d.nextTickIn)
            and finite(d.ticksLeft) and finite(d.interval) then
            local item = string.format("%d:%d:%d:%s:%d:%s", d.spellID, d.school, math.floor(d.damage + 0.5),
                formatNumber(math.max(0, d.nextTickIn)), d.ticksLeft, formatNumber(d.interval))
            local candidate = msg .. (first and "" or ",") .. item
            if #candidate > MAX_BYTES then break end
            msg, first = candidate, false
        end
    end
    return msg
end

-- kind, payload (M: { guid, dots }; H: { query = bool }) or nil.
function party.decode(msg)
    if isSecret(msg) or type(msg) ~= "string" then return nil, "not a string" end
    local kind, version, rest = msg:match("^(%a);(%d+);?(.*)$")
    if not kind or tonumber(version) ~= VERSION then return nil, "not ours or another version" end
    if kind == "H" then return "H", { query = rest == "q" } end
    if kind == "T" then
        if rest == "" then return "T", {} end
        if not isGuid(rest) then return nil, "bad mob key" end
        return "T", { guid = rest }
    end
    if kind ~= "M" then return nil, "unknown kind" end
    local guid, list = rest:match("^([^;]+);(.*)$")
    if not isGuid(guid) then return nil, "bad mob key" end
    local dots = {}
    for item in list:gmatch("[^,]+") do
        local a, b, c, d, e, f = item:match("^(%d+):(%d+):(%d+):([%d%.]+):(%d+):([%d%.]+)$")
        local dot = { spellID = tonumber(a), school = tonumber(b), damage = tonumber(c), nextTickIn = tonumber(d),
            ticksLeft = tonumber(e), interval = tonumber(f) }
        if not (dot.spellID and dot.school and dot.damage and dot.nextTickIn and dot.ticksLeft and dot.interval)
            or dot.ticksLeft < 1 or dot.interval <= 0 then
            return nil, "bad dot"
        end
        dots[#dots + 1] = dot
    end
    return "M", { guid = guid, dots = dots }
end

---------------------------------------------------------------------------
-- Receiving
---------------------------------------------------------------------------

-- Ticks still to come at `now`: the next tick was due at nextTickAt, then one every interval.
local function ticksLeftAt(d, now)
    if now < d.nextTickAt then return d.ticksLeft end
    return math.max(0, d.ticksLeft - (math.floor((now - d.nextTickAt) / d.interval) + 1))
end

local function dropMob(sender, guid)
    local mobs = party.remote[sender]
    if mobs then mobs[guid] = nil end
end

local function store(sender, guid, dots, now)
    local mobs = party.remote[sender]
    if #dots == 0 then
        dropMob(sender, guid)
        return
    end
    if not mobs then
        mobs = {}
        party.remote[sender] = mobs
    end
    local list = {}
    for _, d in ipairs(dots) do
        local nextTickAt = now + d.nextTickIn
        list[#list + 1] = { spellID = d.spellID, school = d.school, perTick = d.damage / d.ticksLeft,
            ticksLeft = d.ticksLeft, interval = d.interval, nextTickAt = nextTickAt, receivedAt = now,
            expiresAt = nextTickAt + (d.ticksLeft - 1) * d.interval }
    end
    mobs[guid] = list
end

-- One sender's DoTs on their mob `guid` into `list`; drops the mob once its last tick is past.
local function addFrom(sender, guid, list, now)
    local dots = party.remote[sender][guid]
    if not dots then return end
    local any = false
    for _, d in ipairs(dots) do
        local left = ticksLeftAt(d, now)
        if left > 0 then
            any = true
            local name = C_Spell and call(C_Spell.GetSpellName, d.spellID)
            list[#list + 1] = { name = name or ("Spell " .. d.spellID), spellID = d.spellID,
                school = d.school, appliedAt = d.receivedAt, expiresAt = d.expiresAt,
                damage = d.perTick * left, remote = true, sender = sender }
        end
    end
    if not any then dropMob(sender, guid) end
end

-- Adds party members' DoTs on the mob behind `key` to `list` (DoesItDie.lua's dotBreakdown calls this): sent under
-- that GUID, or under another GUID their T messages tied to this mob (see aliases at the top).
function party.addRemote(key, list)
    if not enabled() or not isGuid(key) then return end
    local now = GetTime()
    for sender in pairs(party.remote) do
        addFrom(sender, key, list, now)
        local theirs = aliases[sender]
        if theirs then
            for guid, alias in pairs(theirs) do
                if alias.key == key and guid ~= key and party.remote[sender] and party.remote[sender][guid] then
                    alias.usedAt = now
                    addFrom(sender, guid, list, now)
                end
            end
        end
    end
end

local function forgetAll()
    wipe(party.remote)
    wipe(party.peers)
    wipe(sent)
    wipe(pending)
    wipe(targets)
    wipe(aliases)
    announcedTarget = nil
end

---------------------------------------------------------------------------
-- Sending
---------------------------------------------------------------------------

local function channel()
    return call(IsInRaid) == true and "RAID" or "PARTY"
end

local function refill(now)
    if tokensAt then tokens = math.min(BUCKET_SIZE, tokens + (now - tokensAt) * BUCKET_RATE) end
    tokensAt = now
end

-- At load, and again before sending in case C_ChatInfo wasn't there yet.
local function ensurePrefix()
    if prefixRegistered or not (C_ChatInfo and type(C_ChatInfo.RegisterAddonMessagePrefix) == "function") then
        return
    end
    prefixRegistered = pcall(C_ChatInfo.RegisterAddonMessagePrefix, PREFIX)
end
ensurePrefix()

-- One send through the bucket. True when the client accepted it.
local function send(msg, now)
    if not (C_ChatInfo and type(C_ChatInfo.SendAddonMessage) == "function") then return false end
    ensurePrefix()
    refill(now)
    if now < pausedUntil or tokens < 1 then return false end
    tokens = tokens - 1
    local ok, result = pcall(C_ChatInfo.SendAddonMessage, PREFIX, msg, channel())
    if ok and (result == nil or result == 0 or result == true) then
        stats.sent = stats.sent + 1
        return true
    end
    stats.refused = stats.refused + 1
    stats.lastRefusal = tostring(ok and result or "error")
    if ok and result == 3 then
        tokens, pausedUntil = 0, now + THROTTLE_BACKOFF
    else
        pausedUntil = now + REFUSED_PAUSE
    end
    trace("PARTY send refused (" .. tostring(ok and result or "error") .. "): " .. msg:sub(1, 60))
    return false
end

local function canSend()
    if call(IsInGroup) ~= true then return false end
    if call(IsInInstance) == true then return false end
    if call(IsEncounterInProgress) == true then return false end
    return true
end

-- My DoTs on a mob as message dots, plus what the receiver's estimate depends on (spell -> expiry, tick size), to
-- tell a real change (recast, new or dropped DoT, new tick size) from the damage running down.
local function outgoing(list, now)
    local dots, shape = {}, {}
    for _, d in ipairs(list or {}) do
        if finite(d.nextTickAt) and finite(d.expiresAt) and finite(d.interval) and d.interval > 0
            and finite(d.damage) and d.damage > 0 and d.nextTickAt <= d.expiresAt + d.interval / 2 then
            local ticksLeft = math.floor((d.expiresAt - d.nextTickAt) / d.interval + 0.5) + 1
            dots[#dots + 1] = { spellID = d.spellID, school = d.school, damage = d.damage,
                nextTickIn = d.nextTickAt - now, ticksLeft = ticksLeft, interval = d.interval }
            shape[d.spellID] = { expiresAt = d.expiresAt, perTick = d.damage / ticksLeft }
        end
    end
    return dots, shape
end

local function changed(shape, last)
    for spellID, s in pairs(shape) do
        local l = last[spellID]
        if not l or math.abs(s.expiresAt - l.expiresAt) > EXPIRY_TOLERANCE
            or math.abs(s.perTick - l.perTick) > math.max(1, l.perTick * TICK_TOLERANCE) then
            return true
        end
    end
    for spellID in pairs(last) do
        if not shape[spellID] then return true end
    end
    return false
end

local function sendHello(query, now)
    local ok = send("H;" .. VERSION .. ";" .. (query and "q" or "a"), now)
    if ok and query then helloAt = now end
    return ok
end

-- Tells the party which mob I'm targeting (T message) whenever that changes, so their clients can tie my GUID for
-- it to theirs if the two differ. False when the bucket is empty or sending is paused.
local function announceTarget(now)
    local guid = call(UnitGUID, "target")
    if not isGuid(guid) or call(UnitCanAttack, "player", "target") == false then guid = "" end
    if guid == announcedTarget then return true end
    if guid == "" and announcedTarget == nil then -- nothing to take back
        announcedTarget = guid
        return true
    end
    if not send("T;" .. VERSION .. ";" .. guid, now) then return false end
    announcedTarget = guid
    trace("PARTY send T;" .. VERSION .. ";" .. guid)
    return true
end

local function senderTick(now)
    -- First, so a quick target change goes out before the DoT messages and its T replaces the one before.
    if not announceTarget(now) then return end
    local own = ns.tracking and ns.tracking.ownDots and ns.tracking.ownDots() or {}
    local current = {}
    for key, list in pairs(own) do
        if isGuid(key) then
            local dots, shape = outgoing(list, now)
            if #dots > 0 then
                current[key] = { dots = dots, shape = shape }
                local last = sent[key]
                if not last or changed(shape, last.shape) or now - last.at >= REFRESH_SECONDS then
                    pending[key] = true
                end
            end
        end
    end
    for key in pairs(sent) do
        if not current[key] then pending[key] = true end -- gone: tell them once
    end
    for key in pairs(pending) do
        local c = current[key]
        local msg = party.encode(key, c and c.dots or {})
        if not send(msg, now) then break end
        pending[key] = nil
        sent[key] = c and { shape = c.shape, at = now } or nil
        trace("PARTY send " .. msg)
    end
end

-- Who's in the group now: name without realm -> unit token.
local function groupNames()
    local names = {}
    local raid = call(IsInRaid) == true
    for i = 1, raid and 40 or 4 do
        local unit = (raid and "raid" or "party") .. i
        local name = baseName(call(UnitName, unit))
        if name then names[name] = unit end
    end
    return names
end

-- Whether any unit I can see now carries this GUID (then the sender's GUIDs match mine and no alias is needed).
local SEEN_UNITS = { "target", "focus", "mouseover", "softenemy" }
local function visibleGuid(guid)
    for _, unit in ipairs(SEEN_UNITS) do
        if call(UnitGUID, unit) == guid then return true end
    end
    for i = 1, 40 do
        if call(UnitGUID, "nameplate" .. i) == guid then return true end
    end
    return false
end

-- Settles T messages TARGET_SETTLE seconds after arrival, when no newer T replaced them and the sender's target, as
-- I see it, hasn't changed for most of that time: that mob is the one their GUID names. If my GUID for it differs,
-- theirs becomes an alias for mine. Also forgets aliases nobody used for ALIAS_UNUSED seconds.
local function settleTargets(now)
    local names
    for who, t in pairs(targets) do
        if now - t.at >= TARGET_SETTLE then
            targets[who] = nil
            names = names or groupNames()
            local unit = names[who]
            local mine = t.guid and unit and myKey(unit .. "target")
            local theirs = aliases[who]
            if mine and mine == t.guid then
                if theirs then theirs[t.guid] = nil end -- they match now
            elseif mine and isGuid(mine) and (targetChangedAt[who] or -math.huge) <= now - (TARGET_SETTLE - 0.5)
                and npcID(mine) ~= nil and npcID(mine) == npcID(t.guid)
                and not (party.remote[who] and party.remote[who][mine]) and not visibleGuid(t.guid) then
                theirs = theirs or {}
                aliases[who] = theirs
                for guid, alias in pairs(theirs) do
                    if alias.key == mine then theirs[guid] = nil end
                end
                theirs[t.guid] = { key = mine, usedAt = now }
                trace(string.format("PARTY alias %s's %s is my %s (mob IDs differ between our clients)", who, t.guid,
                    mine))
            end
        end
    end
    for who, theirs in pairs(aliases) do
        for guid, alias in pairs(theirs) do
            if now - alias.usedAt > ALIAS_UNUSED then theirs[guid] = nil end
        end
        if next(theirs) == nil then aliases[who] = nil end
    end
end

local function tick(now)
    local on = enabled()
    if on ~= wasEnabled then
        wasEnabled = on
        forgetAll()
        helloAt = -math.huge
    end
    if not on then return end
    settleTargets(now)
    if not canSend() then return end
    if next(party.peers) == nil then
        -- Nobody known yet: ask (now, then every HELLO_RETRY). Covers a /reload inside a dungeon, a loading screen,
        -- or a throttled query.
        if now - helloAt >= HELLO_RETRY then sendHello(true, now) end
        return
    end
    senderTick(now)
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

-- Only group channels count: a whisper or guild message from someone outside the group could otherwise plant DoTs
-- on the marker (and grow party.remote) until the next roster change.
local GROUP_CHANNELS = { PARTY = true, RAID = true, INSTANCE_CHAT = true }

local function onMessage(prefix, text, chan, sender)
    if isSecret(prefix) or prefix ~= PREFIX or not enabled() then return end
    if isSecret(chan) or not GROUP_CHANNELS[chan] then return end
    local who = baseName(sender)
    if not who or who == myName() or not groupNames()[who] then return end
    local kind, payload = party.decode(text)
    if not kind then return end
    local now = GetTime()
    stats.received = stats.received + 1
    if not party.peers[who] then
        party.peers[who] = true
        announcedTarget = nil -- tell the newcomer what I'm targeting
    end
    if kind == "H" then
        if payload.query and now - (answeredAt[who] or -math.huge) >= ANSWER_GAP and canSend() then
            answeredAt[who] = now
            sendHello(false, now)
        end
    elseif kind == "T" then
        targets[who] = { guid = payload.guid, at = now }
        trace(string.format("PARTY recv from %s: %s", who, text))
    else
        store(who, payload.guid, payload.dots, now)
        if ns.wake and next(payload.dots) then ns.wake() end -- the update loops may be asleep (DoesItDie.lua's idle)
        local mine = myKey("target")
        trace(string.format("PARTY recv from %s: %s (%s)", who, text,
            mine == payload.guid and "my target" or "not my target: " .. tostring(mine)))
    end
end

local function onRoster()
    if call(IsInGroup) ~= true then
        forgetAll()
        return
    end
    local names = groupNames()
    for who in pairs(party.peers) do
        if not names[who] then party.peers[who] = nil end
    end
    for _, t in ipairs({ party.remote, aliases, targets, targetChangedAt }) do
        for who in pairs(t) do
            if not names[who] then t[who] = nil end
        end
    end
    if next(party.peers) == nil then helloAt = -math.huge end -- ask on the next tick
end

---------------------------------------------------------------------------
-- /did party: why party DoTs do or don't show (for reports: CurseForge, "one-way", "different mob IDs")
---------------------------------------------------------------------------

local function count(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

-- The status as lines of text (English only, like the other probes); party.status prints and logs them.
function party.statusLines()
    local lines = {}
    local function add(fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end
    if not enabled() then
        add("Party DoTs: off. Turn on \"Share DoTs with party\" on the Marker tab (/did), on every client in"
            .. " the group.")
        return lines
    end
    local sending
    if call(IsInGroup) ~= true then sending = "no, not in a group"
    elseif call(IsInInstance) == true then sending = "no, in an instance (party DoTs work in the open world only)"
    elseif call(IsEncounterInProgress) == true then sending = "no, boss encounter"
    elseif next(party.peers) == nil then
        sending = "no, no party member with DoesItDie and the option on has answered yet"
    elseif GetTime() < pausedUntil then sending = "paused for a moment (the game refused a message)"
    else sending = "yes" end
    add("Party DoTs: on. Sending: %s.", sending)
    local peers = {}
    for who in pairs(party.peers) do peers[#peers + 1] = who end
    table.sort(peers)
    add("Heard from: %s", #peers > 0 and table.concat(peers, ", ") or "nobody yet")
    add("Messages: %d sent, %d received, %d refused%s", stats.sent, stats.received, stats.refused,
        stats.lastRefusal and (" (last: " .. stats.lastRefusal .. ")") or "")
    local mine = myKey("target")
    add("Your target: %s", mine or "none (or its ID is hidden here)")
    local names = groupNames()
    local senders = {}
    for who in pairs(party.remote) do senders[#senders + 1] = who end
    table.sort(senders)
    for _, who in ipairs(senders) do
        local mobs = party.remote[who]
        local onTarget, how = 0, nil
        if mine then
            local list = {}
            addFrom(who, mine, list, GetTime())
            if #list > 0 then onTarget, how = #list, "same mob ID" end
            for guid, alias in pairs(aliases[who] or {}) do
                if alias.key == mine and mobs[guid] then
                    local before = #list
                    addFrom(who, guid, list, GetTime())
                    if #list > before then
                        onTarget, how = #list, "their mob ID " .. guid .. " (matched by their target)"
                    end
                end
            end
        end
        if onTarget > 0 then
            add("  %s: %d DoT(s) on your target, by %s", who, onTarget, how)
        else
            local ids = {}
            for guid in pairs(mobs) do
                if #ids < 3 then ids[#ids + 1] = guid end
            end
            local theirTarget = names[who] and myKey(names[who] .. "target")
            add("  %s: DoTs on %d mob(s), none on your target. Their mob IDs: %s. Their target as you see it: %s",
                who, count(mobs), #ids > 0 and table.concat(ids, ", ") or "none", theirTarget or "none")
        end
    end
    return lines
end

function party.status()
    for _, line in ipairs(party.statusLines()) do
        if ns.print then ns.print(line) end
        trace("PARTY status " .. line)
    end
end

local frame = CreateFrame("Frame")
frame:RegisterEvent("CHAT_MSG_ADDON")
frame:RegisterEvent("GROUP_ROSTER_UPDATE")
frame:RegisterEvent("UNIT_TARGET")
frame:SetScript("OnEvent", function(_, event, ...)
    if event == "CHAT_MSG_ADDON" then
        onMessage(...)
    elseif event == "UNIT_TARGET" then
        local unit = ...
        if type(unit) == "string" and not isSecret(unit) and (unit:match("^party%d$") or unit:match("^raid%d+$"))
            and enabled() then
            local who = baseName(call(UnitName, unit))
            if who then targetChangedAt[who] = GetTime() end
        end
    else
        onRoster()
    end
end)
local elapsedSince = 0
frame:SetScript("OnUpdate", function(_, elapsed)
    elapsedSince = elapsedSince + elapsed
    if elapsedSince < TICK_SECONDS - 0.001 then return end
    elapsedSince = 0
    tick(GetTime())
end)
