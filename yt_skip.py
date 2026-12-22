#!/usr/bin/env python3
"""YouTube TV ad skipper: presses OK when the "Skip" / "Next" button shows up,
turns ads down while they last and collects viewing statistics (SQLite).

Continuous screen capture makes the TV drop video frames, so this only listens
to logcat. YouTube recreates its media session whenever the player switches
(video -> ad -> next ad -> video). After such a switch we take a few raw,
on-device cropped screenshots; if no ad is visible we go back to listening.
"""
import argparse, os, queue, re, signal, sqlite3, subprocess, sys, threading, time
from pathlib import Path

SW, SH = 1920, 1080
ROW0, ROWS = 910, 124                 # captured rows (full resolution)
W, H = SW // 2, ROWS // 2             # analysed at half resolution
TOP = ROW0 // 2 - 440                 # offset against the 960x100 sample strips
BTNS = {"skip": (815, 872), "next": (756, 802)}      # measured with the Polish UI ("Pomiń", "Dalej")
PILL_ROWS = (37, 55)
PILL_TOP, PILL_H = 13, 36             # the pill inside the captured strip
MARGINS = ((17, 23), (69, 75))        # just above / below the pill
RING = (884, 922, 28, 64)             # yellow countdown ring
SHIFTS = (0, -321)                    # controls move left when an ad opens its side panel

PROBE_AT = (1.0, 3.5, 7.0)            # seconds after a switch, while looking for an ad
MORE_PROBES = (3.5, 5.5, 7.5, 10.0, 13.0)   # used instead once something ad-like was seen
AFTER_AD = 4.0                        # s; a session starting this soon after an ad is probably the next ad
AD_INTERVAL = 1.0                     # pause between shots during an ad
MAX_PRESSES = 3
AD_VOLUME = 4                         # volume during ads (the TV scale is 0-100)
MAX_BLIND = 25                        # s without countdown and button before an ad is given up
FILM_POSITION = 10_000                # ms; a session resuming this far in is the film, not an ad
MAX_AD = 90                           # s; nothing is treated as an ad (or kept quiet) longer
KEEP_FRAMES = 60                      # last captures of suspected ads, kept for diagnosis
KEEP_SCREENS = 10                     # whole screens of ads whose controls were not found
USAGE_INTERVAL = 60                   # seconds between usage samples
YOUTUBE = "com.google.android.youtube.tv"


def log(*a):
    print(time.strftime("%F %T"), *a, flush=True)


def px(buf, x, y):
    i = (y * W + x) * 4
    return buf[i], buf[i + 1], buf[i + 2]


def white(buf, x0, x1, y0, y1):
    n = sum(min(px(buf, x, y)) >= 215 for y in range(y0, y1) for x in range(x0, x1))
    return n / ((x1 - x0) * (y1 - y0))


def ring_visible(buf, top=TOP, dx=0):
    """Yellow countdown ring with yellow digits on a dark disc, and a gap between them."""
    x0, x1, y0, y1 = RING[0] + dx, RING[1] + dx, *RING[2:]
    cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
    yellow = gap_yellow = gap = dark = total = 0
    for y in range(y0, y1):
        for x in range(x0, x1):
            d = ((x - cx) ** 2 + (y - cy) ** 2) ** 0.5
            if d > 19:
                continue
            r, g, b = px(buf, x, y - top)
            is_yellow = r > 190 and 130 < g < 220 and b < 110
            total += 1
            yellow += is_yellow
            dark += max(r, g, b) < 110
            if 12 <= d <= 14:
                gap += 1
                gap_yellow += is_yellow
    return yellow >= 15 and dark / total >= 0.5 and gap_yellow / gap <= 0.05


def button_at(buf, top, dx):
    for name, (x0, x1) in BTNS.items():
        x0, x1 = x0 + dx, x1 + dx
        if 0.45 <= white(buf, x0, x1, PILL_ROWS[0] - top, PILL_ROWS[1] - top) <= 0.95 \
                and all(white(buf, x0, x1, a - top, b - top) <= 0.12 for a, b in MARGINS):
            return name
    return None


