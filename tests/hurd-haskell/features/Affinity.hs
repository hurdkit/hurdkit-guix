{-# LANGUAGE ForeignFunctionInterface #-}

-- | +RTS -qa: the thread of capability i may run only on processors whose
-- number is i modulo the number of capabilities.  Where the system has no
-- such affinity the check says SKIP with the error it gets; the program has
-- to run right with the option there too.  Run with -N4 -qa; without -qa it
-- has to say FAIL.
module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import Data.Bits
import Data.Word
import Foreign
import Foreign.C
import GHC.Conc
import Rc

foreign import ccall unsafe "rc_affinity" affinity :: Ptr Word64 -> IO CInt

check :: Ctx -> IO String
check _ = do
  caps <- getNumCapabilities
  processors <- getNumProcessors
  found <- onCaps
    [ do total <- evaluate (added [1 .. 100000 + i])
         (cap, _) <- myThreadId >>= threadCapability
         alloca $ \p -> do
           poke p 0
           err <- affinity p
           mask' <- peek p
           pure (cap, total, err, mask')
    | i <- [0 .. caps - 1] ]
  forM_ (zip [0 ..] found) $ \(i, (cap, total, _, _)) -> do
    same "capability" i cap
    same "sum" ((100000 + i) * (100001 + i) `div` 2) total
  case [ err | (_, _, err, _) <- found, err /= 0 ] of
    (err : _)
      | Errno err == eNOSYS ->
          skip "no processor affinity here (sched_getaffinity: ENOSYS); -qa ran and did nothing"
      | otherwise -> failed ("sched_getaffinity: error " ++ show err)
    [] -> do
      when (processors < caps) (skip "fewer processors than capabilities")
      forM_ (zip [0 :: Int ..] found) $ \(i, (_, _, _, m)) -> do
        let cpus = [ c | c <- [0 .. 63], testBit m c ]
        require (not (null cpus) && all (\c -> c `mod` caps == i) cpus)
          ("capability " ++ show i ++ " may run on " ++ show cpus)
      pure ("capabilities=" ++ show caps ++ " processors=" ++ show processors)

main :: IO ()
main = runChecks [Check "affinity" 60 check] []
