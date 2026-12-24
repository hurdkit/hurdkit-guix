-- | The little of tasty-hunit that the unix library's test programs use.
module Test.Tasty.HUnit
  ( Assertion, testCase, assertFailure, assertBool, assertEqual, (@?=), (@?)
  ) where

import Control.Monad
import Test.Tasty

type Assertion = IO ()

testCase :: String -> Assertion -> TestTree
testCase = TestCase

assertFailure :: String -> IO a
assertFailure = ioError . userError

assertBool :: String -> Bool -> Assertion
assertBool message ok = unless ok (assertFailure message)

assertEqual :: (Eq a, Show a) => String -> a -> a -> Assertion
assertEqual message expected actual =
  unless (expected == actual) . assertFailure $
    message ++ " expected " ++ show expected ++ " but got " ++ show actual

(@?=) :: (Eq a, Show a) => a -> a -> Assertion
actual @?= expected = assertEqual "" expected actual

(@?) :: Bool -> String -> Assertion
ok @? message = assertBool message ok

infix 1 @?=, @?
