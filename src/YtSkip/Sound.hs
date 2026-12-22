-- | Turns the TV down for an ad.
--
-- Leaves alone a mute or level set with the remote. A marker file with the
-- previous level brings it back after a crash, restart or lost connection.
module YtSkip.Sound (Sound (..), adVolume, newSound, lower, restore) where

import Control.Monad (unless, when)
import Data.Char (isDigit, isSpace)
import Data.IORef
import System.Directory (doesFileExist, removeFile)
import YtSkip.Tv (Tv (..))

-- | Volume during ads (the TV scale is 0-100).
adVolume :: Int
adVolume = 4

data Sound f = Sound
  { tv :: Tv f
  , marker :: FilePath
  , dry :: Bool
  , low :: IORef Bool
  , say :: String -> IO ()
  }

newSound :: Tv f -> FilePath -> Bool -> (String -> IO ()) -> IO (Sound f)
newSound t path d logger = do
  quiet <- newIORef =<< doesFileExist path
  pure (Sound t path d quiet logger)

-- | Steps to the level, checking the result. True when reached.
setLevel :: Sound f -> Int -> IO Bool
setLevel s level = go (3 :: Int)
  where
    go 0 = (== Just level) . fmap fst <$> volume (tv s)
    go n =
      volume (tv s) >>= \case
        Nothing -> pure False
        Just (_, True) -> pure False
        Just (now, _)
          | now == level -> pure True
          | otherwise -> stepVolume (tv s) (level - now) >> go (n - 1)

lower :: Sound f -> IO ()
lower s = do
  isLow <- readIORef (low s)
  unless (isLow || dry s) $
    volume (tv s) >>= \case
      Just (now, False) | now > adVolume -> do
        writeFile (marker s) (show now)
        writeIORef (low s) True
        ok <- setLevel s adVolume
        say s ("volume " <> show now <> " -> " <> show adVolume <> if ok then "" else " FAILED")
      _ -> pure ()

restore :: Sound f -> IO ()
restore s = do
  isLow <- readIORef (low s)
  when isLow $
    volume (tv s) >>= \case
      Just (now, False) -> do
        exists <- doesFileExist (marker s)
        text <- if exists then strip <$> readFile' (marker s) else pure ""
        done <-
          if now /= adVolume || null text || not (all isDigit text)
            then True <$ say s ("volume changed with the remote, keeping " <> show now)
            else setLevel s (read text) >>= \case
              True -> True <$ say s ("volume back to " <> text)
              False -> False <$ say s "cannot restore the volume, will retry"
        when done $ do
          writeIORef (low s) False
          stillThere <- doesFileExist (marker s)
          when stillThere (removeFile (marker s))
      _ -> pure () -- unknown or muted with the remote: try again later
  where
    strip = reverse . dropWhile isSpace . reverse . dropWhile isSpace
    readFile' path = do
      c <- readFile path
      length c `seq` pure c
