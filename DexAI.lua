--[[
	DexAI v1.1 — автономный ИИ-агент, управляющий Dex (Dex REContinued)

	Что делает:
	  1. Загружает Dex (out.lua) и захватывает его объект Main (getgenv().Dex).
	     Оригинальный out.lua не возвращает Main, поэтому к исходнику добавляется "return Main".
	  2. Даёт ИИ (OpenAI-совместимый API: DeepSeek / OpenRouter / OpenAI и т.п.) инструменты
	     для исследования игры через Dex: дерево объектов, свойства, скрипты, декомпиляция,
	     поиск ремоутов, выполнение кода.
	  3. Ты вводишь задачу ("автофарм монет" и т.п.) -> агент сам исследует игру,
	     пишет готовый Luau-скрипт, сохраняет его в DexAI/scripts/<name>.lua и (опционально) запускает.

	Использование:
	  Вставь этот файл в исполнитель (Delta, Arceus X, Hydrogen, Codex и т.д.) или:
	    loadstring(game:HttpGet("<ссылка на DexAI.lua>"))()
	  В открывшемся окне введи API-ключ, модель, задачу и нажми "Запустить".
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
	max_steps = 30,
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
local logLabel = nil
local logFrameRef = nil
local statusLabel = nil
local pendingLogs = {}
local currentCfg = nil
local savedScripts = (getgenv and getgenv().DexAI_SavedScripts) or {}
if getgenv then getgenv().DexAI_SavedScripts = savedScripts end

local function log(msg)
	local line = "[DexAI] " .. tostring(msg)
	if logLabel then
		local old = logLabel.Text
		if #old > 14000 then old = old:sub(#old - 10000) end
		logLabel.Text = (old == "" and line or (old .. "\n" .. line))
		if logFrameRef then
			task.defer(function()
				pcall(function()
					logFrameRef.CanvasPosition = Vector2.new(0, math.max(0, logLabel.AbsoluteSize.Y))
				end)
			end)
		end
	else
		pendingLogs[#pendingLogs + 1] = line
		if #pendingLogs > 500 then table.remove(pendingLogs, 1) end
	end
	if rconsoleprint then pcall(rconsoleprint, line .. "\n") end
end

local function setStatus(text)
	if statusLabel then statusLabel.Text = text end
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
		-- ВАЖНО: out.lua заканчивается на Main.Init() и НЕ возвращает Main.
		-- Добавляем return Main, чтобы получить объект Dex наружу.
		local fn, cerr = loadstring(src .. "\nreturn Main\n")
		if not fn then error("loadstring Dex: " .. tostring(cerr)) end
		return fn()
	end)

	if ok and type(res) == "table" then
		Dex = res
		if getgenv then getgenv().Dex = res end
		pcall(function() _G.Dex = res end)
		log("Dex " .. tostring(res.Version or "") .. " загружен, объект доступен как getgenv().Dex")
	else
		log("Ошибка загрузки Dex: " .. tostring(res) .. " (инструменты продолжат работать без API-дампов Dex)")
	end
	dexLoaded = true
	setStatus(dexLoaded and (Dex and "Dex загружен. Введи задачу и нажми Запустить." or "Dex не загрузился, но агент работает.") or "Загрузка Dex...")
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
	if ok then return "Скрипт открыт в окне Dex: " .. getPath(obj) end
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
	toolDef("dex_view_script", "Открыть скрипт в окне Dex для просмотра пользователем.",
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
- You have limited steps: be decisive and efficient. Do not repeat identical calls. Keep outputs small.
- When done: call save_script with a clear file name (e.g. "autofarm_coins") and the FULL final code, then reply with a short summary in the user's language (what it does, how to use/stop it).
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
local function runAgent(userTask, opts)
	if running then return false, "Агент уже работает" end
	local cfg = opts or currentCfg
	if not cfg.api_key or cfg.api_key == "" then
		log("Не задан API key (поле API key или DexAI/config.json)")
		return false, "no api key"
	end
	if not userTask or userTask == "" then
		log("Пустая задача")
		return false, "empty task"
	end
	running = true
	stopRequested = false
	setStatus("Агент работает...")

	local messages = {
		{ role = "system", content = SYSTEM_PROMPT },
		{ role = "user", content = "TASK:\n" .. userTask },
	}
	local lastSaved = nil
	local ok, err = pcall(function()
		local maxSteps = tonumber(cfg.max_steps) or 30
		for step = 1, maxSteps do
			if stopRequested then
				log("Остановлено пользователем (шаг " .. tostring(step) .. ")")
				break
			end
			setStatus("Шаг " .. tostring(step) .. "/" .. tostring(maxSteps) .. ": запрос к LLM...")
			local data, lerr = callLLM(messages, TOOLS, cfg)
			if not data then error("LLM: " .. tostring(lerr)) end
			local choice = data.choices[1]
			local msg = choice.message or {}
			local cleanMsg = { role = "assistant", content = msg.content or "" }
			if msg.tool_calls then cleanMsg.tool_calls = msg.tool_calls end
			messages[#messages + 1] = cleanMsg

			if msg.content and msg.content ~= "" then
				log("AI: " .. tostring(msg.content):sub(1, 500))
			end

			local tcs = msg.tool_calls
			if not tcs or #tcs == 0 then
				break
			end

			for _, tc in ipairs(tcs) do
				if stopRequested then break end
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

				local okr, res = pcall(callTool, fname, args, cfg)
				local result = okr and tostring(res) or ("Ошибка инструмента: " .. tostring(res))
				if #result > 12000 then result = result:sub(1, 12000) .. "\n...[truncated]" end

				if fname == "save_script" and okr then
					local nm = tostring(args.name or "script")
					if not nm:lower():match("%.lua$") then nm = nm .. ".lua" end
					nm = nm:gsub("[\\/:%*%?\"<>|]", "_")
					lastSaved = nm
				end
				log("-> " .. tostring(fname) .. " (" .. tostring(#result) .. " симв.)")
				messages[#messages + 1] = {
					role = "tool",
					tool_call_id = tc.id or "",
					content = result,
				}
			end
			task.wait(0.2)
		end

		if lastSaved then
			log("Готово. Скрипт сохранён: " .. tostring(lastSaved))
		end
	end)

	if not ok then
		log("Ошибка агента: " .. tostring(err))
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
	setStatus(lastSaved and ("Готово: " .. tostring(lastSaved)) or "Готово")
	return ok, ok and lastSaved or err
end

--===========================================================================
-- GUI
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

	local W, H = 320, 430
	local frame = make("Frame", {
		Name = "Main",
		Size = UDim2.new(0, W, 0, H),
		Position = UDim2.new(0, 8, 0, 36),
		BackgroundColor3 = Color3.fromRGB(20, 22, 27),
		BorderSizePixel = 0,
		Active = true,
		ClipsDescendants = true,
	}, gui)
	make("UICorner", { CornerRadius = UDim.new(0, 12) }, frame)
	make("UIStroke", { Color = Color3.fromRGB(52, 58, 72), Thickness = 1 }, frame)

	-- адаптивный масштаб под маленькие экраны
	local vp = Vector2.new(800, 450)
	pcall(function()
		local cam = workspace.CurrentCamera
		if cam then vp = cam.ViewportSize end
	end)
	local uiScale = make("UIScale", {}, frame)
	uiScale.Scale = math.clamp(math.min((vp.X - 16) / W, (vp.Y - 70) / H), 0.55, 1)

	-- Шапка
	local titleBar = make("Frame", {
		Size = UDim2.new(1, 0, 0, 40),
		BackgroundColor3 = Color3.fromRGB(26, 29, 36),
		BorderSizePixel = 0,
	}, frame)
	local dot = make("Frame", {
		Size = UDim2.new(0, 7, 0, 7),
		Position = UDim2.new(0, 12, 0, 16),
		BackgroundColor3 = Color3.fromRGB(74, 222, 128),
		BorderSizePixel = 0,
	}, titleBar)
	make("UICorner", { CornerRadius = UDim.new(1, 0) }, dot)
	make("TextLabel", {
		Size = UDim2.new(0, 180, 0, 18),
		Position = UDim2.new(0, 26, 0, 4),
		BackgroundTransparency = 1,
		Text = "DexAI",
		TextColor3 = Color3.fromRGB(245, 247, 250),
		TextXAlignment = Enum.TextXAlignment.Left,
		Font = Enum.Font.GothamBold,
		TextSize = 15,
	}, titleBar)
	make("TextLabel", {
		Size = UDim2.new(0, 180, 0, 12),
		Position = UDim2.new(0, 26, 0, 21),
		BackgroundTransparency = 1,
		Text = "Dex agent for Roblox",
		TextColor3 = Color3.fromRGB(126, 136, 154),
		TextXAlignment = Enum.TextXAlignment.Left,
		Font = Enum.Font.Gotham,
		TextSize = 10,
	}, titleBar)

	local collapseBtn = make("TextButton", {
		Size = UDim2.new(0, 28, 0, 24),
		Position = UDim2.new(1, -36, 0, 8),
		BackgroundColor3 = Color3.fromRGB(38, 43, 54),
		BorderSizePixel = 0,
		Text = "–",
		TextColor3 = Color3.fromRGB(220, 226, 235),
		Font = Enum.Font.GothamBold,
		TextSize = 15,
		AutoButtonColor = true,
	}, titleBar)
	make("UICorner", { CornerRadius = UDim.new(0, 7) }, collapseBtn)

	local body = make("Frame", {
		Size = UDim2.new(1, -20, 1, -50),
		Position = UDim2.new(0, 10, 0, 40),
		BackgroundTransparency = 1,
	}, frame)

	local function label(text, y)
		return make("TextLabel", {
			Size = UDim2.new(1, 0, 0, 12),
			Position = UDim2.new(0, 0, 0, y),
			BackgroundTransparency = 1,
			Text = text,
			TextColor3 = Color3.fromRGB(132, 141, 158),
			TextXAlignment = Enum.TextXAlignment.Left,
			Font = Enum.Font.Gotham,
			TextSize = 10,
		}, body)
	end

	local function input(placeholder, y, height, text, wrapped)
		local tb = make("TextBox", {
			Size = UDim2.new(1, 0, 0, height),
			Position = UDim2.new(0, 0, 0, y),
			BackgroundColor3 = Color3.fromRGB(12, 14, 18),
			BorderSizePixel = 0,
			Text = text or "",
			PlaceholderText = placeholder,
			PlaceholderColor3 = Color3.fromRGB(92, 101, 118),
			TextColor3 = Color3.fromRGB(240, 243, 247),
			TextSize = 13,
			Font = Enum.Font.Gotham,
			TextWrapped = wrapped == true,
			ClearTextOnFocus = false,
			TextXAlignment = Enum.TextXAlignment.Left,
			TextYAlignment = wrapped and Enum.TextYAlignment.Top or Enum.TextYAlignment.Center,
			MultiLine = wrapped == true,
		}, body)
		make("UICorner", { CornerRadius = UDim.new(0, 7) }, tb)
		make("UIStroke", { Color = Color3.fromRGB(44, 50, 62), Thickness = 1 }, tb)
		make("UIPadding", {
			PaddingLeft = UDim.new(0, 8),
			PaddingRight = UDim.new(0, 8),
			PaddingTop = UDim.new(0, wrapped and 6 or 0),
		}, tb)
		return tb
	end

	label("Задача для ИИ", 0)
	local taskBox = input("Например: автофарм монет, авто-сбор наград...", 13, 46, "", true)

	label("API ключ (хранится только в меню)", 65)
	local keyBox = input("Вставь API-ключ...", 78, 28, cfg.api_key, false)

	label("Модель", 112)
	local modelBox = input("model", 124, 26, cfg.model, false)

	label("Base URL", 156)
	local urlBox = input("https://api.aimlapi.com/v1", 168, 26, cfg.base_url, false)

	local function button(text, xScale, xOff, wScale, wOff, bg)
		local b = make("TextButton", {
			Size = UDim2.new(wScale, wOff, 0, 30),
			Position = UDim2.new(xScale, xOff, 0, 202),
			BackgroundColor3 = bg,
			BorderSizePixel = 0,
			Text = text,
			TextColor3 = Color3.fromRGB(245, 247, 250),
			Font = Enum.Font.GothamBold,
			TextSize = 12,
			AutoButtonColor = true,
		}, body)
		make("UICorner", { CornerRadius = UDim.new(0, 8) }, b)
		return b
	end

	local autoBtn = button("Авто: " .. (cfg.auto_run and "ВКЛ" or "ВЫКЛ"), 0, 0, 0.30, -2,
		cfg.auto_run and Color3.fromRGB(37, 110, 82) or Color3.fromRGB(38, 43, 54))
	local startBtn = button("Запустить", 0.30, 1, 0.36, -2, Color3.fromRGB(37, 150, 98))
	local stopBtn = button("Стоп", 0.68, 2, 0.32, -2, Color3.fromRGB(155, 58, 58))

	local status = make("TextLabel", {
		Size = UDim2.new(1, 0, 0, 14),
		Position = UDim2.new(0, 0, 0, 239),
		BackgroundTransparency = 1,
		Text = "Загрузка Dex...",
		TextColor3 = Color3.fromRGB(176, 186, 202),
		TextXAlignment = Enum.TextXAlignment.Left,
		Font = Enum.Font.Gotham,
		TextSize = 11,
	}, body)
	statusLabel = status

	local logFrame = make("ScrollingFrame", {
		Size = UDim2.new(1, 0, 1, -256),
		Position = UDim2.new(0, 0, 0, 256),
		BackgroundColor3 = Color3.fromRGB(10, 12, 16),
		BorderSizePixel = 0,
		CanvasSize = UDim2.new(0, 0, 0, 0),
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
		ScrollBarThickness = 3,
		ScrollBarImageColor3 = Color3.fromRGB(70, 80, 95),
		ScrollingDirection = Enum.ScrollingDirection.Y,
		ClipsDescendants = true,
	}, body)
	make("UICorner", { CornerRadius = UDim.new(0, 8) }, logFrame)
	make("UIStroke", { Color = Color3.fromRGB(36, 41, 52), Thickness = 1 }, logFrame)

	local lbl = make("TextLabel", {
		Size = UDim2.new(1, -16, 0, 0),
		Position = UDim2.new(0, 8, 0, 6),
		BackgroundTransparency = 1,
		Text = "",
		TextColor3 = Color3.fromRGB(205, 213, 225),
		TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = Enum.TextYAlignment.Top,
		TextWrapped = true,
		AutomaticSize = Enum.AutomaticSize.Y,
		Font = Enum.Font.Code,
		TextSize = 11,
	}, logFrame)
	logLabel = lbl
	logFrameRef = logFrame
	if #pendingLogs > 0 then
		lbl.Text = table.concat(pendingLogs, "\n")
		pendingLogs = {}
	end

	-- Перетаскивание за заголовок
	local dragging, dragStart, startPos
	titleBar.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			dragStart = input.Position
			startPos = frame.Position
			input.Changed:Connect(function()
				if input.UserInputState == Enum.UserInputState.End then dragging = false end
			end)
		end
	end)
	titleBar.InputChanged:Connect(function(input)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			local delta = input.Position - dragStart
			local sc = uiScale.Scale or 1
			frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X / sc, startPos.Y.Scale, startPos.Y.Offset + delta.Y / sc)
		end
	end)

	-- Свернуть/развернуть
	local collapsed = false
	collapseBtn.MouseButton1Click:Connect(function()
		collapsed = not collapsed
		body.Visible = not collapsed
		frame.Size = collapsed and UDim2.new(0, W, 0, 40) or UDim2.new(0, W, 0, H)
		collapseBtn.Text = collapsed and "+" or "–"
	end)

	local function applyFields()
		cfg.api_key = keyBox.Text:gsub("^%s+", ""):gsub("%s+$", "")
		cfg.model = modelBox.Text:gsub("^%s+", ""):gsub("%s+$", "")
		cfg.base_url = urlBox.Text:gsub("^%s+", ""):gsub("%s+$", "")
		if cfg.model == "" then cfg.model = CONFIG_DEFAULTS.model end
		if cfg.base_url == "" then cfg.base_url = CONFIG_DEFAULTS.base_url end
	end

	autoBtn.MouseButton1Click:Connect(function()
		local ok, e = pcall(function()
			cfg.auto_run = not cfg.auto_run
			autoBtn.Text = "Авто: " .. (cfg.auto_run and "ВКЛ" or "ВЫКЛ")
			autoBtn.BackgroundColor3 = cfg.auto_run and Color3.fromRGB(37, 110, 82) or Color3.fromRGB(38, 43, 54)
			applyFields()
			saveConfig(cfg)
		end)
		if not ok then log("Ошибка: " .. tostring(e)) end
	end)

	startBtn.MouseButton1Click:Connect(function()
		local ok, e = pcall(function()
			applyFields()
			saveConfig(cfg)
			local taskText = taskBox.Text:gsub("^%s+", ""):gsub("%s+$", "")
			if taskText == "" then
				log("Введи задачу в поле «Задача для ИИ».")
				return
			end
			if running then
				log("Агент уже работает — дождись завершения или нажми Стоп.")
				return
			end
			if not cfg.api_key or cfg.api_key == "" then
				log("Укажи API-ключ в поле «API ключ».")
				return
			end
			logLabel.Text = ""
			log("=== Задача: " .. taskText)
			task.spawn(function()
				runAgent(taskText, cfg)
			end)
		end)
		if not ok then log("Ошибка запуска: " .. tostring(e)) end
	end)

	stopBtn.MouseButton1Click:Connect(function()
		if running then
			stopRequested = true
			log("Останавливаю после текущего шага...")
		end
	end)

	return gui
end

--===========================================================================
-- Запуск
--===========================================================================
currentCfg = loadConfig()
buildUI(currentCfg)
setStatus("Загрузка Dex...")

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
			return false, "Не задан API key. Задай getgenv().DexAI_CONFIG = {api_key='...'} или введи в окне DexAI."
		end
		return runAgent(userTask, currentCfg)
	end,
	runSaved = runSavedByName,
	getSavedScripts = function() return savedScripts end,
	tools = ToolImpl,
	getDex = function() return Dex end,
	config = currentCfg,
	version = "1.1",
}
if getgenv then getgenv().DexAI = publicAPI end
log("DexAI загружен (v1.1). Жду загрузку Dex...")
