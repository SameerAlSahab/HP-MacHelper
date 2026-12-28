# HP-MacHelper

Auto-rotation, LEDs, Compass, Sensors, IR Camera and ALS drivers for the HP EliteBook x360 1030 G2 (May some features work in other HP laptops) on macOS:  a Control Center toggle (From high sierra to Tahoe).

Supports Mic Control, Mute, Wireless with LED support, IR Face scanner, rotation sensor with rotate features with smooth rotate in MacOS with rotation lock features and multi sensors support.

Features a DIY Camera for laptops does not ship with ALS sensors, which is near accurate.

Needs stock Lilu and VirtualSMC. 

## Mute lights and mic mute
Needs AppleALC with a Conexant CX8200 layout and the boot-arg `alcverbs=1` (this lets any local program send codec commands).
- The speaker light follows the current output (speakers, headphones, Bluetooth): muted or volume zero.
- Mic mute: menu item, Control Center button (Tahoe) or shortcut (default ⌃⌥⌘M, change it in Settings). It mutes the built-in mic and the current input.
- HP Speaker Power sends the amp settings from HP's Windows preset. Off by default; shut down to clear.
- If you installed `hp-mute-led` before, remove it with `sudo ./uninstall.sh`.

## macOS support
The app targets macOS 10.13 and later. Face Unlock needs macOS 13. Rotation runs on macOS 13 and 26 only.

## Credits
Modified in December 2026 from [yjmd2222/IntelISH](https://github.com/yjmd2222/IntelISH) (GPL-2.0).
Rotation code comes from yjmd2222's HP fork of YogaSMC, by Zhen-zen and contributors.
Lilu and VirtualSMC are by Acidanthera. UI idea inspired by YogaSMC.
Not affiliated with HP. Original driver notes: docs-IntelISH-original.md.
Face ID animations and models are taken from Glance.
