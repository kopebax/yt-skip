"""Run: python3 -m unittest discover tests   (no TV needed)"""
import queue, sys, tempfile, unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).parent.parent))
import yt_skip as y


AD, SKIP, NEXT, LONE, NONE = (None, True), ("skip", False), ("next", True), ("skip", False), (None, False)

MOVED = ("moved", False)        # a button outside its usual place


class FakeTv:
    """Plays a list of screen states; 'switch' means the player changed during that shot."""
    def __init__(self, events, states=(), position=0, volume=14, ok="skip"):
        self.events, self.states, self.pos = events, list(states), position
        self.level, self.ok, self.presses, self.history = volume, ok, 0, []
        self.remote_mute = False
        self.playing, self.shots = True, 0

    def youtube(self): return self.playing, self.pos
    def volume(self): return self.level, self.remote_mute
    def play(self): self.playing = True

    def step_volume(self, steps):
        self.level += steps
        self.history.append(self.level)

    def shot(self):
        self.shots += 1
        s = self.states.pop(0) if self.states else NONE
        if s == "pause":
            self.playing, s = False, AD
        if s == "switch":
            self.events.put(1)
        return s

    def press_ok(self):
        self.presses += 1
        if self.ok == "skip":
            self.events.put(1)
        elif self.ok == "pause":
            self.playing = False


