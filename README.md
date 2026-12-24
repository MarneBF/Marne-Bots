# MARNE-Bots

Bots for Battlefield 1 servers running MARNE. They join like real players and fill up the teams, so you can play a
full round with only a few friends, or alone.

## What the bots do

- Play the objectives: capture and defend flags, arm and defuse the telegraphs in Rush, carry the pigeon in War Pigeons.
- Fight with real weapons, on foot and from vehicles.
- Revive teammates and give out ammo and health.
- Drive tanks and cars, ride along as gunners, fly planes, and use boats, trains, horses and Behemoths.
- Have names and ranks that fit their army, like Lt Smith or Gefr Weber.
- Leave to make room when a real player joins, and come back when they leave.

## Install

1. Copy the `MARNE-Bots` folder into your Battlefield 1 `plugins` folder. If you downloaded a ZIP from GitHub, rename
   the folder inside it to `MARNE-Bots` first.
2. Open `plugins\modlist.txt` and add a line that says `MARNE-Bots`.
3. Start your MARNE server and join it. The bots arrive about ten seconds after the map has loaded.

Only the server needs the plugin. Players who join don't need to install anything.

Running the server with `-Server.InstancePath`? Then the plugin goes in the `plugins` folder inside that instance
folder instead.

Always use the latest MARNE DLL. New bot features need it.

## Modes

| Mode | Mode name |
|---|---|
| Conquest | `Conquest0` |
| Operations | `Breakthrough0`, `BreakthroughLarge0` |
| Rush | `Rush0` |
| Frontlines | `TugOfWar0` |
| Domination | `Domination0` |
| Team Deathmatch | `TeamDeathMatch0` |
| War Pigeons | `Possession0` |
| Supply Drop | `ZoneControl0` |
| Air Assault | `AirAssault0` |

Pick a mode the map really has.

## Something wrong? Report it

When a bot does something odd, type this in chat right away:

```
!bots report what happened
```

For example: `!bots report tank stuck on the rocks near B`

This saves a file in `plugins\MARNE-Bots\data\` on the server. Send that file along with your message. It tells us your
player name, the map, where you were standing and what the bots around you were doing. Nobody else sees the command in
chat.

`!bots perf` shows how much work the bots are giving the server.

## Chat commands

Type these in chat. Nobody else sees them.

| Command | What it does |
|---|---|
| `!bots report what happened` | Saves a problem report (see above) |
| `!bots perf` | How much work the bots are giving the server |
| `!bots settings` | Lists the settings and their values |
| `!bots set RespawnDelay 3` | Changes a setting. It stays changed after a restart |
| `!bots set amount 20` | Sets how many bots play, right away: missing bots join one by one, extra ones leave one at a time. It stays set for the next maps too. `!bots set amount auto` goes back to the mode's normal size |
| `!bots reset RespawnDelay` | Puts a setting back. `!bots reset all` puts them all back |
| `!bots add 5` | Adds 5 bots until the next map. `!bots add 5 2` adds them to team 2 |
| `!bots kickall` | Removes every bot until the next map |
| `!bots help` | Lists the commands |

At first, everyone can use every command. On a public server, open `Shared\Config.lua` in a text editor and put
your name in `Admins`, e.g. `Admins = { "YourName" },`. Then only the players listed there can change settings or
add and remove bots. Everyone can still send reports.

## Settings

The settings you might want to change, with `!bots set` or in `Shared\Config.lua`:

| Setting | What it does |
|---|---|
| `AutoBotCount` | How many bots join. `auto` (the default) fills the server to the mode's normal size (Conquest 64, Team Deathmatch 24). A number, like `32`, puts that many bots on every map |
| `AutoBotsWaitForHuman` | `true`: bots wait for a real player. `false`: bots start on an empty server |
| `RespawnDelay` | Seconds before a dead bot spawns again |
| `SoldierNames` | `true`: names with a rank that fit the bot's army. `false`: `NamePrefix` and a number |
| `Vehicles` | `false`: bots stay on foot. `Aircraft`, `Boats`, `Behemoths` and `Horses` switch off one kind |
| `Revives` | `false`: bots don't revive anyone |

Settings changed in chat are saved in `plugins\MARNE-Bots\data\settings.txt`, and they win over `Config.lua`.
Delete that file, or use `!bots reset all`, to go back to `Config.lua`'s values.

## Questions

**No bots join.** Check that `MARNE-Bots` is in `modlist.txt`, then wait ten seconds after the map has loaded. Also make
sure you have the latest MARNE DLL.

**The server feels slow.** Type `!bots perf`, then lower the bot amount, e.g. `!bots set amount 32`.

**I want to see everything the bots do.** Set `DebugLog = true`. The MARNE log, in
`%LOCALAPPDATA%\Dispatch\MARNE\logs\`, then lists every bot decision. This is meant for developers, and the log gets
very long.

## Credits

- **[Tonga-Bots](https://github.com/MarneBF/TONGA-Bots)**: the Battlefield V bots this plugin takes its walking and chat
  commands from.
- **[MARNE](https://marne.io)**: the server platform the bots run on.
