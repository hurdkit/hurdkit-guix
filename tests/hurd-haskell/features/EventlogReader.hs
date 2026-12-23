-- | Reads a GHC eventlog from its first byte to its last: the header with
-- the event types, then events up to the end marker.  Anything else is an
-- error.
module EventlogReader (Event (..), readEvents) where

import qualified Data.ByteString as B
import qualified Data.Map as M

data Event = Event { eventType :: !Int, eventData :: !B.ByteString }

type Parse a = Either String a

readEvents :: FilePath -> IO (Either String [Event])
readEvents path = parse <$> B.readFile path

number :: Int -> B.ByteString -> Parse (Int, B.ByteString)
number n bytes
  | B.length bytes < n = Left "the file ends inside a field"
  | otherwise =
      Right ( B.foldl' (\v b -> v * 256 + fromIntegral b) 0 (B.take n bytes)
            , B.drop n bytes )

chunk :: Int -> B.ByteString -> Parse (B.ByteString, B.ByteString)
chunk n bytes
  | B.length bytes < n = Left "the file ends inside a record"
  | otherwise = Right (B.splitAt n bytes)

expect :: Int -> String -> B.ByteString -> Parse B.ByteString
expect want what bytes = do
  (got, rest) <- number 4 bytes
  if got == want then Right rest else Left ("no " ++ what)

parse :: B.ByteString -> Parse [Event]
parse bytes = do
  r1 <- expect 0x68647262 "header" bytes
  r2 <- expect 0x68657462 "list of event types" r1
  (sizes, r3) <- types M.empty r2
  r4 <- expect 0x68647265 "end of the header" r3
  r5 <- expect 0x64617462 "data" r4
  events sizes [] r5

types :: M.Map Int Int -> B.ByteString -> Parse (M.Map Int Int, B.ByteString)
types sizes bytes = do
  (mark, r1) <- number 4 bytes
  case mark of
    0x68657465 -> Right (sizes, r1)
    0x65746200 -> do
      (kind, r2) <- number 2 r1
      (size, r3) <- number 2 r2
      (dlen, r4) <- number 4 r3
      (_, r5) <- chunk dlen r4
      (elen, r6) <- number 4 r5
      (_, r7) <- chunk elen r6
      r8 <- expect 0x65746500 "end of an event type" r7
      types (M.insert kind size sizes) r8
    _ -> Left "the list of event types is damaged"

events :: M.Map Int Int -> [Event] -> B.ByteString -> Parse [Event]
events sizes seen bytes = do
  (kind, r1) <- number 2 bytes
  if kind == 0xffff
    then if B.null r1 then Right (reverse seen) else Left "bytes after the end"
    else case M.lookup kind sizes of
      Nothing -> Left ("an event of the undeclared type " ++ show kind)
      Just size -> do
        (_, r2) <- number 8 r1
        (len, r3) <- if size == 0xffff then number 2 r2 else Right (size, r2)
        (body, r4) <- chunk len r3
        events sizes (Event kind body : seen) r4
