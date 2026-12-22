-- | Timestamped log lines on standard output (the systemd journal).
module YtSkip.Log (say, pyBool, pyMaybe) where

import Data.Time (defaultTimeLocale, formatTime, getZonedTime)
import System.IO (hFlush, hPutStr, stdout)

say :: String -> IO ()
say msg = do
  now <- getZonedTime
  hPutStr stdout (formatTime defaultTimeLocale "%F %T " now <> msg <> "\n")
  hFlush stdout

pyBool :: Bool -> String
pyBool b = if b then "True" else "False"

pyMaybe :: (a -> String) -> Maybe a -> String
pyMaybe = maybe "None"
