-- ═══════════════════════════════════════════════════════════════
--  Technified Watcher · https://technified.xyz
-- ═══════════════════════════════════════════════════════════════
--
-- Watcher test: client-side errors.
-- Place as a LocalScript in StarterPlayer > StarterPlayerScripts. Make sure
-- Watcher.init has already been called on the client (in your client
-- "Watcher Init" LocalScript) so the RemoteEvent bridge is connected.
--
-- Expected: each task.spawn block triggers a separate Discord embed with
-- Side="client" and User=<player name> (<userId>).

print("[WatcherTest] client: dispatching error scenarios")

-- 1) plain error()
task.spawn(function()
	task.wait(3)
	error("client test 1: plain error()")
end)

-- 2) attempt to index nil
task.spawn(function()
	task.wait(4)
	local t: any = nil
	print(t.bar)
end)

-- 3) arithmetic on a string
task.spawn(function()
	task.wait(5)
	local s: any = "hello"
	local _ = s + 1
end)

-- 4) assert failure
task.spawn(function()
	task.wait(6)
	assert(false, "client test 4: assertion failed")
end)

-- 5) error inside RenderStepped (one frame only, then disconnect)
task.spawn(function()
	task.wait(7)
	local RunService = game:GetService("RunService")
	local conn: RBXScriptConnection
	conn = RunService.RenderStepped:Connect(function()
		conn:Disconnect()
		error("client test 5: error inside RenderStepped")
	end)
end)

-- 6) error inside UserInputService connection (fires on next keypress)
task.spawn(function()
	task.wait(8)
	local UIS = game:GetService("UserInputService")
	local conn: RBXScriptConnection
	conn = UIS.InputBegan:Connect(function()
		conn:Disconnect()
		error("client test 6: error inside InputBegan (press any key)")
	end)
	print("[WatcherTest] client test 6 armed - press any key to trigger")
end)
