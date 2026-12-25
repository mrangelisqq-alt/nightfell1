--[[
  PlazaHelper - Player Bases & Duel Loop
  - Player list with avatars, view each player's base (their animals), send duels
  - Loop duel (invite every player once, with pause / stop)
  - Filter with Trash / Stash (hide rules without deleting them, saved between runs)
  - Delay is saved automatically between runs
  - One-time Changelog overlay per script version
]]

if not game:IsLoaded() then game.Loaded:Wait() end

local Players           = game:GetService("Players")
local UIS               = game:GetService("UserInputService")
local TweenService      = game:GetService("TweenService")

local cloneref = cloneref or function(o) return o end
local ReplicatedStorage = cloneref(game:GetService("ReplicatedStorage"))
local HttpService       = cloneref(game:GetService("HttpService"))

local lp = Players.LocalPlayer

-- stop an older copy if it is still open
local genv = (getgenv and getgenv()) or _G
if genv.__plazaHelperStop then pcall(genv.__plazaHelperStop) end

-- ===== Settings =====
local SCRIPT_VERSION = "4.0.0"
local CHANGELOG_FILE = "PlazaHelper_Changelog.json"
local CHANGELOG_ITEMS = {
	{ kind = "ADDED",   text = "Added optimization" },
	{ kind = "ADDED",   text = "Added mutation search" },
	{ kind = "ADDED",   text = "Added trash saver in filter" },
	{ kind = "REMOVED", text = "Removed anti-logger and anti-webhook logger" },
}

local MAX_TRIES     = 3     -- attempts per player if the server refuses
local RETRY_WAIT    = 0.6   -- seconds between attempts on the same player
local delaySec      = 0.6   -- seconds between players in the loop (changeable & saved in the menu)
local MAX_VIEWPORTS = 24    -- 3D previews drawn per base (the rest show a letter)
local AUTO_REFRESH  = 15    -- seconds between automatic rescans

-- ============================================================
-- Upvalue helpers + duel remote lookup
-- ============================================================
local getup  = debug and debug.getupvalue  or getupvalue
local getups = debug and debug.getupvalues or getupvalues

local function safeUp(fn, i)
	local a, b = getup(fn, i)
	return b ~= nil and b or a
end

local function findRemote(fn)
	local ok, up = pcall(safeUp, fn, 1)
	if ok and typeof(up) == "Instance" and up:IsA("RemoteFunction") then return up end
	local ok2, ups = pcall(getups, fn)
	if ok2 and type(ups) == "table" then
		for _, v in pairs(ups) do
			if typeof(v) == "Instance" and v:IsA("RemoteFunction") then return v end
		end
	end
	return nil
end

local duelRemote = nil
local function resolveDuel()
	if duelRemote and duelRemote.Parent then return duelRemote end
	if type(getup) ~= "function" then return nil end
	pcall(function()
		local DC = require(ReplicatedStorage.Controllers.DuelsMachineController)
		if type(DC) == "table" and type(DC.SendInvite) == "function" then
			duelRemote = findRemote(DC.SendInvite)
		end
	end)
	return duelRemote
end

-- ============================================================
-- Duel sending
-- ============================================================
local function invoke(remote, timeout, ...)
	local args = table.pack(...)
	local done, ok, r1, r2, r3 = false, false, nil, nil, nil
	task.spawn(function()
		local a, b, c, d = pcall(function()
			return remote:InvokeServer(table.unpack(args, 1, args.n))
		end)
		ok, r1, r2, r3 = a, b, c, d
		done = true
	end)
	local t0 = os.clock()
	while not done and os.clock() - t0 < (timeout or 8) do task.wait() end
	if not done then return false, "timeout" end
	return ok, r1, r2, r3
end

local function shortReason(m)
	if type(m) ~= "string" or m == "" then return "NO REASON" end
	local s = m:gsub("^%s+", ""):gsub("%s+$", "")
	if #s > 14 then s = s:sub(1, 13) .. "…" end
	return s:upper()
end

-- players we invited recently (used to recognise the "accepted" message)
local pending, notified = {}, {}
local ensureWatchers = function() end   -- replaced in the popup section (starts the watchers once)

local function markPending(userId)
	local p = Players:GetPlayerByUserId(userId)
	if not p then return end
	pending[userId] = {
		t = os.clock(),
		nameL = p.Name:lower(),
		dispL = p.DisplayName:lower(),
	}
	ensureWatchers()
end

local function sendDuel(userId)
	local remote = resolveDuel()
	if not remote then return false, "NO REMOTE" end
	local ok, res, extra = invoke(remote, 8, userId)
	if not ok then return false, "ERROR" end
	if res ~= true then return false, shortReason(extra) end
	markPending(userId)
	return true, "SENT"
end

-- ============================================================
-- Game data (animals, traits, mutations)
-- ============================================================
local Animals, Traits, Mutations
pcall(function() Animals   = require(ReplicatedStorage.Datas.Animals) end)
pcall(function() Traits    = require(ReplicatedStorage.Datas.Traits) end)
pcall(function() Mutations = require(ReplicatedStorage.Datas.Mutations) end)

local function genRate(name, mutation, traits)
	local info = type(Animals) == "table" and Animals[name]
	if type(info) ~= "table" then return nil, nil end
	local gen, price = info.Generation, info.Price
	if not gen then return nil, price end
	local mult = 1
	if mutation and Mutations and Mutations[mutation] then
		mult = mult + (Mutations[mutation].Modifier or 0)
	end
	if type(traits) == "table" and Traits then
		for _, t in ipairs(traits) do
			local ti = Traits[t]
			if ti then mult = mult + (ti.MultiplierModifier or 0) end
		end
	end
	return gen * mult, price
end

local function fmt(v)
	if not v then return "-" end
	if v >= 1e12 then return ("%.2fT"):format(v / 1e12) end
	if v >= 1e9  then return ("%.2fB"):format(v / 1e9) end
	if v >= 1e6  then return ("%.2fM"):format(v / 1e6) end
	if v >= 1e3  then return ("%.2fK"):format(v / 1e3) end
	return ("%.0f"):format(v)
end

local MUT_COLORS = {
	Gold=Color3.fromRGB(237,178,0), Diamond=Color3.fromRGB(37,196,50),
	Rainbow=Color3.fromRGB(255,120,200), Candy=Color3.fromRGB(255,105,180),
	Lava=Color3.fromRGB(88,13,0), Galaxy=Color3.fromRGB(140,60,220),
	Bloodrot=Color3.fromRGB(124,0,27), YinYang=Color3.fromRGB(200,200,210),
	Radioactive=Color3.fromRGB(120,255,0), Cursed=Color3.fromRGB(255,23,23),
	Divine=Color3.fromRGB(255,37,0), Cyber=Color3.fromRGB(12,155,88),
	Phantom=Color3.fromRGB(145,90,180), Crystal=Color3.fromRGB(150,220,255),
}

