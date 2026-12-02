# Backpack

A menu bar 🎒 that keeps the Mac awake with the lid closed for 1 or 2 hours, then hands sleep back.
It ends the session early and sleeps the Mac (if the lid is shut and no external display is connected) when:
- macOS reports thermal state `critical`, or `serious` for 3 minutes straight
- the battery is at 10% or below and not charging

Starting a session joins your hotspot first. Set its name under "Choose hotspot…" in the menu; it has to be a network this Mac has joined before. If it's already on the hotspot the session starts right away. If it can't join, it warns you and the session doesn't start.
When the screen wakes while on the hotspot, or you pick "Stop and re-enable sleep", it scans for another saved network and joins the strongest one. With none in range it stays on the hotspot. It never joins an open network, or one this Mac hasn't saved, or one with "Automatically join this network" off.

Joins use the password macOS already has, through Apple's private CoreWiFi framework. A macOS update may break that, and Backpack then warns that it can't join.

## Requirements
macOS 14 or later, and the Swift toolchain (Xcode or its Command Line Tools) to build it. Tested on an Apple silicon MacBook.

## Setup (once)
```
sudo install -m 440 sudoers /etc/sudoers.d/backpack && sudo visudo -c
./build
```
`./build` runs the tests (`swift test`), builds and signs `Backpack.app`, and installs a login item.
If the app dies mid-session (crash, kill, force quit), a watchdog process turns sleep back on within a few seconds, and launchd relaunches the app.
Otherwise use "Re-enable sleep" in the menu, or run `sudo pmset -a disablesleep 0`.

Each session is logged to `~/Library/Logs/backpack.log`: start, heat changes, battery every minute, lid open and close, and why it ended.

## Uninstall
```
launchctl bootout gui/$(id -u)/local.backpack
rm ~/Library/LaunchAgents/local.backpack.plist
sudo rm /etc/sudoers.d/backpack
```
Then delete this folder.
