# dmgbuild settings for Dover's .dmg window: Dover.app on the left, an Applications link on the
# right, and the background art that asks the user to drag one onto the other.
# dist.sh passes the paths: dmgbuild -s settings.py -D app=<Dover.app> -D bg=<background.png> ...
import os.path

app = defines["app"]  # noqa: F821 (dmgbuild provides `defines`)
background = defines["bg"]  # noqa: F821; background@2x.png beside it makes a HiDPI image
icon = defines.get("icon")  # noqa: F821; the mounted volume shows Dover's icon

format = "ULMO"  # LZMA: the smallest image, readable on macOS 10.15 and later (Dover needs 12)
filesystem = "APFS"
files = [app]
symlinks = {"Applications": "/Applications"}
hide_extensions = [os.path.basename(app)]

# The art is drawn for a 660 x 400 pt window with the icons centred at (170, 200) and (490, 200).
window_rect = ((200, 120), (660, 400))
icon_size = 128
text_size = 13
icon_locations = {
    os.path.basename(app): (170, 200),
    "Applications": (490, 200),
}
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
arrange_by = None
show_icon_preview = False
