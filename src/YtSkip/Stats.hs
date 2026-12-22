{-# LANGUAGE OverloadedStrings #-}
-- | Viewing statistics in SQLite. Other tools read this schema: keep it.
module YtSkip.Stats (Stats, openStats, recordAd, recordUse, usageRows) where

import Control.Exception (bracket)
import Data.Int (Int64)
import qualified Data.Text as T
import Database.SQLite3

newtype Stats = Stats FilePath

withDb :: Stats -> (Database -> IO a) -> IO a
withDb (Stats path) = bracket open' close
  where
    open' = do
      db <- open (T.pack path)
      exec db "PRAGMA busy_timeout = 10000"
      pure db

openStats :: FilePath -> IO Stats
openStats path = do
  let st = Stats path
  withDb st $ \db -> do
    exec db "CREATE TABLE IF NOT EXISTS usage(hour INTEGER, app TEXT, seconds REAL, playing REAL, PRIMARY KEY(hour, app))"
    exec db "CREATE TABLE IF NOT EXISTS ads(ts INTEGER, seconds REAL, result TEXT, muted INTEGER)"
  pure st

run :: Stats -> T.Text -> [SQLData] -> IO ()
run st sql params = withDb st $ \db ->
  bracket (prepare db sql) finalize $ \stmt -> bind stmt params >> () <$ step stmt

-- | An ad: start time (Unix seconds), duration, "skipped" or "played", turned down.
recordAd :: Stats -> Double -> Double -> String -> Bool -> IO ()
recordAd st ts seconds result muted =
  run st "INSERT INTO ads VALUES(?,?,?,?)"
    [ SQLInteger (floor ts)
    , SQLFloat (fromIntegral (round (seconds * 10) :: Int64) / 10)
    , SQLText (T.pack result)
    , SQLInteger (if muted then 1 else 0) ]

-- | Seconds spent in an app, added to its hour.
recordUse :: Stats -> Double -> String -> Double -> Bool -> IO ()
recordUse st ts app seconds playing =
  run st "INSERT INTO usage VALUES(?,?,?,?) ON CONFLICT(hour, app) DO UPDATE SET \
         \seconds=seconds+excluded.seconds, playing=playing+excluded.playing"
    [ SQLInteger (floor (ts / 3600) * 3600)
    , SQLText (T.pack app)
    , SQLFloat seconds
    , SQLFloat (if playing then seconds else 0) ]

-- | All usage rows, for tests and diagnosis.
usageRows :: Stats -> IO [[SQLData]]
usageRows st = withDb st $ \db ->
  bracket (prepare db "SELECT * FROM usage ORDER BY hour, app") finalize $ \stmt ->
    let loop = step stmt >>= \case
          Row -> (:) <$> columns stmt <*> loop
          Done -> pure []
     in loop