def classify(buf, top=TOP):
    """(button name or None, is the countdown ring visible)"""
    for dx in SHIFTS:
        if ring_visible(buf, top, dx):
            button = button_at(buf, top, dx)
            # "Skip" replaces the countdown; both at once is a white shape in the ad.
            return (None if button == "skip" else button), True
    return button_at(buf, top, 0), False


def find_pill(buf):
    """Left edge of a white button anywhere in the captured strip, else None.

    A side panel opened by an ad moves the whole row of controls to the left. Ads may
    contain white shapes too, so this is only used once the ad is confirmed."""
    white_rows = [bytes(min(buf[i], buf[i + 1], buf[i + 2]) >= 215
                        for i in range(y * W * 4, (y + 1) * W * 4, 4)) for y in range(H)]
    for top in sorted(range(5, H - PILL_H - 5), key=lambda t: abs(t - PILL_TOP)):
        edge = [white_rows[top + d] for d in (3, 5, PILL_H - 6, PILL_H - 4)]
        outside = [white_rows[top + d] for d in (-5, -3, PILL_H + 2, PILL_H + 4)]
        body = bytes(all(e) and not any(o) for e, o in zip(zip(*edge), zip(*outside)))
        for m in re.finditer(rb"\x01{30,90}", body):
            x0, x1 = m.span()
            if (x0 and body[x0 - 1]) or x1 - x0 == 90:
                continue            # part of something wider
            label = [white_rows[y][x0:x1] for y in range(top + 11, top + PILL_H - 11)]
            fill = sum(map(sum, label)) / (len(label) * (x1 - x0))
            beyond = [white_rows[y][x] for y in range(top + 8, top + PILL_H - 8, 4)
                      for x in (x0 - 24, x0 - 20) if x >= 0]
            if 0.4 <= fill <= 0.95 and not any(beyond):
                return x0
    return None


class Tv:
    def __init__(self, serial):
        self.adb = ["adb", "-s", serial]
        self.serial = serial

    def run(self, *cmd, timeout=10):
        return subprocess.run([*self.adb, *cmd], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              timeout=timeout).stdout

    def sh(self, cmd):
        return self.run("shell", cmd).decode(errors="replace")

    def connect(self):
        subprocess.run(["adb", "connect", self.serial], stdin=subprocess.DEVNULL,
                       capture_output=True, timeout=20)
        return self.run("get-state").strip() == b"device"

    def youtube(self):
        """(is playing, position in ms) when YouTube is in the foreground, else None."""
        out = self.sh("dumpsys window | grep mCurrentFocus; dumpsys media_session")
        if not re.search(r"mCurrentFocus=.*" + re.escape(YOUTUBE), out):
            return None
        return next(((playing, pos) for app, playing, pos in sessions(out) if app == YOUTUBE), None)

    def play(self):
        self.sh("input keyevent KEYCODE_MEDIA_PLAY")      # no effect when already playing

    def shot(self):
        stride = SW * 4
        raw = self.run("exec-out", f"screencap 2>/dev/null | tail -c +{16 + ROW0 * stride + 1}"
                                   f" | head -c {ROWS * stride}")
        if len(raw) != ROWS * stride:
            return None
        out = bytearray(W * H * 4)
        for y in range(H):              # every second pixel of every second row
            row = memoryview(raw)[y * 2 * stride:(y * 2 + 1) * stride]
            for c in range(3):
                out[y * W * 4 + c:(y + 1) * W * 4:4] = row[c::8]
        return out

    def screen(self):
        """The whole screen as PNG; slow (about 5 s), for diagnosis only."""
        raw = self.run("exec-out", "screencap -p 2>/dev/null", timeout=20)
        start = raw.find(b"\x89PNG")
        return raw[start:] if start >= 0 else None

    def press_ok(self):
        self.sh("input keyevent KEYCODE_DPAD_CENTER")

    def volume(self):
        """(level, is muted) of the media stream, None when unknown."""
        out = self.sh("dumpsys audio | grep -A6 'STREAM_MUSIC:'")
        mute, level = re.search(r"Muted: (true|false)", out), re.search(r"streamVolume:(\d+)", out)
        return (int(level[1]), mute[1] == "true") if mute and level else None

    def step_volume(self, steps):
        # `cmd audio set-volume` and `cmd media_session volume --set` are ignored by some TVs.
        key = "KEYCODE_VOLUME_UP" if steps > 0 else "KEYCODE_VOLUME_DOWN"
        for done in range(0, abs(steps), 20):
            self.sh("input keyevent" + f" {key}" * min(20, abs(steps) - done))

    def usage(self):
        """(foreground app, is it playing) or None when the screen is off / TV offline."""
        out = self.sh("dumpsys power | grep mWakefulness=; dumpsys window | grep mCurrentFocus; "
                      "dumpsys media_session")
        app = re.search(r"mCurrentFocus=Window\{\S+ \S+ ([\w.]+)/", out)
        if "mWakefulness=Awake" not in out or not app:
            return None
        return app[1], any(a == app[1] and playing for a, playing, _ in sessions(out))


