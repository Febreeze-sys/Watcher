-- ═══════════════════════════════════════════════════════════════
--  Technified Watcher · https://technified.xyz
-- ═══════════════════════════════════════════════════════════════
--
-- Watcher test: server-side errors.
-- Place as a Script in ServerScriptService. Run a playtest after Watcher.init
-- has executed (in your "Watcher Init" script).
--
-- Expected: each task.spawn block triggers a separate Discord embed with
-- Side="server". Errors inside one script kill only that thread, not the others.

print("[WatcherTest] server: dispatching error scenarios")

-- 1) plain error()
task.spawn(function()
	task.wait(3)
	error("server test 1: plain error()")
end)

-- 2) attempt to index nil
task.spawn(function()
	task.wait(4)
	local t: any = nil
	print(t.foo) -- runtime error
end)

-- 3) attempt to call a non-function
task.spawn(function()
	task.wait(5)
	local notAFunction: any = 42
	notAFunction() -- runtime error
end)

-- 4) assert failure
task.spawn(function()
	task.wait(6)
	assert(1 == 2, "server test 4: assertion failed (1 == 2)")
end)

-- 5) coroutine error via task.defer
task.defer(function()
	task.wait(7)
	error("server test 5: deferred error")
end)

-- 6) error inside a connection (BindableEvent fired immediately)
task.spawn(function()
	task.wait(8)
	local b = Instance.new("BindableEvent")
	b.Event:Connect(function()
		error("server test 6: error inside event handler")
	end)
	b:Fire()
end)