local function sortTraits(list)
	if type(list) ~= "table" then return {} end
	local out = {}
	for _, t in ipairs(list) do
		if type(t) == "string" and t ~= "" then
			local ti = Traits and Traits[t]
			out[#out + 1] = { name = t, mod = ti and ti.MultiplierModifier or 0 }
		end
	end
	table.sort(out, function(a, b)
		if a.mod ~= b.mod then return a.mod > b.mod end
		return a.name < b.name
	end)
	return out
end

-- ============================================================
-- Reading other players' bases
-- ============================================================
local function looksLikePlotReg(t)
	if type(t) ~= "table" then return false end
	local n = 0
	for _, v in pairs(t) do
		n = n + 1
		if type(v) == "table" then
			local ch = rawget(v, "Channel")
			if type(ch) == "table"
				and type(rawget(ch, "CacheTable")) == "table"
				and rawget(ch, "Index") ~= nil then
				return true
			end
		end
		if n > 50 then break end
	end
	return false
end

local function looksLikeChanReg(t)
	if type(t) ~= "table" then return false end
	local n = 0
	for _, v in pairs(t) do
		n = n + 1
		if type(v) == "table"
			and type(rawget(v, "CacheTable")) == "table"
			and rawget(v, "Index") ~= nil then
			return true
		end
		if n > 50 then break end
	end
	return false
end

local plotRegCache, chanRegCache

local function resolvePlotReg()
	if plotRegCache and looksLikePlotReg(plotRegCache) then return plotRegCache end
	plotRegCache = nil
	if type(getup) ~= "function" then return nil end
	local ok, ctrl = pcall(require, ReplicatedStorage.Controllers.PlotController)
	if not ok or type(ctrl) ~= "table" or type(ctrl.Start) ~= "function" then return nil end
	for i = 1, 24 do
		local ok3, up = pcall(safeUp, ctrl.Start, i)
		if ok3 then
			if looksLikePlotReg(up) then plotRegCache = up return up end
			if type(up) == "table" then
				for _, v in pairs(up) do
					if looksLikePlotReg(v) then plotRegCache = v return v end
				end
			end
		end
	end
	return nil
end

local function resolveChanReg()
	if chanRegCache and looksLikeChanReg(chanRegCache) then return chanRegCache end
	chanRegCache = nil
	if type(getup) ~= "function" then return nil end
	local ok, sync = pcall(require, ReplicatedStorage.Packages.Synchronizer)
	if not ok or type(sync) ~= "table" then return nil end
	local getFn = rawget(sync, "Get")
	if type(getFn) ~= "function" then return nil end
	for i = 1, 32 do
		local ok3, up = pcall(safeUp, getFn, i)
		if ok3 then
			if looksLikeChanReg(up) then chanRegCache = up return up end
			if type(up) == "table" then
				for _, v in pairs(up) do
					if looksLikeChanReg(v) then chanRegCache = v return v end
				end
			end
		end
	end
	return nil
end

local function extractAnimal(e)
	if type(e) ~= "table" then return nil end
	local name = rawget(e, "Index")
	if type(name) ~= "string" or name == "" then return nil end
	local mut = rawget(e, "Mutation")
	if mut == "" or mut == "None" then mut = nil end
	local tr = rawget(e, "Traits")
	local list = {}
	if type(tr) == "table" then
		for _, v in ipairs(tr) do
			if type(v) == "string" and v ~= "" then list[#list + 1] = v end
		end
	elseif type(tr) == "string" and tr ~= "" then
		list[1] = tr
	end
	return { name = name, mutation = mut, traits = list }
end

-- returns { [userId] = { inventory = {...}, best = animal } }, info text
local function scanPlots()
	local reg = resolvePlotReg() or resolveChanReg()
	local byUser = {}
	if not reg then return byUser, "no base data (game or executor not supported)" end
	local total, read = 0, 0
	for _, plot in pairs(reg) do
		if type(plot) == "table" then
			local cache = rawget(plot, "CacheTable")
			if type(cache) ~= "table" then
				local ch = rawget(plot, "Channel")
				if type(ch) == "table" then cache = rawget(ch, "CacheTable") end
			end
			if type(cache) == "table" then
				local owner = rawget(cache, "Owner")
				local list = rawget(cache, "AnimalList")
				if typeof(owner) == "Instance" and owner:IsA("Player")
					and owner ~= lp and type(list) == "table" then
					total += 1
					local inv = {}
					for _, a in pairs(list) do
						read += 1
						local info = extractAnimal(a)
						if info then
							info.gen = genRate(info.name, info.mutation, info.traits) or 0
							inv[#inv + 1] = info
						end
					end
					table.sort(inv, function(a, b) return (a.gen or 0) > (b.gen or 0) end)
					byUser[owner.UserId] = { inventory = inv, best = inv[1] }
				end
			end
		end
	end
	return byUser, ("%d bases, %d animals"):format(total, read)
end

-- ============================================================
-- 3D animal preview (viewport)
-- ============================================================
local missCache = {}

local function registryModel(name)
	local reg = resolvePlotReg()
	if not reg then return nil end
	for _, plot in pairs(reg) do
		if type(plot) == "table" then
			local models = rawget(plot, "Models")
			if type(models) == "table" then
				for _, m in pairs(models) do
					if typeof(m) == "Instance" and m:IsA("Model") and m.Name == name then
						return m
					end
				end
			end
		end
	end
	return nil
end

local function findAnimalModel(n)
	local a = ReplicatedStorage:FindFirstChild("Controllers")
	a = a and a:FindFirstChild("AssetStreamController")
	a = a and a:FindFirstChild("AssetCache")
	a = a and a:FindFirstChild(n)
	if a and a:IsA("Model") then return a end
	local m = ReplicatedStorage:FindFirstChild("Models")
	m = m and m:FindFirstChild("Animals")
	m = m and m:FindFirstChild(n)
	if m and m:IsA("Model") then return m end
	local plots = workspace:FindFirstChild("Plots")
	if plots then
		for _, child in ipairs(plots:GetChildren()) do
			local x = child:FindFirstChild(n)
			if x and x:IsA("Model") then return x end
		end
	end
	return nil
end

local function findModel(name)
	if not name or name == "" then return nil end
	local t = missCache[name]
	if t and os.clock() - t < 20 then return nil end
	local found = findAnimalModel(name) or registryModel(name)
	if not found then missCache[name] = os.clock() end
	return found
end

local function buildViewport(holder, animalName)
	local src = findModel(animalName)
	if not src then return false end

	local vp = Instance.new("ViewportFrame")
	vp.Size = UDim2.new(1, 0, 1, 0)
	vp.BackgroundTransparency = 1
	vp.BorderSizePixel = 0
	vp.ZIndex = holder.ZIndex + 1
	vp.LightColor = Color3.fromRGB(255, 255, 255)
	vp.Ambient = Color3.fromRGB(150, 150, 160)
	vp.LightDirection = Vector3.new(-1, -1, -1).Unit
	vp.Parent = holder

	local world = Instance.new("WorldModel", vp)
	local clone = src:Clone()
	for _, d in ipairs(clone:GetDescendants()) do
		if d:IsA("Script") or d:IsA("LocalScript") or d:IsA("ModuleScript")
			or d:IsA("ParticleEmitter") or d:IsA("Beam") or d:IsA("Trail")
			or d:IsA("ProximityPrompt") or d:IsA("BillboardGui") or d:IsA("SurfaceGui") then
			d:Destroy()
		elseif d:IsA("BasePart") then
			d.LocalTransparencyModifier = 0
			d.CastShadow = false
			d.Anchored = true
		end
	end
	clone.Parent = world

	local cam = Instance.new("Camera", vp)
	vp.CurrentCamera = cam
	cam.FieldOfView = 40

	local ok, bbox, size = pcall(function() return clone:GetBoundingBox() end)
	local center = ok and bbox and bbox.Position or Vector3.new()
	size = ok and size or Vector3.new(4, 4, 4)
	local tanH = math.tan(math.rad(cam.FieldOfView * 0.5))
	local aspect = 1
	if holder.AbsoluteSize.Y > 0 then
		aspect = math.clamp(holder.AbsoluteSize.X / holder.AbsoluteSize.Y, 0.5, 3)
	end
	local dist = math.max(
		math.max(size.X, size.Z) * 0.5 / (tanH * aspect),
		size.Y * 0.5 / tanH) * 1.15
	dist = math.max(dist, 2)
	cam.CFrame = CFrame.new(center + Vector3.new(1, 0.5, 1).Unit * dist, center)
	return true
end

-- ============================================================
-- Auto send filter + Trash / Stash (hidden rules)
-- ============================================================
local FILTER_FILE = "PlazaHelper_Filter.json"

-- name  = the animal's real in-game name
-- label = optional nickname shown in the menu
-- muts  = optional list of allowed mutations ("none" = no mutation); no list = any mutation
local DEFAULT_RULES = {
	{ name = "Garama and Madundung", muts = { "none" } },
	{ name = "Garama and Madundung", label = "Color Garama",
		muts = { "Bloodrot", "Candy", "Lava", "Galaxy", "Yin Yang", "Radioactive",
			"Cursed", "Divine", "Cyber", "Phantom", "Crystal", "Eclipse", "Hacker" } },
	{ name = "Dragon Cannelloni" },
}

local filterOn = true
local rules = {}   -- active filter rules
local trash = {}   -- hidden/stashed rules (saved, do NOT affect filter matching)
local showTrash = false

local function norm(s)
	return (tostring(s):lower():gsub("[^%w]", ""))   -- "Yin Yang" == "YinYang"
end

local NONE_WORDS = { none = true, normal = true, nomutation = true, plain = true, default = true }

local function compileRule(r)
	r.anyAnimal = r.name == "*"          -- "*" = any pet (rule is only about the mutation)
	r.n = r.anyAnimal and "" or norm(r.name)
	r.set, r.allowNone, r.hasMuts = {}, false, false
	if type(r.muts) == "table" and #r.muts > 0 then
		r.hasMuts = true
		for _, m in ipairs(r.muts) do
			local nm = norm(m)
			if NONE_WORDS[nm] then r.allowNone = true else r.set[nm] = true end
		end
	else
		r.muts = nil
	end
	return r
end

local function ruleKey(r)
	local parts = {}
	for _, m in ipairs(r.muts or {}) do parts[#parts + 1] = norm(m) end
	table.sort(parts)
	return r.n .. "|" .. table.concat(parts, ",")
end

local function serializeRule(r)
	return { name = r.name, label = r.label, muts = r.muts }
end

local function saveFilter()
	if typeof(writefile) ~= "function" then return end
	local data = { on = filterOn, delay = delaySec, rules = {}, trash = {} }
	for _, r in ipairs(rules) do
		data.rules[#data.rules + 1] = serializeRule(r)
	end
	for _, r in ipairs(trash) do
		data.trash[#data.trash + 1] = serializeRule(r)
	end
	pcall(function() writefile(FILTER_FILE, HttpService:JSONEncode(data)) end)
end

local function isValidRawRule(r)
	return type(r) == "table" and type(r.name) == "string"
		and (norm(r.name) ~= "" or (r.name == "*" and type(r.muts) == "table"))
end

local function loadFilter()
	local loaded = false
	if typeof(isfile) == "function" and typeof(readfile) == "function" then
		local ok, data = pcall(function()
			if isfile(FILTER_FILE) then return HttpService:JSONDecode(readfile(FILTER_FILE)) end
		end)
		if ok and type(data) == "table" then
			if type(data.rules) == "table" then
				for _, r in ipairs(data.rules) do
					if isValidRawRule(r) then
						rules[#rules + 1] = compileRule({ name = r.name, label = r.label, muts = r.muts })
					end
				end
				loaded = true
			end
			if type(data.trash) == "table" then
				for _, r in ipairs(data.trash) do
					if isValidRawRule(r) then
						trash[#trash + 1] = compileRule({ name = r.name, label = r.label, muts = r.muts })
					end
				end
			end
			if data.on ~= nil then filterOn = data.on == true end
			if tonumber(data.delay) then delaySec = math.clamp(tonumber(data.delay), 0.3, 10) end
		end
	end
	if not loaded then
		for _, r in ipairs(DEFAULT_RULES) do
			local copy = { name = r.name, label = r.label }
			if r.muts then copy.muts = table.clone(r.muts) end
			rules[#rules + 1] = compileRule(copy)
		end
	end
end
loadFilter()

local function animalMatchesRule(a, r)
	if not r.anyAnimal then
		local an = norm(a.name)
		if an ~= r.n and not an:find(r.n, 1, true) then return false end
	end
	if r.hasMuts then
		if a.mutation == nil then return r.allowNone == true end
		return r.set[norm(a.mutation)] == true
	end
	return true
end

-- returns the first animal in the base that matches any ACTIVE rule (trash is ignored)
local function findMatch(inv)
	if type(inv) ~= "table" then return nil end
	for _, a in ipairs(inv) do
		for _, r in ipairs(rules) do
			if animalMatchesRule(a, r) then return a, r end
		end
	end
	return nil
end

-- ============================================================
-- GUI
-- ============================================================
local parent = (gethui and gethui()) or game:GetService("CoreGui")
if not pcall(function() return parent.Name end) then
	parent = lp:WaitForChild("PlayerGui")
end

local gui = Instance.new("ScreenGui")
gui.Name = "PlazaHelperGui"
gui.ResetOnSpawn = false
gui.IgnoreGuiInset = true
gui.Parent = parent

local BG     = Color3.fromRGB(8, 8, 12)
local BG1    = Color3.fromRGB(14, 13, 19)
local BG2    = Color3.fromRGB(20, 19, 27)
local BG3    = Color3.fromRGB(28, 26, 36)
local BG4    = Color3.fromRGB(40, 32, 56)
local BDR    = Color3.fromRGB(60, 45, 80)
local PINK   = Color3.fromRGB(235, 90, 175)
local PINKD  = Color3.fromRGB(120, 40, 140)
local PINKL  = Color3.fromRGB(255, 160, 200)
local TEXT   = Color3.fromRGB(245, 215, 150)
local TEXT2  = Color3.fromRGB(190, 180, 210)
local GREY   = Color3.fromRGB(120, 110, 140)
local GREEN  = Color3.fromRGB(90, 220, 150)
local RED    = Color3.fromRGB(235, 80, 100)
local GOLD   = Color3.fromRGB(255, 215, 0)
local AMBER  = Color3.fromRGB(230, 160, 60)
local DUELBG = Color3.fromRGB(38, 24, 90)
local DUELTX = Color3.fromRGB(120, 190, 60)

local function corner(o, r)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, r or 8)
	c.Parent = o
end

local function stroke(o, col, th, tr)
	local s = Instance.new("UIStroke")
	s.Color = col or PINK
	s.Thickness = th or 1
	s.Transparency = tr or 0.4
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Parent = o
	return s
end

local function make(class, props, par)
	local o = Instance.new(class)
	for k, v in pairs(props) do o[k] = v end
	o.Parent = par
	return o
end

local function text(props, par)
	props.BackgroundTransparency = 1
	props.Font = props.Font or Enum.Font.Gotham
	props.TextXAlignment = props.TextXAlignment or Enum.TextXAlignment.Left
	return make("TextLabel", props, par)
end

local function clearChildren(scroll)
	for _, ch in ipairs(scroll:GetChildren()) do
		if ch:IsA("GuiObject") then ch:Destroy() end
	end
end

local W, H = 640, 440
local cam = workspace.CurrentCamera
local vs = cam and cam.ViewportSize or Vector2.new(1280, 720)
local fit = math.clamp(math.min((vs.X * 0.94) / W, (vs.Y * 0.92) / H), 0.5, 1)

local frame = make("Frame", {
	Size = UDim2.fromOffset(W, H),
	AnchorPoint = Vector2.new(0.5, 0.5),
	Position = UDim2.new(0.5, 0, 0.5, 0),
	BackgroundColor3 = BG, BorderSizePixel = 0, ClipsDescendants = true,
}, gui)
corner(frame, 14)
stroke(frame, PINK, 1.8, 0.1)
make("UIScale", { Scale = fit }, frame)

-- ===== Header =====
local header = make("Frame", {
	Size = UDim2.new(1, -20, 0, 40), Position = UDim2.fromOffset(10, 8),
	BackgroundColor3 = BG1, BorderSizePixel = 0,
}, frame)
corner(header, 10)
stroke(header, BDR, 1, 0.4)

text({
	Size = UDim2.new(1, -160, 1, 0), Position = UDim2.fromOffset(14, 0),
	Text = "PLAZAHELPER  •  PLAYER BASES", TextColor3 = PINKL,
	Font = Enum.Font.GothamBlack, TextSize = 14,
}, header)

local function headBtn(txt, xFromRight, color)
	local b = make("TextButton", {
		Size = UDim2.fromOffset(28, 28), Position = UDim2.new(1, xFromRight, 0, 6),
		BackgroundColor3 = BG3, Text = txt, TextColor3 = color or PINKL,
		Font = Enum.Font.GothamBold, TextSize = 13, AutoButtonColor = false,
	}, header)
	corner(b, 14)
	stroke(b, BDR, 1, 0.4)
	return b
end

local btnTest    = headBtn("T", -140)
local btnRefresh = headBtn("R", -106)
local btnMin     = headBtn("-", -72)
local btnClose   = headBtn("X", -38, Color3.fromRGB(255, 120, 120))

-- ===== Body =====
local body = make("Frame", {
	Size = UDim2.new(1, 0, 1, -56), Position = UDim2.fromOffset(0, 56),
	BackgroundTransparency = 1,
}, frame)

-- left: players
local leftCol = make("Frame", {
	Size = UDim2.fromOffset(250, 298), Position = UDim2.fromOffset(10, 0),
	BackgroundColor3 = BG1, BorderSizePixel = 0, ClipsDescendants = true,
}, body)
corner(leftCol, 10)
stroke(leftCol, BDR, 1, 0.4)

text({
	Size = UDim2.new(1, -20, 0, 22), Position = UDim2.fromOffset(12, 5),
	Text = "PLAYERS", TextColor3 = PINKL, Font = Enum.Font.GothamBlack, TextSize = 12,
}, leftCol)

local playerScroll = make("ScrollingFrame", {
	Size = UDim2.new(1, -12, 1, -34), Position = UDim2.fromOffset(6, 28),
	BackgroundTransparency = 1, BorderSizePixel = 0,
	CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y,
	ScrollingDirection = Enum.ScrollingDirection.Y, ScrollBarThickness = 5,
	ScrollBarImageColor3 = PINKD,
}, leftCol)
make("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 5) }, playerScroll)

-- right: base of the selected player
local rightCol = make("Frame", {
	Size = UDim2.fromOffset(360, 298), Position = UDim2.fromOffset(270, 0),
	BackgroundColor3 = BG1, BorderSizePixel = 0, ClipsDescendants = true,
}, body)
corner(rightCol, 10)
stroke(rightCol, BDR, 1, 0.4)

local tabBase = make("TextButton", {
	Size = UDim2.fromOffset(62, 22), Position = UDim2.fromOffset(10, 5),
	BackgroundColor3 = PINKD, Text = "BASE", TextColor3 = PINKL,
	Font = Enum.Font.GothamBold, TextSize = 10, AutoButtonColor = false,
}, rightCol)
corner(tabBase, 11)

local tabFilter = make("TextButton", {
	Size = UDim2.fromOffset(62, 22), Position = UDim2.fromOffset(76, 5),
	BackgroundColor3 = BG3, Text = "FILTER", TextColor3 = GREY,
	Font = Enum.Font.GothamBold, TextSize = 10, AutoButtonColor = false,
}, rightCol)
corner(tabFilter, 11)

local invStatus = text({
	Size = UDim2.new(1, -156, 0, 22), Position = UDim2.fromOffset(146, 5),
	Text = "select a player on the left", TextColor3 = GREY,
	Font = Enum.Font.GothamBold, TextSize = 10, TextTruncate = Enum.TextTruncate.AtEnd,
}, rightCol)

local invScroll = make("ScrollingFrame", {
	Size = UDim2.new(1, -12, 1, -34), Position = UDim2.fromOffset(6, 28),
	BackgroundTransparency = 1, BorderSizePixel = 0,
	CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y,
	ScrollingDirection = Enum.ScrollingDirection.Y, ScrollBarThickness = 5,
	ScrollBarImageColor3 = PINKD,
}, rightCol)
make("UIGridLayout", {
	SortOrder = Enum.SortOrder.LayoutOrder,
	CellSize = UDim2.fromOffset(106, 124), CellPadding = UDim2.fromOffset(6, 6),
}, invScroll)

-- ===== FILTER tab (with Trash / Stash) =====
local onRulesChanged = function() end   -- assigned after the player list exists

local filterPane = make("Frame", {
	Size = UDim2.new(1, -12, 1, -34), Position = UDim2.fromOffset(6, 28),
	BackgroundTransparency = 1, Visible = false,
}, rightCol)

local filterSubBtnActive = make("TextButton", {
	Size = UDim2.fromOffset(88, 26), Position = UDim2.fromOffset(0, 4),
	BackgroundColor3 = PINKD, Text = "ACTIVE (0)", TextColor3 = PINKL,
	Font = Enum.Font.GothamBold, TextSize = 10, AutoButtonColor = false,
}, filterPane)
corner(filterSubBtnActive, 8)

local filterSubBtnTrash = make("TextButton", {
	Size = UDim2.fromOffset(88, 26), Position = UDim2.fromOffset(92, 4),
	BackgroundColor3 = BG3, Text = "TRASH (0)", TextColor3 = GREY,
	Font = Enum.Font.GothamBold, TextSize = 10, AutoButtonColor = false,
}, filterPane)
corner(filterSubBtnTrash, 8)

local bulkBtn = make("TextButton", {
	Size = UDim2.fromOffset(80, 26), Position = UDim2.fromOffset(184, 4),
	BackgroundColor3 = Color3.fromRGB(48, 36, 18), Text = "HIDE ALL", TextColor3 = AMBER,
	Font = Enum.Font.GothamBold, TextSize = 10, AutoButtonColor = false,
}, filterPane)
corner(bulkBtn, 8)
stroke(bulkBtn, BDR, 1, 0.5)

local filterToggle = make("TextButton", {
	Size = UDim2.fromOffset(68, 26), Position = UDim2.new(1, -68, 0, 4),
	BackgroundColor3 = BG3, Text = "OFF", TextColor3 = GREY,
	Font = Enum.Font.GothamBold, TextSize = 11, AutoButtonColor = false,
}, filterPane)
corner(filterToggle, 13)
stroke(filterToggle, BDR, 1, 0.4)

local function refreshFilterToggle()
	filterToggle.Text = filterOn and "ON" or "OFF"
	filterToggle.TextColor3 = filterOn and Color3.fromRGB(20, 22, 28) or GREY
	filterToggle.BackgroundColor3 = filterOn and GREEN or BG3
end
refreshFilterToggle()

local ruleScroll = make("ScrollingFrame", {
	Size = UDim2.new(1, 0, 0, 124), Position = UDim2.fromOffset(0, 38),
	BackgroundTransparency = 1, BorderSizePixel = 0,
	CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y,
	ScrollingDirection = Enum.ScrollingDirection.Y, ScrollBarThickness = 4,
	ScrollBarImageColor3 = PINKD,
}, filterPane)
make("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 4) }, ruleScroll)

local function refreshFilterSubTabs()
	filterSubBtnActive.Text = ("ACTIVE (%d)"):format(#rules)
	filterSubBtnTrash.Text  = ("TRASH (%d)"):format(#trash)
	filterSubBtnActive.BackgroundColor3 = not showTrash and PINKD or BG3
	filterSubBtnActive.TextColor3       = not showTrash and PINKL or GREY
	filterSubBtnTrash.BackgroundColor3  = showTrash and Color3.fromRGB(70, 50, 20) or BG3
	filterSubBtnTrash.TextColor3        = showTrash and AMBER or GREY

	if showTrash then
		bulkBtn.Text = "RESTORE ALL"
		bulkBtn.TextColor3 = GREEN
		bulkBtn.BackgroundColor3 = Color3.fromRGB(18, 44, 30)
	else
		bulkBtn.Text = "HIDE ALL"
		bulkBtn.TextColor3 = AMBER
		bulkBtn.BackgroundColor3 = Color3.fromRGB(48, 36, 18)
	end
end

local function rebuildRules()
	refreshFilterSubTabs()
	clearChildren(ruleScroll)
	local list = showTrash and trash or rules
	if #list == 0 then
		text({
			Size = UDim2.new(1, -8, 0, 40),
			Text = showTrash
				and "trash is empty - hide rules here to save them without deleting"
				or "no active rules - add one below or restore from trash",
			TextColor3 = GREY, TextSize = 10, TextWrapped = true,
			TextXAlignment = Enum.TextXAlignment.Center,
		}, ruleScroll)
		return
	end
	for i, r in ipairs(list) do
		local row = make("Frame", {
			Size = UDim2.new(1, -6, 0, 38),
			BackgroundColor3 = showTrash and Color3.fromRGB(24, 21, 18) or BG2,
			BorderSizePixel = 0, LayoutOrder = i,
		}, ruleScroll)
		corner(row, 8)

		text({
			Size = UDim2.new(1, -82, 0, 16), Position = UDim2.fromOffset(10, 4),
			Text = r.label or (r.anyAnimal and "Any pet" or r.name),
			TextColor3 = showTrash and TEXT2 or TEXT, Font = Enum.Font.GothamBold, TextSize = 11,
			TextTruncate = Enum.TextTruncate.AtEnd,
		}, row)

		text({
			Size = UDim2.new(1, -82, 0, 14), Position = UDim2.fromOffset(10, 21),
			Text = ((r.label and not r.anyAnimal) and (r.name .. "  •  ") or "")
				.. (r.muts and ("only: " .. table.concat(r.muts, ", ")) or "any mutation"),
			TextColor3 = GREY, TextSize = 9, TextTruncate = Enum.TextTruncate.AtEnd,
		}, row)

		if showTrash then
			-- Restore from trash -> active rules
			local restoreBtn = make("TextButton", {
				Size = UDim2.fromOffset(30, 26), Position = UDim2.new(1, -68, 0.5, -13),
				BackgroundColor3 = Color3.fromRGB(18, 44, 30), Text = "RESTORE", TextColor3 = GREEN,
				Font = Enum.Font.GothamBlack, TextSize = 13, AutoButtonColor = false,
			}, row)
			corner(restoreBtn, 13)

			restoreBtn.MouseButton1Click:Connect(function()
				for idx, rr in ipairs(trash) do
					if rr == r then
						table.remove(trash, idx)
						rules[#rules + 1] = r
						break
					end
				end
				saveFilter()
				rebuildRules()
				onRulesChanged()
			end)

			-- Permanently delete from trash
			local delBtn = make("TextButton", {
				Size = UDim2.fromOffset(26, 26), Position = UDim2.new(1, -34, 0.5, -13),
				BackgroundColor3 = Color3.fromRGB(44, 14, 22), Text = "X", TextColor3 = RED,
				Font = Enum.Font.GothamBold, TextSize = 11, AutoButtonColor = false,
			}, row)
			corner(delBtn, 13)

			delBtn.MouseButton1Click:Connect(function()
				for idx, rr in ipairs(trash) do
					if rr == r then table.remove(trash, idx) break end
				end
				saveFilter()
				rebuildRules()
			end)
		else
			-- Hide to trash (does NOT delete, just stops matching)
			local hideBtn = make("TextButton", {
				Size = UDim2.fromOffset(30, 26), Position = UDim2.new(1, -68, 0.5, -13),
				BackgroundColor3 = Color3.fromRGB(48, 36, 18), Text = "HIDE", TextColor3 = AMBER,
				Font = Enum.Font.GothamBlack, TextSize = 13, AutoButtonColor = false,
			}, row)
			corner(hideBtn, 13)

			hideBtn.MouseButton1Click:Connect(function()
				for idx, rr in ipairs(rules) do
					if rr == r then
						table.remove(rules, idx)
						trash[#trash + 1] = r
						break
					end
				end
				saveFilter()
				rebuildRules()
				onRulesChanged()
			end)

			-- Permanently delete
			local rm = make("TextButton", {
				Size = UDim2.fromOffset(26, 26), Position = UDim2.new(1, -34, 0.5, -13),
				BackgroundColor3 = Color3.fromRGB(44, 14, 22), Text = "X", TextColor3 = RED,
				Font = Enum.Font.GothamBold, TextSize = 11, AutoButtonColor = false,
			}, row)
			corner(rm, 13)

			rm.MouseButton1Click:Connect(function()
				for idx, rr in ipairs(rules) do
					if rr == r then table.remove(rules, idx) break end
				end
				saveFilter()
				rebuildRules()
				onRulesChanged()
			end)
		end
	end
end
rebuildRules()

filterSubBtnActive.MouseButton1Click:Connect(function()
	showTrash = false
	rebuildRules()
end)
filterSubBtnTrash.MouseButton1Click:Connect(function()
	showTrash = true
	rebuildRules()
end)
bulkBtn.MouseButton1Click:Connect(function()
	if showTrash then
		if #trash == 0 then return end
		for _, r in ipairs(trash) do rules[#rules + 1] = r end
		table.clear(trash)
	else
		if #rules == 0 then return end
		for _, r in ipairs(rules) do trash[#trash + 1] = r end
		table.clear(rules)
	end
	saveFilter()
	rebuildRules()
	onRulesChanged()
end)

local addBox = make("TextBox", {
	Size = UDim2.new(1, -80, 0, 30), Position = UDim2.fromOffset(0, 168),
	BackgroundColor3 = BG3, Text = "", PlaceholderText = "name   or   name: mut1, mut2",
	PlaceholderColor3 = GREY, TextColor3 = Color3.new(1, 1, 1),
	Font = Enum.Font.GothamBold, TextSize = 11, ClearTextOnFocus = false,
	TextXAlignment = Enum.TextXAlignment.Left,
}, filterPane)
corner(addBox, 8)
stroke(addBox, PINK, 1, 0.6)
make("UIPadding", { PaddingLeft = UDim.new(0, 8) }, addBox)

local addBtn = make("TextButton", {
	Size = UDim2.fromOffset(74, 30), Position = UDim2.new(1, -74, 0, 168),
	BackgroundColor3 = PINKD, Text = "ADD", TextColor3 = PINKL,
	Font = Enum.Font.GothamBold, TextSize = 11, AutoButtonColor = false,
}, filterPane)
corner(addBtn, 8)

text({
	Size = UDim2.new(1, 0, 0, 56), Position = UDim2.fromOffset(0, 204),
	Text = "[HIDE] = hide rule in TRASH (saved, inactive)   •   [RESTORE] = restore from TRASH\nPet, any mutation:  Dragon Cannelloni   |   Pet + muts:  Garama: lava, candy\nAny pet with mut:  mut: lava, candy   |   Label:  Color Garama = Garama: lava",
	TextColor3 = GREY, TextSize = 9, TextWrapped = true, TextYAlignment = Enum.TextYAlignment.Top,
}, filterPane)

local function trim(s)
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function parseList(str)
	if not str then return nil end
	local out = {}
	for m in str:gmatch("[^,]+") do
		local t = trim(m)
		if norm(t) ~= "" then out[#out + 1] = t end
	end
	if #out == 0 then return nil end
	return out
end

-- names the game knows, so "Lava" can be told apart from a pet called "Lava ..."
local knownMutCache, knownAnimalCache
local function isKnownMutation(m)
	if not knownMutCache then
		knownMutCache = {}
		if type(Mutations) == "table" then
			for k in pairs(Mutations) do
				if type(k) == "string" then knownMutCache[norm(k)] = true end
			end
		end
		for _, k in ipairs({ "Gold", "Diamond", "Rainbow", "Candy", "Lava", "Galaxy", "Bloodrot", "YinYang",
			"Radioactive", "Cursed", "Divine", "Cyber", "Phantom", "Crystal", "Eclipse", "Hacker" }) do
			knownMutCache[norm(k)] = true
		end
	end
	return knownMutCache[norm(m)] == true
end

local function isKnownAnimal(n)
	if not knownAnimalCache then
		knownAnimalCache = {}
		if type(Animals) == "table" then
			for k in pairs(Animals) do
				if type(k) == "string" then knownAnimalCache[norm(k)] = true end
			end
		end
	end
	return knownAnimalCache[norm(n)] == true
end

local ANY_WORDS = { mut = true, mutation = true, mutations = true, any = true, anypet = true, anyanimal = true }

local function addRuleFromText(str)
	local s = trim(str)
	if s == "" then return false end

	local label
	local lab, rest = s:match("^(.-)%s*=%s*(.+)$")
	if lab and norm(lab) ~= "" then label, s = trim(lab), rest end

	local name, mutPart = s:match("^(.-)%s*:%s*(.+)$")
	if not name then name = s end
	name = trim(name)
	local muts = parseList(mutPart)

	if mutPart then
		if name == "*" or ANY_WORDS[norm(name)] then name = "*" end
	else
		local list = parseList(name)
		if list and not isKnownAnimal(name) then
			local allMuts = true
			for _, m in ipairs(list) do
				if not isKnownMutation(m) then allMuts = false break end
			end
			if allMuts then name, muts = "*", list end
		end
	end

	if name ~= "*" and norm(name) == "" then return false end
	if name == "*" and not muts then return false end
	local newRule = compileRule({ name = name, label = label, muts = muts })

	local key = ruleKey(newRule)
	for i = #rules, 1, -1 do
		if ruleKey(rules[i]) == key then table.remove(rules, i) end
	end
	rules[#rules + 1] = newRule
	return true
end

local function submitRule()
	if addRuleFromText(addBox.Text) then
		addBox.Text = ""
		showTrash = false
		saveFilter()
		rebuildRules()
		onRulesChanged()
	end
end
addBtn.MouseButton1Click:Connect(submitRule)
addBox.FocusLost:Connect(function(enter) if enter then submitRule() end end)

filterToggle.MouseButton1Click:Connect(function()
	filterOn = not filterOn
	saveFilter()
	refreshFilterToggle()
	onRulesChanged()
end)

local function setTab(which)
	invScroll.Visible = which == "base"
	invStatus.Visible = which == "base"
	filterPane.Visible = which == "filter"
	tabBase.BackgroundColor3 = which == "base" and PINKD or BG3
	tabBase.TextColor3 = which == "base" and PINKL or GREY
	tabFilter.BackgroundColor3 = which == "filter" and PINKD or BG3
	tabFilter.TextColor3 = which == "filter" and PINKL or GREY
end
tabBase.MouseButton1Click:Connect(function() setTab("base") end)
tabFilter.MouseButton1Click:Connect(function() setTab("filter") end)
setTab("base")

-- bottom: loop controls
local bottom = make("Frame", {
	Size = UDim2.fromOffset(620, 74), Position = UDim2.fromOffset(10, 306),
	BackgroundColor3 = BG1, BorderSizePixel = 0,
}, body)
corner(bottom, 10)
stroke(bottom, BDR, 1, 0.4)

local currentLbl = text({
	Size = UDim2.fromOffset(300, 20), Position = UDim2.fromOffset(12, 8),
	Text = "Loop ready", TextColor3 = TEXT, Font = Enum.Font.GothamBold, TextSize = 14,
	TextTruncate = Enum.TextTruncate.AtEnd,
}, bottom)

local statsLbl = text({
	Size = UDim2.fromOffset(300, 16), Position = UDim2.fromOffset(12, 30),
	Text = "Sent 0   Skipped 0   Total 0", TextColor3 = TEXT2, TextSize = 12,
}, bottom)

local noteLbl = text({
	Size = UDim2.fromOffset(300, 14), Position = UDim2.fromOffset(12, 50),
	Text = "Loop invites every other player once", TextColor3 = GREY, TextSize = 10,
	TextTruncate = Enum.TextTruncate.AtEnd,
}, bottom)

text({
	Size = UDim2.fromOffset(70, 28), Position = UDim2.fromOffset(318, 22),
	Text = "Delay (s)", TextColor3 = GREY, TextSize = 11,
}, bottom)

local delayBox = make("TextBox", {
	Size = UDim2.fromOffset(50, 28), Position = UDim2.fromOffset(384, 22),
	BackgroundColor3 = BG3, Text = tostring(delaySec), TextColor3 = Color3.new(1, 1, 1),
	Font = Enum.Font.GothamBold, TextSize = 13, ClearTextOnFocus = false,
}, bottom)
corner(delayBox, 8)
stroke(delayBox, PINK, 1, 0.6)

delayBox.FocusLost:Connect(function()
	local n = tonumber((delayBox.Text:gsub(",", ".")))
	if n then delaySec = math.clamp(n, 0.3, 10) end
	delayBox.Text = tostring(delaySec)
	saveFilter()   -- saves delay together with filter rules & trash
end)

local startBtn = make("TextButton", {
	Size = UDim2.fromOffset(110, 34), Position = UDim2.fromOffset(446, 19),
	BackgroundColor3 = Color3.fromRGB(88, 150, 40), Text = "START LOOP",
	TextColor3 = Color3.new(1, 1, 1), Font = Enum.Font.GothamBlack, TextSize = 12,
	AutoButtonColor = false,
}, bottom)
corner(startBtn, 10)

local stopBtn = make("TextButton", {
	Size = UDim2.fromOffset(50, 34), Position = UDim2.fromOffset(562, 19),
	BackgroundColor3 = Color3.fromRGB(44, 14, 22), Text = "STOP",
	TextColor3 = RED, Font = Enum.Font.GothamBlack, TextSize = 12,
	AutoButtonColor = false, Visible = false,
}, bottom)
corner(stopBtn, 10)

-- ============================================================
-- Player list + base viewer
-- ============================================================
local entries = {}
local cards = {}            -- userId -> card frame
local selectedId = nil
local loopingId = nil
local scanning, lastSig, scanInfo = false, nil, ""

local function cardColor(uid)
	if uid == loopingId then return Color3.fromRGB(46, 18, 34) end
	if uid == selectedId then return BG4 end
	return BG2
end

local function recolorCards()
	for uid, c in pairs(cards) do
		if c.Parent then c.BackgroundColor3 = cardColor(uid) end
	end
end

local function buildAnimalCard(a, withModel, order)
	local c = make("Frame", { BackgroundColor3 = BG2, BorderSizePixel = 0, LayoutOrder = order }, invScroll)
	corner(c, 10)
	stroke(c, a.mutation and PINKD or BDR, 1, 0.5)

	local holder = make("Frame", {
		Size = UDim2.new(1, -8, 0, 68), Position = UDim2.fromOffset(4, 4),
		BackgroundColor3 = BG3, BorderSizePixel = 0,
	}, c)
	corner(holder, 8)

	task.spawn(function()
		local built = false
		if withModel then
			task.wait(math.floor((order - 1) / 3) * 0.06)
			if not holder.Parent then return end
			pcall(function() built = buildViewport(holder, a.name) end)
		end
		if not built and holder.Parent then
			text({
				Size = UDim2.fromScale(1, 1), Text = a.name:sub(1, 1):upper(),
				TextColor3 = PINKL, Font = Enum.Font.GothamBlack, TextSize = 28,
				TextXAlignment = Enum.TextXAlignment.Center,
			}, holder)
		end
	end)

	text({
		Size = UDim2.new(1, -8, 0, 16), Position = UDim2.fromOffset(4, 76),
		Text = a.name, TextColor3 = TEXT, Font = Enum.Font.GothamBold, TextSize = 11,
		TextXAlignment = Enum.TextXAlignment.Center, TextTruncate = Enum.TextTruncate.AtEnd,
	}, c)

	text({
		Size = UDim2.new(1, -8, 0, 14), Position = UDim2.fromOffset(4, 94),
		Text = (a.gen and a.gen > 0) and ("$" .. fmt(a.gen) .. "/s") or "",
		TextColor3 = GREEN, Font = Enum.Font.GothamBold, TextSize = 11,
		TextXAlignment = Enum.TextXAlignment.Center,
	}, c)

	if a.mutation then
		local dot = make("Frame", {
			Size = UDim2.fromOffset(12, 12), Position = UDim2.fromOffset(7, 7),
			BackgroundColor3 = MUT_COLORS[a.mutation] or PINK, BorderSizePixel = 0, ZIndex = 5,
		}, c)
		corner(dot, 6)
		stroke(dot, BG, 1, 0.3)
	end

	local tr = sortTraits(a.traits)
	if #tr > 0 then
		local chip = make("Frame", {
			Size = UDim2.fromOffset(28, 14), Position = UDim2.new(1, -34, 0, 7),
			BackgroundColor3 = BG4, BorderSizePixel = 0, ZIndex = 5,
		}, c)
		corner(chip, 7)
		text({
			Size = UDim2.fromScale(1, 1), Text = "x" .. #tr, TextColor3 = GOLD,
			Font = Enum.Font.GothamBlack, TextSize = 9,
			TextXAlignment = Enum.TextXAlignment.Center, ZIndex = 6,
		}, chip)
	end
	return c
end

local function refillInventory(entry)
	clearChildren(invScroll)
	if not entry then
		invStatus.Text = "select a player on the left"
		return
	end
	local inv = entry.inventory
	if not inv then
		invStatus.Text = entry.name .. "  •  no base data"
		text({
			Size = UDim2.new(1, -12, 0, 60), Position = UDim2.fromOffset(6, 20),
			Text = "No base data for this player.\n" .. (scanInfo ~= "" and scanInfo or ""),
			TextColor3 = GREY, TextSize = 12, TextWrapped = true,
			TextXAlignment = Enum.TextXAlignment.Center,
		}, invScroll)
		return
	end
	invStatus.Text = ("%s  •  %d animals  •  %s"):format(entry.name, #inv, scanInfo)
	if #inv == 0 then
		text({
			Size = UDim2.new(1, -12, 0, 40), Position = UDim2.fromOffset(6, 20),
			Text = "base is empty", TextColor3 = GREY, TextSize = 12,
			TextXAlignment = Enum.TextXAlignment.Center,
		}, invScroll)
		return
	end
	for i, a in ipairs(inv) do
		buildAnimalCard(a, i <= MAX_VIEWPORTS, i)
	end
end

local function selectEntry(entry)
	selectedId = entry and entry.userId or nil
	recolorCards()
	refillInventory(entry)
end

local function buildPlayerCard(entry, order)
	local card = make("Frame", {
		Size = UDim2.new(1, -6, 0, 62), BackgroundColor3 = cardColor(entry.userId),
		BorderSizePixel = 0, LayoutOrder = order,
	}, playerScroll)
	corner(card, 10)
	stroke(card, BDR, 1, 0.5)
	cards[entry.userId] = card

	local avatar = make("ImageLabel", {
		Size = UDim2.fromOffset(44, 44), Position = UDim2.fromOffset(8, 9),
		BackgroundColor3 = BG3, BorderSizePixel = 0,
		Image = ("rbxthumb://type=AvatarHeadShot&id=%d&w=100&h=100"):format(entry.userId),
	}, card)
	corner(avatar, 22)
	stroke(avatar, PINK, 1, 0.4)

	text({
		Size = UDim2.new(1, -140, 0, 16), Position = UDim2.fromOffset(60, 8),
		Text = entry.name, TextColor3 = TEXT, Font = Enum.Font.GothamBold, TextSize = 12,
		TextTruncate = Enum.TextTruncate.AtEnd,
	}, card)

	text({
		Size = UDim2.new(1, -140, 0, 12), Position = UDim2.fromOffset(60, 24),
		Text = "@" .. entry.userName, TextColor3 = GREY, TextSize = 9,
		TextTruncate = Enum.TextTruncate.AtEnd,
	}, card)

	local best = entry.best
	local m = entry.match
	local line, lineColor
	if m then
		line = "✓ " .. m.name .. (m.mutation and (" (" .. m.mutation .. ")") or "")
		lineColor = GREEN
	elseif best then
		line = best.name .. "  $" .. fmt(best.gen) .. "/s"
		lineColor = PINKL
	else
		line = "no base data"
		lineColor = GREY
	end
	text({
		Size = UDim2.new(1, -140, 0, 14), Position = UDim2.fromOffset(60, 38),
		Text = line, TextColor3 = lineColor, Font = Enum.Font.GothamBold, TextSize = 10,
		TextTruncate = Enum.TextTruncate.AtEnd,
	}, card)

	local duelBtn = make("TextButton", {
		Size = UDim2.fromOffset(64, 26), Position = UDim2.new(1, -72, 0.5, -13),
		BackgroundColor3 = DUELBG, Text = "DUEL", TextColor3 = DUELTX,
		Font = Enum.Font.GothamBold, TextSize = 10, AutoButtonColor = false,
	}, card)
	corner(duelBtn, 13)
	stroke(duelBtn, BDR, 1, 0.4)

	duelBtn.MouseButton1Click:Connect(function()
		duelBtn.Text = "..."
		task.spawn(function()
			local ok, reason = sendDuel(entry.userId)
			if not duelBtn.Parent then return end
			duelBtn.Text = ok and "SENT" or (reason or "FAIL")
			duelBtn.TextColor3 = ok and GREEN or RED
			task.delay(1.8, function()
				if duelBtn.Parent then
					duelBtn.Text = "DUEL"
					duelBtn.TextColor3 = DUELTX
				end
			end)
		end)
	end)

	card.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1
			or input.UserInputType == Enum.UserInputType.Touch then
			selectEntry(entry)
		end
	end)
end

local function rebuildPlayers()
	clearChildren(playerScroll)
	cards = {}
	if #entries == 0 then
		text({
			Size = UDim2.new(1, -12, 0, 50), Position = UDim2.fromOffset(6, 20),
			Text = "no other players in this server", TextColor3 = GREY, TextSize = 12,
			TextXAlignment = Enum.TextXAlignment.Center,
		}, playerScroll)
		selectEntry(nil)
		return
	end
	local selectedEntry = nil
	for i, e in ipairs(entries) do
		buildPlayerCard(e, i)
		if e.userId == selectedId then selectedEntry = e end
	end
	selectEntry(selectedEntry or entries[1])
end

local function sortEntries(list)
	table.sort(list, function(a, b)
		local am, bm = a.match ~= nil, b.match ~= nil
		if am ~= bm then return am end
		if (a.gen or 0) ~= (b.gen or 0) then return (a.gen or 0) > (b.gen or 0) end
		return a.name:lower() < b.name:lower()
	end)
end

local function applyMatches()
	for _, e in ipairs(entries) do
		e.match = filterOn and findMatch(e.inventory) or nil
	end
	sortEntries(entries)
end

local function buildEntries(byUser)
	local list = {}
	for _, p in ipairs(Players:GetPlayers()) do
		if p ~= lp then
			local d = byUser[p.UserId]
			local inv = d and d.inventory or nil
			list[#list + 1] = {
				userId = p.UserId, name = p.DisplayName, userName = p.Name,
				inventory = inv,
				best = d and d.best or nil,
				gen = d and d.best and d.best.gen or 0,
				match = filterOn and findMatch(inv) or nil,
			}
		end
	end
	sortEntries(list)
	return list
end

local function scan(force)
	if scanning then return end
	scanning = true
	task.spawn(function()
		local ok, byUser, info = pcall(scanPlots)
		if not ok then byUser, info = {}, "scan error" end
		scanInfo = info or ""
		entries = buildEntries(byUser)
		local sig = {}
		for _, e in ipairs(entries) do
			sig[#sig + 1] = ("%d:%s:%d:%d"):format(
				e.userId, e.best and e.best.name or "-",
				e.inventory and #e.inventory or -1, math.floor(e.gen or 0))
		end
		local newSig = table.concat(sig, "|")
		if force or newSig ~= lastSig then
			lastSig = newSig
			if gui.Parent then rebuildPlayers() end
		end
		scanning = false
	end)
end

btnRefresh.MouseButton1Click:Connect(function() scan(true) end)

local function loopNote()
	if filterOn and #rules > 0 then
		return "Filter ON: only players with your brainrots"
	end
	return "Loop invites every other player once"
end

onRulesChanged = function()
	applyMatches()
	local t = noteLbl.Text
	if t == "Loop invites every other player once" or t:find("^Filter ON") then
		noteLbl.Text = loopNote()
	end
	if gui.Parent then rebuildPlayers() end
end

-- ============================================================
-- Loop
-- ============================================================
local state = { running = false, paused = false, cancel = false }
local sent, skipped, total = 0, 0, 0

local function updateStats()
	statsLbl.Text = ("Sent %d   Skipped %d   Total %d"):format(sent, skipped, total)
end

local function refreshButtons()
	if state.running then
		startBtn.Text = state.paused and "RESUME" or "PAUSE"
		startBtn.BackgroundColor3 = state.paused and Color3.fromRGB(150, 85, 18) or Color3.fromRGB(120, 40, 140)
		stopBtn.Visible = true
	else
		startBtn.Text = "START LOOP"
		startBtn.BackgroundColor3 = Color3.fromRGB(88, 150, 40)
		stopBtn.Visible = false
	end
end

local function waitWhilePaused()
	while state.paused and not state.cancel do task.wait(0.15) end
end

local function setLooping(uid)
	loopingId = uid
	recolorCards()
end

local function runLoop()
	state.running, state.paused, state.cancel = true, false, false
	sent, skipped = 0, 0
	refreshButtons()

	task.spawn(function()
		local targets = {}
		for _, p in ipairs(Players:GetPlayers()) do
			if p ~= lp then targets[#targets + 1] = p end
		end
		total = #targets
		updateStats()
		if total == 0 then currentLbl.Text = "No other players here" end

		local filtering = filterOn and #rules > 0
		local byUser = {}
		if filtering and total > 0 then
			currentLbl.Text = "Checking bases..."
			local okScan, res, info = pcall(scanPlots)
			if okScan and type(res) == "table" then byUser = res end
			if not okScan or (type(info) == "string" and info:find("^no base data")) then
				currentLbl.Text = "Filter can't read bases"
				noteLbl.Text = "Turn the filter OFF in the FILTER tab to invite everyone"
				state.cancel = true
			end
		end

		for _, p in ipairs(targets) do
			if state.cancel then break end
			local hit = nil
			local allowed = true
			if filtering then
				local d = byUser[p.UserId]
				hit = d and findMatch(d.inventory) or nil
				allowed = hit ~= nil
			end

			if not allowed then
				skipped += 1
			elseif p.Parent == Players then
				currentLbl.Text = p.DisplayName
				if hit then
					noteLbl.Text = "Has: " .. hit.name .. (hit.mutation and (" (" .. hit.mutation .. ")") or "")
				end
				setLooping(p.UserId)
				local landed = false
				for _ = 1, MAX_TRIES do
					waitWhilePaused()
					if state.cancel then break end
					local ok, reason = sendDuel(p.UserId)
					if ok then
						landed = true
						break
					end
					if reason == "NO REMOTE" then
						currentLbl.Text = "Duel remote not found"
						noteLbl.Text = "Wrong game or executor has no debug.getupvalue"
						state.cancel = true
						break
					end
					noteLbl.Text = "Refused: " .. tostring(reason)
					task.wait(RETRY_WAIT)
				end
				if landed then sent += 1 else skipped += 1 end
			else
				skipped += 1
			end
			updateStats()

			if allowed and not state.cancel then
				local t0 = os.clock()
				while os.clock() - t0 < delaySec and not state.cancel do
					waitWhilePaused()
					task.wait(0.05)
				end
			end
		end

		setLooping(nil)
		if not state.cancel and total > 0 then
			currentLbl.Text = "Done"
			if filtering and sent == 0 then
				noteLbl.Text = "Nobody here has the wanted brainrots"
			else
				noteLbl.Text = loopNote()
			end
		elseif state.cancel and currentLbl.Text ~= "Duel remote not found"
			and currentLbl.Text ~= "Filter can't read bases" then
			currentLbl.Text = "Stopped"
		end
		state.running, state.paused = false, false
		refreshButtons()
	end)
end

startBtn.MouseButton1Click:Connect(function()
	if not state.running then
		runLoop()
	else
		state.paused = not state.paused
		refreshButtons()
	end
end)

stopBtn.MouseButton1Click:Connect(function()
	state.cancel = true
	state.paused = false
end)

-- ============================================================
-- Window: collapse, close, drag
-- ============================================================
local conns = {}
local alive = true
local popupGui = nil

local collapsed = false
btnMin.MouseButton1Click:Connect(function()
	collapsed = not collapsed
	body.Visible = not collapsed
	frame.Size = UDim2.fromOffset(W, collapsed and 56 or H)
	btnMin.Text = collapsed and "+" or "-"
end)

local function stopAll()
	alive = false
	state.cancel = true
	state.paused = false
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	pcall(function() if popupGui then popupGui:Destroy() end end)
	pcall(function() gui:Destroy() end)
end
genv.__plazaHelperStop = stopAll
btnClose.MouseButton1Click:Connect(stopAll)

local dragging, dragStart, startPos
header.InputBegan:Connect(function(i)
	if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then
		dragging, dragStart, startPos = true, i.Position, frame.Position
	end
end)
conns[#conns + 1] = UIS.InputChanged:Connect(function(i)
	if dragging and (i.UserInputType == Enum.UserInputType.MouseMovement or i.UserInputType == Enum.UserInputType.Touch) then
		local d = i.Position - dragStart
		frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
	end
end)
conns[#conns + 1] = UIS.InputEnded:Connect(function(i)
	if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then
		dragging = false
	end
end)

-- ============================================================
-- "Accepted" popup (slides in at the top of the screen)
-- ============================================================
local ACCEPT_WINDOW = 180

popupGui = make("ScreenGui", {
	Name = "PlazaHelperPopup", ResetOnSpawn = false, IgnoreGuiInset = true, DisplayOrder = 300,
}, parent)

local popupQueue, popupBusy = {}, false

local function popupNext()
	if popupBusy then return end
	local item = table.remove(popupQueue, 1)
	if not item then return end
	popupBusy = true
	task.spawn(function()
		if not alive or not popupGui or not popupGui.Parent then
			popupBusy = false
			return
		end
		local card = make("Frame", {
			Size = UDim2.fromOffset(380, 82), AnchorPoint = Vector2.new(0.5, 0),
			Position = UDim2.new(0.5, 0, 0, -110),
			BackgroundColor3 = BG1, BorderSizePixel = 0,
		}, popupGui)
		corner(card, 14)
		stroke(card, GREEN, 1.8, 0.1)
		make("UIScale", { Scale = math.clamp(fit * 1.15, 0.65, 1) }, card)

		local av = make("ImageLabel", {
			Size = UDim2.fromOffset(54, 54), Position = UDim2.fromOffset(14, 14),
			BackgroundColor3 = BG3, BorderSizePixel = 0,
			Image = ("rbxthumb://type=AvatarHeadShot&id=%d&w=100&h=100"):format(item.userId or 1),
		}, card)
		corner(av, 27)
		stroke(av, GREEN, 1.5, 0.2)

		text({
			Size = UDim2.new(1, -88, 0, 20), Position = UDim2.fromOffset(78, 10),
			Text = item.title, TextColor3 = Color3.new(1, 1, 1),
			Font = Enum.Font.GothamBlack, TextSize = 14, TextTruncate = Enum.TextTruncate.AtEnd,
		}, card)

		text({
			Size = UDim2.new(1, -88, 0, 44), Position = UDim2.fromOffset(78, 31),
			Text = item.detail, TextColor3 = item.good and GREEN or TEXT2,
			Font = Enum.Font.GothamBold, TextSize = 11, TextWrapped = true,
			TextYAlignment = Enum.TextYAlignment.Top,
		}, card)

		TweenService:Create(card, TweenInfo.new(0.4, Enum.EasingStyle.Back, Enum.EasingDirection.Out),
			{ Position = UDim2.new(0.5, 0, 0, 14) }):Play()
		task.wait(item.duration or 6)
		local out = TweenService:Create(card, TweenInfo.new(0.3, Enum.EasingStyle.Quad, Enum.EasingDirection.In),
			{ Position = UDim2.new(0.5, 0, 0, -110) })
		out:Play()
		out.Completed:Wait()
		card:Destroy()
		popupBusy = false
		popupNext()
	end)
end

local function enqueuePopup(item)
	popupQueue[#popupQueue + 1] = item
	popupNext()
end

local function wantedIn(inv)
	local order, counts = {}, {}
	if type(inv) ~= "table" then return order, counts end
	for _, a in ipairs(inv) do
		for _, r in ipairs(rules) do
			if animalMatchesRule(a, r) then
				local label = a.name .. (a.mutation and (" (" .. a.mutation .. ")") or "")
				if not counts[label] then
					order[#order + 1] = label
					counts[label] = 0
				end
				counts[label] = counts[label] + 1
				break
			end
		end
	end
	return order, counts
end

local function onAccepted(userId)
	local last = notified[userId]
	if last and os.clock() - last < 20 then return end
	notified[userId] = os.clock()

	task.spawn(function()
		local p = Players:GetPlayerByUserId(userId)
		local nm = p and p.DisplayName or ("user " .. tostring(userId))

		local d
		local okS, byUser = pcall(scanPlots)
		if okS and type(byUser) == "table" then d = byUser[userId] end
		if not d then
			for _, e in ipairs(entries) do
				if e.userId == userId then
					d = { inventory = e.inventory, best = e.best }
					break
				end
			end
		end

		local detail, good
		if not d or not d.inventory then
			detail = "No base data for this player"
		else
			local order, counts = wantedIn(d.inventory)
			if #order > 0 then
				local parts = {}
				for i = 1, math.min(#order, 4) do
					local label = order[i]
					parts[#parts + 1] = counts[label] > 1 and (label .. " x" .. counts[label]) or label
				end
				detail = "Has: " .. table.concat(parts, ", ")
				if #order > 4 then detail = detail .. (" +%d more"):format(#order - 4) end
				good = true
			else
				detail = "Nothing from your filter"
				if d.best then
					detail = detail .. ("  •  best: %s $%s/s"):format(d.best.name, fmt(d.best.gen))
				end
			end
		end

		enqueuePopup({ userId = userId, title = nm .. " accepted your duel", detail = detail, good = good })
	end)
end

local function checkAcceptText(s)
	if type(s) ~= "string" or #s < 6 or #s > 200 then return end
	local l = s:lower()
	if not l:find("accept", 1, true) then return end
	local now = os.clock()
	for uid, info in pairs(pending) do
		if now - info.t > ACCEPT_WINDOW then
			pending[uid] = nil
		elseif l:find(info.nameL, 1, true) or (#info.dispL >= 3 and l:find(info.dispL, 1, true)) then
			pending[uid] = nil
			onAccepted(uid)
		end
	end
end

local watchedLabels = setmetatable({}, { __mode = "k" })

local function isOurs(o)
	return (gui and o:IsDescendantOf(gui)) or (popupGui and o:IsDescendantOf(popupGui))
end

local function watchLabel(o)
	if watchedLabels[o] then return end
	if not (o:IsA("TextLabel") or o:IsA("TextButton")) then return end
	watchedLabels[o] = true
	local function check()
		if not alive or next(pending) == nil or isOurs(o) then return end
		checkAcceptText(o.Text)
	end
	o:GetPropertyChangedSignal("Text"):Connect(check)
	task.defer(check)
end

local function scanArg(v, depth)
	local tv = type(v)
	if tv == "string" then
		checkAcceptText(v)
	elseif tv == "table" and depth < 3 then
		local n = 0
		for _, x in pairs(v) do
			n += 1
			if n > 40 then break end
			scanArg(x, depth + 1)
		end
	end
end

local watchedRemotes = setmetatable({}, { __mode = "k" })
local function watchRemote(r)
	if watchedRemotes[r] or not r:IsA("RemoteEvent") then return end
	watchedRemotes[r] = true
	pcall(function()
		r.OnClientEvent:Connect(function(...)
			if not alive or next(pending) == nil then return end
			for i = 1, math.min(select("#", ...), 6) do
				scanArg((select(i, ...)), 1)
			end
		end)
	end)
end

local watchersOn = false
ensureWatchers = function()
	if watchersOn or not alive then return end
	watchersOn = true
	task.spawn(function()
		local pgui = lp:FindFirstChildOfClass("PlayerGui") or lp:WaitForChild("PlayerGui", 5)
		if pgui then
			conns[#conns + 1] = pgui.DescendantAdded:Connect(watchLabel)
			for i, d in ipairs(pgui:GetDescendants()) do
				watchLabel(d)
				if i % 300 == 0 then task.wait() end
			end
		end
		conns[#conns + 1] = ReplicatedStorage.DescendantAdded:Connect(watchRemote)
		for i, d in ipairs(ReplicatedStorage:GetDescendants()) do
			watchRemote(d)
			if i % 300 == 0 then task.wait() end
		end
	end)
end

btnTest.MouseButton1Click:Connect(function()
	enqueuePopup({
		userId = lp.UserId,
		title = "Test accepted your duel",
		detail = "Has: Garama and Madundung (Bloodrot), Dragon Cannelloni",
		good = true,
	})
end)

-- ============================================================
-- One-time Full-Screen Changelog (shows once per SCRIPT_VERSION)
-- ============================================================
local function hasSeenChangelog()
	if typeof(isfile) ~= "function" or typeof(readfile) ~= "function" then
		return false
	end
	local ok, data = pcall(function()
		if isfile(CHANGELOG_FILE) then
			return HttpService:JSONDecode(readfile(CHANGELOG_FILE))
		end
	end)
	return ok and type(data) == "table" and data.lastVersion == SCRIPT_VERSION
end

local function markChangelogSeen()
	if typeof(writefile) ~= "function" then return end
	pcall(function()
		writefile(CHANGELOG_FILE, HttpService:JSONEncode({ lastVersion = SCRIPT_VERSION }))
	end)
end

local function showChangelogOnce()
	if hasSeenChangelog() then return end

	local clGui = make("ScreenGui", {
		Name = "PlazaHelperChangelog",
		ResetOnSpawn = false,
		IgnoreGuiInset = true,
		DisplayOrder = 500,
	}, parent)

	local backdrop = make("Frame", {
		Size = UDim2.fromScale(1, 1),
		BackgroundColor3 = Color3.fromRGB(6, 6, 10),
		BackgroundTransparency = 0.08,
		BorderSizePixel = 0,
	}, clGui)

	local card = make("Frame", {
		Size = UDim2.fromOffset(480, 340),
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		BackgroundColor3 = BG1,
		BorderSizePixel = 0,
	}, backdrop)
	corner(card, 16)
	stroke(card, PINK, 2, 0.1)
	make("UIScale", { Scale = math.clamp(fit * 1.05, 0.65, 1) }, card)

	text({
		Size = UDim2.new(1, -40, 0, 28),
		Position = UDim2.fromOffset(20, 18),
		Text = "PLAZAHELPER  •  CHANGELOG",
		TextColor3 = PINKL,
		Font = Enum.Font.GothamBlack,
		TextSize = 18,
		TextXAlignment = Enum.TextXAlignment.Center,
	}, card)

	text({
		Size = UDim2.new(1, -40, 0, 18),
		Position = UDim2.fromOffset(20, 46),
		Text = "Version " .. SCRIPT_VERSION .. " — What's new",
		TextColor3 = GREY,
		Font = Enum.Font.GothamBold,
		TextSize = 12,
		TextXAlignment = Enum.TextXAlignment.Center,
	}, card)

	local listFrame = make("ScrollingFrame", {
		Size = UDim2.new(1, -40, 0, 190),
		Position = UDim2.fromOffset(20, 78),
		BackgroundColor3 = BG2,
		BorderSizePixel = 0,
		CanvasSize = UDim2.new(),
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
		ScrollingDirection = Enum.ScrollingDirection.Y,
		ScrollBarThickness = 4,
		ScrollBarImageColor3 = PINKD,
	}, card)
	corner(listFrame, 10)
	stroke(listFrame, BDR, 1, 0.4)
	make("UIPadding", {
		PaddingTop = UDim.new(0, 10),
		PaddingBottom = UDim.new(0, 10),
		PaddingLeft = UDim.new(0, 12),
		PaddingRight = UDim.new(0, 12),
	}, listFrame)
	make("UIListLayout", {
		SortOrder = Enum.SortOrder.LayoutOrder,
		Padding = UDim.new(0, 8),
	}, listFrame)

	for i, item in ipairs(CHANGELOG_ITEMS) do
		local row = make("Frame", {
			Size = UDim2.new(1, 0, 0, 34),
			BackgroundColor3 = BG3,
			BorderSizePixel = 0,
			LayoutOrder = i,
		}, listFrame)
		corner(row, 8)

		local isRemoved = item.kind == "REMOVED"
		local badge = make("Frame", {
			Size = UDim2.fromOffset(74, 22),
			Position = UDim2.new(0, 8, 0.5, -11),
			BackgroundColor3 = isRemoved and Color3.fromRGB(58, 18, 28) or Color3.fromRGB(18, 52, 34),
			BorderSizePixel = 0,
		}, row)
		corner(badge, 6)

		text({
			Size = UDim2.fromScale(1, 1),
			Text = item.kind,
			TextColor3 = isRemoved and RED or GREEN,
			Font = Enum.Font.GothamBlack,
			TextSize = 10,
			TextXAlignment = Enum.TextXAlignment.Center,
		}, badge)

		text({
			Size = UDim2.new(1, -96, 1, 0),
			Position = UDim2.fromOffset(90, 0),
			Text = item.text,
			TextColor3 = TEXT,
			Font = Enum.Font.GothamBold,
			TextSize = 12,
			TextTruncate = Enum.TextTruncate.AtEnd,
		}, row)
	end

	local skipBtn = make("TextButton", {
		Size = UDim2.fromOffset(180, 38),
		AnchorPoint = Vector2.new(0.5, 1),
		Position = UDim2.new(0.5, 0, 1, -18),
		BackgroundColor3 = PINKD,
		Text = "SKIP",
		TextColor3 = Color3.new(1, 1, 1),
		Font = Enum.Font.GothamBlack,
		TextSize = 14,
		AutoButtonColor = false,
	}, card)
	corner(skipBtn, 10)
	stroke(skipBtn, PINK, 1.5, 0.2)

	skipBtn.MouseButton1Click:Connect(function()
		markChangelogSeen()
		pcall(function() clGui:Destroy() end)
	end)
end

showChangelogOnce()

-- ============================================================
-- Boot
-- ============================================================
refreshButtons()
noteLbl.Text = loopNote()
scan(true)

local scanToken = 0
local function scanSoon(delay)
	scanToken += 1
	local my = scanToken
	task.delay(delay, function()
		if alive and my == scanToken then scan(true) end
	end)
end

conns[#conns + 1] = Players.PlayerAdded:Connect(function() scanSoon(4) end)
conns[#conns + 1] = Players.PlayerRemoving:Connect(function() scanSoon(1) end)

task.spawn(function()
	while alive and gui.Parent do
		task.wait(AUTO_REFRESH)
		if alive and body.Visible and not state.running then scan(false) end
	end
end)
