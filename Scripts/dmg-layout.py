"""Finder layout for the main installer, loaded by dmgbuild."""
from pathlib import Path
import plistlib
from unicodedata import normalize

app = Path(defines["app"])
shortcut = Path(defines["shortcut"])
launcher = Path(defines["launcher"])
applications = Path(defines.get("applications", "/Applications"))
applications_label = "Программы"
# A .fileloc opens this exact bundle with Finder, including on first installation.
# Writing in place preserves the shortcut's custom icon in its resource fork.
launcher.write_bytes(plistlib.dumps({"URL": (applications / app.name).as_uri()}))
files = [str(app), str(shortcut), str(launcher)]
symlinks = {applications_label: str(applications)}
hide_extensions = [shortcut.name, launcher.name]
background = defines["background"]
icon = str(app / "Contents/Resources/AppIcon.icns")
format = "UDZO"
compression_level = 9
window_rect = ((180, 110), (640, 454))
icon_size = 72
text_size = 12
icon_locations = {
    app.name: (111, 165),
    applications_label: (303, 165),
    normalize("NFD", launcher.name): (506, 165),
    # Finder looks up the decomposed filename that HFS+ actually stores.
    normalize("NFD", shortcut.name): (106, 322),
}
