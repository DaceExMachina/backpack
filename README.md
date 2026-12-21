# Backpack

A menu bar 🎒 for working on the move. Start a 1 or 2 hour Backpack mode session, close the lid, put the Mac in your bag, and whatever you left running (a build, a download, a coding agent) keeps going over your phone's hotspot. When the session ends, the Mac goes back to sleep on its own.

## Why it exists

A MacBook sleeps when you close the lid unless a monitor is plugged in. Keeping it awake in a bag is easy. The trouble is that a bag traps heat, and a Mac that never sleeps can run its battery flat.

[Amphetamine](https://apps.apple.com/app/id937984704) is great at keeping a Mac awake, lid closed included, and it can end a session on low battery. Backpack is the harm reduction, built only for the bag:

- **It stops when the Mac gets hot.** macOS reports how hot the Mac is running. Backpack ends the session as soon as that reaches `critical`, or stays at `serious` for 3 minutes.
- **It puts the Mac to sleep when the session ends.** Turning sleep back on doesn't sleep a Mac whose lid is already shut, so Backpack sleeps it on purpose.
- **It handles the Wi-Fi.** Starting a session joins your phone's hotspot. Opening the lid switches back to a known network nearby.

## What it does

**Starting a session**
- Joins your hotspot first, or starts right away if you're already on it.
- If it can't join, it warns you and doesn't start, so you never end up offline in a bag.
- Set the hotspot under "Choose hotspot…" in the menu. It has to be a network this Mac has joined before.

**During a session**
- Keeps the Mac awake with the lid closed.
- Ends early when:
  - the Mac is running `critical`, or `serious` for 3 minutes straight
  - the battery is at 10% or below and not charging
- When a session ends with the lid shut and no external display, it puts the Mac to sleep.

**At home, on a charger**
- "Stay awake while lid is closed" keeps the Mac awake with the lid shut for as long as it's plugged in. No timer, and it leaves the Wi-Fi alone.
- Unplugging ends it, and if the lid is shut, the Mac goes to sleep, so you can pull the cable and pack it.
- The heat limits still apply.

**Getting back to normal Wi-Fi**
- When you open the lid, or pick "Stop and re-enable sleep", it looks for another saved network and joins the strongest one.
- With none in range, it stays on the hotspot.
- It only joins saved, password-protected networks. Never an open one.

**If something goes wrong**
- If the app crashes mid-session, a watchdog turns sleep back on within a few seconds.
- Each session is logged to `~/Library/Logs/backpack.log`.

Running a coding agent while it's in your bag? [AGENT-GUIDE.md](AGENT-GUIDE.md) has a short section to add to its instructions, so it eases off before heat or battery ends the session.

## A note on Wi-Fi

Backpack joins networks with the password macOS already has saved, so you never type one in. That uses Apple's private CoreWiFi framework, so a macOS update could break it. If it does, Backpack warns that it can't join.

## Requirements

- macOS 14 or later
- The Swift toolchain (Xcode or its Command Line Tools) to build it
- Tested on an Apple silicon MacBook

## Setup (once)

```
sudo install -m 440 sudoers /etc/sudoers.d/backpack && sudo visudo -c
./build
```

- The first line lets Backpack turn lid-closed sleep off and on without asking for your password. It allows nothing else.
- `./build` builds the app and adds it as a login item so it starts with your Mac.

## Uninstall

```
launchctl bootout gui/$(id -u)/local.backpack
rm ~/Library/LaunchAgents/local.backpack.plist
sudo rm /etc/sudoers.d/backpack
```

Then delete this folder.
