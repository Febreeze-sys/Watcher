--!strict
--
--   ██╗    ██╗ █████╗ ████████╗ ██████╗██╗  ██╗███████╗██████╗
--   ██║    ██║██╔══██╗╚══██╔══╝██╔════╝██║  ██║██╔════╝██╔══██╗
--   ██║ █╗ ██║███████║   ██║   ██║     ███████║█████╗  ██████╔╝
--   ██║███╗██║██╔══██║   ██║   ██║     ██╔══██║██╔══╝  ██╔══██╗
--   ╚███╔███╔╝██║  ██║   ██║   ╚██████╗██║  ██║███████╗██║  ██║
--    ╚══╝╚══╝ ╚═╝  ╚═╝   ╚═╝    ╚═════╝╚═╝  ╚═╝╚══════╝╚═╝  ╚═╝
--
--   Technified Watcher — error reporting for Roblox games, sent straight to Discord.
--   https://technified.xyz
--
-- Roblox only allows HTTP requests from the server, so the SDK auto-bridges
-- client events through a RemoteEvent to the server, which is the only side
-- that talks to Discord.
--
-- Server usage (ServerScriptService):
--   local Watcher = require(game:GetService("ReplicatedStorage").Watcher)
--   Watcher.init({ webhookUrl = "https://discord.com/api/webhooks/...", environment = "prod" })
--
-- Client usage (StarterPlayerScripts, LocalScript):
--   local Watcher = require(game:GetService("ReplicatedStorage").Watcher)
--   Watcher.init({ environment = "prod" })  -- webhookUrl ignored on client

local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")
local ScriptContext = game:GetService("ScriptContext")
local Players = game:GetService("Players")

export type Config = {
	webhookUrl: string?,
	environment: string?,
	release: string?,
	tags: { [string]: string }?,
	rateLimitPerMinute: number?,
	perPlayerRateLimitPerMinute: number?,
	dedupeWindowSeconds: number?,
	captureUnhandled: boolean?,
	username: string?,
}

export type Context = {
	tags: { [string]: string }?,
	extra: { [string]: any }?,
	user: { userId: number?, name: string? }?,
	level: string?,
}

type Event = {
	message: string,
	stack: string?,
	scriptName: string?,
	level: string?,
	tags: { [string]: string }?,
	extra: { [string]: any }?,
	user: { userId: number?, name: string? }?,
}

local Watcher = {}

local DEFAULTS = {
	rateLimitPerMinute = 30,
	perPlayerRateLimitPerMinute = 10,
	dedupeWindowSeconds = 60,
	captureUnhandled = true,
	username = "Watcher",
}

local IS_SERVER = RunService:IsServer()
local BRIDGE_NAME = "WatcherBridge"

local state = {
	initialized = false,
	config = nil :: Config?,
	sentTimestamps = {} :: { number },
	playerTimestamps = {} :: { [Player]: { number } },
	fingerprintCache = {} :: { [string]: number },
	errorConnection = nil :: RBXScriptConnection?,
	bridge = nil :: RemoteEvent?,
	bridgeConnection = nil :: RBXScriptConnection?,
	playerRemovingConnection = nil :: RBXScriptConnection?,
}

local LEVEL_COLORS = {
	fatal = 10038562,
	error = 15158332,
	warning = 16098851,
	info = 3447003,
	debug = 9807270,
}

local function fingerprint(message: string, scriptName: string?): string
	local firstLine = string.match(message, "^[^\n]*") or message
	firstLine = string.gsub(firstLine, ":%d+:", ":N:")
	firstLine = string.gsub(firstLine, "0x%x+", "0xN")
	return (scriptName or "?") .. "|" .. firstLine
end

local function withinRateLimit(): boolean
	local cfg = state.config :: Config
	local limit = cfg.rateLimitPerMinute or DEFAULTS.rateLimitPerMinute
	local now = os.time()
	local kept = {}
	for _, t in ipairs(state.sentTimestamps) do
		if now - t < 60 then
			table.insert(kept, t)
		end
	end
	state.sentTimestamps = kept
	if #kept >= limit then
		return false
	end
	table.insert(state.sentTimestamps, now)
	return true
end

