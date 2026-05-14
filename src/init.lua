--!strict
-- Watcher: error reporting for Roblox games, sent directly to a Discord webhook.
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

export type Config = {
	webhookUrl: string?,
	environment: string?,
	release: string?,
	tags: { [string]: string }?,
	rateLimitPerMinute: number?,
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
	fingerprintCache = {} :: { [string]: number },
	errorConnection = nil :: RBXScriptConnection?,
	bridge = nil :: RemoteEvent?,
	bridgeConnection = nil :: RBXScriptConnection?,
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
	local now = os.clock()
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
	local now = os.clock()
	local last = state.fingerprintCache[fp]
	if last and (now - last) < window then
		return true
	end
	state.fingerprintCache[fp] = now
	return false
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

local function postToDiscord(event: Event, side: string): boolean
	local cfg = state.config :: Config
	if not cfg.webhookUrl or cfg.webhookUrl == "" then
		warn("[Watcher] no webhookUrl on server, dropping event")
		return false
	end
	local payload = {
		username = cfg.username or DEFAULTS.username,
		embeds = { buildEmbed(event, side) },
	}
	local ok, err = pcall(function()
		HttpService:PostAsync(
			cfg.webhookUrl :: string,
			HttpService:JSONEncode(payload),
			Enum.HttpContentType.ApplicationJson
		)
	end)
	if not ok then
		warn("[Watcher] failed to send: " .. tostring(err))
		return false
	end
	return true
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
		local event: Event = {
			message = typeof(raw.message) == "string" and raw.message or tostring(raw.message),
			stack = typeof(raw.stack) == "string" and raw.stack or nil,
			scriptName = typeof(raw.scriptName) == "string" and raw.scriptName or nil,
			level = typeof(raw.level) == "string" and raw.level or nil,
			tags = typeof(raw.tags) == "table" and raw.tags or nil,
			extra = typeof(raw.extra) == "table" and raw.extra or nil,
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
	state.initialized = false
	state.config = nil
	state.bridge = nil
end

return Watcher
