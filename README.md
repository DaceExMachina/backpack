# Backpack

A menu bar 🎒 that keeps the Mac awake with the lid closed for 1 or 2 hours, then hands sleep back.
When the lid shuts during a session it sleeps the displays, so nothing keeps drawing in the bag.
It ends the session early and sleeps the Mac (if the lid is shut) when:
- macOS reports thermal state `critical`, or `serious` for 3 minutes straight
- the battery is at 10% or below and not charging

Starting a session joins your hotspot first (Flarp unless you change it under "Hotspot:" in the menu). If the phone isn't broadcasting, it warns you and the session doesn't start.
When the screen wakes while on the iPhone hotspot (172.20.10.x), it cycles Wi-Fi so auto-join
can pick a known network, and rejoins Flarp if nothing connects within 20 seconds.

## Setup (once)
```
sudo install -m 440 sudoers /etc/sudoers.d/backpack && sudo visudo -c
./build
```
`./build` compiles, runs the self-check, and installs a login item.

If the app dies mid-session (crash, kill, force quit), a watchdog process turns sleep back on within a few seconds, and launchd relaunches the app.
Otherwise use "Re-enable sleep" in the menu, or run `sudo pmset -a disablesleep 0`.
