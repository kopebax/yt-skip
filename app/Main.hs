module Main (main) where

import Control.Concurrent (forkIO, myThreadId, threadDelay, throwTo)
import Control.Concurrent.STM
import Control.Exception (catch, finally)
import Control.Monad (void, when)
import Data.IORef
import Data.List (isInfixOf)
import GHC.Clock (getMonotonicTime)
import Options.Applicative
import System.Directory (createDirectoryIfMissing, getHomeDirectory)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath ((</>))
import System.IO (BufferMode (..), hPutStrLn, hSetBuffering, stderr, stdout)
import System.Posix.Signals (Handler (..), installHandler, sigTERM)
import YtSkip.Log (say)
import qualified YtSkip.Skipper as S
import YtSkip.Sound (newSound, restore)
import qualified YtSkip.Stats as Stats
import YtSkip.Tv (AdbTimeout (..), adbTv, connect, logcat, usage)
import YtSkip.Vision (classify, findPill, toPpm)

data Options = Options {optTv :: Maybe String, optDry :: Bool}

options :: Parser Options
options =
  Options
    <$> optional (strOption (long "tv" <> metavar "HOST[:PORT]"
          <> help "address of the TV, port 5555 by default (environment: TV)"))
    <*> switch (long "dry" <> help "only log, never press or change the volume")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  envTv <- lookupEnv "TV"
  opts <- execParser (info (options <**> helper)
            (fullDesc <> progDesc "Presses Skip on YouTube ads on Android TV over ADB"))
  serial <- case optTv opts <|> (nonEmpty =<< envTv) of
    Nothing -> do
      hPutStrLn stderr "yt-skip: no TV address: use --tv or set TV"
      exitWith (ExitFailure 2)
    Just a -> pure (if ":" `isInfixOf` a then a else a <> ":5555") -- adb -s needs the full serial
  stateDir <- lookupEnv "STATE_DIRECTORY" >>= \case
    Just d | not (null d) -> pure d
    _ -> (</> ".local/state/yt-skip") <$> getHomeDirectory
  createDirectoryIfMissing True stateDir
  let dry = optDry opts
      tv = adbTv serial
      frames = stateDir </> "frames"
  sound <- newSound tv (stateDir </> "volume") dry say
  stats <- Stats.openStats (stateDir </> if dry then "dry.db" else "stats.db")
  mainThread <- myThreadId
  void $ installHandler sigTERM (Catch (throwTo mainThread ExitSuccess)) Nothing
  say ("start " <> serial <> if dry then " DRY" else "")
  when (not dry) $ void (forkIO (S.collectUsage say (usage serial) stats))
  lastAdRef <- newIORef (-1 / 0)
  online <- newIORef Nothing
  let watch = do
        ok <- connect serial `catch` \AdbTimeout -> pure False
        was <- readIORef online
        when (was /= Just ok) $ say (if ok then "TV connected" else "TV offline")
        writeIORef online (Just ok)
        when ok $ do
          q <- newTQueueIO
          void (forkIO (S.listen (logcat serial) q))
          getMonotonicTime >>= atomically . writeTQueue q . Just -- an ad may already be playing
          let env = S.Env
                { S.tv = tv, S.events = q, S.sound = sound, S.recordAd = Stats.recordAd stats
                , S.lastAd = lastAdRef, S.clock = getMonotonicTime, S.switched = S.switchedIn q
                , S.say = say, S.dry = dry, S.classify = classify, S.findPill = findPill
                , S.keepFrame = Just (\f -> S.saveFrame frames (toPpm f))
                , S.keepScreen = Just (S.saveScreen frames) }
              next = atomically (readTQueue q) >>= \case
                Nothing -> pure ()
                Just _ -> do
                  ( do S.handleSwitch env
                       idle <- atomically (isEmptyTQueue q)
                       when idle (restore sound) )
                    `catch` \AdbTimeout -> say "adb timeout"
                  next
          next
        threadDelay 15000000
        watch
  watch `finally` (restore sound `catch` \AdbTimeout -> say "adb timeout, sound will be restored on next start")
  where
    nonEmpty s = if null s then Nothing else Just s
