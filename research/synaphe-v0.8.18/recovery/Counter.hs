{-# LANGUAGE OverloadedStrings #-}
module Counter where
import Common (owner,era,write,get,message)
import Control.Monad (unless, forM_)
import GHC.Clock (getMonotonicTimeNSec)
import qualified Synaphe as S
import Synaphe.Storage
import Synaphe.Storage.Program
import Synaphe.Storage.Backend (Backend(..))
import Synaphe.Storage.Conformance (fixture)
import Synaphe.Storage.PostgreSQL
-- Each accepted signal opens a fresh listener. Each old label remains in
-- the session. A deliberate code substitution keeps the definition tag.
spec :: Int -> Spec Integer () Bool () String ()
spec drift = out
  where
    out = fixture { workflow = wf, identify = key }
    key i = let Start k _ v rs = identify fixture i in Start k (formatOf out) v rs
    listen k = Right (S.Await () [S.Listen (S.Label (show (k::Int)))])
    wf = S.Workflow (S.Definition "counter" 1) (\_ _ -> listen 0)
          react S.noSettlement (const (S.Policy S.MustResolve S.SameOperationKey))
    react _ _ (S.Signalled (S.Label k) _) =
      let i=read k in if i==drift then Right (S.Complete ()) else listen (i+1)
    react _ _ _ = Left "unexpected input"
backend :: Int -> Backend
backend drift = Backend owner era [Program (spec drift)]
cold :: IO PostgreSQL
cold = reopen "" (backend (-1)) Manual >>= either (fail . show) pure
measure :: IO a -> IO (a,Double)
measure action = do
  a <- getMonotonicTimeNSec
  v <- action
  b <- getMonotonicTimeNSec
  pure (v,fromIntegral (b-a)/1e6)

cfg :: Backend
cfg = backend (-1)
counterStart :: Start
counterStart = identify (spec (-1)) 100
signal :: Int -> Envelope
signal i = message (Run 1) (show i) True (show i)
initialise :: IO PostgreSQL
initialise = initialiseWith Manual

sampled :: Clock
sampled = Sampled "constant-zero" (pure 0)

initialiseWith :: Clock -> IO PostgreSQL
initialiseWith clock = do
  Right () <- installSchema ""
  Right db <- initialize "" cfg clock 1
  pure db

ordinary :: Int -> IO ()
ordinary n = do
  db <- initialise
  Created (Run 1) <- write db "start" (StartOrLoad counterStart)
  forM_ [0..n-1] $ \i -> do
    Inserted _ <- write db ("admit/"++show i) (Admit (signal i))
    Just plan <- get db (NextPlan (Run 1))
    Saved (Accepted (Turn rev _ _ _)) <- write db ("publish/"++show i) (Publish plan)
    unless (rev == Rev (fromIntegral i+1)) (fail "turn")
  close db