local function withinDedupeWindow(fp: string): boolean
	local cfg = state.config :: Config
	local window = cfg.dedupeWindowSeconds or DEFAULTS.dedupeWindowSeconds
	local now = os.time()
	local last = state.fingerprintCache[fp]
	if last and (now - last) < window then
		return true
	end
	state.fingerprintCache[fp] = now
	return false
end

-- Client payloads arrive over a RemoteEvent and are fully untrusted: an
-- exploiter can fire arbitrary tables. Clamp every field so a client cannot
-- forge oversized embeds or stall JSONEncode on a giant/deeply nested table,
-- and cap each player independently so one client cannot drain the global budget.
local MAX_CLIENT_MESSAGE = 500
local MAX_CLIENT_STACK = 2000
local MAX_CLIENT_STRING = 200
local MAX_CLIENT_TAGS = 20
local MAX_CLIENT_EXTRA_KEYS = 30

local function withinPlayerRateLimit(player: Player): boolean
	local cfg = state.config :: Config
	local limit = cfg.perPlayerRateLimitPerMinute or DEFAULTS.perPlayerRateLimitPerMinute
	local now = os.time()
	local kept = {}
	for _, t in ipairs(state.playerTimestamps[player] or {}) do
		if now - t < 60 then
			table.insert(kept, t)
		end
	end
	state.playerTimestamps[player] = kept
	if #kept >= limit then
		return false
	end
	table.insert(kept, now)
	return true
end

local function clampString(value: any, max: number): string?
	if typeof(value) ~= "string" then
		return nil
	end
	if #value > max then
		return string.sub(value, 1, max)
	end
	return value
end

local function sanitizeClientLevel(value: any): string
	if typeof(value) == "string" and LEVEL_COLORS[value] then
		return value
	end
	return "error"
end

local function sanitizeClientTags(raw: any): { [string]: string }?
	if typeof(raw) ~= "table" then
		return nil
	end
	local out: { [string]: string } = {}
	local count = 0
	for k, v in pairs(raw) do
		if count >= MAX_CLIENT_TAGS then
			break
		end
		local key = clampString(k, MAX_CLIENT_STRING)
		local val = clampString(v, MAX_CLIENT_STRING)
		if key and val then
			out[key] = val
			count += 1
		end
	end
	if next(out) == nil then
		return nil
	end
	return out
end

-- Keep only a shallow map of scalar values; nested tables are dropped so a
-- client cannot send a deeply nested structure to stall JSONEncode.
local function sanitizeClientExtra(raw: any): { [string]: any }?
	if typeof(raw) ~= "table" then
		return nil
	end
	local out: { [string]: any } = {}
	local count = 0
	for k, v in pairs(raw) do
		if count >= MAX_CLIENT_EXTRA_KEYS then
			break
		end
		if typeof(k) == "string" then
			local t = typeof(v)
			if t == "string" then
				out[k] = clampString(v, MAX_CLIENT_STRING)
				count += 1
			elseif t == "number" or t == "boolean" then
				out[k] = v
				count += 1
			end
		end
	end
	if next(out) == nil then
		return nil
	end
	return out
end

local function truncate(text: string, max: number): string
	if #text <= max then
		return text
	end
	return string.sub(text, 1, max - 3) .. "..."
end

local function buildEmbed(event: Event, side: string): { [string]: any }
	local cfg = state.config :: Config
	local level = event.level or "error"

	local fields = {
		{ name = "Environment", value = cfg.environment or "unknown", inline = true },
		{ name = "Release", value = cfg.release or "unknown", inline = true },
		{ name = "Side", value = side, inline = true },
		{ name = "PlaceId", value = tostring(game.PlaceId), inline = true },
		{ name = "PlaceVersion", value = tostring(game.PlaceVersion), inline = true },
		{ name = "JobId", value = game.JobId ~= "" and game.JobId or "(studio)", inline = true },
	}

	if event.scriptName then
		table.insert(fields, { name = "Script", value = truncate(event.scriptName, 1024), inline = false })
	end

	if event.stack and #event.stack > 0 then
		table.insert(fields, {
			name = "Stack",
			value = "```\n" .. truncate(event.stack, 1000) .. "\n```",
			inline = false,
		})
	end

	local mergedTags: { [string]: string } = {}
	if cfg.tags then
		for k, v in pairs(cfg.tags) do
			mergedTags[k] = v
		end
	end
	if event.tags then
		for k, v in pairs(event.tags) do
			mergedTags[k] = v
		end
	end
	local tagPairs = {}
	for k, v in pairs(mergedTags) do
		table.insert(tagPairs, string.format("`%s`=`%s`", k, v))
	end
	if #tagPairs > 0 then
		table.insert(fields, { name = "Tags", value = truncate(table.concat(tagPairs, " "), 1024), inline = false })
	end

	if event.user then
		local u = event.user
		local label = (u.name or "?") .. (u.userId and (" (" .. tostring(u.userId) .. ")") or "")
		table.insert(fields, { name = "User", value = label, inline = true })
	end

	if event.extra then
		local ok, encoded = pcall(HttpService.JSONEncode, HttpService, event.extra)
		if ok then
			table.insert(fields, {
				name = "Extra",
				value = "```json\n" .. truncate(encoded, 1000) .. "\n```",
				inline = false,
			})
		end
	end

	return {
		title = truncate(event.message, 256),
		color = LEVEL_COLORS[level] or LEVEL_COLORS.error,
		timestamp = DateTime.now():ToIsoDate(),
		fields = fields,
		footer = { text = "Watcher" },
	}
