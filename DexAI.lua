--[[
	DexAI v1.4 — автономный ИИ-агент с чат-интерфейсом и памятью диалога (Dex REContinued скрыт)

	Что делает:
	  1. Загружает Dex (out.lua) в фоне и захватывает его объект Main (getgenv().Dex).
	     Родной интерфейс Dex отключается (интро, кнопка DexRE, окна), но API и инструменты работают.
	  2. Даёт ИИ (OpenAI-совместимый API: AIML / DeepSeek / OpenRouter / OpenAI и т.п.) инструменты
	     для исследования игры через Dex: дерево объектов, свойства, скрипты, декомпиляция,
	     поиск ремоутов, выполнение кода.
	  3. Ты пишешь задачу в чат ("автофарм монет" и т.п.) -> агент сам исследует игру,
	     пишет готовый Luau-скрипт, сохраняет его в DexAI/scripts/<name>.lua и (опционально) запускает.

	Использование:
	  Вставь этот файл в исполнитель (Delta, Arceus X, Hydrogen, Codex и т.д.) или:
	    loadstring(game:HttpGet("<ссылка на DexAI.lua>"))()
	  В открывшемся чате нажми ⚙, вставь API-ключ, сохрани и напиши задачу в поле ввода.
	  ИИ помнит контекст диалога: после завершения задачи можно задавать уточняющие вопросы.
	  Кнопка ＋ в шапке начинает новый чат (сбрасывает контекст).
	  Настройки сохраняются в DexAI/config.json. Скрипты сохраняются в DexAI/scripts/.
	  Программный вызов: getgenv().DexAI.ask("автофарм монет")
--]]

local DEX_URL = "https://github.com/Tesker-103/DexRecontinued/releases/latest/download/out.lua"

local CONFIG_DEFAULTS = {
	api_key = "",
	base_url = "https://api.aimlapi.com/v1",
	model = "aimlapi/deepseek-v4.1-flash-1214-uncensored",
	auto_run = false,
	out_dir = "DexAI/scripts",
	max_steps = 0, -- 0 = без лимита шагов
}

local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local CollectionService = game:GetService("CollectionService")

--===========================================================================
-- Состояние
--===========================================================================
local Dex = nil
local dexLoaded = false
local running = false
local stopRequested = false
local statusLabel = nil
local statusDot = nil
local pendingLogs = {}
local currentCfg = nil
local conversation = nil
local ui = {
	addUser = nil,
	addAssistant = nil,
	addTool = nil,
	addSystem = nil,
	addError = nil,
	resetChat = nil,
	setRunning = nil,
	updateModel = nil,
}
local savedScripts = (getgenv and getgenv().DexAI_SavedScripts) or {}
if getgenv then getgenv().DexAI_SavedScripts = savedScripts end

local function consoleOut(line)
	if rconsoleprint then pcall(rconsoleprint, tostring(line) .. "\n") end
end

