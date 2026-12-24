-- | The little of tasty that the unix library's test programs use, so that
-- they build with a compiler's own packages (lib-suites.sh).  Every case
-- runs; any failure fails the program.
module Test.Tasty (TestTree (..), testGroup, defaultMain) where

import Control.Exception
import Control.Monad
import System.Exit

data TestTree = TestCase String (IO ()) | TestGroup String [TestTree]

testGroup :: String -> [TestTree] -> TestTree
testGroup = TestGroup

defaultMain :: TestTree -> IO ()
defaultMain tree = do
  failed <- run tree
  unless (failed == (0 :: Int)) exitFailure
  where
    run (TestGroup _ trees) = sum <$> mapM run trees
    run (TestCase name act) = do
      result <- try act
      case result of
        Right () -> putStrLn ("ok " ++ name) >> pure 0
        Left (e :: SomeException) -> do
          putStrLn ("FAILED " ++ name ++ ": " ++ displayException e)
          pure 1