class Base(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.events, self.stats = queue.Queue(), mock.Mock(last_ad=float("-inf"))
        for p in (mock.patch.object(y, "classify", lambda b: (None, False) if b == MOVED else b),
                  mock.patch.object(y, "find_pill", lambda b: 400 if b in (MOVED, LONE) else None),
                  mock.patch.object(y, "log"),
                  mock.patch.object(y, "switched", lambda ev, s: not ev.empty())):
            p.start()
            self.addCleanup(p.stop)

    def play(self, states, **kw):
        """handle_switch followed by what main() does after it."""
        tv = FakeTv(self.events, states, **kw)
        self.sound = y.Sound(tv, self.dir / "volume")
        y.handle_switch(tv, self.events, self.sound, self.stats)
        if self.events.empty():
            self.sound.restore()
        return tv


class Ads(Base):
    def test_skippable(self):
        tv = self.play([AD, AD, SKIP])
        self.assertEqual((tv.presses, tv.level), (1, 4))   # quiet until the next session is known
        self.assertEqual(self.stats.ad.call_args[0][2:], ("skipped", True))

    def test_next_same_as_skip(self):
        self.assertEqual(self.play([NEXT, NEXT]).presses, 1)

    def test_unskippable_is_quiet(self):
        tv = self.play([AD, AD, AD, "switch"])
        self.assertEqual((tv.presses, tv.level), (0, 4))
        self.assertEqual(self.stats.ad.call_args[0][2:], ("played", True))

    def test_button_without_countdown_is_ignored(self):      # OK paused the playback
        tv = self.play([LONE] * 9)
        self.assertEqual((tv.presses, tv.history), (0, []))
        self.stats.ad.assert_not_called()

    def test_single_false_countdown(self):
        tv = self.play([AD] + [NONE] * 9)
        self.assertEqual((tv.presses, tv.history), (0, []))

    def test_countdown_caught_once_then_button(self):
        for states in ([AD, SKIP], [AD, NONE, SKIP], [AD, NONE, NONE, NONE, SKIP]):
            self.setUp()
            self.assertEqual(self.play(states).presses, 1, states)

    def test_right_after_an_ad(self):
        for states, presses, history in (([AD, NONE, "switch"], 0, [4]), ([LONE, LONE], 1, [4]),
                                         ([LONE] + [NONE] * 9, 0, []), ([NONE] * 9, 0, [])):
            self.setUp()
            self.stats.last_ad = y.time.monotonic()
            tv = self.play(states)
            self.assertEqual((tv.presses, tv.history), (presses, history), states)

    def test_film_resumed_after_an_ad_is_not_touched(self):
        self.stats.last_ad = y.time.monotonic()
        self.assertEqual(self.play([LONE] * 9, position=400_000).presses, 0)

    def test_ok_that_pauses_is_undone(self):
        tv = self.play([AD, AD] + [SKIP] * 9, ok="pause")
        self.assertEqual((tv.presses, tv.playing, tv.level), (1, True, 14))

    def test_paused_by_user(self):
        tv = self.play([AD, AD, "pause"] + [SKIP] * 9)
        self.assertEqual((tv.presses, tv.playing, tv.level), (0, False, 14))

    def test_never_quiet_longer_than_limit(self):
        clock = iter(range(0, 100000, 5))
        with mock.patch.object(y.time, "monotonic", lambda: next(clock)):
            tv = self.play([AD] * 1000)
        self.assertLess(tv.shots, 30)
        self.assertEqual(tv.history, [4, 14])

    def test_ad_ends_without_switch(self):
        clock = iter(range(0, 100000))
        with mock.patch.object(y.time, "monotonic", lambda: next(clock)):
            tv = self.play([AD, AD])
        self.assertEqual(tv.history, [4, 14])
        self.assertLess(tv.shots, 30)

    def test_controls_moved_by_side_panel(self):
        tv = self.play([AD, AD, NONE, NONE, NONE, NONE, NONE, MOVED])
        self.assertEqual((tv.presses, tv.history), (1, [4]))

    def test_moved_button_without_confirmed_ad(self):
        self.assertEqual(self.play([MOVED] * 9).presses, 0)

    def test_dead_button(self):
        self.assertEqual(self.play([AD, AD] + [SKIP] * 9 + ["switch"], ok="nothing").presses, y.MAX_PRESSES)

    def test_film_position_restores_before_any_shot(self):
        (self.dir / "volume").write_text("14")
        self.assertEqual(self.play(["switch"], position=400_000, volume=4).level, 14)

    def test_next_ad_stays_quiet(self):
        (self.dir / "volume").write_text("14")
        self.assertEqual(self.play([AD, AD, "switch"], volume=4).history, [])

    def test_preroll_film_from_zero_restores(self):
        (self.dir / "volume").write_text("14")
        self.assertEqual(self.play([NONE, NONE, NONE], volume=4).level, 14)


class Volume(Base):
    def sound(self, tv): return y.Sound(tv, self.dir / "volume")

    def test_remote_mute_or_low_volume_is_left_alone(self):
        for level, mute in ((14, True), (3, False), (4, False)):
            tv = FakeTv(self.events, volume=level)
            tv.remote_mute = mute
            s = self.sound(tv)
            s.lower(); s.restore()
            self.assertEqual((tv.level, tv.history), (level, []))

    def test_level_chosen_during_ad_is_kept(self):
        tv = FakeTv(self.events)
        s = self.sound(tv)
        s.lower(); tv.level = 9; s.lower(); s.restore()
        self.assertEqual((tv.level, s.low), (9, False))

    def test_muted_with_remote_during_ad(self):
        tv = FakeTv(self.events)
        s = self.sound(tv)
        s.lower(); tv.remote_mute = True; s.restore()
        self.assertEqual((tv.level, s.low), (4, True))
        tv.remote_mute = False; s.restore()
        self.assertEqual(tv.level, 14)

    def test_lost_key_press_is_repeated(self):
        tv = FakeTv(self.events)
        step, lost = tv.step_volume, [1]
        tv.step_volume = lambda n: step(n + lost.pop() if lost else n)
        self.sound(tv).lower()
        self.assertEqual(tv.level, 4)

    def test_restores_after_restart(self):
        tv = FakeTv(self.events)
        self.sound(tv).lower()
        self.sound(tv).restore()
        self.assertEqual(tv.level, 14)
        self.assertFalse((self.dir / "volume").exists())

    def test_parsing(self):
        tv = y.Tv("x")
        tv.sh = lambda cmd: "- STREAM_MUSIC:\n   Muted: false\n   Max: 100\n   streamVolume:14\n"
        self.assertEqual(tv.volume(), (14, False))
        tv.sh = lambda cmd: ""
        self.assertIsNone(tv.volume())


class Controls(unittest.TestCase):
    @staticmethod
    def ring(buf, dx):
        x0, x1, y0, y1 = y.RING
        cx, cy = (x0 + x1) / 2 + dx, (y0 + y1) / 2 - y.TOP
        for row in range(y.H):
            for x in range(int(cx) - 20, int(cx) + 21):
                if 16 <= ((x - cx) ** 2 + (row - cy) ** 2) ** .5 <= 18:
                    buf[(row * y.W + x) * 4:(row * y.W + x) * 4 + 3] = bytes((250, 190, 40))
        return buf

    def test_usual_place_and_side_panel(self):
        for dx in y.SHIFTS:
            self.assertEqual(y.classify(self.ring(Pill.strip(748 + dx, 63), dx)), ("next", True))
            self.assertEqual(y.classify(self.ring(bytearray(y.W * y.H * 4), dx)), (None, True))

    def test_skip_beside_countdown_is_part_of_the_ad(self):
        with mock.patch.object(y, "button_at", lambda *a: "skip"):
            self.assertEqual(y.classify(self.ring(bytearray(y.W * y.H * 4), 0)), (None, True))
            self.assertEqual(y.classify(bytearray(y.W * y.H * 4)), ("skip", False))


class Pill(unittest.TestCase):
    @staticmethod
    def strip(x0, width, top=y.PILL_TOP, height=y.PILL_H):
        """A dark strip with a rounded white button and dark lettering."""
        buf, radius = bytearray(y.W * y.H * 4), height / 2
        for row in range(top, top + height):
            for x in range(x0, x0 + width):
                cx = min(max(x + .5, x0 + radius), x0 + width - radius)
                inside = (x + .5 - cx) ** 2 + (row + .5 - top - radius) ** 2 <= radius ** 2
                letter = top + 12 <= row < top + 24 and x0 + 18 <= x < x0 + width - 18 and x % 5 < 2
                if inside and not letter:
                    buf[(row * y.W + x) * 4:(row * y.W + x) * 4 + 3] = b"\xff" * 3
        return buf

    def test_found_anywhere(self):
        for x0 in (30, 400, 748, 850):
            self.assertIsNotNone(y.find_pill(self.strip(x0, 63)), x0)
        self.assertIsNotNone(y.find_pill(self.strip(300, 100, top=17)))

    def test_other_shapes(self):
        self.assertIsNone(y.find_pill(bytearray(y.W * y.H * 4)))
        self.assertIsNone(y.find_pill(bytearray(b"\xff" * (y.W * y.H * 4))))
        self.assertIsNone(y.find_pill(self.strip(100, 400)))
        self.assertIsNone(y.find_pill(self.strip(100, 63, top=0, height=62)))


class Parsing(unittest.TestCase):
    DUMP = """  mWakefulness=Awake
  mCurrentFocus=Window{d895385 u0 com.google.android.youtube.tv/com.google.android.apps.youtube.tv.activity.MainActivity}
      package=com.google.android.youtube.tv
      state=PlaybackState {state=PLAYING(3), position=411141, buffered position=0, speed=1.0}
      package=com.soundcloud.android
      state=PlaybackState {state=PAUSED(2), position=10468, buffered position=0}
"""
    def tv(self, out):
        t = y.Tv("x"); t.sh = lambda cmd: out
        return t

    def test_usage(self):
        self.assertEqual(self.tv(self.DUMP).usage(), (y.YOUTUBE, True))
        self.assertEqual(self.tv(self.DUMP).youtube(), (True, 411141))
        self.assertFalse(self.tv(self.DUMP.replace("PLAYING(3)", "PAUSED(2)")).youtube()[0])
        self.assertIsNone(self.tv(self.DUMP.replace("mCurrentFocus", "x")).youtube())
        self.assertIsNone(self.tv(self.DUMP.replace("Awake", "Asleep")).usage())
        self.assertIsNone(self.tv("").usage())

    def test_stats_accumulate(self):
        s = y.Stats(Path(tempfile.mkdtemp()) / "s.db")
        s.use(7200, "a", 60, True); s.use(7260, "a", 60, False)
        self.assertEqual(s.db().execute("SELECT * FROM usage").fetchall(), [(7200, "a", 120.0, 60.0)])


if __name__ == "__main__":
    unittest.main()
