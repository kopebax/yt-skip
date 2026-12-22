{-# LANGUAGE OverloadedStrings #-}
-- | Watches YouTube player sessions and skips ads.
--
-- Continuous screen capture makes the TV drop video frames, so this only
-- listens to logcat. YouTube recreates its media session whenever the player
-- switches (video -> ad -> next ad -> video). After such a switch a few raw,
-- on-device cropped screenshots are taken; if no ad is visible it goes back to
-- listening.
module YtSkip.Skipper
  ( Env (..)
  , probeAt, moreProbes, afterAdWindow, adInterval, maxPresses, maxBlind, filmPosition, maxAd
  , keepFrames, keepScreens, usageInterval
  , handleSwitch, switchedIn, listen, collectUsage, saveFrame, saveScreen
  ) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.STM
import Control.Exception (SomeException, catch, finally, try)
import Control.Monad (forM_, forever, unless, when)
import qualified Data.ByteString as B
import Data.IORef
import Data.List (isSuffixOf, sort)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Time (defaultTimeLocale, formatTime, getZonedTime)
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import System.Directory (createDirectoryIfMissing, listDirectory, removeFile)
import System.FilePath ((</>))
import System.IO (IOMode (..), hClose, openFile)
import System.Process
import YtSkip.Log (pyBool, pyMaybe)
import YtSkip.Sound (Sound, lower, restore)
import qualified YtSkip.Sound as Sound
import YtSkip.Stats (Stats, recordUse)
import YtSkip.Tv (AdbTimeout (..), Tv (..))

probeAt, moreProbes :: [Double]
probeAt = [1.0, 3.5, 7.0]                   -- seconds after a switch, while looking for an ad
moreProbes = [3.5, 5.5, 7.5, 10.0, 13.0]    -- used instead once something ad-like was seen

afterAdWindow, adInterval, maxBlind, maxAd, usageInterval :: Double
afterAdWindow = 4.0   -- s; a session starting this soon after an ad is probably the next ad
adInterval = 1.0      -- pause between shots during an ad
maxBlind = 25         -- s without countdown and button before an ad is given up
maxAd = 90            -- s; nothing is treated as an ad (or kept quiet) longer
usageInterval = 60    -- seconds between usage samples

maxPresses, filmPosition, keepFrames, keepScreens :: Int
maxPresses = 3
filmPosition = 10000  -- ms; a session resuming this far in is the film, not an ad
keepFrames = 60       -- last captures of suspected ads, kept for diagnosis
keepScreens = 10      -- whole screens of ads whose controls were not found

data Env f = Env
  { tv :: Tv f
  , events :: TQueue (Maybe Double)
  -- ^ time of every player switch; Nothing when logcat ended
  , sound :: Sound f
  , recordAd :: Double -> Double -> String -> Bool -> IO ()
  , lastAd :: IORef Double
  -- ^ monotonic time when the last ad ended
  , clock :: IO Double
  , switched :: Double -> IO Bool
  -- ^ waits; True as soon as the player switches again
  , say :: String -> IO ()
  , dry :: Bool
  , classify :: f -> (Maybe String, Bool)
  , findPill :: f -> Maybe Int
  , keepFrame :: Maybe (f -> String -> IO ())
  , keepScreen :: Maybe (B.ByteString -> IO ())
  }

data St = St
  { ad, quiet, screenSaved, ring :: Bool
  , lastSeen :: Maybe (Maybe String, Bool)
  , rings, buttons, presses :: Int
  , blind, pressedAt :: Maybe Double
  , probes :: [Double]
  , afterAd :: Bool
  }

-- | 'switched' for a real queue.
switchedIn :: TQueue a -> Double -> IO Bool
switchedIn q secs = do
  waiting <- atomically (not <$> isEmptyTQueue q)
  if waiting || secs <= 0
    then pure waiting
    else do
      timer <- registerDelay (round (secs * 1e6))
      atomically $
        (isEmptyTQueue q >>= check . not >> pure True)
          `orElse` (readTVar timer >>= check >> pure False)

-- | Watches one player session. Returns when it is not an ad or it changed.
--
-- It is an ad once two shots show its controls and at least one of them the
-- countdown (a short countdown may be caught only once before "Skip" replaces
-- it). Right after another ad one countdown, or a button seen twice, is enough.
-- Otherwise a button alone proves nothing: OK on a film pauses it.
handleSwitch :: Env f -> IO ()
handleSwitch env = do
  start <- clock env
  wall <- realToFrac <$> getPOSIXTime
  previous <- readIORef (lastAd env)
  gone <- switched env 0.4
  unless gone $ do
    now <- youtube (tv env)
    say env ("switch, playing/position " <> showYt now)
    let film = maybe False ((>= filmPosition) . snd) now
    when film (restore (sound env)) -- back to the film: do not wait for a screenshot
    let st0 =
          St False False False False Nothing 0 0 0 Nothing Nothing
             (if film then take 1 probeAt else probeAt)
             (not film && start - previous < afterAdWindow)
    state <- newIORef st0
    loop start state st0 `finally` finish start wall state
  where
    empty = atomically (isEmptyTQueue (events env))
    finish start wall state = do
      s <- readIORef state
      when (ad s) $ do
        end <- clock env
        writeIORef (lastAd env) end
        e <- empty
        let skipped = maybe False (\p -> end - p < 6) (pressedAt s) && not e
        recordAd env wall (end - start) (if skipped then "skipped" else "played") (quiet s)

    loop start state s0 = do
      writeIORef state s0
      next <- nextWait start s0
      forM_ next $ \(wait, s1) -> do
        writeIORef state s1
        gone <- switched env wait
        unless gone $ do
          now <- youtube (tv env)
          -- other app or paused: never press, never keep quiet
          when (maybe False fst now) $ do
            t <- clock env
            if t - start > maxAd
              then say env "too long for an ad, leaving it alone"
              else do
                buf <- shot (tv env)
                e <- empty
                when e (look start state s1 buf) -- else the picture may belong to the next session

    nextWait start s
      | ad s = pure (Just (adInterval, s))
      | ring s && rings s == 1 = pure (Just (0, s)) -- confirm the first sighting at once
      | p : ps <- probes s = do
          t <- clock env
          pure (Just (start + p - t, s {probes = ps}))
      | otherwise = pure Nothing

    look start state s buf = do
      let (button0, seenRing) = maybe (Nothing, False) (classify env) buf
          button = case buf of
            Just b | ad s, isNothing button0, isJust (findPill env b) -> Just "moved"
            _ -> button0
          seen = (button, seenRing)
      when (lastSeen s /= Just seen) $
        say env ("state: button " <> pyMaybe id button <> " countdown " <> pyBool seenRing)
      forM_ ((,) <$> keepFrame env <*> buf) $ \(save, b) ->
        when (isJust button || seenRing) $
          save b (fromMaybe "-" button <> "-" <> if seenRing then "ring" else "-")
      elapsed <- subtract start <$> clock env
      let firstSign = (seenRing || (isJust button && afterAd s)) && rings s + buttons s == 0
          rings' = rings s + fromEnum seenRing
          buttons' = buttons s + fromEnum (isJust button && not seenRing)
          isAd = ad s || (rings' + buttons' >= 2 && (rings' > 0 || afterAd s)) || (afterAd s && rings' > 0)
          s1 = s { lastSeen = Just seen, ring = seenRing, rings = rings', buttons = buttons', ad = isAd
                 , probes = if firstSign then filter (> elapsed) moreProbes else probes s }
      writeIORef state s1
      if
        | not isAd -> do
            unless seenRing (restore (sound env))
            loop start state s1
        | not seenRing && isNothing button -> do
            -- Not the end of the ad: that is always a player switch. The controls
            -- may have moved, so stay quiet and keep looking.
            t <- clock env
            s2 <- case (blind s1, keepScreen env) of
              (Nothing, _) -> pure s1 {blind = Just t}
              (Just _, Just save) | not (screenSaved s1) -> do
                (screen (tv env) >>= mapM_ save)
                  `catch` \AdbTimeout -> say env "screen capture timed out"
                pure s1 {screenSaved = True}
              _ -> pure s1
            t' <- clock env
            if t' - fromMaybe t' (blind s2) > maxBlind
              then writeIORef state s2 >> say env "no countdown or button for too long, leaving it alone"
              else loop start state s2
        | otherwise -> do
            lower (sound env)
            isLow <- readIORef (Sound.low (sound env))
            let s2 = s1 {blind = Nothing, quiet = quiet s1 || isLow}
            e <- empty
            case button of
              Just name | presses s2 < maxPresses, e -> do
                let s3 = s2 {presses = presses s2 + 1}
                say env ("button '" <> name <> "' -> OK (" <> show (presses s3) <> ")" <> if dry env then " DRY" else "")
                if dry env
                  then loop start state s3
                  else do
                    pressOk (tv env)
                    t <- clock env
                    let s4 = s3 {pressedAt = Just t}
                    writeIORef state s4
                    gone <- switched env 1.5
                    unless gone $ do
                      afterOk <- youtube (tv env)
                      e' <- empty
                      case afterOk of
                        Just (False, _) | e' -> do
                          say env "OK paused the playback: resuming, leaving this session alone"
                          play (tv env)
                        _ -> loop start state s4
              _ -> loop start state s2

showYt :: Maybe (Bool, Int) -> String
showYt = pyMaybe (\(p, pos) -> "(" <> pyBool p <> ", " <> show pos <> ")")

-- | Puts the time of every YouTube player switch into the queue, then Nothing.
listen :: CreateProcess -> TQueue (Maybe Double) -> IO ()
listen cmd q =
  ( do
      inH <- openFile "/dev/null" ReadMode
      errH <- openFile "/dev/null" WriteMode
      (_, Just out, _, ph) <- createProcess cmd {std_in = UseHandle inH, std_out = CreatePipe, std_err = UseHandle errH}
      let go = do
            line <- try (B.hGetLine out)
            case line of
              Left (_ :: SomeException) -> pure ()
              Right l -> do
                when ("addSession" `B.isInfixOf` l && "youtube.tv/starboard" `B.isInfixOf` l) $
                  getMonotonicTime >>= atomically . writeTQueue q . Just
                go
      go `finally` (hClose out >> cleanupProcess (Nothing, Nothing, Nothing, ph))
  )
    `finally` atomically (writeTQueue q Nothing)

-- | Samples the foreground app every minute, forever.
collectUsage :: (String -> IO ()) -> IO (Maybe (String, Bool)) -> Stats -> IO ()
collectUsage logger sample st = do
  start <- getMonotonicTime
  ref <- newIORef start
  forever $ do
    threadDelay (round (usageInterval * 1e6))
    now <- getMonotonicTime
    previous <- readIORef ref
    writeIORef ref now
    let spent = min (now - previous) (1.5 * usageInterval)
    r <- try $ sample >>= mapM_ (\(app, playing) -> do
      ts <- realToFrac <$> getPOSIXTime
      recordUse st ts app spent playing)
    case r of
      Left (e :: SomeException) -> logger ("usage sample failed: " <> show e)
      Right () -> pure ()

stamp :: IO String
stamp = formatTime defaultTimeLocale "%Y%m%d-%H%M%S" <$> getZonedTime

-- | Keeps the newest files with the suffix.
prune :: FilePath -> String -> Int -> IO ()
prune folder suffix keep = do
  files <- sort . filter (suffix `isSuffixOf`) <$> listDirectory folder
  mapM_ (removeFile . (folder </>)) (take (length files - keep) files)

saveFrame :: FilePath -> B.ByteString -> String -> IO ()
saveFrame folder ppm label = do
  createDirectoryIfMissing True folder
  name <- stamp
  B.writeFile (folder </> (name <> "-" <> label <> ".ppm")) ppm
  prune folder ".ppm" keepFrames

saveScreen :: FilePath -> B.ByteString -> IO ()
saveScreen folder png = do
  createDirectoryIfMissing True folder
  name <- stamp
  B.writeFile (folder </> (name <> "-screen.png")) png
  prune folder "-screen.png" keepScreens

