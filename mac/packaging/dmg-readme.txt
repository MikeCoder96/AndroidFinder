AndroidFinder - use an Android tablet as a second screen for your Mac

Needs a Mac with Apple silicon (M1 or later) and macOS 14 Sonoma or later,
and the AndroidFinder app on the tablet.


INSTALL

  1. Drag AndroidFinder onto the Applications folder in this window.
  2. Open AndroidFinder from Applications. It lives in the menu bar
     (top right of the screen, a small monitor icon); it has no Dock icon.


FIRST LAUNCH: "Apple could not verify AndroidFinder..."

  AndroidFinder is shared privately, not through the App Store, so macOS
  blocks the very first launch. This happens once:

  1. Click "Done" in that message.
  2. Open System Settings > Privacy & Security, scroll down to
     "AndroidFinder was blocked..." and click "Open Anyway".
  3. Confirm with your password or Touch ID.


PERMISSIONS

  The first time a tablet connects, macOS asks for two permissions. Turn
  AndroidFinder on in both lists, then quit it (menu bar icon > Quit) and
  open it again:

    System Settings > Privacy & Security > Screen & System Audio Recording
    System Settings > Privacy & Security > Accessibility


START AT LOGIN

  Off unless you turn it on: menu bar icon > "Start at Login", or
  Settings... > "Start AndroidFinder at login".


TEXT SIZE ON THE TABLET

  Menu bar icon > Settings... > "Text size": from Largest (250 %) to
  Smallest (100 %). The default, 200 %, draws everything twice as big and
  as sharp as a Retina screen; the tablet keeps its full resolution with
  every choice. The same choices are in System Settings > Displays.


ON THE TABLET

  Open the AndroidFinder app and connect with a USB cable, or use the same
  Wi-Fi as the Mac. A tablet with USB debugging on also needs adb: menu bar
  icon > Settings... > "Download adb..." fetches it from Google and keeps it
  up to date.


IF SOMETHING GOES WRONG

  Send these to whoever gave you AndroidFinder:

    - The app's logs: menu bar icon > "Show Log Files". One file per launch,
      the newest has the latest date in its name.
    - Crash reports, if it quit by itself: in Finder, Go > Go to Folder...,
      paste  ~/Library/Logs/DiagnosticReports  and send the files whose
      names start with "AndroidFinder" (they end in .ips).


UNINSTALL

  Quit AndroidFinder from its menu bar icon, then move it from Applications
  to the Trash.
