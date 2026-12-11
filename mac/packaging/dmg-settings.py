# dmgbuild settings for the AndroidFinder disk image; make-dmg.sh passes the paths with -D.
# Positions are icon centres in the 660 x 460 window, matching dmg-background.swift.
import os.path

app = defines["app"]  # noqa: F821 (provided by dmgbuild)
app_name = os.path.basename(app)

files = [app, (defines["readme"], "Read Me First.txt")]  # noqa: F821
symlinks = {"Applications": "/Applications"}
icon = defines["volume_icon"]  # noqa: F821
background = defines["background"]  # noqa: F821

format = "UDZO"
filesystem = "HFS+"
# The content area is 660 x 460 (the background); the window adds Finder's 32-point title bar.
window_rect = ((200, 140), (660, 492))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False
arrange_by = None
icon_size = 100
text_size = 13
# No hide_extensions: it writes Finder info onto the app bundle, which breaks the code signature
# check (and Finder hides ".app" anyway).

icon_locations = {
    app_name: (170, 196),
    "Applications": (490, 196),
    "Read Me First.txt": (565, 370),
}
