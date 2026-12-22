-- | Recognises the ad controls of the YouTube TV app in a strip of the screen.
--
-- Positions were measured on a 1920x1080 TV with the app in Polish ("Pomiń" =
-- Skip, "Dalej" = Next). All horizontal positions are at half resolution.
module YtSkip.Vision
  ( Frame (..)
  , Button
  , screenW, row0, rows, frameW, frameH, captureTop
  , buttons, pillRows, pillTop, pillH, margins, ring, shifts
  , captureBytes, fromScreencap, toPpm
  , white, ringVisible, buttonAt, classify, classifyWith, findPill
  ) where

import Data.Array.Unboxed (UArray, listArray, (!))
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.Unsafe as BU
import Data.List (find, sortOn)
import Data.Maybe (listToMaybe)

-- | The captured strip at half resolution, 3 bytes (RGB) per pixel, row by row.
newtype Frame = Frame B.ByteString
  deriving (Eq, Show)

type Button = String

screenW, row0, rows, frameW, frameH, captureTop :: Int
screenW = 1920
row0 = 910                      -- first captured row (full resolution)
rows = 124                      -- captured rows (full resolution)
frameW = screenW `div` 2        -- analysed at half resolution
frameH = rows `div` 2
captureTop = row0 `div` 2 - 440 -- offset against the 960x100 sample strips

-- | Horizontal range of each button.
buttons :: [(Button, (Int, Int))]
buttons = [("skip", (815, 872)), ("next", (756, 802))]

pillRows :: (Int, Int)
pillRows = (37, 55)

-- | The pill inside the captured strip.
pillTop, pillH :: Int
pillTop = 13
pillH = 36

-- | Rows just above and below the pill.
margins :: [(Int, Int)]
margins = [(17, 23), (69, 75)]

-- | Bounds of the yellow countdown ring: x0, x1, y0, y1.
ring :: (Int, Int, Int, Int)
ring = (884, 922, 28, 64)

-- | Controls move left when an ad opens its side panel.
shifts :: [Int]
shifts = [0, -321]

-- | Bytes the TV sends for the captured rows (RGBA, full resolution).
captureBytes :: Int
captureBytes = rows * screenW * 4

-- | Every second pixel of every second row of a raw RGBA capture.
fromScreencap :: B.ByteString -> Maybe Frame
fromScreencap raw
  | B.length raw /= captureBytes = Nothing
  | otherwise = Just . Frame . fst $ B.unfoldrN (frameW * frameH * 3) pick 0
  where
    stride = screenW * 4
    pick i =
      let (p, c) = i `quotRem` 3
          (y, x) = p `quotRem` frameW
       in Just (BU.unsafeIndex raw (y * 2 * stride + x * 8 + c), i + 1)

-- | The frame as a binary PPM picture.
toPpm :: Frame -> B.ByteString
toPpm (Frame b) = BC.pack ("P6 " <> show frameW <> " " <> show frameH <> " 255\n") <> b

px :: Frame -> Int -> Int -> (Int, Int, Int)
px (Frame b) x y = (at i, at (i + 1), at (i + 2))
  where
    i = (y * frameW + x) * 3
    at = fromIntegral . B.index b

isWhite :: (Int, Int, Int) -> Bool
isWhite (r, g, b) = minimum [r, g, b] >= 215

-- | Share of white pixels in a rectangle.
white :: Frame -> Int -> Int -> Int -> Int -> Double
white f x0 x1 y0 y1 =
  fromIntegral (length [() | y <- [y0 .. y1 - 1], x <- [x0 .. x1 - 1], isWhite (px f x y)])
    / fromIntegral ((x1 - x0) * (y1 - y0))

