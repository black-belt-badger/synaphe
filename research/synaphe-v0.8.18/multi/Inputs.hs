module Inputs where
import Counter (spec)
import Common (message)
import Synaphe.Storage
import Synaphe.Storage.Program (identify)

start :: Int -> Start
start j = identify (spec (-1)) (100+fromIntegral j)

run :: Int -> Run
run = Run . fromIntegral

key :: Int -> String -> String
key j s = show j ++ "/" ++ s

event :: Int -> Int -> Envelope
event j i = message (run j) (key j (show i)) True (show i)