local function log(msg)
	local text = tostring(msg)
	consoleOut("[DexAI] " .. text)
	if ui.addSystem then
		pcall(ui.addSystem, text)
	else
		pendingLogs[#pendingLogs + 1] = text
		if #pendingLogs > 200 then table.remove(pendingLogs, 1) end
	end
end

local function uiError(text)
	consoleOut("[DexAI] ERROR: " .. tostring(text))
	if ui.addError then
		pcall(ui.addError, tostring(text))
	else
		pendingLogs[#pendingLogs + 1] = tostring(text)
		if #pendingLogs > 200 then table.remove(pendingLogs, 1) end
	end
end

local function uiAddTool(fname, args)
	if ui.addTool then
		local ok, card = pcall(ui.addTool, fname, args)
		if ok then return card end
		consoleOut("[DexAI] UI addTool error: " .. tostring(card))
	end
	return nil
end

local STATUS_COLORS = {
	busy = Color3.fromRGB(245, 196, 81),
	ready = Color3.fromRGB(61, 220, 151),
	error = Color3.fromRGB(255, 107, 107),
	idle = Color3.fromRGB(124, 140, 255),
}

local function setStatus(text, state)
	if statusLabel then statusLabel.Text = tostring(text) end
	if statusDot then
		statusDot.BackgroundColor3 = STATUS_COLORS[state or "ready"] or STATUS_COLORS.ready
	end
end

--===========================================================================
-- Файлы / конфиг
--===========================================================================
local function hasFS()
	return type(writefile) == "function" and type(isfile) == "function" and type(isfolder) == "function" and type(makefolder) == "function"
end

local function ensureFolder(dir)
	if not hasFS() then return end
	local acc = ""
	for part in string.gmatch(dir, "[^/\\]+") do
		acc = (acc == "" and part) or (acc .. "/" .. part)
		if not isfolder(acc) then pcall(makefolder, acc) end
	end
end

local function loadConfig()
	local cfg = {}
	for k, v in pairs(CONFIG_DEFAULTS) do cfg[k] = v end

	if getgenv and type(getgenv().DexAI_CONFIG) == "table" then
		for k, v in pairs(getgenv().DexAI_CONFIG) do
			if cfg[k] ~= nil then cfg[k] = v end
		end
	end

	if type(isfile) == "function" and type(readfile) == "function" and type(isfolder) == "function" then
		local okf = pcall(isfile, "DexAI/config.json")
		if okf and isfile("DexAI/config.json") then
			local ok, data = pcall(function()
				return HttpService:JSONDecode(readfile("DexAI/config.json"))
			end)
			if ok and type(data) == "table" then
				for k, v in pairs(data) do
					if cfg[k] ~= nil then cfg[k] = v end
				end
				-- миграция со старого дефолта 30 шагов на безлимит
				if tonumber(cfg.max_steps) == 30 then cfg.max_steps = 0 end
			end
		end
	end
	return cfg
end

local function saveConfig(cfg)
	if not hasFS() then return end
	ensureFolder("DexAI")
	local data = {
		api_key = cfg.api_key,
		base_url = cfg.base_url,
		model = cfg.model,
		auto_run = cfg.auto_run,
		out_dir = cfg.out_dir,
		max_steps = cfg.max_steps,
	}
	pcall(function()
		writefile("DexAI/config.json", HttpService:JSONEncode(data))
	end)
end

--===========================================================================
-- Загрузка Dex
--===========================================================================
local function loadDex()
	if Dex then return Dex end
	local ok, res = pcall(function()
		local src = game:HttpGet(DEX_URL)
		if type(src) ~= "string" or #src < 1000 then
			error("не удалось скачать исходник Dex")
		end

		-- DexAI: полностью скрываем родной интерфейс Dex, оставляя его API и модули работать.
		-- 1) После загрузки модуля Lib отключаем Lib.ShowGui — ни одно окно Dex не попадёт на экран.
		local libMarker = 'Lib = Main.LoadModule("Lib")'
		local li = src:find(libMarker, 1, true)
		if li then
			local inject = 'Lib = Main.LoadModule("Lib"); if Lib then Lib.ShowGui = function() end end'
			src = src:sub(1, li - 1) .. inject .. src:sub(li + #libMarker)
		end
		-- 2) Перед запуском Main.Init() подменяем Intro и Main.ShowGui на заглушки.
		local initCall = "Main.Init()"
		local ii = nil
		local from = 1
		while true do
			local a, b = src:find(initCall, from, true)
			if not a then break end
			ii = a
			from = b + 1
		end
		if ii then
			local prelude = [[
-- DexAI: родной интерфейс Dex отключён (работают только API и инструменты)
do
	local _dexaiNoop = function() end
	local _dexaiDummyIntro = {}
	function _dexaiDummyIntro:SetProgress() end
	function _dexaiDummyIntro:Close() end
	Main.CreateIntro = function() return _dexaiDummyIntro end
	Main.ShowGui = _dexaiNoop
end
]]
			src = src:sub(1, ii - 1) .. prelude .. src:sub(ii)
		end

		-- ВАЖНО: out.lua заканчивается на Main.Init() и НЕ возвращает Main.
		-- Добавляем return Main, чтобы получить объект Dex наружу.
		local fn, cerr = loadstring(src .. "\nreturn Main\n")
		if not fn then error("loadstring Dex: " .. tostring(cerr)) end
		return fn()
	end)

	if ok and type(res) == "table" then
		Dex = res
		-- Страховка: если Dex успел создать GUI — скрываем/убираем их
		pcall(function()
			if res.MainGui then
				pcall(function() res.MainGui.Enabled = false end)
				pcall(function() res.MainGui:Destroy() end)
			end
			if type(res.Apps) == "table" then
				for _, app in pairs(res.Apps) do
					if type(app) == "table" and type(app.Window) == "table" and app.Window.Gui then
						pcall(function() app.Window.Gui.Enabled = false end)
					end
				end
			end
		end)
		if getgenv then getgenv().Dex = res end
		pcall(function() _G.Dex = res end)
		if not running then
			setStatus("Готов · Dex скрыт", "ready")
		end
	else
		uiError("Ошибка загрузки Dex: " .. tostring(res) .. " (инструменты продолжат работать без API-дампов Dex)")
		if not running then
			setStatus("Готов · без Dex", "error")
		end
	end
	dexLoaded = true
	return Dex
end

--===========================================================================
-- Утилиты: сериализация значений, пути, разрешение путей
--===========================================================================
local function manualPath(obj)
	if obj == game then return "game" end
	local parts = {}
	local cur = obj
	local guard = 0
	while cur and cur ~= game and guard < 200 do
		guard += 1
		local ok, name = pcall(function() return cur.Name end)
		local okClass, cls = pcall(function() return cur.ClassName end)
		if not ok then break end
		local segment
		if type(name) == "string" and name:match("^[%a_][%w_]*$") then
			segment = "." .. name
		else
			local esc = tostring(name):gsub("\\", "\\\\"):gsub('"', '\\"')
			segment = '["' .. esc .. '"]'
		end
		if okClass and cls == "DataModel" then break end
		table.insert(parts, 1, segment)
		local okP, par = pcall(function() return cur.Parent end)
		if not okP then break end
		cur = par
	end
	if #parts == 0 then return "game" end
	return "game" .. table.concat(parts)
end

local function getPath(obj)
	if typeof(obj) ~= "Instance" then return tostring(obj) end
	if Dex then
		local ok, p = pcall(function()
			return Dex.Apps.Explorer.GetInstancePath(obj)
		end)
		if ok and type(p) == "string" and p ~= "" then return p end
	end
	return manualPath(obj)
end

local function resolvePath(path)
	if typeof(path) == "Instance" then return path end
	if type(path) ~= "string" or path == "" then
		return nil, "пустой путь"
	end
	path = path:gsub("^%s+", ""):gsub("%s+$", "")
	if path == "game" then return game end

	local src = path
	if src ~= "game" and not src:match("^game[%.%[:]") then
		src = "game." .. src
	end

	-- Пробуем как выражение (поддерживает game.Workspace["Имя"], GetChildren()[i] и т.п.)
	local fn = loadstring("return " .. src)
	if fn then
		local ok, res = pcall(fn)
		if ok and typeof(res) == "Instance" then return res end
	end

	-- Ручной обход по сегментам
	local rest = src:gsub("^game%.?", "")
	if rest == "" then return game end
	local cur = game
	for seg in string.gmatch(rest, "[^%.]+") do
		local name = seg
		local idx = nil
		local rawName, rawIdx = seg:match('^%["(.-)"%]%[(%d+)%]$')
		if rawName then
			name, idx = rawName, tonumber(rawIdx)
		else
			rawName = seg:match('^%["(.*)"%]$')
			if rawName then name = rawName end
		end
		if not cur then break end
		local ok, child = pcall(function()
			local c = cur:FindFirstChild(name)
			return c
		end)
		if not ok or not child then
			return nil, "не найден сегмент '" .. tostring(name) .. "' в пути " .. tostring(path)
		end
		cur = child
	end
	if cur then return cur end
	return nil, "не удалось разрешить путь " .. tostring(path)
end

local function fmtValue(v, depth, seen)
	depth = depth or 0
	if depth > 0 and seen == nil then seen = {} end
	local tv = typeof(v)
	if tv == "nil" then return "nil" end
	if tv == "string" then
		local s = v:gsub("\n", "\\n"):gsub("\r", "\\r")
		if #s > 400 then s = s:sub(1, 400) .. "..." end
		return '"' .. s:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
	end
	if tv == "boolean" or tv == "number" then
		if tv == "number" then
			if v ~= v then return "nan" end
			if v == math.huge then return "inf" end
			if v == -math.huge then return "-inf" end
			return tostring(v)
		end
		return tostring(v)
	end
	if tv == "Instance" then return getPath(v) end
	if tv == "EnumItem" then return tostring(v) end
	if tv == "Vector3" then return string.format("Vector3.new(%g, %g, %g)", v.X, v.Y, v.Z) end
	if tv == "Vector2" then return string.format("Vector2.new(%g, %g)", v.X, v.Y) end
	if tv == "CFrame" then
		local ok, s = pcall(function()
			local pos = v.Position
			return string.format("CFrame.new(%g, %g, %g)", pos.X, pos.Y, pos.Z)
		end)
		return ok and s or "CFrame"
	end
	if tv == "Color3" then
		return string.format("Color3.fromRGB(%d, %d, %d)", math.floor(v.R * 255 + 0.5), math.floor(v.G * 255 + 0.5), math.floor(v.B * 255 + 0.5))
	end
	if tv == "BrickColor" then return tostring(v) end
	if tv == "UDim2" then return string.format("UDim2.new(%g, %d, %g, %d)", v.X.Scale, v.X.Offset, v.Y.Scale, v.Y.Offset) end
	if tv == "UDim" then return string.format("UDim.new(%g, %d)", v.Scale, v.Offset) end
	if tv == "NumberRange" then return string.format("NumberRange.new(%g, %g)", v.Min, v.Max) end
	if tv == "NumberSequence" or tv == "ColorSequence" then return tostring(v) end
	if tv == "Ray" then return string.format("Ray.new(%s, %s)", fmtValue(v.Origin), fmtValue(v.Direction)) end
	if tv == "Rect" then return string.format("Rect.new(%g, %g, %g, %g)", v.Min.X, v.Min.Y, v.Max.X, v.Max.Y) end
	if tv == "table" then
		if seen[v] then return "{...}" end
		if depth > 3 then return "{...}" end
		seen[v] = true
		local parts = {}
		local n = 0
		for k, val in pairs(v) do
			n += 1
			if n > 25 then
				parts[#parts + 1] = "..."
				break
			end
			local keyStr
			if type(k) == "string" and k:match("^[%a_][%w_]*$") then
				keyStr = k
			else
				keyStr = "[" .. fmtValue(k) .. "]"
			end
			parts[#parts + 1] = keyStr .. "=" .. fmtValue(val, depth + 1, seen)
		end
		seen[v] = nil
		return "{" .. table.concat(parts, ", ") .. "}"
	end
	local ok, s = pcall(tostring, v)
	return ok and s or tv
end

--===========================================================================
-- Инструменты (то, что вызывает LLM)
--===========================================================================
local function joinPath(parentPath, child)
	local ok, name = pcall(function() return child.Name end)
	if not ok then return parentPath end
	if type(name) == "string" and name:match("^[%a_][%w_]*$") then
		return parentPath .. "." .. name
	end
	local esc = tostring(name):gsub("\\", "\\\\"):gsub('"', '\\"')
	return parentPath .. '["' .. esc .. '"]'
end

local function toolGetGameInfo(args)
	local lines = {}
	lines[#lines + 1] = "Place: " .. tostring(game.Name)
	lines[#lines + 1] = "PlaceId: " .. tostring(game.PlaceId)
	lines[#lines + 1] = "JobId: " .. tostring(game.JobId)
	lines[#lines + 1] = "GameId: " .. tostring(game.GameId)
	local ok, plr = pcall(function() return Players.LocalPlayer end)
	if ok and plr then
		lines[#lines + 1] = "LocalPlayer: " .. tostring(plr.Name) .. " (DisplayName: " .. tostring(plr.DisplayName) .. ")"
		local okChar, char = pcall(function() return plr.Character end)
		if okChar and char then
			lines[#lines + 1] = "Character: " .. getPath(char)
			local okH, hum = pcall(function() return char:FindFirstChildOfClass("Humanoid") end)
			if okH and hum then
				lines[#lines + 1] = string.format("Humanoid HP: %g / %g, WalkSpeed: %g", hum.Health, hum.MaxHealth, hum.WalkSpeed)
			end
		end
	end
	local okId = pcall(function()
		if identifyexecutor then
			local a, b = identifyexecutor()
			lines[#lines + 1] = "Executor: " .. tostring(a) .. " " .. tostring(b or "")
		end
	end)
	if not okId then end
	lines[#lines + 1] = "Dex loaded: " .. tostring(Dex ~= nil)
	-- Быстрый обзор сервисов верхнего уровня
	local svcNames = {}
	local okS, svcs = pcall(function() return game:GetChildren() end)
	if okS and type(svcs) == "table" then
		for _, s in ipairs(svcs) do
			local oks, n = pcall(function() return s.Name end)
			if oks then svcNames[#svcNames + 1] = n end
		end
	end
	lines[#lines + 1] = "Top-level services: " .. table.concat(svcNames, ", ")
	return table.concat(lines, "\n")
end

local function toolGetTree(args)
	local root, err = resolvePath(args.path or "game")
	if not root then return "Ошибка: " .. tostring(err) end
	local maxDepth = tonumber(args.depth) or 2
	local maxNodes = tonumber(args.max_nodes) or 150
	local lines = {}
	local count = 0
	local truncated = false

	local function sortedChildren(obj)
		local out = {}
		local ok, raw = pcall(function() return obj:GetChildren() end)
		if not ok or type(raw) ~= "table" then return out end
		for _, c in ipairs(raw) do
			if typeof(c) == "Instance" then out[#out + 1] = c end
		end
		table.sort(out, function(a, b)
			local an = tostring(a.Name):lower()
			local bn = tostring(b.Name):lower()
			if an == bn then return tostring(a.ClassName) < tostring(b.ClassName) end
			return an < bn
		end)
		return out
	end

	local function walk(obj, d)
		if d > maxDepth then return end
		local children = sortedChildren(obj)
		for _, c in ipairs(children) do
			if count >= maxNodes then
				truncated = true
				return
			end
			count += 1
			local okCls, cls = pcall(function() return c.ClassName end)
			local childCount = 0
			pcall(function() childCount = #c:GetChildren() end)
			local suffix = childCount > 0 and (" [" .. childCount .. " children]") or ""
			lines[#lines + 1] = string.rep("  ", d) .. tostring(c.Name) .. " (" .. tostring(cls) .. ")" .. suffix
			if childCount > 0 and d < maxDepth then
				walk(c, d + 1)
			end
		end
	end

	local okClsRoot, rootCls = pcall(function() return root.ClassName end)
	local rootName = root == game and "game" or tostring(root.Name)
	lines[#lines + 1] = rootName .. " (" .. tostring(rootCls or "?") .. ")"
	walk(root, 1)
	if truncated then
		lines[#lines + 1] = "... (обрезано на " .. tostring(maxNodes) .. " объектах; уменьши depth или укажи path)"
	end
	if #lines == 1 then lines[#lines + 1] = "(нет детей)" end
	return table.concat(lines, "\n")
end

local function toolSearchInstances(args)
	local root, err = resolvePath(args.path or "game")
	if not root then return "Ошибка: " .. tostring(err) end
	local query = args.query and tostring(args.query):lower() or nil
	if query == "" then query = nil end
	local className = args.class_name and tostring(args.class_name) or nil
	if className == "" then className = nil end
	local limit = tonumber(args.limit) or 50
	local lines = {}
	local scanned = 0
	local matched = 0

	local okDesc, list = pcall(function() return root:GetDescendants() end)
	if not okDesc or type(list) ~= "table" then
		return "Ошибка: не удалось получить GetDescendants для " .. getPath(root) .. ": " .. tostring(list)
	end
	for _, obj in ipairs(list) do
		scanned += 1
		local okN, name = pcall(function() return obj.Name end)
		local okC, cls = pcall(function() return obj.ClassName end)
		if okN and okC then
			local okMatch = true
			if query then
				okMatch = tostring(name):lower():find(query, 1, true) ~= nil
			end
			if okMatch and className then
				local okIs = pcall(function() return obj:IsA(className) end)
				okMatch = okIs and obj:IsA(className) or (cls == className)
			end
			if okMatch then
				matched += 1
				lines[#lines + 1] = getPath(obj) .. " | " .. tostring(cls)
				if #lines >= limit then break end
			end
		end
	end
	if #lines == 0 then
		return "Ничего не найдено (просмотрено " .. tostring(scanned) .. " объектов). Попробуй другой query/class_name/path."
	end
	local header = "Найдено " .. tostring(matched) .. " (показано " .. tostring(#lines) .. ", просмотрено " .. tostring(scanned) .. "):\n"
	return header .. table.concat(lines, "\n")
end

local function toolGetProperties(args)
	local obj, err = resolvePath(args.path)
	if not obj then return "Ошибка: " .. tostring(err) end
	local names = args.names
	local limit = tonumber(args.limit) or 80
	local allNames = {}
	local seen = {}
	local function addName(nm)
		nm = tostring(nm)
		if not seen[nm] then
			seen[nm] = true
			allNames[#allNames + 1] = nm
		end
	end

	if type(names) == "table" then
		for _, n in ipairs(names) do addName(n) end
	end

	local okC, cls = pcall(function() return obj.ClassName end)
	if type(names) ~= "table" then
		local foundAPI = false
		if Dex and Dex.API and Dex.API.Classes then
			local cd = Dex.API.Classes[cls]
			while cd do
				if cd.Properties then
					for _, p in ipairs(cd.Properties) do
						if p.Name then addName(p.Name) end
					end
					foundAPI = true
				end
				cd = cd.Superclass
			end
		end
		if not foundAPI then
			for _, n in ipairs({
				"Name", "ClassName", "Parent", "Position", "Size", "CFrame", "Anchored", "CanCollide",
				"Transparency", "Value", "Disabled", "Text", "Health", "MaxHealth", "WalkSpeed", "JumpPower",
				"Speed", "Level", "Coins", "Money", "Amount", "Count", "Visible", "Image", "Color",
			}) do
				addName(n)
			end
		end
	end

	local lines = {}
	lines[#lines + 1] = "Instance: " .. getPath(obj) .. " (" .. tostring(cls) .. ")"
	local shown = 0
	for _, nm in ipairs(allNames) do
		if shown >= limit then break end
		local ok, val = pcall(function() return obj[nm] end)
		if not ok or val == nil then
			local gh = gethiddenproperty or (getgenv and getgenv().gethiddenproperty)
			if type(gh) == "function" then
				local ok2, v2 = pcall(gh, obj, nm)
				if ok2 and v2 ~= nil then
					ok, val = true, v2
				end
			end
		end
		if ok and val ~= nil then
			shown += 1
			lines[#lines + 1] = nm .. " = " .. fmtValue(val, 0)
		end
	end

	-- Атрибуты
	local okAttr, attrs = pcall(function() return obj:GetAttributes() end)
	if okAttr and type(attrs) == "table" then
		local attrLines = {}
		for k, v in pairs(attrs) do
			attrLines[#attrLines + 1] = "Attribute " .. tostring(k) .. " = " .. fmtValue(v, 0)
		end
		if #attrLines > 0 then
			table.sort(attrLines)
			lines[#lines + 1] = "--- Attributes ---"
			for _, l in ipairs(attrLines) do lines[#lines + 1] = l end
		end
	end
	-- Теги
	local okTags, tags = pcall(function() return CollectionService:GetTags(obj) end)
	if okTags and type(tags) == "table" and #tags > 0 then
		lines[#lines + 1] = "Tags: " .. table.concat(tags, ", ")
	end

	if type(names) ~= "table" and #allNames > limit then
		lines[#lines + 1] = "--- Доступные свойства (всего " .. tostring(#allNames) .. ") ---"
		local joined = table.concat(allNames, ", ")
		if #joined > 2500 then joined = joined:sub(1, 2500) .. "..." end
		lines[#lines + 1] = joined
		lines[#lines + 1] = "(показаны первые " .. tostring(limit) .. "; передай names=[...] для конкретных)"
	end
	if #lines == 1 then
		lines[#lines + 1] = "(свойства не прочитаны — проверь путь/класс)"
	end
	return table.concat(lines, "\n")
end

local function isScriptClass(cls)
	return cls == "LocalScript" or cls == "Script" or cls == "ModuleScript"
end

local function toolGetScripts(args)
	local root, err = resolvePath(args.path or "game")
	if not root then return "Ошибка: " .. tostring(err) end
	local filter = args.filter and tostring(args.filter):lower() or nil
	if filter == "" then filter = nil end
	local classFilter = args.class_filter and tostring(args.class_filter) or nil
	if classFilter == "all" or classFilter == "" then classFilter = nil end
	local limit = tonumber(args.limit) or 60
	local lines = {}
	local total = 0
	local okDesc, list = pcall(function() return root:GetDescendants() end)
	if not okDesc or type(list) ~= "table" then
		return "Ошибка: не удалось получить GetDescendants: " .. tostring(list)
	end
	for _, obj in ipairs(list) do
		local okC, cls = pcall(function() return obj.ClassName end)
		if okC and isScriptClass(cls) and (not classFilter or cls == classFilter) then
			local p = getPath(obj)
			if not filter or p:lower():find(filter, 1, true) then
				total += 1
				if #lines < limit then
					local okD, disabled = pcall(function() return obj.Disabled end)
					local runCtx = ""
					if cls == "Script" then
						local okR, rc = pcall(function() return obj.RunContext end)
						if okR and rc then runCtx = " RunContext=" .. tostring(rc) end
					end
					lines[#lines + 1] = p .. " | " .. cls .. (okD and (disabled and " | Disabled" or " | Enabled") or "") .. runCtx
				end
			end
		end
	end
	if #lines == 0 then return "Скрипты не найдены." end
	local header = "Скриптов найдено: " .. tostring(total) .. (total > #lines and (" (показаны первые " .. tostring(#lines) .. ")") or "") .. "\n"
	return header .. table.concat(lines, "\n")
end

local function toolGetRemotes(args)
	local root, err = resolvePath(args.path or "game")
	if not root then return "Ошибка: " .. tostring(err) end
	local filter = args.filter and tostring(args.filter):lower() or nil
	if filter == "" then filter = nil end
	local limit = tonumber(args.limit) or 80
	local classes = { RemoteEvent = true, RemoteFunction = true, BindableEvent = true, BindableFunction = true, UnreliableRemoteEvent = true }
	local lines = {}
	local total = 0
	local okDesc, list = pcall(function() return root:GetDescendants() end)
	if not okDesc or type(list) ~= "table" then return "Ошибка: " .. tostring(list) end
	for _, obj in ipairs(list) do
		local okC, cls = pcall(function() return obj.ClassName end)
		if okC and classes[cls] then
			local p = getPath(obj)
			if not filter or p:lower():find(filter, 1, true) then
				total += 1
				if #lines < limit then lines[#lines + 1] = p .. " | " .. cls end
			end
		end
	end
	if #lines == 0 then return "Ремоуты не найдены." end
	return "Ремоутов найдено: " .. tostring(total) .. (total > #lines and (" (показаны первые " .. tostring(#lines) .. ")") or "") .. "\n" .. table.concat(lines, "\n")
end

local function toolGetScriptSource(args)
	local obj, err = resolvePath(args.path)
	if not obj then return "Ошибка: " .. tostring(err) end
	local okIs, isLua = pcall(function() return obj:IsA("LuaSourceContainer") end)
	if not okIs or not isLua then
		local okC, cls = pcall(function() return obj.ClassName end)
		return "Ошибка: " .. tostring(cls) .. " не является скриптом (нужен LocalScript/Script/ModuleScript): " .. getPath(obj)
	end
	local src = nil
	local sourceErr = nil

	-- 1) Прямое свойство Source (иногда доступно)
	local okS, s = pcall(function() return obj.Source end)
	if okS and type(s) == "string" and s ~= "" then src = s end

	-- 2) Декомпиляция (decompile исполнителя)
	if not src then
		local dc = decompile or (getgenv and getgenv().decompile)
		if type(dc) == "function" then
			local okD, d = pcall(dc, obj)
			if okD and type(d) == "string" and d ~= "" then
				src = d
			else
				sourceErr = tostring(d)
			end
		else
			sourceErr = "decompile недоступен в этом исполнителе"
		end
	end

	-- 3) Попытка через байткод (как есть, если декомпиляции нет)
	if not src then
		local gsb = getscriptbytecode or (getgenv and getgenv().getscriptbytecode)
		if type(gsb) == "function" then
			local okB, b = pcall(gsb, obj)
			if okB and type(b) == "string" and b ~= "" then
				src = "-- (байткод, декомпиляция недоступна)\n" .. b
			end
		end
	end

	if not src then
		return "Не удалось получить исходник " .. getPath(obj) .. ": " .. tostring(sourceErr or "пусто")
	end
	local maxChars = tonumber(args.max_chars) or 12000
	local note = ""
	if #src > maxChars then
		note = "\n... [обрезано: " .. tostring(#src) .. " символов всего; передай max_chars больше]"
		src = src:sub(1, maxChars)
	end
	return "-- Script: " .. getPath(obj) .. "\n" .. src .. note
end

local function toolRunCode(args)
	local code = args.code
	if type(code) ~= "string" or code == "" then return "Ошибка: пустой code" end
	local fn, cerr = loadstring(code)
	if not fn then return "Ошибка компиляции: " .. tostring(cerr) end

	-- Захват print, если доступен setfenv/getfenv
	local logs = {}
	local origPrint = print
	local envCapture = false
	local baseEnv
	if type(getfenv) == "function" and type(setfenv) == "function" then
		local okE, env = pcall(getfenv, fn)
		if okE and type(env) == "table" then
			baseEnv = env
			local proxy = setmetatable({}, {
				__index = function(_, k)
					if k == "print" then
						return function(...)
							local parts = {}
							for i = 1, select("#", ...) do
								parts[i] = tostring(select(i, ...))
							end
							logs[#logs + 1] = table.concat(parts, " ")
						end
					end
					return env[k]
				end,
				__newindex = function(t, k, v)
					rawset(t, k, v)
				end,
			})
			if pcall(setfenv, fn, proxy) then envCapture = true end
		end
	end

	local results = table.pack(pcall(fn))
	local out = {}
	if not results[1] then
		out[#out + 1] = "Ошибка выполнения: " .. tostring(results[2])
	else
		if #logs > 0 then
			out[#out + 1] = "--- print ---"
			out[#out + 1] = table.concat(logs, "\n")
		end
		local vals = {}
		for i = 2, results.n do
			vals[#vals + 1] = "return[" .. tostring(i - 1) .. "] = " .. fmtValue(results[i], 0)
		end
		if #vals > 0 then
			out[#out + 1] = "--- return ---"
			out[#out + 1] = table.concat(vals, "\n")
		end
		if #out == 0 then out[#out + 1] = "OK (нет вывода и возвращаемых значений)" end
	end
	local res = table.concat(out, "\n")
	if #res > 10000 then res = res:sub(1, 10000) .. "\n...[truncated]" end
	return res
end

local function toolSaveScript(args, cfg)
	local name = tostring(args.name or "script")
	name = name:gsub("[\\/:%*%?\"<>|]", "_")
	if not name:lower():match("%.lua$") then name = name .. ".lua" end
	local code = args.code
	if type(code) ~= "string" or code == "" then return "Ошибка: пустой code" end

	local dir = cfg.out_dir or "DexAI/scripts"
	ensureFolder(dir)
	local path = dir .. "/" .. name

	local written = false
	if type(writefile) == "function" then
		local ok, werr = pcall(writefile, path, code)
		written = ok
		if not ok then log("writefile ошибка: " .. tostring(werr)) end
	end
	savedScripts[name] = { code = code, path = path, at = os.time(), description = args.description }

	if args.run_after == true and getgenv then
		getgenv().DexAI_PendingRun = name
	end

	if written then
		return "Скрипт сохранён: " .. path .. " (" .. tostring(#code) .. " байт). Запуск: run_saved_script(name=\"" .. name .. "\") или кнопка/авто-запуск."
	end
	if type(setclipboard) == "function" then pcall(setclipboard, code) end
	return "Файловая система недоступна: скрипт сохранён в памяти как \"" .. name .. "\" (и скопирован в буфер обмена)."
end

local function toolListSavedScripts()
	local names = {}
	for name, info in pairs(savedScripts) do
		names[#names + 1] = tostring(name) .. (info.path and (" -> " .. tostring(info.path)) or "")
	end
	if #names == 0 then return "Сохранённых скриптов пока нет." end
	table.sort(names)
	return table.concat(names, "\n")
end

local function toolReadSavedScript(args)
	local name = tostring(args.name or "")
	if not name:lower():match("%.lua$") then name = name .. ".lua" end
	local info = savedScripts[name]
	if not info then return "Скрипт \"" .. name .. "\" не найден. Список: list_saved_scripts" end
	local code = info.code
	if #code > 20000 then code = code:sub(1, 20000) .. "\n...[truncated]" end
	return code
end

local function runSavedByName(name)
	if not name:lower():match("%.lua$") then name = name .. ".lua" end
	local info = savedScripts[name]
	if not info then return "Скрипт \"" .. name .. "\" не найден." end
	local fn, cerr = loadstring(info.code)
	if not fn then return "Ошибка компиляции: " .. tostring(cerr) end
	task.spawn(function()
		local ok, err = pcall(fn)
		if not ok then log("Ошибка выполнения " .. name .. ": " .. tostring(err)) end
	end)
	return "Скрипт \"" .. name .. "\" запущен."
end

local function toolRunSavedScript(args)
	return runSavedByName(tostring(args.name or ""))
end

local function toolDexViewScript(args)
	if not Dex then return "Dex ещё не загружен или не загрузился." end
	local obj, err = resolvePath(args.path)
	if not obj then return "Ошибка: " .. tostring(err) end
	local ok, res = pcall(function()
		Dex.Apps.ScriptViewer.ViewScript(obj)
	end)
	if ok then return "Скрипт загружен в Dex ScriptViewer (интерфейс Dex скрыт): " .. getPath(obj) end
	return "Не удалось открыть в Dex: " .. tostring(res)
end

local ToolImpl = {
	get_game_info = toolGetGameInfo,
	get_tree = toolGetTree,
	search_instances = toolSearchInstances,
	get_properties = toolGetProperties,
	get_scripts = toolGetScripts,
	get_remotes = toolGetRemotes,
	get_script_source = toolGetScriptSource,
	run_code = toolRunCode,
	save_script = toolSaveScript,
	list_saved_scripts = toolListSavedScripts,
	read_saved_script = toolReadSavedScript,
	run_saved_script = toolRunSavedScript,
	dex_view_script = toolDexViewScript,
}
-- save_script принимает второй аргумент cfg, остальные — нет
local function callTool(name, args, cfg)
	local impl = ToolImpl[name]
	if not impl then return "Ошибка: неизвестный инструмент '" .. tostring(name) .. "'" end
	if name == "save_script" then
		return impl(args, cfg)
	end
	return impl(args)
end

--===========================================================================
-- Описание инструментов для LLM (OpenAI functions)
--===========================================================================
local function toolDef(name, description, properties, required)
	return {
		type = "function",
		["function"] = {
			name = name,
			description = description,
			parameters = {
				type = "object",
				properties = properties or {},
				required = required or {},
			},
		},
	}
end

local TOOLS = {
	toolDef("get_game_info", "Контекст игры: placeId, игрок, персонаж, сервисы верхнего уровня.", {}),
	toolDef("get_tree", "Показать дерево объектов (Explorer) от указанного пути с ограничением глубины и количества узлов.",
		{
			path = { type = "string", description = "Путь, например 'game' или 'game.Workspace'. По умолчанию 'game'." },
			depth = { type = "integer", description = "Глубина (по умолчанию 2, максимум разумно 4)." },
			max_nodes = { type = "integer", description = "Максимум строк (по умолчанию 150)." },
		}),
	toolDef("search_instances", "Поиск объектов по имени (подстрока) и/или классу. Возвращает полные пути.",
		{
			query = { type = "string", description = "Подстрока имени (регистронезависимо). Можно не указывать, если задан class_name." },
			class_name = { type = "string", description = "Фильтр по классу/Isa, напр. 'RemoteEvent', 'Part', 'Coin', 'TextButton'." },
			path = { type = "string", description = "Где искать (по умолчанию 'game')." },
			limit = { type = "integer", description = "Максимум результатов (по умолчанию 50)." },
		}),
	toolDef("get_properties", "Прочитать свойства, атрибуты и теги объекта. Без names возвращает популярные свойства класса из базы Dex.",
		{
			path = { type = "string", description = "Полный путь к объекту (из search_instances/get_tree)." },
			names = { type = "array", items = { type = "string" }, description = "Конкретные имена свойств (необязательно)." },
			limit = { type = "integer", description = "Максимум свойств (по умолчанию 80)." },
		},
		{ "path" }),
	toolDef("get_scripts", "Список скриптов (LocalScript/Script/ModuleScript) с путями, классом и состоянием.",
		{
			path = { type = "string", description = "Где искать (по умолчанию 'game')." },
			filter = { type = "string", description = "Подстрока пути/имени (необязательно)." },
			class_filter = { type = "string", description = "LocalScript | Script | ModuleScript | all (по умолчанию all)." },
			limit = { type = "integer", description = "Максимум строк (по умолчанию 60)." },
		}),
	toolDef("get_remotes", "Список RemoteEvent/RemoteFunction/BindableEvent/BindableFunction/UnreliableRemoteEvent.",
		{
			path = { type = "string", description = "Где искать (по умолчанию 'game')." },
			filter = { type = "string", description = "Подстрока пути (необязательно)." },
			limit = { type = "integer", description = "Максимум строк (по умолчанию 80)." },
		}),
	toolDef("get_script_source", "Получить исходник скрипта (декомпиляция через Dex/decompile).",
		{
			path = { type = "string", description = "Путь к LocalScript/Script/ModuleScript." },
			max_chars = { type = "integer", description = "Максимум символов (по умолчанию 12000)." },
		},
		{ "path" }),
	toolDef("run_code", "Выполнить короткий Luau-код прямо сейчас в клиенте, вернуть print-вывод и return-значения. НЕ используй бесконечные циклы и долгие ожидания.",
		{
			code = { type = "string", description = "Luau-код. Для возврата значения используй return ...; print тоже захватывается." },
		},
		{ "code" }),
	toolDef("save_script", "Сохранить готовый скрипт в файл DexAI/scripts/<name>.lua. Обязательно вызывай для финального результата.",
		{
			name = { type = "string", description = "Имя файла без .lua, напр. 'autofarm_coins'." },
			code = { type = "string", description = "Полный текст Luau-скрипта." },
			description = { type = "string", description = "Краткое описание (необязательно)." },
		},
		{ "name", "code" }),
	toolDef("list_saved_scripts", "Список сохранённых скриптов.", {}),
	toolDef("read_saved_script", "Прочитать код сохранённого скрипта по имени.",
		{ name = { type = "string", description = "Имя скрипта." } },
		{ "name" }),
	toolDef("run_saved_script", "Запустить сохранённый скрипт в отдельном потоке (не блокирует агента).",
		{ name = { type = "string", description = "Имя скрипта." } },
		{ "name" }),
	toolDef("dex_view_script", "Загрузить скрипт в скрытый Dex ScriptViewer (декомпиляция/просмотр через Dex).",
		{ path = { type = "string", description = "Путь к скрипту." } },
		{ "path" }),
}

--===========================================================================
-- Системный промпт
--===========================================================================
local SYSTEM_PROMPT = [[
You are DexAI — an autonomous Luau engineer working inside a live Roblox game client through a mobile executor (Delta, Arceus X, Hydrogen, Codex, etc.). You control the Dex explorer through the provided tools.

YOUR JOB
Given a user task (e.g. "autofarm coins", "auto collect rewards", "auto click", "teleport to X", "ESP"), research the running game with the tools and produce ONE complete, ready-to-run Luau script that accomplishes the task. Deliver it with save_script.

WORKFLOW
1. get_game_info — context (place, player, character, services).
2. get_tree / search_instances — discover instances (folders, parts, GUIs, values, remotes). NEVER guess paths you have not seen — verify them with search_instances or get_tree.
3. get_properties — inspect values, attributes, tags (coins/money/health/etc).
4. get_scripts / get_script_source — list game scripts and read (decompiled) source. Reading game scripts is the best way to find remotes, argument names and real game mechanics. Prefer this over guessing.
5. get_remotes — list RemoteEvent/RemoteFunction/BindableEvent instances.
6. run_code — execute a SHORT finite Luau snippet NOW in the client and read print output / return values. Use it to test hypotheses (e.g. fire a remote and check the result, check a value change). NEVER run infinite loops or long waits here — it blocks you. For long-running scripts use save_script + run_saved_script.
7. save_script — save the finished script (goes to DexAI/scripts/<name>.lua). You MUST deliver the final result with save_script.
8. read_saved_script / list_saved_scripts / run_saved_script / dex_view_script — manage/inspect saved scripts and show them in Dex.

SCRIPT RULES (mobile executors)
- Self-contained Luau using standard executor APIs only: game:HttpGet, loadstring, task.wait, task.spawn, pcall, request (optional).
- Start with a short comment header and print useful status via print("[Name] ...").
- Every loop must yield (task.wait), risky calls wrapped in pcall; guard with FindFirstChild/WaitForChild. Never index unverified objects unguarded.
- Cache local services (Players, workspace, ReplicatedStorage). Mobile-safe: no mouse/keyboard dependency unless the task needs it.
- Do not require external modules/files; no Studio-only APIs.
- For farming: use the game's REAL remote/clicker/ProximityPrompt/ClickDetector found during research. Add configurable delays at the top of the script; handle respawn/teleport (loops re-check character).
- Provide a way to stop it (e.g. _G.<Name>_Stop flag or _G flag checked in loop).
- If a remote needs an instance argument (e.g. a coin part or prompt), pass the real object found in the game (e.g. character, tool, prompt.Parent), not nil.
- Test critical pieces with run_code when feasible (a single remote:FireServer with task.wait is fine).

EFFICIENCY
- Be decisive and efficient. Do not repeat identical calls. Keep outputs small.
- When done: call save_script with a clear file name (e.g. "autofarm_coins") and the FULL final code, then reply with a short summary in the user's language (what it does, how to use/stop it).

DIALOG CONTEXT
- This is a multi-turn conversation. You remember all earlier user messages, your research, tool results, saved scripts and replies.
- If the user asks a follow-up question (e.g. "почему не работает", "добавь X", "что ты сделал", "запусти ещё раз"), use the existing context and answer or modify the script directly. Do not repeat full game research unless the new request requires it.
- If the user asks an informational question (not a scripting task), just answer clearly and concisely. Only call save_script when a script is actually needed/updated.
]]

--===========================================================================
-- HTTP / LLM (OpenAI-совместимый API)
--===========================================================================
local function requestRaw(opts)
	if type(request) == "function" then
		return request(opts)
	elseif type(http_request) == "function" then
		return http_request(opts)
	elseif type(syn) == "table" and type(syn.request) == "function" then
		return syn.request(opts)
	end
	local r = HttpService:RequestAsync(opts)
	return { Success = r.Success, StatusCode = r.StatusCode, Body = r.Body, Headers = r.Headers }
end

local function callLLM(messages, tools, cfg)
	local url = tostring(cfg.base_url):gsub("/+$", "") .. "/chat/completions"
	local payload = {
		model = cfg.model,
		messages = messages,
		tools = tools,
		tool_choice = "auto",
		temperature = 0.2,
	}
	local body = HttpService:JSONEncode(payload)
	local headers = {
		["Content-Type"] = "application/json",
		["Authorization"] = "Bearer " .. tostring(cfg.api_key),
	}
	local lastErr = "unknown"
	for attempt = 1, 3 do
		local ok, res = pcall(requestRaw, {
			Url = url,
			Method = "POST",
			Headers = headers,
			Body = body,
		})
		if ok and type(res) == "table" then
			local code = tonumber(res.StatusCode) or 0
			if code >= 200 and code < 300 then
				local dok, data = pcall(function() return HttpService:JSONDecode(res.Body) end)
				if dok and type(data) == "table" and data.choices and data.choices[1] then
					return data
				end
				lastErr = "Некорректный JSON ответа: " .. tostring(res.Body):sub(1, 300)
			else
				lastErr = "HTTP " .. tostring(code) .. ": " .. tostring(res.Body or res.StatusMessage):sub(1, 500)
				if code == 400 or code == 401 or code == 403 then break end
			end
		else
			lastErr = tostring(res)
		end
		if attempt < 3 then task.wait(2) end
	end
	return nil, lastErr
end

--===========================================================================
-- Агент
--===========================================================================
local function trimConversation()
	if not conversation then return end
	local LIMIT = 120000
	local function charCount()
		local n = 0
		for i = 2, #conversation do
			local m = conversation[i]
			if type(m.content) == "string" then n += #m.content end
			if type(m.tool_calls) == "table" then
				for _, tc in ipairs(m.tool_calls) do
					local f = tc["function"] or tc
					if type(f.arguments) == "string" then n += #f.arguments end
				end
			end
		end
		return n
	end
	while charCount() > LIMIT do
		-- Режем только по границе пользовательского сообщения, чтобы не порвать пары assistant(tool_calls) -> tool
		local cut = nil
		for i = 3, #conversation do
			if conversation[i].role == "user" then cut = i break end
		end
		if not cut then break end
		for _ = 1, cut - 2 do
			table.remove(conversation, 2)
		end
	end
end

local function runAgent(userTask, opts)
	if running then return false, "Агент уже работает" end
	local cfg = opts or currentCfg
	if not cfg.api_key or cfg.api_key == "" then
		log("Не задан API-ключ (открой ⚙ Настройки и вставь ключ)")
		return false, "no api key"
	end
	if not userTask or userTask == "" then
		log("Пустая задача")
		return false, "empty task"
	end
	running = true
	stopRequested = false
	if ui.addUser then pcall(ui.addUser, userTask) end
	if ui.setRunning then pcall(ui.setRunning, true) end
	setStatus("Думаю…", "busy")

	if not conversation then
		conversation = { { role = "system", content = SYSTEM_PROMPT } }
	end
	conversation[#conversation + 1] = { role = "user", content = tostring(userTask) }
	trimConversation()
	local messages = conversation
	local lastSaved = nil
	local ok, err = pcall(function()
		local maxSteps = tonumber(cfg.max_steps) or 0
		local step = 0
		while true do
			step += 1
			if maxSteps > 0 and step > maxSteps then
				log("Достигнут лимит шагов: " .. tostring(maxSteps))
				break
			end
			if stopRequested then
				log("Остановлено пользователем (шаг " .. tostring(step) .. ")")
				break
			end
			local stepLabel = maxSteps > 0 and ("Шаг " .. tostring(step) .. "/" .. tostring(maxSteps)) or ("Шаг " .. tostring(step))
			setStatus(stepLabel .. " · запрос к LLM…", "busy")
			trimConversation()
			local data, lerr = callLLM(messages, TOOLS, cfg)
			if not data then error("LLM: " .. tostring(lerr)) end
			local choice = data.choices[1]
			local msg = choice.message or {}
			local cleanMsg = { role = "assistant", content = msg.content or "" }
			if msg.tool_calls then cleanMsg.tool_calls = msg.tool_calls end
			messages[#messages + 1] = cleanMsg

			if msg.content and msg.content ~= "" then
				if ui.addAssistant then
					pcall(ui.addAssistant, tostring(msg.content))
				else
					consoleOut("[DexAI] AI: " .. tostring(msg.content):sub(1, 500))
				end
			end

			local tcs = msg.tool_calls
			if not tcs or #tcs == 0 then
				break
			end

			for _, tc in ipairs(tcs) do
				if stopRequested then
					-- Обязательно закрываем каждый tool_call ответом, иначе следующий запрос к LLM вернёт 400
					messages[#messages + 1] = {
						role = "tool",
						tool_call_id = tc.id or "",
						content = "Остановлено пользователем до выполнения инструмента.",
					}
				else
					local fname, fargsRaw
					if type(tc["function"]) == "table" then
						fname = tc["function"].name
						fargsRaw = tc["function"].arguments
					else
						fname = tc.name
						fargsRaw = tc.arguments
					end
					local args = {}
					if type(fargsRaw) == "string" and fargsRaw ~= "" then
						local okd, d = pcall(function() return HttpService:JSONDecode(fargsRaw) end)
						if okd and type(d) == "table" then args = d else args = {} end
					elseif type(fargsRaw) == "table" then
						args = fargsRaw
					end
					if type(args) ~= "table" then args = {} end

					local card = uiAddTool(fname, args)
					setStatus("Инструмент: " .. tostring(fname) .. "…", "busy")
					local okr, res = pcall(callTool, fname, args, cfg)
					local result = okr and tostring(res) or ("Ошибка инструмента: " .. tostring(res))
					if #result > 12000 then result = result:sub(1, 12000) .. "\n...[truncated]" end

					if card then
						local okc, cerr = pcall(card.finish, result, not okr)
						if not okc then consoleOut("[DexAI] tool card error: " .. tostring(cerr)) end
					end
					consoleOut("[DexAI] -> " .. tostring(fname) .. " (" .. tostring(#result) .. " симв.)")

					if fname == "save_script" and okr then
						local nm = tostring(args.name or "script")
						if not nm:lower():match("%.lua$") then nm = nm .. ".lua" end
						nm = nm:gsub("[\\/:%*%?\"<>|]", "_")
						lastSaved = nm
					end
					messages[#messages + 1] = {
						role = "tool",
						tool_call_id = tc.id or "",
						content = result,
					}
				end
			end
			task.wait(0.2)
		end

		if lastSaved then
			log("Готово. Скрипт сохранён: " .. tostring(lastSaved))
		end
	end)

	if not ok then
		uiError("Ошибка агента: " .. tostring(err))
	end

	-- Авто-запуск сохранённого скрипта
	if lastSaved and ok and cfg.auto_run then
		local r = runSavedByName(lastSaved)
		log("Авто-запуск: " .. tostring(r))
	end
	-- Пользователь мог запросить run_after=true у save_script
	if getgenv and getgenv().DexAI_PendingRun and ok then
		local nm = getgenv().DexAI_PendingRun
		getgenv().DexAI_PendingRun = nil
		if nm ~= lastSaved or not cfg.auto_run then
			local r = runSavedByName(nm)
			log("run_after: " .. tostring(r))
		end
	end

	running = false
	if ui.setRunning then pcall(ui.setRunning, false) end
	if not ok then
		setStatus("Ошибка — смотри чат", "error")
	elseif stopRequested then
		setStatus("Остановлено", "idle")
	elseif lastSaved then
		setStatus("Готово · " .. tostring(lastSaved), "ready")
	else
		setStatus("Готов", "ready")
	end
	return ok, ok and lastSaved or err
end

--===========================================================================
-- GUI (чат в стиле Claude Code / OpenCode)
--===========================================================================
local function make(className, props, parent)
	local obj = Instance.new(className)
	if props then
		for k, v in pairs(props) do
			pcall(function() obj[k] = v end)
		end
	end
	if parent then pcall(function() obj.Parent = parent end) end
	return obj
end

local COL = {
	bg = Color3.fromRGB(11, 13, 18),
	header = Color3.fromRGB(16, 19, 26),
	surface = Color3.fromRGB(19, 23, 32),
	surface2 = Color3.fromRGB(24, 30, 42),
	border = Color3.fromRGB(36, 43, 58),
	text = Color3.fromRGB(232, 237, 245),
	textDim = Color3.fromRGB(145, 155, 172),
	muted = Color3.fromRGB(98, 108, 126),
	accent = Color3.fromRGB(124, 140, 255),
	green = Color3.fromRGB(61, 220, 151),
	yellow = Color3.fromRGB(245, 196, 81),
	red = Color3.fromRGB(255, 107, 107),
	codeBg = Color3.fromRGB(14, 17, 24),
	userBg = Color3.fromRGB(21, 25, 38),
}

local function corner(obj, r)
	return make("UICorner", { CornerRadius = UDim.new(0, r) }, obj)
end

local function border(obj, color, thickness)
	return make("UIStroke", { Color = color or COL.border, Thickness = thickness or 1 }, obj)
end

local function shortModel(m)
	m = tostring(m or "")
	local tail = m:match("([^/]+)$") or m
	if tail == "" then tail = "модель не задана" end
	if #tail > 30 then tail = tail:sub(1, 28) .. "…" end
	return tail
end

local function buildUI(cfg)
	local parent
	if type(gethui) == "function" then
		local ok, h = pcall(gethui)
		if ok and h then parent = h end
	end
	if not parent then
		local ok, cg = pcall(function() return game:GetService("CoreGui") end)
		if ok and cg then parent = cg end
	end
	if not parent then
		parent = Players.LocalPlayer:WaitForChild("PlayerGui")
	end

	local gui = make("ScreenGui", {
		Name = "DexAI",
		ResetOnSpawn = false,
		DisplayOrder = 999999,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
	})
	pcall(function() gui.Parent = parent end)

	local W, H = 360, 540
	local frame = make("Frame", {
		Name = "Main",
		Size = UDim2.new(0, W, 0, H),
		Position = UDim2.new(0, 8, 0, 34),
		BackgroundColor3 = COL.bg,
		BorderSizePixel = 0,
		Active = true,
		ClipsDescendants = true,
	}, gui)
	corner(frame, 14)
	border(frame, COL.border, 1)

	local vp = Vector2.new(800, 450)
	pcall(function()
		local cam = workspace.CurrentCamera
		if cam then vp = cam.ViewportSize end
	end)
	local uiScale = make("UIScale", {}, frame)
	uiScale.Scale = math.clamp(math.min((vp.X - 16) / W, (vp.Y - 42) / H), 0.5, 1)

	-- Шапка
	local header = make("Frame", {
		Name = "Header",
		Size = UDim2.new(1, 0, 0, 46),
		BackgroundColor3 = COL.header,
		BorderSizePixel = 0,
	}, frame)
	make("Frame", { Size = UDim2.new(1, 0, 0, 1), Position = UDim2.new(0, 0, 1, 0), BackgroundColor3 = COL.border, BorderSizePixel = 0 }, header)

	local logo = make("Frame", { Size = UDim2.new(0, 26, 0, 26), Position = UDim2.new(0, 12, 0, 10), BackgroundColor3 = COL.accent, BorderSizePixel = 0 }, header)
	corner(logo, 8)
	make("TextLabel", { Size = UDim2.new(1, 0, 1, 0), BackgroundTransparency = 1, Text = "D", TextColor3 = Color3.fromRGB(255, 255, 255), Font = Enum.Font.GothamBold, TextSize = 15 }, logo)

	make("TextLabel", { Size = UDim2.new(0, 200, 0, 20), Position = UDim2.new(0, 46, 0, 4), BackgroundTransparency = 1, Text = "DexAI", Font = Enum.Font.GothamBold, TextSize = 15, TextColor3 = COL.text, TextXAlignment = Enum.TextXAlignment.Left }, header)
	local modelChip = make("TextLabel", { Size = UDim2.new(1, -130, 0, 14), Position = UDim2.new(0, 46, 0, 24), BackgroundTransparency = 1, Text = shortModel(cfg.model), Font = Enum.Font.Gotham, TextSize = 10, TextColor3 = COL.textDim, TextXAlignment = Enum.TextXAlignment.Left, TextTruncate = Enum.TextTruncate.AtEnd }, header)

	local function iconButton(text, xOff)
		local b = make("TextButton", {
			Size = UDim2.new(0, 30, 0, 30),
			Position = UDim2.new(1, xOff, 0, 8),
			BackgroundColor3 = COL.surface,
			BorderSizePixel = 0,
			Text = text,
			TextColor3 = COL.textDim,
			Font = Enum.Font.GothamBold,
			TextSize = 16,
			AutoButtonColor = true,
		}, header)
		corner(b, 8)
		return b
	end
	local newChatBtn = iconButton("＋", -108)
	local settingsBtn = iconButton("⚙", -74)
	local collapseBtn = iconButton("–", -40)

	-- Строка статуса
	local statusBar = make("Frame", { Size = UDim2.new(1, 0, 0, 22), Position = UDim2.new(0, 0, 0, 46), BackgroundColor3 = COL.bg, BorderSizePixel = 0 }, frame)
	local statusDotObj = make("Frame", { Size = UDim2.new(0, 7, 0, 7), Position = UDim2.new(0, 14, 0, 8), BackgroundColor3 = COL.yellow, BorderSizePixel = 0 }, statusBar)
	corner(statusDotObj, 999)
	statusDot = statusDotObj
	local statusLabelObj = make("TextLabel", { Size = UDim2.new(1, -42, 1, 0), Position = UDim2.new(0, 27, 0, 0), BackgroundTransparency = 1, Text = "Загрузка…", Font = Enum.Font.Gotham, TextSize = 11, TextColor3 = COL.textDim, TextXAlignment = Enum.TextXAlignment.Left, TextTruncate = Enum.TextTruncate.AtEnd }, statusBar)
	statusLabel = statusLabelObj

	-- Страница чата
	local chatPage = make("Frame", { Name = "ChatPage", Size = UDim2.new(1, 0, 1, -68), Position = UDim2.new(0, 0, 0, 68), BackgroundTransparency = 1 }, frame)

	local transcript = make("ScrollingFrame", {
		Name = "Transcript",
		Size = UDim2.new(1, 0, 1, -66),
		Position = UDim2.new(0, 0, 0, 0),
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		CanvasSize = UDim2.new(0, 0, 0, 0),
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
		ScrollBarThickness = 3,
		ScrollBarImageColor3 = COL.border,
		ScrollingDirection = Enum.ScrollingDirection.Y,
		ClipsDescendants = true,
	}, chatPage)
	make("UIPadding", { PaddingLeft = UDim.new(0, 10), PaddingRight = UDim.new(0, 10), PaddingTop = UDim.new(0, 8), PaddingBottom = UDim.new(0, 8) }, transcript)
	local transcriptLayout = make("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 8), HorizontalAlignment = Enum.HorizontalAlignment.Left }, transcript)

	local msgOrder = 0
	local welcomeFrame = nil
	local function nextOrder()
		msgOrder += 1
		return msgOrder
	end

	local function scrollToBottom()
		task.defer(function()
			pcall(function()
				local contentY = 0
				local ok, sz = pcall(function() return transcriptLayout.AbsoluteContentSize end)
				if ok and type(sz) == "table" and sz.Y then contentY = sz.Y end
				if contentY <= 0 then contentY = 1e6 end
				local viewH = transcript.AbsoluteSize and transcript.AbsoluteSize.Y or 0
				transcript.CanvasPosition = Vector2.new(0, math.max(0, contentY - viewH + 12))
			end)
		end)
	end

	local function hideWelcome()
		if welcomeFrame then welcomeFrame.Visible = false end
	end

	local function resetChat()
		for _, child in ipairs(transcript:GetChildren()) do
			if child ~= transcriptLayout then
				pcall(function() child:Destroy() end)
			end
		end
		msgOrder = 0
		local welcome = make("Frame", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1, LayoutOrder = nextOrder() }, transcript)
		make("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 6), HorizontalAlignment = Enum.HorizontalAlignment.Center }, welcome)
		local wlogo = make("Frame", { Size = UDim2.new(0, 42, 0, 42), BackgroundColor3 = COL.surface2, BorderSizePixel = 0, LayoutOrder = 1 }, welcome)
		corner(wlogo, 12)
		border(wlogo, COL.border, 1)
		make("TextLabel", { Size = UDim2.new(1, 0, 1, 0), BackgroundTransparency = 1, Text = "D", Font = Enum.Font.GothamBold, TextSize = 20, TextColor3 = COL.accent }, wlogo)
		make("TextLabel", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1, Text = "DexAI", Font = Enum.Font.GothamBold, TextSize = 18, TextColor3 = COL.text, TextXAlignment = Enum.TextXAlignment.Center, LayoutOrder = 2 }, welcome)
		make("TextLabel", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1, Text = "Опиши задачу — я исследую игру через Dex и напишу готовый скрипт.", Font = Enum.Font.Gotham, TextSize = 12, TextColor3 = COL.textDim, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Center, LayoutOrder = 3 }, welcome)
		make("TextLabel", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1, Text = "Например: автофарм монет · авто-сбор наград · ESP · телепорт", Font = Enum.Font.Gotham, TextSize = 10, TextColor3 = COL.muted, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Center, LayoutOrder = 4 }, welcome)
		welcomeFrame = welcome
		transcript.CanvasPosition = Vector2.new(0, 0)
	end

	local function addUserMessage(text)
		hideWelcome()
		local wrap = make("Frame", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundColor3 = COL.userBg, BorderSizePixel = 0, LayoutOrder = nextOrder() }, transcript)
		corner(wrap, 10)
		border(wrap, COL.accent, 1)
		make("UIPadding", { PaddingLeft = UDim.new(0, 12), PaddingRight = UDim.new(0, 12), PaddingTop = UDim.new(0, 8), PaddingBottom = UDim.new(0, 8) }, wrap)
		make("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 4) }, wrap)
		make("TextLabel", { Size = UDim2.new(1, 0, 0, 12), BackgroundTransparency = 1, Text = "ВЫ", Font = Enum.Font.GothamBold, TextSize = 9, TextColor3 = COL.accent, TextXAlignment = Enum.TextXAlignment.Left, LayoutOrder = 1 }, wrap)
		make("TextLabel", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1, Text = tostring(text), Font = Enum.Font.Gotham, TextSize = 13, TextColor3 = COL.text, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Left, LayoutOrder = 2 }, wrap)
		scrollToBottom()
	end

	local function addAssistantMessage(text)
		text = tostring(text or "")
		if text == "" then return end
		hideWelcome()
		local wrap = make("Frame", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1, LayoutOrder = nextOrder() }, transcript)
		make("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 5) }, wrap)
		make("TextLabel", { Size = UDim2.new(1, 0, 0, 12), BackgroundTransparency = 1, Text = "DEXAI", Font = Enum.Font.GothamBold, TextSize = 9, TextColor3 = COL.textDim, TextXAlignment = Enum.TextXAlignment.Left, LayoutOrder = 1 }, wrap)

		local lines = {}
		for line in (text .. "\n"):gmatch("(.-)\n") do
			lines[#lines + 1] = (line:gsub("\r$", ""))
		end
		local i = 1
		local blockIdx = 0
		while i <= #lines do
			local line = lines[i]
			if line:match("^%s*```") then
				i += 1
				local code = {}
				while i <= #lines and not lines[i]:match("^%s*```") do
					code[#code + 1] = lines[i]
					i += 1
				end
				if i <= #lines then i += 1 end
				blockIdx += 1
				local codeLbl = make("TextLabel", {
					Size = UDim2.new(1, 0, 0, 0),
					AutomaticSize = Enum.AutomaticSize.Y,
					BackgroundColor3 = COL.codeBg,
					BorderSizePixel = 0,
					Text = table.concat(code, "\n"),
					Font = Enum.Font.Code,
					TextSize = 11,
					TextColor3 = Color3.fromRGB(206, 218, 238),
					TextWrapped = true,
					TextXAlignment = Enum.TextXAlignment.Left,
					TextYAlignment = Enum.TextYAlignment.Top,
					LayoutOrder = 10 + blockIdx,
				}, wrap)
				corner(codeLbl, 8)
				border(codeLbl, COL.border, 1)
				make("UIPadding", { PaddingLeft = UDim.new(0, 10), PaddingRight = UDim.new(0, 10), PaddingTop = UDim.new(0, 8), PaddingBottom = UDim.new(0, 8) }, codeLbl)
			else
				local para = {}
				while i <= #lines and not lines[i]:match("^%s*```") do
					para[#para + 1] = lines[i]
					i += 1
				end
				local paraText = table.concat(para, "\n"):gsub("^\n+", ""):gsub("\n+$", "")
				if paraText ~= "" then
					blockIdx += 1
					make("TextLabel", {
						Size = UDim2.new(1, 0, 0, 0),
						AutomaticSize = Enum.AutomaticSize.Y,
						BackgroundTransparency = 1,
						Text = paraText,
						Font = Enum.Font.Gotham,
						TextSize = 13,
						TextColor3 = COL.text,
						TextWrapped = true,
						TextXAlignment = Enum.TextXAlignment.Left,
						LayoutOrder = 10 + blockIdx,
					}, wrap)
				end
			end
		end
		scrollToBottom()
	end

	local function summarizeArgs(args)
		if type(args) ~= "table" then return "" end
		local parts = {}
		for k, v in pairs(args) do
			local vs
			if type(v) == "string" then
				vs = v:gsub("%s+", " ")
				if #vs > 24 then vs = vs:sub(1, 22) .. "…" end
				vs = '"' .. vs .. '"'
			elseif type(v) == "table" then
				local ok, enc = pcall(function() return HttpService:JSONEncode(v) end)
				vs = ok and tostring(enc) or "{...}"
				if #vs > 26 then vs = vs:sub(1, 24) .. "…" end
			else
				vs = tostring(v)
			end
			parts[#parts + 1] = tostring(k) .. "=" .. tostring(vs)
		end
		table.sort(parts)
		local s = table.concat(parts, ", ")
		if #s > 48 then s = s:sub(1, 46) .. "…" end
		return s
	end

	local function addToolCall(fname, args)
		hideWelcome()
		local argsStr = summarizeArgs(args)
		local card = make("Frame", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundColor3 = COL.surface, BorderSizePixel = 0, LayoutOrder = nextOrder() }, transcript)
		corner(card, 10)
		border(card, COL.border, 1)
		make("UIPadding", { PaddingLeft = UDim.new(0, 10), PaddingRight = UDim.new(0, 10), PaddingTop = UDim.new(0, 8), PaddingBottom = UDim.new(0, 8) }, card)
		make("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 4) }, card)

		local headerRow = make("Frame", { Size = UDim2.new(1, 0, 0, 18), BackgroundTransparency = 1, Active = true, LayoutOrder = 1 }, card)
		local titleText = "⚙ " .. tostring(fname) .. "(" .. argsStr .. ")"
		make("TextLabel", { Size = UDim2.new(1, -86, 1, 0), BackgroundTransparency = 1, Text = titleText, Font = Enum.Font.Code, TextSize = 11, TextColor3 = COL.accent, TextXAlignment = Enum.TextXAlignment.Left, TextTruncate = Enum.TextTruncate.AtEnd }, headerRow)
		local st = make("TextLabel", { Size = UDim2.new(0, 82, 1, 0), Position = UDim2.new(1, -82, 0, 0), BackgroundTransparency = 1, Text = "выполняется…", Font = Enum.Font.Gotham, TextSize = 10, TextColor3 = COL.yellow, TextXAlignment = Enum.TextXAlignment.Right }, headerRow)
		local detail = make("TextLabel", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1, Text = "", Font = Enum.Font.Code, TextSize = 10, TextColor3 = COL.textDim, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top, Visible = false, LayoutOrder = 2 }, card)
		headerRow.InputBegan:Connect(function(input)
			if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
				detail.Visible = not detail.Visible
				scrollToBottom()
			end
		end)

		local function finish(result, isError)
			result = tostring(result or "")
			local n = #result
			st.Text = (isError and "ошибка · " or "готово · ") .. tostring(n) .. " симв."
			st.TextColor3 = isError and COL.red or COL.green
			local preview = result
			if #preview > 1500 then preview = preview:sub(1, 1500) .. "\n…[ещё " .. tostring(#result - 1500) .. " симв.]" end
			detail.Text = (argsStr ~= "" and ("аргументы: " .. argsStr .. "\n") or "") .. preview
			scrollToBottom()
		end
		scrollToBottom()
		return { finish = finish, frame = card }
	end

	local function addSystemMessage(text)
		hideWelcome()
		make("TextLabel", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1, Text = tostring(text), Font = Enum.Font.Gotham, TextSize = 10, TextColor3 = COL.muted, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Left, LayoutOrder = nextOrder() }, transcript)
		scrollToBottom()
	end

	local function addErrorMessage(text)
		hideWelcome()
		local box = make("Frame", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundColor3 = Color3.fromRGB(38, 21, 25), BorderSizePixel = 0, LayoutOrder = nextOrder() }, transcript)
		corner(box, 10)
		border(box, Color3.fromRGB(110, 45, 55), 1)
		make("UIPadding", { PaddingLeft = UDim.new(0, 10), PaddingRight = UDim.new(0, 10), PaddingTop = UDim.new(0, 8), PaddingBottom = UDim.new(0, 8) }, box)
		make("TextLabel", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1, Text = tostring(text), Font = Enum.Font.Gotham, TextSize = 11, TextColor3 = Color3.fromRGB(255, 160, 160), TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Left }, box)
		scrollToBottom()
	end

	-- Композер
	local composer = make("Frame", { Size = UDim2.new(1, 0, 0, 58), Position = UDim2.new(0, 0, 1, -58), BackgroundColor3 = COL.bg, BorderSizePixel = 0 }, chatPage)
	make("Frame", { Size = UDim2.new(1, 0, 0, 1), Position = UDim2.new(0, 0, 0, 0), BackgroundColor3 = COL.border, BorderSizePixel = 0 }, composer)
	local inputBox = make("TextBox", {
		Size = UDim2.new(1, -64, 1, -10),
		Position = UDim2.new(0, 10, 0, 5),
		BackgroundColor3 = COL.surface,
		BorderSizePixel = 0,
		Text = "",
		PlaceholderText = "Опиши задачу или задай вопрос…",
		PlaceholderColor3 = COL.muted,
		TextColor3 = COL.text,
		Font = Enum.Font.Gotham,
		TextSize = 13,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = Enum.TextYAlignment.Top,
		TextWrapped = true,
		ClearTextOnFocus = false,
		MultiLine = true,
	}, composer)
	corner(inputBox, 12)
	local inputStroke = border(inputBox, COL.border, 1)
	make("UIPadding", { PaddingLeft = UDim.new(0, 12), PaddingRight = UDim.new(0, 8), PaddingTop = UDim.new(0, 9), PaddingBottom = UDim.new(0, 8) }, inputBox)
	inputBox.Focused:Connect(function()
		pcall(function() inputStroke.Color = COL.accent end)
	end)
	inputBox.FocusLost:Connect(function()
		pcall(function() inputStroke.Color = COL.border end)
	end)

	local sendBtn = make("TextButton", {
		Size = UDim2.new(0, 40, 0, 40),
		Position = UDim2.new(1, -50, 0, 9),
		BackgroundColor3 = COL.accent,
		BorderSizePixel = 0,
		Text = "↑",
		TextColor3 = Color3.fromRGB(255, 255, 255),
		Font = Enum.Font.GothamBold,
		TextSize = 21,
		AutoButtonColor = true,
	}, composer)
	corner(sendBtn, 12)

	-- Страница настроек
	local settingsPage = make("Frame", { Name = "SettingsPage", Size = UDim2.new(1, 0, 1, -68), Position = UDim2.new(0, 0, 0, 68), BackgroundTransparency = 1, Visible = false }, frame)
	local sBody = make("Frame", { Size = UDim2.new(1, -32, 1, -16), Position = UDim2.new(0, 16, 0, 10), BackgroundTransparency = 1 }, settingsPage)
	make("TextLabel", { Size = UDim2.new(1, 0, 0, 20), BackgroundTransparency = 1, Text = "Настройки", Font = Enum.Font.GothamBold, TextSize = 15, TextColor3 = COL.text, TextXAlignment = Enum.TextXAlignment.Left }, sBody)
	make("TextLabel", { Size = UDim2.new(1, 0, 0, 12), Position = UDim2.new(0, 0, 0, 22), BackgroundTransparency = 1, Text = "Ключ и настройки хранятся локально в DexAI/config.json", Font = Enum.Font.Gotham, TextSize = 10, TextColor3 = COL.muted, TextXAlignment = Enum.TextXAlignment.Left }, sBody)

	local function fieldLabel(text, y)
		return make("TextLabel", { Size = UDim2.new(1, 0, 0, 12), Position = UDim2.new(0, 0, 0, y), BackgroundTransparency = 1, Text = text, Font = Enum.Font.GothamBold, TextSize = 9, TextColor3 = COL.muted, TextXAlignment = Enum.TextXAlignment.Left }, sBody)
	end
	local function fieldBox(placeholder, y, text, height)
		local tb = make("TextBox", {
			Size = UDim2.new(1, 0, 0, height or 32),
			Position = UDim2.new(0, 0, 0, y),
			BackgroundColor3 = COL.surface,
			BorderSizePixel = 0,
			Text = text or "",
			PlaceholderText = placeholder,
			PlaceholderColor3 = COL.muted,
			TextColor3 = COL.text,
			Font = Enum.Font.Gotham,
			TextSize = 12,
			TextXAlignment = Enum.TextXAlignment.Left,
			TextYAlignment = Enum.TextYAlignment.Center,
			ClearTextOnFocus = false,
		}, sBody)
		corner(tb, 8)
		border(tb, COL.border, 1)
		make("UIPadding", { PaddingLeft = UDim.new(0, 10), PaddingRight = UDim.new(0, 10) }, tb)
		return tb
	end

	fieldLabel("API-КЛЮЧ", 46)
	local keyBox = fieldBox("Вставь API-ключ…", 62, cfg.api_key, 34)
	fieldLabel("МОДЕЛЬ", 108)
	local modelBox = fieldBox("model", 124, cfg.model, 32)
	fieldLabel("BASE URL", 168)
	local urlBox = fieldBox("https://api.aimlapi.com/v1", 184, cfg.base_url, 32)

	-- Авто-запуск
	local autoRow = make("Frame", { Size = UDim2.new(1, 0, 0, 40), Position = UDim2.new(0, 0, 0, 230), BackgroundColor3 = COL.surface, BorderSizePixel = 0 }, sBody)
	corner(autoRow, 8)
	border(autoRow, COL.border, 1)
	make("TextLabel", { Size = UDim2.new(1, -76, 1, 0), Position = UDim2.new(0, 12, 0, 0), BackgroundTransparency = 1, Text = "Авто-запуск скрипта после создания", Font = Enum.Font.Gotham, TextSize = 11, TextColor3 = COL.textDim, TextXAlignment = Enum.TextXAlignment.Left, TextTruncate = Enum.TextTruncate.AtEnd }, autoRow)
	local tempAuto = cfg.auto_run and true or false
	local autoBtn = make("TextButton", { Size = UDim2.new(0, 52, 0, 26), Position = UDim2.new(1, -62, 0, 7), BackgroundColor3 = COL.surface2, BorderSizePixel = 0, Text = "ВЫКЛ", Font = Enum.Font.GothamBold, TextSize = 10, TextColor3 = COL.textDim, AutoButtonColor = true }, autoRow)
	corner(autoBtn, 8)
	local function refreshAutoBtn()
		if tempAuto then
			autoBtn.Text = "ВКЛ"
			autoBtn.BackgroundColor3 = Color3.fromRGB(30, 98, 74)
			autoBtn.TextColor3 = COL.green
		else
			autoBtn.Text = "ВЫКЛ"
			autoBtn.BackgroundColor3 = COL.surface2
			autoBtn.TextColor3 = COL.textDim
		end
	end
	refreshAutoBtn()

	autoBtn.MouseButton1Click:Connect(function()
		tempAuto = not tempAuto
		pcall(refreshAutoBtn)
	end)

	local saveBtn = make("TextButton", {
		Size = UDim2.new(1, 0, 0, 40),
		Position = UDim2.new(0, 0, 0, 286),
		BackgroundColor3 = COL.accent,
		BorderSizePixel = 0,
		Text = "Сохранить и закрыть",
		Font = Enum.Font.GothamBold,
		TextSize = 13,
		TextColor3 = Color3.fromRGB(255, 255, 255),
		AutoButtonColor = true,
	}, sBody)
	corner(saveBtn, 10)
	make("TextLabel", { Size = UDim2.new(1, 0, 0, 44), Position = UDim2.new(0, 0, 0, 340), BackgroundTransparency = 1, Text = "DexAI v1.4 · интерфейс Dex скрыт, но его API и инструменты работают\nСкрипты сохраняются в DexAI/scripts/", Font = Enum.Font.Gotham, TextSize = 10, TextColor3 = COL.muted, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Center }, sBody)

	local function applyFields()
		cfg.api_key = keyBox.Text:gsub("^%s+", ""):gsub("%s+$", "")
		cfg.model = modelBox.Text:gsub("^%s+", ""):gsub("%s+$", "")
		cfg.base_url = urlBox.Text:gsub("^%s+", ""):gsub("%s+$", "")
		if cfg.model == "" then cfg.model = CONFIG_DEFAULTS.model end
		if cfg.base_url == "" then cfg.base_url = CONFIG_DEFAULTS.base_url end
		cfg.auto_run = tempAuto and true or false
	end

	local collapsed = false
	local settingsOpen = false
	local function refreshPages()
		if collapsed then
			statusBar.Visible = false
			chatPage.Visible = false
			settingsPage.Visible = false
		else
			statusBar.Visible = true
			chatPage.Visible = not settingsOpen
			settingsPage.Visible = settingsOpen
		end
	end
	local function setSettingsVisible(v)
		settingsOpen = v
		if v then
			keyBox.Text = cfg.api_key or ""
			modelBox.Text = cfg.model or ""
			urlBox.Text = cfg.base_url or ""
			tempAuto = cfg.auto_run and true or false
			refreshAutoBtn()
		end
		refreshPages()
	end

	settingsBtn.MouseButton1Click:Connect(function()
		local ok, e = pcall(function()
			setSettingsVisible(not settingsOpen)
		end)
		if not ok then uiError("UI: " .. tostring(e)) end
	end)

	saveBtn.MouseButton1Click:Connect(function()
		local ok, e = pcall(function()
			applyFields()
			saveConfig(cfg)
			if modelChip then modelChip.Text = shortModel(cfg.model) end
			setSettingsVisible(false)
			if not running then
				setStatus(Dex and "Готов · Dex скрыт" or "Готов", "ready")
			end
		end)
		if not ok then uiError("Ошибка сохранения настроек: " .. tostring(e)) end
	end)

	collapseBtn.MouseButton1Click:Connect(function()
		local ok, e = pcall(function()
			collapsed = not collapsed
			frame.Size = collapsed and UDim2.new(0, W, 0, 46) or UDim2.new(0, W, 0, H)
			collapseBtn.Text = collapsed and "+" or "–"
			refreshPages()
		end)
		if not ok then uiError("UI: " .. tostring(e)) end
	end)

	newChatBtn.MouseButton1Click:Connect(function()
		local ok, e = pcall(function()
			if running then
				setStatus("Сначала останови агента (■)", "error")
				return
			end
			conversation = nil
			resetChat()
			setStatus(Dex and "Новый чат · Dex скрыт" or "Новый чат", "ready")
		end)
		if not ok then uiError("UI: " .. tostring(e)) end
	end)

	-- Отправка / остановка
	local function setRunningUI(isRunning)
		if isRunning then
			sendBtn.Text = "■"
			sendBtn.BackgroundColor3 = Color3.fromRGB(178, 58, 66)
		else
			sendBtn.Text = "↑"
			sendBtn.BackgroundColor3 = COL.accent
		end
	end

	sendBtn.MouseButton1Click:Connect(function()
		local ok, e = pcall(function()
			if running then
				stopRequested = true
				setStatus("Останавливаю после текущего шага…", "busy")
				return
			end
			local taskText = inputBox.Text:gsub("^%s+", ""):gsub("%s+$", "")
			if taskText == "" then
				setStatus("Введи задачу в поле ввода", "error")
				return
			end
			if not cfg.api_key or cfg.api_key == "" then
				setSettingsVisible(true)
				setStatus("Укажи API-ключ в настройках", "error")
				return
			end
			inputBox.Text = ""
			task.spawn(function()
				runAgent(taskText, cfg)
			end)
		end)
		if not ok then
			uiError("Ошибка запуска: " .. tostring(e))
		end
	end)

	-- Перетаскивание за шапку
	local dragging, dragStart, startPos
	header.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			dragStart = input.Position
			startPos = frame.Position
			input.Changed:Connect(function()
				if input.UserInputState == Enum.UserInputState.End then dragging = false end
			end)
		end
	end)
	header.InputChanged:Connect(function(input)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			local delta = input.Position - dragStart
			local sc = uiScale.Scale or 1
			frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X / sc, startPos.Y.Scale, startPos.Y.Offset + delta.Y / sc)
		end
	end)

	-- Подключаем UI к агенту/логу
	ui.addUser = addUserMessage
	ui.addAssistant = addAssistantMessage
	ui.addTool = addToolCall
	ui.addSystem = addSystemMessage
	ui.addError = addErrorMessage
	ui.resetChat = resetChat
	ui.setRunning = setRunningUI
	ui.updateModel = function(m)
		if modelChip then modelChip.Text = shortModel(m) end
	end

	resetChat()
	if #pendingLogs > 0 then
		for _, line in ipairs(pendingLogs) do addSystemMessage(line) end
		pendingLogs = {}
	end
	scrollToBottom()
	return gui
end

--===========================================================================
-- Запуск
--===========================================================================
currentCfg = loadConfig()
buildUI(currentCfg)
setStatus("Загрузка Dex…", "busy")

task.spawn(function()
	task.wait(0.2)
	loadDex()
end)

-- Публичный API для других скриптов
local publicAPI = {
	ask = function(userTask, opts)
		if opts and type(opts) == "table" then
			for k, v in pairs(opts) do
				if currentCfg[k] ~= nil then currentCfg[k] = v end
			end
		end
		if not (opts and opts.api_key) and (not currentCfg.api_key or currentCfg.api_key == "") then
			return false, "Не задан API-ключ. Введи его в ⚙ Настройки или задай getgenv().DexAI_CONFIG = {api_key='...'}."
		end
		return runAgent(userTask, currentCfg)
	end,
	runSaved = runSavedByName,
	getSavedScripts = function() return savedScripts end,
	tools = ToolImpl,
	getDex = function() return Dex end,
	config = currentCfg,
	version = "1.4",
}
if getgenv then getgenv().DexAI = publicAPI end