-- | Yellow countdown ring with yellow digits on a dark disc, and a gap between them.
ringVisible :: Frame -> Int -> Int -> Bool
ringVisible f top dx =
  count isYellow disc >= 15
    && ratio (count dark disc) (length disc) >= 0.5
    && ratio (count isYellow gap) (length gap) <= 0.05
  where
    (rx0, rx1, y0, y1) = ring
    (x0, x1) = (rx0 + dx, rx1 + dx)
    cx = fromIntegral (x0 + x1) / 2 :: Double
    cy = fromIntegral (y0 + y1) / 2
    points =
      [ (d, px f x (y - top))
      | y <- [y0 .. y1 - 1], x <- [x0 .. x1 - 1]
      , let d = sqrt ((fromIntegral x - cx) ^ (2 :: Int) + (fromIntegral y - cy) ^ (2 :: Int))
      , d <= 19 ]
    disc = map snd points
    gap = [c | (d, c) <- points, d >= 12, d <= 14]
    isYellow (r, g, b) = r > 190 && g > 130 && g < 220 && b < 110
    dark (r, g, b) = maximum [r, g, b] < 110
    count p = length . filter p
    ratio :: Int -> Int -> Double
    ratio a b = if b == 0 then 0 else fromIntegral a / fromIntegral b

-- | A white pill with dark text at the place of a button, with dark rows around it.
buttonAt :: Frame -> Int -> Int -> Maybe Button
buttonAt f top dx = fst <$> find pill buttons
  where
    pill (_, (bx0, bx1)) =
      let (x0, x1) = (bx0 + dx, bx1 + dx)
          w = white f x0 x1 (fst pillRows - top) (snd pillRows - top)
       in w >= 0.45 && w <= 0.95
            && all (\(a, b) -> white f x0 x1 (a - top) (b - top) <= 0.12) margins

-- | (button, is the countdown ring visible)
classify :: Frame -> (Maybe Button, Bool)
classify = classifyWith buttonAt

classifyWith :: (Frame -> Int -> Int -> Maybe Button) -> Frame -> (Maybe Button, Bool)
classifyWith button f = case filter (ringVisible f captureTop) shifts of
  -- "Skip" replaces the countdown; both at once is a white shape in the ad.
  dx : _ -> (case button f captureTop dx of Just "skip" -> Nothing; b -> b, True)
  [] -> (button f captureTop 0, False)

-- | Left edge of a white button anywhere in the strip.
--
-- A side panel opened by an ad moves the whole row of controls to the left. Ads
-- may contain white shapes too, so this is only used once the ad is confirmed.
findPill :: Frame -> Maybe Int
findPill f =
  listToMaybe
    [ x0
    | top <- sortOn (\t -> abs (t - pillTop)) [5 .. frameH - pillH - 6]
    , (x0, x1) <- runs (body top)
    , x1 - x0 >= 30, x1 - x0 < 90
    , let label = [(y, x) | y <- [top + 11 .. top + pillH - 12], x <- [x0 .. x1 - 1]]
          fill = fromIntegral (length (filter (uncurry w) label)) / fromIntegral (length label) :: Double
          beyond = [w y x | y <- [top + 8, top + 12 .. top + pillH - 9], x <- [x0 - 24, x0 - 20], x >= 0]
    , fill >= 0.4, fill <= 0.95, not (or beyond) ]
  where
    whites :: UArray Int Bool
    whites = listArray (0, frameW * frameH - 1) [isWhite (px f x y) | y <- [0 .. frameH - 1], x <- [0 .. frameW - 1]]
    w y x = whites ! (y * frameW + x)
    body top =
      [ all (\d -> w (top + d) x) [3, 5, pillH - 6, pillH - 4]
          && not (any (\d -> w (top + d) x) [-5, -3, pillH + 2, pillH + 4])
      | x <- [0 .. frameW - 1] ]

-- | Maximal runs of True as [start, end).
runs :: [Bool] -> [(Int, Int)]
runs = go 0
  where
    go _ [] = []
    go i bs@(b : _) =
      let (r, rest) = span (== b) bs
          n = length r
       in (if b then ((i, i + n) :) else id) (go (i + n) rest)