end

local MAX_SEND_ATTEMPTS = 3

local function postToDiscord(event: Event, side: string): boolean
	local cfg = state.config :: Config
	if not cfg.webhookUrl or cfg.webhookUrl == "" then
		warn("[Watcher] no webhookUrl on server, dropping event")
		return false
	end
	local body = HttpService:JSONEncode({
		username = cfg.username or DEFAULTS.username,
		embeds = { buildEmbed(event, side) },
	})

	-- Discord rate-limits webhooks (HTTP 429) and can return transient 5xx.
	-- Use RequestAsync so we can read the status code and honor Retry-After
	-- instead of blindly dropping the event the way PostAsync would.
	for attempt = 1, MAX_SEND_ATTEMPTS do
		local ok, response = pcall(function()
			return HttpService:RequestAsync({
				Url = cfg.webhookUrl :: string,
				Method = "POST",
				Headers = { ["Content-Type"] = "application/json" },
				Body = body,
			})
		end)

		if not ok then
			-- Transport failure (e.g. HttpService disabled); retrying won't help.
			warn("[Watcher] failed to send: " .. tostring(response))
			return false
		end

		local res = response :: any
		if res.Success then
			return true
		end

		local status = tonumber(res.StatusCode) or 0
		local retryable = status == 429 or status >= 500
		if retryable and attempt < MAX_SEND_ATTEMPTS then
			local headers = res.Headers or {}
			local backoff = tonumber(headers["retry-after"]) or (2 ^ (attempt - 1))
			task.wait(math.clamp(backoff, 0, 30))
		else
			warn(string.format("[Watcher] webhook rejected event (HTTP %d), dropping", status))
			return false
		end
	end

	return false
end

-- Common dispatch: filters then routes to discord (server) or remote (client).
local function dispatch(event: Event): boolean
	if not state.initialized then
		warn("[Watcher] not initialized, dropping event")
		return false
	end
	local fp = fingerprint(event.message, event.scriptName)
	if withinDedupeWindow(fp) then
		return false
	end
	if not withinRateLimit() then
		return false
	end

	if IS_SERVER then
		return postToDiscord(event, "server")
	else
		local bridge = state.bridge
		if not bridge then
			warn("[Watcher] no server bridge available, dropping event")
			return false
		end
		bridge:FireServer(event)
		return true
	end
end

local function getOrCreateBridge(): RemoteEvent
	local existing = script:FindFirstChild(BRIDGE_NAME)
	if existing and existing:IsA("RemoteEvent") then
		return existing
	end
	local ev = Instance.new("RemoteEvent")
	ev.Name = BRIDGE_NAME
	ev.Parent = script
	return ev
end

