{-# LANGUAGE OverloadedStrings #-}
-- | The TV over ADB, and parsing of what it reports.
module YtSkip.Tv
  ( Tv (..)
  , AdbTimeout (..)
  , youtubeApp
  , adbTv, connect, usage, logcat
  , sessions, parseYoutube, parseUsage, parseVolume
  , readCommand
  ) where

import Control.Exception (Exception, bracket, throwIO)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as BC
import Data.Char (isAlphaNum, isDigit, isSpace)
import Data.List (isInfixOf, isPrefixOf, stripPrefix, tails)
import Data.Maybe (listToMaybe, mapMaybe)
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8With)
import Data.Text.Encoding.Error (lenientDecode)
import System.IO (Handle, IOMode (..), openFile)
import System.Process
import System.Timeout (timeout)
import YtSkip.Vision (Frame, captureBytes, fromScreencap, row0, rows, screenW)

-- | What the skipper needs from the TV; @f@ is a captured strip.
data Tv f = Tv
  { youtube :: IO (Maybe (Bool, Int))
  -- ^ (is playing, position in ms) when YouTube is in the foreground
  , shot :: IO (Maybe f)
  , screen :: IO (Maybe B.ByteString)
  -- ^ the whole screen as PNG; slow (about 5 s), for diagnosis only
  , pressOk :: IO ()
  , play :: IO ()
  -- ^ no effect when already playing
  , volume :: IO (Maybe (Int, Bool))
  -- ^ (level, is muted) of the media stream
  , stepVolume :: Int -> IO ()
  }

data AdbTimeout = AdbTimeout
  deriving (Show)

instance Exception AdbTimeout

youtubeApp :: String
youtubeApp = "com.google.android.youtube.tv"

devNull :: IOMode -> IO Handle
devNull = openFile "/dev/null"

-- | Standard output of a command; throws 'AdbTimeout' after the given seconds.
readCommand :: Double -> String -> [String] -> IO B.ByteString
readCommand secs cmd args = do
  inH <- devNull ReadMode
  errH <- devNull WriteMode
  let p = (proc cmd args) {std_in = UseHandle inH, std_out = CreatePipe, std_err = UseHandle errH}
  bracket (createProcess p) cleanupProcess $ \case
    (_, Just out, _, ph) ->
      timeout (round (secs * 1e6)) (B.hGetContents out) >>= \case
        Nothing -> terminateProcess ph >> throwIO AdbTimeout
        Just s -> s <$ waitForProcess ph
    _ -> pure B.empty

run :: String -> Double -> [String] -> IO B.ByteString
run serial secs args = readCommand secs "adb" ("-s" : serial : args)

sh :: String -> String -> IO String
sh serial cmd = T.unpack . decodeUtf8With lenientDecode <$> run serial 10 ["shell", cmd]

-- | A TV at "host:port".
adbTv :: String -> Tv Frame
adbTv serial =
  Tv
    { youtube = parseYoutube <$> sh serial "dumpsys window | grep mCurrentFocus; dumpsys media_session"
    , shot = do
        let stride = screenW * 4
        raw <- run serial 10 ["exec-out", "screencap 2>/dev/null | tail -c +" <> show (16 + row0 * stride + 1)
                                          <> " | head -c " <> show (rows * stride)]
        pure (if B.length raw == captureBytes then fromScreencap raw else Nothing)
    , screen = do
        raw <- run serial 20 ["exec-out", "screencap -p 2>/dev/null"]
        let (_, png) = B.breakSubstring "\x89PNG" raw
        pure (if B.null png then Nothing else Just png)
    , pressOk = () <$ sh serial "input keyevent KEYCODE_DPAD_CENTER"
    , play = () <$ sh serial "input keyevent KEYCODE_MEDIA_PLAY"
    , volume = parseVolume <$> sh serial "dumpsys audio | grep -A6 'STREAM_MUSIC:'"
    , stepVolume = \steps -> do
        -- `cmd audio set-volume` and `cmd media_session volume --set` are ignored by some TVs.
        let key = if steps > 0 then " KEYCODE_VOLUME_UP" else " KEYCODE_VOLUME_DOWN"
            n = abs steps
        mapM_ (\done -> sh serial ("input keyevent" <> concat (replicate (min 20 (n - done)) key)))
              [0, 20 .. n - 1]
    }

-- | Connects ADB; True when the TV is ready.
connect :: String -> IO Bool
connect serial = do
  _ <- readCommand 20 "adb" ["connect", serial]
  (== "device") . BC.strip <$> run serial 10 ["get-state"]

-- | (foreground app, is it playing), Nothing when the screen is off.
usage :: String -> IO (Maybe (String, Bool))
usage serial =
  parseUsage <$> sh serial "dumpsys power | grep mWakefulness=; dumpsys window | grep mCurrentFocus; dumpsys media_session"

-- | The command that prints YouTube player switches.
logcat :: String -> CreateProcess
logcat serial = proc "adb" ["-s", serial, "logcat", "-v", "brief", "-T", "1", "-s", "MediaSessionStack:I"]

-- | Text after the first occurrence of a needle.
after :: String -> String -> Maybe String
after needle = listToMaybe . mapMaybe (stripPrefix needle) . tails

-- | [(package, is playing, position ms)] from @dumpsys media_session@.
sessions :: String -> [(String, Bool, Int)]
sessions = go Nothing . lines
  where
    go _ [] = []
    go app (l : ls)
      | Just rest <- stripPrefix "package=" (dropWhile isSpace l), (p@(_ : _), _) <- break isSpace rest = go (Just p) ls
      | Just p <- app, Just s <- playback l = let (st, pos) = s in (p, st `elem` ["PLAYING", "3"], pos) : go Nothing ls
      | otherwise = go app ls
    playback l = do
      rest <- after "PlaybackState {state=" l
      let (st, rest') = span word rest
      pos <- after "position=" rest'
      let (sign, digits) = case pos of '-' : d -> (negate, d); d -> (id, d)
      case takeWhile isDigit digits of
        "" -> Nothing
        n | not (null st) -> Just (st, sign (read n))
        _ -> Nothing
    word c = isAlphaNum c || c == '_'

parseYoutube :: String -> Maybe (Bool, Int)
parseYoutube out
  | any (maybe False (youtubeApp `isInfixOf`) . after "mCurrentFocus=") (lines out) =
      listToMaybe [(playing, pos) | (app, playing, pos) <- sessions out, app == youtubeApp]
  | otherwise = Nothing

parseUsage :: String -> Maybe (String, Bool)
parseUsage out = do
  app <- listToMaybe (mapMaybe focus (lines out))
  if "mWakefulness=Awake" `isInfixOf` out
    then Just (app, or [playing | (a, playing, _) <- sessions out, a == app])
    else Nothing
  where
    focus l = do
      rest <- after "mCurrentFocus=Window{" l
      (_ : _, ' ' : r1) <- Just (break isSpace rest)
      (_ : _, ' ' : r2) <- Just (break isSpace r1)
      (name@(_ : _), '/' : _) <- Just (span (\c -> isAlphaNum c || c == '_' || c == '.') r2)
      Just name

parseVolume :: String -> Maybe (Int, Bool)
parseVolume out = do
  mute <- after "Muted: " out
  muted <- if "true" `isPrefixOf` mute then Just True else if "false" `isPrefixOf` mute then Just False else Nothing
  level <- after "streamVolume:" out
  case takeWhile isDigit level of
    "" -> Nothing
    n -> Just (read n, muted)
