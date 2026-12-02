# Backpack

A menu bar 🎒 that keeps the Mac awake with the lid closed for 1 or 2 hours, then hands sleep back.
It ends the session early and sleeps the Mac (if the lid is shut) when:
- macOS reports thermal state `critical`, or `serious` for 3 minutes straight
- the battery is at 10% or below and not charging

Starting a session joins your hotspot first (Flarp unless you change it under "Hotspot:" in the menu). If it's already on the hotspot the session starts right away. If it can't join, it warns you and the session doesn't start.
When the screen wakes while on the hotspot, it looks for another known network in range. If it finds one, it
leaves the hotspot so macOS can join that network, and rejoins the hotspot if nothing connects within 20 seconds.
Turn off "Automatically join this network" for the hotspot in Wi-Fi settings so macOS doesn't pick it again.

## Setup (once)
```
sudo install -m 440 sudoers /etc/sudoers.d/backpack && sudo visudo -c
./build
```
`./build` compiles and signs `Backpack.app`, runs the self-check, and installs a login item.
Then allow Location when asked (macOS hides Wi-Fi names without it) and enter the hotspot's password
under "Hotspot:" in the menu. The password stays in your login keychain.

If the app dies mid-session (crash, kill, force quit), a watchdog process turns sleep back on within a few seconds, and launchd relaunches the app.
Otherwise use "Re-enable sleep" in the menu, or run `sudo pmset -a disablesleep 0`.