local function setupServerBridge()
	local bridge = getOrCreateBridge()
	state.bridge = bridge
	state.bridgeConnection = bridge.OnServerEvent:Connect(function(player: Player, raw: any)
		if typeof(raw) ~= "table" then
			return
		end
		-- Per-player cap first: one exploiter cannot drain the shared global budget.
		if not withinPlayerRateLimit(player) then
			return
		end
		-- Everything below is attacker-controlled; clamp before we build the embed.
		local message = clampString(raw.message, MAX_CLIENT_MESSAGE)
		if not message then
			return
		end
		local event: Event = {
			message = message,
			stack = clampString(raw.stack, MAX_CLIENT_STACK),
			scriptName = clampString(raw.scriptName, MAX_CLIENT_STRING),
			level = sanitizeClientLevel(raw.level),
			tags = sanitizeClientTags(raw.tags),
			extra = sanitizeClientExtra(raw.extra),
			user = { userId = player.UserId, name = player.Name },
		}
		-- Server-side filter on top of client filter (cross-server dedupe + rate-limit).
		local fp = fingerprint(event.message, event.scriptName)
		if withinDedupeWindow(fp) then
			return
		end
		if not withinRateLimit() then
			return
		end
		postToDiscord(event, "client")
	end)

	state.playerRemovingConnection = Players.PlayerRemoving:Connect(function(player: Player)
		state.playerTimestamps[player] = nil
	end)
end

local function setupClientBridge()
	local bridge = script:WaitForChild(BRIDGE_NAME, 10)
	if not bridge or not bridge:IsA("RemoteEvent") then
		warn("[Watcher] client could not find server bridge (RemoteEvent). Did you call Watcher.init on the server?")
		return
	end
	state.bridge = bridge
end

function Watcher.init(config: Config)
	assert(typeof(config) == "table", "Watcher.init: config table required")

	if state.initialized then
		warn("[Watcher] already initialized")
		return
	end

	if IS_SERVER then
		assert(
			typeof(config.webhookUrl) == "string" and #config.webhookUrl > 0,
			"Watcher.init (server): webhookUrl required"
		)
	end

	state.config = config
	state.initialized = true

	if IS_SERVER then
		setupServerBridge()
	else
		setupClientBridge()
	end

	local captureUnhandled = config.captureUnhandled
	if captureUnhandled == nil then
		captureUnhandled = DEFAULTS.captureUnhandled
	end

	if captureUnhandled then
		state.errorConnection = ScriptContext.Error:Connect(function(message: string, stack: string, sourceScript: Instance?)
			local scriptName: string? = nil
			if sourceScript then
				scriptName = sourceScript:GetFullName()
			end
			dispatch({
				message = message,
				stack = stack,
				scriptName = scriptName,
				level = "error",
			})
		end)
	end
end

function Watcher.captureException(err: any, ctx: Context?, stack: string?, scriptName: string?): boolean
	local message = typeof(err) == "string" and err or tostring(err)
	local effectiveStack = stack or debug.traceback(nil, 2)
	local event: Event = {
		message = message,
		stack = effectiveStack,
		scriptName = scriptName,
		level = ctx and ctx.level or "error",
		tags = ctx and ctx.tags or nil,
		extra = ctx and ctx.extra or nil,
		user = ctx and ctx.user or nil,
	}
	return dispatch(event)
end

function Watcher.captureMessage(message: string, level: string?, ctx: Context?): boolean
	local event: Event = {
		message = message,
		stack = debug.traceback(nil, 2),
		scriptName = nil,
		level = level or (ctx and ctx.level) or "info",
		tags = ctx and ctx.tags or nil,
		extra = ctx and ctx.extra or nil,
		user = ctx and ctx.user or nil,
	}
	return dispatch(event)
end

function Watcher.wrap<T...>(fn: (T...) -> ...any): (T...) -> ...any
	return function(...)
		local args = table.pack(...)
		local results = table.pack(xpcall(function()
			return fn(table.unpack(args, 1, args.n))
		end, function(err)
			Watcher.captureException(err, nil, debug.traceback(nil, 2), nil)
			return err
		end))
		if results[1] then
			return table.unpack(results, 2, results.n)
		else
			error(results[2], 2)
		end
	end
end

function Watcher.addPlayerContext(player: Player): Context
	return {
		user = { userId = player.UserId, name = player.Name },
	}
end

function Watcher.shutdown()
	if state.errorConnection then
		state.errorConnection:Disconnect()
		state.errorConnection = nil
	end
	if state.bridgeConnection then
		state.bridgeConnection:Disconnect()
		state.bridgeConnection = nil
	end
	if state.playerRemovingConnection then
		state.playerRemovingConnection:Disconnect()
		state.playerRemovingConnection = nil
	end
	state.playerTimestamps = {}
	state.initialized = false
	state.config = nil
	state.bridge = nil
end

return Watcher
