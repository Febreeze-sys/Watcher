-- ═══════════════════════════════════════════════════════════════
--  Technified Watcher · https://technified.xyz
-- ═══════════════════════════════════════════════════════════════
--
-- Place in ServerScriptService as a Script.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")

local Watcher = require(ReplicatedStorage.Watcher)

Watcher.init({
	webhookUrl = "https://discord.com/api/webhooks/REPLACE_ME",
	environment = "production",
	release = "v0.1.0",
	tags = { service = "main-game" },
})

-- Manually capture
local ok, err = pcall(function()
	error("something broke")
end)
if not ok then
	Watcher.captureException(err)
end

-- Wrap a risky callback
Players.PlayerAdded:Connect(Watcher.wrap(function(player)
	-- any error in here is reported automatically
	print("welcome", player.Name)
end))
