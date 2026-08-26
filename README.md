```
 ██╗    ██╗ █████╗ ████████╗ ██████╗██╗  ██╗███████╗██████╗
 ██║    ██║██╔══██╗╚══██╔══╝██╔════╝██║  ██║██╔════╝██╔══██╗
 ██║ █╗ ██║███████║   ██║   ██║     ███████║█████╗  ██████╔╝
 ██║███╗██║██╔══██║   ██║   ██║     ██╔══██║██╔══╝  ██╔══██╗
 ╚███╔███╔╝██║  ██║   ██║   ╚██████╗██║  ██║███████╗██║  ██║
  ╚══╝╚══╝ ╚═╝  ╚═╝   ╚═╝    ╚═════╝╚═╝  ╚═╝╚══════╝╚═╝  ╚═╝
```

# Technified Watcher

**Error reporting for Roblox games.** Captures unhandled errors on the server and the client and posts them to a Discord webhook as formatted embeds.

<sub>By [Technified](https://technified.xyz) · [technified.xyz](https://technified.xyz)</sub>

There is no backend service to run. The SDK ships as a single Luau module. Client errors are forwarded to the server through an internal RemoteEvent because Roblox only allows outbound HTTP from the server.

## What you get

Unhandled errors via `ScriptContext.Error` on both sides, manual `captureException` and `captureMessage`, a `wrap` helper for risky callbacks, per-minute rate limiting, and fingerprint based dedupe so the same error firing every frame does not flood your channel.

Each Discord embed includes the message, stack trace, the script path that raised it, `PlaceId`, `PlaceVersion`, `JobId`, the side (server or client), the environment, the release string, your tags, and the player when the error came from the client.

## Install

This is a [Rojo](https://rojo.space) project. Build it once:

```sh
rojo build -o Watcher.rbxm
```

Drop `Watcher.rbxm` into `ReplicatedStorage`, or use `rojo serve` to sync live.

The project file mounts the module at `ReplicatedStorage.Watcher`.

`HttpService.HttpEnabled` must be on (Game Settings, Security).

## Usage

You need to call `Watcher.init` on both sides. The server call needs the webhook URL. The client call sets up the RemoteEvent bridge.

Server script in `ServerScriptService`:

```lua
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Watcher = require(ReplicatedStorage.Watcher)

Watcher.init({
    webhookUrl = "https://discord.com/api/webhooks/...",
    environment = "production",
    release = "v0.1.0",
    tags = { service = "main-game" },
})
```

LocalScript in `StarterPlayer.StarterPlayerScripts`:

```lua
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Watcher = require(ReplicatedStorage.Watcher)

Watcher.init({
    environment = "production",
    release = "v0.1.0",
})
```

The `webhookUrl` is ignored on the client. Do not put your webhook URL in client code.

### Manual capture

```lua
local ok, err = pcall(doThing)
if not ok then
    Watcher.captureException(err, { tags = { area = "shop" } })
end
```

### Wrap a callback

Errors raised inside the wrapped function are reported and then re-raised, so existing error handling keeps working.

```lua
Players.PlayerAdded:Connect(Watcher.wrap(function(player)
    -- ...
end))
```

### Attach player context

```lua
Watcher.captureException(err, Watcher.addPlayerContext(player))
```

## Config

| Field | Default | Notes |
|---|---|---|
| `webhookUrl` | required on server | Discord webhook URL. Ignored on client. |
| `environment` | `"unknown"` | e.g. `production`, `staging` |
| `release` | `"unknown"` | game version string |
| `tags` | `{}` | merged into every event |
| `rateLimitPerMinute` | `30` | global hard cap before events are dropped |
| `perPlayerRateLimitPerMinute` | `10` | per-player cap on client-reported events (untrusted RemoteEvent input) |
| `dedupeWindowSeconds` | `60` | suppress same fingerprint within window |
| `captureUnhandled` | `true` | hook `ScriptContext.Error` |
| `username` | `"Watcher"` | webhook display name |

A fingerprint is built from the first line of the error and the originating script. Line numbers and memory addresses are normalized so a flickering error groups as one.

Client errors reach the server over a RemoteEvent, so everything a client sends is treated as untrusted. The message, stack, tags, and extra are size-clamped, `extra` is flattened to scalar values (nested tables are dropped), the level is restricted to a known set, and each player gets an independent per-minute cap so a single exploiter cannot forge oversized alerts or drain the global budget. Player identity (`UserId`/`Name`) is always filled in server-side and cannot be spoofed.

## Examples

`examples/basic_usage.server.lua` shows a typical server setup. `examples/error_tests.server.lua` and `examples/error_tests.client.lua` fire a handful of different error shapes on a timer, useful for verifying that the webhook actually receives events.

## Acknowledgements

The branding, the final safety checks, the Discord rate limit check, and various bug fixes were done with the help of Claude Opus 4.8.

## License

MIT © [Technified](https://technified.xyz)

---

<div align="center">
  <sub>Built by <a href="https://technified.xyz"><b>Technified</b></a> · <a href="https://technified.xyz">technified.xyz</a></sub>
</div>
