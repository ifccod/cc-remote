"""One fullscreen window per monitor for test_gnome: a plain colour, and a log of the input it gets."""
import os
import sys
import gi

gi.require_version("Gdk", "4.0")
gi.require_version("Gtk", "4.0")
from gi.repository import Gdk, Gtk  # noqa: E402

log = open(sys.argv[1], "a", buffering=1)


def window(app, monitor):
    size = monitor.get_geometry().width
    say = lambda *a: print(size, *a, file=log)
    win = Gtk.ApplicationWindow(application=app)
    win.add_css_class("m%d" % size)
    motion = Gtk.EventControllerMotion()
    motion.connect("motion", lambda _, x, y: say("motion", int(x), int(y)))
    click = Gtk.GestureClick(button=0)
    click.connect("pressed", lambda g, *_: say("press", g.get_current_button()))
    click.connect("released", lambda g, *_: say("release", g.get_current_button()))
    scroll = Gtk.EventControllerScroll(flags=Gtk.EventControllerScrollFlags.BOTH_AXES)
    scroll.connect("scroll", lambda _, dx, dy: say("scroll", int(dx), "+" if dy > 0 else "-", dy))
    key = Gtk.EventControllerKey()
    held = Gdk.ModifierType.SHIFT_MASK | Gdk.ModifierType.CONTROL_MASK | Gdk.ModifierType.ALT_MASK
    key.connect("key-pressed", lambda _, k, c, s: say("key", Gdk.keyval_name(k), "mods", int(s & held)))
    key.connect("key-released", lambda _, k, c, s: say("keyup", Gdk.keyval_name(k)))
    for c in (motion, click, scroll, key):
        win.add_controller(c)
    if os.environ.get("CC_ANIMATE"):  # something to stream at full rate
        win.set_child(Gtk.Label())
        win.get_child().add_tick_callback(lambda w, c: w.set_label(str(c.get_frame_counter())) or True)
    win.fullscreen_on_monitor(monitor)
    win.present()


def start(app):
    css = Gtk.CssProvider()
    css.load_from_string(".m1280 {background:#204060;} .m1920 {background:#602040;}")
    Gtk.StyleContext.add_provider_for_display(Gdk.Display.get_default(), css, 800)
    for m in Gdk.Display.get_default().get_monitors():
        window(app, m)


app = Gtk.Application(application_id="cc.remote.test")
app.connect("activate", start)
app.run()