def sessions(dump):
    """[(package, is playing, position ms)] from `dumpsys media_session`."""
    found, app = [], None
    for line in dump.splitlines():
        if m := re.search(r"^\s*package=(\S+)", line):
            app = m[1]
        elif app and (m := re.search(r"PlaybackState \{state=(\w+).*?position=(-?\d+)", line)):
            found.append((app, m[1] in ("PLAYING", "3"), int(m[2])))
            app = None
    return found


class Sound:
    """Turns the TV down for an ad. Leaves alone a mute or level set with the remote; a
    marker file with the previous level brings it back after a crash, restart or lost
    connection."""

    def __init__(self, tv, marker, dry=False):
        self.tv, self.marker, self.dry = tv, marker, dry
        self.low = marker.exists()

    def set(self, level):
        """Steps to the level, checking the result. True when reached."""
        for _ in range(3):
            now = self.tv.volume()
            if not now or now[1]:
                return False
            if now[0] == level:
                return True
            self.tv.step_volume(level - now[0])
        now = self.tv.volume()
        return bool(now) and now[0] == level

    def lower(self):
        if self.low or self.dry:
            return
        now = self.tv.volume()
        if not now or now[1] or now[0] <= AD_VOLUME:
            return
        self.marker.write_text(str(now[0]))
        self.low = True
        log(f"volume {now[0]} -> {AD_VOLUME}", "" if self.set(AD_VOLUME) else "FAILED")

    def restore(self):
        if not self.low:
            return
        now = self.tv.volume()
        if not now or now[1]:
            return                  # unknown or muted with the remote: try again later
        text = self.marker.read_text().strip() if self.marker.exists() else ""
        if now[0] != AD_VOLUME or not text.isdigit():
            log("volume changed with the remote, keeping", now[0])
        elif self.set(int(text)):
            log("volume back to", text)
        else:
            log("cannot restore the volume, will retry")
            return
        self.low = False
        self.marker.unlink(missing_ok=True)


