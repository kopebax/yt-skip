{-# LANGUAGE OverloadedStrings #-}

-- | No TV or adb needed.
module Main (main) where

import Control.Concurrent.STM
import Control.Monad (forM_, when)
import qualified Data.ByteString as B
import Data.IORef
import Data.Maybe (isJust, isNothing)
import Database.SQLite3 (SQLData (..))
import GHC.Clock (getMonotonicTime)
import System.Directory (doesFileExist, getTemporaryDirectory, createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Unsafe (unsafePerformIO)
import Test.Tasty
import Test.Tasty.HUnit
import YtSkip.Skipper hiding (classify, findPill)
import qualified YtSkip.Skipper as S
import YtSkip.Sound (Sound, lower, newSound, restore)
import qualified YtSkip.Sound as Sound
import YtSkip.Stats (openStats, recordUse, usageRows)
import YtSkip.Tv hiding (Tv (..))
import qualified YtSkip.Tv as Tv
import YtSkip.Vision

-- * A fake TV that plays a list of screen states

type Look = (Maybe String, Bool)

data Shot = See Look | Switch | Pause

ad', skip, next', lone, none, moved :: Shot
ad' = See (Nothing, True)
skip = See (Just "skip", False)
next' = See (Just "next", True)
lone = See (Just "skip", False)
none = See (Nothing, False)
moved = See (Just "moved", False) -- a button outside its usual place

data Fake = Fake
  { fEvents :: TQueue (Maybe Double)
  , fStates :: IORef [Shot]
  , fPos :: Int
  , fLevel :: IORef Int
  , fMute :: IORef Bool
  , fOk :: String
  , fPresses :: IORef Int
  , fHistory :: IORef [Int]
  , fPlaying :: IORef Bool
  , fShots :: IORef Int
  , fLost :: IORef [Int]
  }

data Opts = Opts {position :: Int, level :: Int, ok :: String}

defaults :: Opts
defaults = Opts 0 14 "skip"

newFake :: TQueue (Maybe Double) -> [Shot] -> Opts -> IO Fake
newFake q states o =
  Fake q <$> newIORef states <*> pure (position o) <*> newIORef (level o) <*> newIORef False
    <*> pure (ok o) <*> newIORef 0 <*> newIORef [] <*> newIORef True <*> newIORef 0 <*> newIORef []

switchNow :: TQueue (Maybe Double) -> IO ()
switchNow q = atomically (writeTQueue q (Just 1))

fakeTv :: Fake -> Tv.Tv Look
fakeTv f =
  Tv.Tv
    { Tv.youtube = (\p -> Just (p, fPos f)) <$> readIORef (fPlaying f)
    , Tv.shot = do
        modifyIORef' (fShots f) (+ 1)
        states <- readIORef (fStates f)
        let (s, rest) = case states of x : xs -> (x, xs); [] -> (none, [])
        writeIORef (fStates f) rest
        case s of
          See l -> pure (Just l)
          Pause -> writeIORef (fPlaying f) False >> pure (Just (Nothing, True))
          Switch -> switchNow (fEvents f) >> pure (Just (Nothing, False))
    , Tv.screen = pure Nothing
    , Tv.pressOk = do
        modifyIORef' (fPresses f) (+ 1)
        case fOk f of
          "skip" -> switchNow (fEvents f)
          "pause" -> writeIORef (fPlaying f) False
          _ -> pure ()
    , Tv.play = writeIORef (fPlaying f) True
    , Tv.volume = (\l m -> Just (l, m)) <$> readIORef (fLevel f) <*> readIORef (fMute f)
    , Tv.stepVolume = \n -> do
        lost <- readIORef (fLost f)
        extra <- case lost of x : xs -> x <$ writeIORef (fLost f) xs; [] -> pure 0
        modifyIORef' (fLevel f) (+ (n + extra))
        l <- readIORef (fLevel f)
        modifyIORef' (fHistory f) (<> [l])
    }

-- * Running one session as main does

{-# NOINLINE counter #-}
counter :: IORef Int
counter = unsafePerformIO (newIORef 0)

tempDir :: IO FilePath
tempDir = do
  n <- atomicModifyIORef' counter (\i -> (i + 1, i))
  base <- getTemporaryDirectory
  t <- getMonotonicTime
  let d = base </> ("yt-skip-test-" <> show (round (t * 1000) :: Integer) <> "-" <> show n)
  createDirectoryIfMissing True d
  pure d

data Run = Run {fake :: Fake, ads :: [(String, Bool)]}

play' :: [Shot] -> Opts -> Maybe Double -> Maybe (IO Double) -> Maybe String -> IO Run
play' states o lastAdAt clk markerLevel = do
  d <- tempDir
  forM_ markerLevel (writeFile (d </> "volume"))
  q <- newTQueueIO
  f <- newFake q states o
  s <- newSound (fakeTv f) (d </> "volume") False (const (pure ()))
  recorded <- newIORef []
  lastRef <- newIORef =<< maybe (pure (-1 / 0)) pure lastAdAt
  let env = Env
        { tv = fakeTv f, events = q, sound = s
        , recordAd = \_ _ result quiet' -> modifyIORef' recorded (<> [(result, quiet')])
        , lastAd = lastRef, clock = maybe getMonotonicTime id clk
        , switched = \_ -> not <$> atomically (isEmptyTQueue q)
        , say = const (pure ()), dry = False
        , S.classify = \case (Just "moved", False) -> (Nothing, False); l -> l
        , S.findPill = \l -> if l `elem` [(Just "moved", False), (Just "skip", False)] then Just 400 else Nothing
        , keepFrame = Nothing, keepScreen = Nothing }
  handleSwitch env
  idle <- atomically (isEmptyTQueue q)
  when idle (restore s)
  Run f <$> readIORef recorded

play :: [Shot] -> IO Run
play states = play' states defaults Nothing Nothing Nothing

presses, levelNow, shots :: Run -> IO Int
presses = readIORef . fPresses . fake
levelNow = readIORef . fLevel . fake
shots = readIORef . fShots . fake

history :: Run -> IO [Int]
history = readIORef . fHistory . fake

playing :: Run -> IO Bool
playing = readIORef . fPlaying . fake

lastAdResult :: Run -> Maybe (String, Bool)
lastAdResult r = if null (ads r) then Nothing else Just (last (ads r))

-- | A clock that advances by a step on every reading.
ticking :: Double -> IO (IO Double)
ticking stepSize = do
  ref <- newIORef 0
  pure (atomicModifyIORef' ref (\t -> (t + stepSize, t)))

adTests :: TestTree
adTests =
  testGroup "ads"
    [ testCase "skippable" $ do
        r <- play [ad', ad', skip]
        p <- presses r; l <- levelNow r
        (p, l) @?= (1, 4) -- quiet until the next session is known
        lastAdResult r @?= Just ("skipped", True)
    , testCase "next is the same as skip" $ (play [next', next'] >>= presses) >>= (@?= 1)
    , testCase "unskippable is quiet" $ do
        r <- play [ad', ad', ad', Switch]
        p <- presses r; l <- levelNow r
        (p, l) @?= (0, 4)
        lastAdResult r @?= Just ("played", True)
    , testCase "button without countdown is ignored" $ do -- OK paused the playback
        r <- play (replicate 9 lone)
        p <- presses r; h <- history r
        (p, h) @?= (0, [])
        ads r @?= []
    , testCase "single false countdown" $ do
        r <- play (ad' : replicate 9 none)
        p <- presses r; h <- history r
        (p, h) @?= (0, [])
    , testCase "countdown caught once, then the button" $
        forM_ [[ad', skip], [ad', none, skip], [ad', none, none, none, skip]] $ \states ->
          (play states >>= presses) >>= (@?= 1)
    , testCase "right after an ad" $
        forM_ [([ad', none, Switch], 0, [4]), ([lone, lone], 1, [4]), (lone : replicate 9 none, 0, []), (replicate 9 none, 0, [])] $
          \(states, p, h) -> do
            now <- getMonotonicTime
            r <- play' states defaults (Just now) Nothing Nothing
            p' <- presses r; h' <- history r
            (p', h') @?= (p, h)
    , testCase "film resumed after an ad is not touched" $ do
        now <- getMonotonicTime
        r <- play' (replicate 9 lone) defaults {position = 400000} (Just now) Nothing Nothing
        presses r >>= (@?= 0)
    , testCase "OK that pauses is undone" $ do
        r <- play' ([ad', ad'] <> replicate 9 skip) defaults {ok = "pause"} Nothing Nothing Nothing
        p <- presses r; pl <- playing r; l <- levelNow r
        (p, pl, l) @?= (1, True, 14)
    , testCase "paused by the user" $ do
        r <- play ([ad', ad', Pause] <> replicate 9 skip)
        p <- presses r; pl <- playing r; l <- levelNow r
        (p, pl, l) @?= (0, False, 14)
    , testCase "never quiet longer than the limit" $ do
        clk <- ticking 5
        r <- play' (replicate 1000 ad') defaults Nothing (Just clk) Nothing
        n <- shots r; h <- history r
        assertBool ("shots: " <> show n) (n < 30)
        h @?= [4, 14]
    , testCase "ad ends without a switch" $ do
        clk <- ticking 1
        r <- play' [ad', ad'] defaults Nothing (Just clk) Nothing
        n <- shots r; h <- history r
        h @?= [4, 14]
        assertBool ("shots: " <> show n) (n < 30)
    , testCase "controls moved by a side panel" $ do
        r <- play ([ad', ad'] <> replicate 5 none <> [moved])
        p <- presses r; h <- history r
        (p, h) @?= (1, [4])
    , testCase "moved button without a confirmed ad" $ (play (replicate 9 moved) >>= presses) >>= (@?= 0)
    , testCase "dead button" $ do
        r <- play' ([ad', ad'] <> replicate 9 skip <> [Switch]) defaults {ok = "nothing"} Nothing Nothing Nothing
        presses r >>= (@?= maxPresses)
    , testCase "film position restores before any shot" $ do
        r <- play' [Switch] defaults {position = 400000, level = 4} Nothing Nothing (Just "14")
        levelNow r >>= (@?= 14)
    , testCase "next ad stays quiet" $ do
        r <- play' [ad', ad', Switch] defaults {level = 4} Nothing Nothing (Just "14")
        history r >>= (@?= [])
    , testCase "pre-roll, then the film from zero restores" $ do
        r <- play' [none, none, none] defaults {level = 4} Nothing Nothing (Just "14")
        levelNow r >>= (@?= 14)
    ]

volumeTests :: TestTree
volumeTests =
  testGroup "volume"
    [ testCase "remote mute or low volume is left alone" $
        forM_ [(14, True), (3, False), (4, False)] $ \(l, m) -> do
          (f, s) <- soundWith defaults {level = l}
          writeIORef (fMute f) m
          lower s >> restore s
          l' <- readIORef (fLevel f); h <- readIORef (fHistory f)
          (l', h) @?= (l, [])
    , testCase "level chosen during an ad is kept" $ do
        (f, s) <- soundWith defaults
        lower s >> writeIORef (fLevel f) 9 >> lower s >> restore s
        l <- readIORef (fLevel f); q <- readIORef (Sound.low s)
        (l, q) @?= (9, False)
    , testCase "muted with the remote during an ad" $ do
        (f, s) <- soundWith defaults
        lower s >> writeIORef (fMute f) True >> restore s
        l <- readIORef (fLevel f); q <- readIORef (Sound.low s)
        (l, q) @?= (4, True)
        writeIORef (fMute f) False >> restore s
        readIORef (fLevel f) >>= (@?= 14)
    , testCase "a lost key press is repeated" $ do
        (f, s) <- soundWith defaults
        writeIORef (fLost f) [1]
        lower s
        readIORef (fLevel f) >>= (@?= 4)
    , testCase "restores after a restart" $ do
        (f, s) <- soundWith defaults
        lower s
        s2 <- newSound (fakeTv f) (Sound.marker s) False (const (pure ()))
        restore s2
        readIORef (fLevel f) >>= (@?= 14)
        doesFileExist (Sound.marker s) >>= (@?= False)
    , testCase "parsing" $ do
        parseVolume "- STREAM_MUSIC:\n   Muted: false\n   Max: 100\n   streamVolume:14\n" @?= Just (14, False)
        parseVolume "" @?= Nothing
    ]
  where
    soundWith o = do
      d <- tempDir
      q <- newTQueueIO
      f <- newFake q [] o
      s <- newSound (fakeTv f) (d </> "volume") False (const (pure ()))
      pure (f, s)

-- * Pictures

type Painter = Int -> Int -> Maybe (Int, Int, Int)

render :: [Painter] -> Frame
render layers =
  Frame . B.pack $
    concat
      [ maybe [0, 0, 0] (\(r, g, b) -> map fromIntegral [r, g, b]) (pick x y)
      | y <- [0 .. frameH - 1], x <- [0 .. frameW - 1] ]
  where
    pick x y = case [c | l <- reverse layers, Just c <- [l x y]] of c : _ -> Just c; [] -> Nothing

-- | The yellow countdown ring.
ringAt :: Int -> Painter
ringAt dx x row
  | d >= 16 && d <= 18 && abs (fromIntegral x - cx) <= 20 = Just (250, 190, 40)
  | otherwise = Nothing
  where
    (x0, x1, y0, y1) = ring
    cx = fromIntegral (x0 + x1) / 2 + fromIntegral dx :: Double
    cy = fromIntegral (y0 + y1) / 2 - fromIntegral captureTop
    d = sqrt ((fromIntegral x - cx) ^ (2 :: Int) + (fromIntegral row - cy) ^ (2 :: Int))

-- | A rounded white button with dark lettering.
pill :: Int -> Int -> Int -> Int -> Painter
pill x0 width top height x row
  | row < top || row >= top + height || x < x0 || x >= x0 + width = Nothing
  | inside && not letter = Just (255, 255, 255)
  | otherwise = Nothing
  where
    radius = fromIntegral height / 2 :: Double
    cx = min (max (fromIntegral x + 0.5) (fromIntegral x0 + radius)) (fromIntegral (x0 + width) - radius)
    inside = (fromIntegral x + 0.5 - cx) ^ (2 :: Int) + (fromIntegral row + 0.5 - fromIntegral top - radius) ^ (2 :: Int) <= radius ^ (2 :: Int)
    letter = row >= top + 12 && row < top + 24 && x >= x0 + 18 && x < x0 + width - 18 && x `mod` 5 < 2

strip :: Int -> Int -> Painter
strip x0 width = pill x0 width pillTop pillH

pictureTests :: TestTree
pictureTests =
  testGroup "pictures"
    [ testCase "usual place and side panel" $
        forM_ shifts $ \dx -> do
          classify (render [strip (748 + dx) 63, ringAt dx]) @?= (Just "next", True)
          classify (render [ringAt dx]) @?= (Nothing, True)
    , testCase "skip beside the countdown is part of the ad" $ do
        let always _ _ _ = Just "skip"
        classifyWith always (render [ringAt 0]) @?= (Nothing, True)
        classifyWith always (render []) @?= (Just "skip", False)
    , testCase "pill found anywhere" $ do
        forM_ [30, 400, 748, 850] $ \x0 ->
          assertBool (show x0) (isJust (findPill (render [strip x0 63])))
        assertBool "lower" (isJust (findPill (render [pill 300 100 17 pillH])))
    , testCase "other shapes" $ do
        assertBool "black" (isNothing (findPill (render [])))
        assertBool "white" (isNothing (findPill (render [\_ _ -> Just (255, 255, 255)])))
        assertBool "wide" (isNothing (findPill (render [strip 100 400])))
        assertBool "tall" (isNothing (findPill (render [pill 100 63 0 62])))
    , testCase "screencap is halved" $ do
        let raw = B.pack [fromIntegral ((x `div` 4) `mod` 251) | _ <- [1 .. rows], x <- [0 .. screenW * 4 - 1]]
        case fromScreencap raw of
          Nothing -> assertFailure "no frame"
          Just (Frame b) -> do
            B.length b @?= frameW * frameH * 3
            B.unpack (B.take 6 b) @?= [0, 0, 0, 2, 2, 2]
        fromScreencap (B.drop 1 raw) @?= Nothing
    ]

dump :: String
dump =
  unlines
    [ "  mWakefulness=Awake"
    , "  mCurrentFocus=Window{d895385 u0 com.google.android.youtube.tv/com.google.android.apps.youtube.tv.activity.MainActivity}"
    , "      package=com.google.android.youtube.tv"
    , "      state=PlaybackState {state=PLAYING(3), position=411141, buffered position=0, speed=1.0}"
    , "      package=com.soundcloud.android"
    , "      state=PlaybackState {state=PAUSED(2), position=10468, buffered position=0}" ]

replace :: String -> String -> String -> String
replace old new = go
  where
    go [] = []
    go s@(c : cs)
      | take (length old) s == old = new <> go (drop (length old) s)
      | otherwise = c : go cs

parsingTests :: TestTree
parsingTests =
  testGroup "parsing"
    [ testCase "usage and YouTube" $ do
        parseUsage dump @?= Just (youtubeApp, True)
        parseYoutube dump @?= Just (True, 411141)
        fmap fst (parseYoutube (replace "PLAYING(3)" "PAUSED(2)" dump)) @?= Just False
        parseYoutube (replace "mCurrentFocus" "x" dump) @?= Nothing
        parseUsage (replace "Awake" "Asleep" dump) @?= Nothing
        parseUsage "" @?= Nothing
    , testCase "statistics accumulate" $ do
        d <- tempDir
        st <- openStats (d </> "s.db")
        recordUse st 7200 "a" 60 True
        recordUse st 7260 "a" 60 False
        usageRows st >>= (@?= [[SQLInteger 7200, SQLText "a", SQLFloat 120, SQLFloat 60]])
    ]

main :: IO ()
main = defaultMain (testGroup "yt-skip" [adTests, volumeTests, pictureTests, parsingTests])