class Stats:
    def __init__(self, path):
        self.path = path
        self.last_ad = float("-inf")    # monotonic time when the last ad ended
        with self.db() as c:
            c.execute("CREATE TABLE IF NOT EXISTS usage(hour INTEGER, app TEXT, seconds REAL, playing REAL, "
                      "PRIMARY KEY(hour, app))")
            c.execute("CREATE TABLE IF NOT EXISTS ads(ts INTEGER, seconds REAL, result TEXT, muted INTEGER)")

    def db(self):
        return sqlite3.connect(self.path, timeout=10)

    def ad(self, ts, seconds, result, muted):
        with self.db() as c:
            c.execute("INSERT INTO ads VALUES(?,?,?,?)", (int(ts), round(seconds, 1), result, int(muted)))

    def use(self, ts, app, seconds, playing):
        with self.db() as c:
            c.execute("INSERT INTO usage VALUES(?,?,?,?) ON CONFLICT(hour, app) DO UPDATE SET "
                      "seconds=seconds+excluded.seconds, playing=playing+excluded.playing",
                      (int(ts // 3600) * 3600, app, seconds, seconds if playing else 0))

    def collect(self, tv):
        last = time.monotonic()
        while True:
            time.sleep(USAGE_INTERVAL)
            now = time.monotonic()
            spent, last = min(now - last, 1.5 * USAGE_INTERVAL), now
            try:
                if sample := tv.usage():
                    self.use(time.time(), sample[0], spent, sample[1])
            except (subprocess.TimeoutExpired, sqlite3.Error) as e:
                log("usage sample failed:", e)


def listen(tv, events):
    """Puts the time of every YouTube player switch into the queue; None = lost."""
    p = subprocess.Popen([*tv.adb, "logcat", "-v", "brief", "-T", "1", "-s", "MediaSessionStack:I"],
                         stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, text=True, errors="replace")
    for line in p.stdout:
        if "addSession" in line and "youtube.tv/starboard" in line:
            events.put(time.monotonic())
    p.wait()
    events.put(None)


def switched(events, seconds):
    """Waits; True as soon as the player switches again."""
    end = time.monotonic() + seconds
    while events.empty():
        left = end - time.monotonic()
        if left <= 0:
            return False
        time.sleep(min(0.1, left))
    return True


def save_frame(folder, buf, label):
    folder.mkdir(exist_ok=True)
    rgb = bytearray(W * H * 3)
    for c in range(3):
        rgb[c::3] = buf[c::4]
    (folder / f"{time.strftime('%Y%m%d-%H%M%S')}-{label}.ppm").write_bytes(b"P6 %d %d 255\n" % (W, H) + rgb)
    for old in sorted(folder.glob("*.ppm"))[:-KEEP_FRAMES]:
        old.unlink()


def save_screen(folder, png):
    if png:
        folder.mkdir(exist_ok=True)
        (folder / f"{time.strftime('%Y%m%d-%H%M%S')}-screen.png").write_bytes(png)
        for old in sorted(folder.glob("*-screen.png"))[:-KEEP_SCREENS]:
            old.unlink()


def handle_switch(tv, events, sound, stats, dry=False, frames=None):
    """Watches one player session. Returns when it is not an ad or it changed.

    It is an ad once two shots show its controls and at least one of them the countdown
    (a short countdown may be caught only once before "Skip" replaces it). Right after
    another ad one countdown, or a button seen twice, is enough. Otherwise a button alone
    proves nothing: OK on a film pauses it."""
    start, wall = time.monotonic(), time.time()
    ad = quiet = screen_saved = ring = False
    last, rings, buttons, presses, blind, pressed_at = None, 0, 0, 0, None, None
    after_ad = start - stats.last_ad < AFTER_AD
    if switched(events, 0.4):
        return
    now = tv.youtube()
    log("switch, playing/position", now)
    probes = list(PROBE_AT)
    if now and now[1] >= FILM_POSITION:
        sound.restore()          # back to the film: do not wait for a screenshot
        del probes[1:]
        after_ad = False
    try:
        while True:
            if ad:
                wait = AD_INTERVAL
            elif ring and rings == 1:
                wait = 0        # confirm the first sighting at once
            elif probes:
                wait = start + probes.pop(0) - time.monotonic()
            else:
                return
            if switched(events, wait):
                return
            now = tv.youtube()
            if not now or not now[0]:
                return          # other app or paused: never press, never keep quiet
            if time.monotonic() - start > MAX_AD:
                log("too long for an ad, leaving it alone")
                return
            buf = tv.shot()
            if not events.empty():
                return          # the picture may belong to the next session
            button, ring = classify(buf) if buf else (None, False)
            if ad and buf and not button and find_pill(buf) is not None:
                button = "moved"
            if (button, ring) != last:
                log("state: button", button, "countdown", ring)
                last = button, ring
            if frames and (button or ring):
                save_frame(frames, buf, f"{button or '-'}-{'ring' if ring else '-'}")
            if (ring or (button and after_ad)) and not rings + buttons:
                elapsed = time.monotonic() - start
                probes = [t for t in MORE_PROBES if t > elapsed]
            rings += ring
            buttons += bool(button) and not ring
            ad = ad or rings + buttons >= 2 and (rings > 0 or after_ad) or after_ad and rings > 0
            if not ad:
                if not ring:
                    sound.restore()
                continue
            if not ring and not button:
                # Not the end of the ad: that is always a player switch. The controls
                # may have moved, so stay quiet and keep looking.
                if blind is None:
                    blind = time.monotonic()
                elif frames and not screen_saved:
                    screen_saved = True
                    try:
                        save_screen(frames, tv.screen())
                    except subprocess.TimeoutExpired:
                        log("screen capture timed out")
                if time.monotonic() - blind > MAX_BLIND:
                    log("no countdown or button for too long, leaving it alone")
                    return
                continue
            blind = None
            sound.lower()
            quiet |= sound.low
            if button and presses < MAX_PRESSES and events.empty():
                presses += 1
                log(f"button '{button}' -> OK ({presses})", "DRY" if dry else "")
                if dry:
                    continue
                tv.press_ok()
                pressed_at = time.monotonic()
                if switched(events, 1.5):
                    return
                after = tv.youtube()
                if after and not after[0] and events.empty():
                    log("OK paused the playback: resuming, leaving this session alone")
                    tv.play()
                    return
    finally:
        if ad:
            end = stats.last_ad = time.monotonic()
            skipped = pressed_at and not events.empty() and end - pressed_at < 6
            stats.ad(wall, end - start, "skipped" if skipped else "played", quiet)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tv", default=os.environ.get("TV"), metavar="HOST[:PORT]",
                    help="address of the TV, port 5555 by default (environment: TV)")
    ap.add_argument("--dry", action="store_true", help="only log, never press or change the volume")
    args = ap.parse_args()
    if not args.tv:
        ap.error("no TV address: use --tv or set TV")
    if ":" not in args.tv:
        args.tv += ":5555"             # adb -s needs the full serial
    state = Path(os.environ.get("STATE_DIRECTORY") or Path.home() / ".local/state/yt-skip")
    state.mkdir(parents=True, exist_ok=True)
    tv, online = Tv(args.tv), None
    sound, stats = Sound(tv, state / "volume", args.dry), Stats(state / ("dry.db" if args.dry else "stats.db"))
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    log("start", args.tv, "DRY" if args.dry else "")
    if not args.dry:
        threading.Thread(target=stats.collect, args=(tv,), daemon=True).start()
    try:
        while True:
            try:
                ok = tv.connect()
            except subprocess.TimeoutExpired:
                ok = False
            if ok != online:
                log("TV connected" if ok else "TV offline")
                online = ok
            if ok:
                events = queue.Queue()
                threading.Thread(target=listen, args=(tv, events), daemon=True).start()
                events.put(time.monotonic())    # an ad may already be playing
                while events.get() is not None:
                    try:
                        handle_switch(tv, events, sound, stats, args.dry, state / "frames")
                        if events.empty():
                            sound.restore()
                    except subprocess.TimeoutExpired:
                        log("adb timeout")
            time.sleep(15)
    finally:
        try:
            sound.restore()
        except subprocess.TimeoutExpired:
            log("adb timeout, sound will be restored on next start")


if __name__ == "__main__":
    main()
