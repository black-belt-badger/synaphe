{-# LANGUAGE GADTs, RankNTypes, OverloadedStrings #-}
-- All submissions go to the original registration. Each alternate changes
-- one workflow only, after the normal fixtures' final admission clock.
module Main where

import Control.Exception (bracket)
import Control.Monad (unless, forM, forM_, foldM, when)
import Data.IORef
import qualified Data.ByteString as B
import qualified Database.PostgreSQL.Simple as Q
import qualified Common as C
import Codecs (businessRegistrations,codecs)
import qualified Synaphe as S
import Synaphe.Storage
import qualified Synaphe.Storage.Backend as K
import Synaphe.Storage.Program
import Synaphe.Storage.PostgreSQL
import Synaphe.Storage.PostgreSQL.Shadow
import qualified BranchDemo
import qualified Approval as A
import qualified Saga as FX
import StoragePrograms (ai,fx)
import System.IO (hSetBuffering,BufferMode(..),stdout)
import System.Environment (getArgs,getEnv)
import qualified System.Posix.Env.ByteString as Env
import qualified Data.ByteString.Char8 as Char8

variant :: String -> Registration -> Registration
variant family (Registration spec inv) =
    Registration (spec {workflow=wf {S.react=update}}) inv
  where
    wf=workflow spec
    results=if family=="AI" then [putResult ai A.ExecutionExcluded,putResult ai A.Done]
                           else [putResult fx FX.Returned,putResult fx FX.Purchased]
    update t s c = case S.react wf t s c of
      Right (S.Complete r) | t>=9 && putResult spec r `elem` results ->
        Right (S.Await s [S.Listen (S.Label "hypothetical-recheck")])
      decision -> decision

intercept :: (Plan -> IO ()) -> Storage IO -> Storage IO
intercept check store = store { submit=write }
  where
    write :: Request a -> IO (Write a)
    write req@(Request _ _ _ cmd) = do
      case cmd of
        Publish plan -> check plan
        _ -> pure ()
      submit store req

records :: IO [(B.ByteString,B.ByteString)]
records = bracket (Q.connectPostgreSQL "") Q.close $ \c ->
    Q.query_ c "SELECT op,body FROM synaphe08.receipt ORDER BY height"

compareAt :: K.Backend -> [Run] -> String -> S.Time -> Bool -> IO Int
compareAt backend runs family now differs = do
  rows <- records
  compareRows backend runs family now differs rows

compareRows :: K.Backend -> [Run] -> String -> S.Time -> Bool -> [(B.ByteString,B.ByteString)] -> IO Int
compareRows backend runs family now differs rows = do
  Right decoded <- pure (mapM (K.decodeRecord . snd) rows)
  let restore n = forM runs $ \r ->
        let mine = [x | x<-take n decoded,Just (K.RunHead rid _)<-[K.recordHead x],rid==r]
        in K.restoreRun backend (K.RunHead r (fromIntegral (length mine))) mine
      changed = [K.ShadowCodec spec s a e r |
                       Registration spec (Inverse s a e r)<-map (variant family) businessRegistrations]
  Right original <- pure (restore 34)
  Right frozen <- pure (mapM (K.freezeChecked codecs 8 8) original)
  let probe cs = do
        seed <- K.startShadow backend cs 8 now (map fst (take 34 rows)) frozen
        foldM K.pushShadow seed (drop 34 decoded)
  Right expected <- pure (restore (length rows))
  Right normal <- pure (probe codecs)
  Right alternate <- pure (probe changed)
  unless (K.shadowProjections normal==K.shadowProjections alternate) (fail "projection mismatch")
  forM_ [now..10] $ \sample -> do
    unless (K.finishShadow normal sample expected==Right ()) (fail "canonical fold")
    unless (K.finishShadow alternate sample expected==(if differs then Left Corrupt else Right ()))
      (fail ("unexpected drift "++show (family,now,sample,length rows,differs)))
  pure (length rows)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  [tick,mode] <- getArgs
  deployment <- getEnv "SYNAPHE_SHADOW_DEPLOYMENT"
  Just bundle <- Env.getEnv "SYNAPHE_SHADOW_CONFIGURATION"
  let at=read tick
      release=Deployment (Char8.pack deployment)
      config=PrefixRequest C.owner C.era release bundle
      catalog=[("business/1",businessRegistrations)]
  Right original <- pure (registeredRequest catalog C.owner C.era release bundle)
  Left Incompatible <- pure (registeredRequest catalog C.owner C.era release "business/other")
  Left Incompatible <- pure (registeredRequest (catalog++catalog) C.owner C.era release "business/1")
  let
      backend=registeredBackend (original Original Nothing)
      dest="dbname=shadow"
      full=1024*1024*1024
  Right () <- installSchema ""
  Right () <- installShadow dest
  Right db <- initialize "" backend Manual 1
  active <- newIORef (fail "missing clock")
  completed <- newIORef (fail "missing final check" :: IO ())
  let handover runs = do
        Right (point,plan) <- prepareStop db release
        Right () <- takeOfflinePrepared plan point
        Right permit <- verifyOffline "" backend Manual release point
        Right token <- activate permit (ActivationId "rotate")
        Left Fenced <- checkReady db
        close db
        let scope=Activated token
            open b cap=openActivatedWithCache cap "" b Manual release token
        Right live <- open backend full
        writeIORef active (advanceTo live at >>= either (fail.show) pure)
        Right start <- restoreManifest live release
        Right pin <- capturePrefix "" Manual (original scope (Just start)) dest
        let agree n snap cfg = do
              Right (PrefixReport (PrefixAgrees 2 34 k) Nothing (Just (CacheMatched 2 _ _))) <-
                inspectPrefix full Nothing "" Manual (cfg scope (Just snap)) dest pin
              unless (fromIntegral k==n-34) (fail "tail mismatch")
            altered family = config (map (variant family) businessRegistrations)
            check proposal@(Plan rid fmt rev trigger decision) = do
              let family=if rid==Run 1 then "AI" else "FX"
                  alt=altered family
                  other=registeredBackend (alt Original Nothing)
                  drift=case trigger of Mail _ (Position t _) -> t>=9; _ -> False
              n <- compareAt backend runs family at drift
              when (at==8 && n==39) $ do
                payloads <- records
                forM_ [34..39] $ \size -> forM_ ["AI","FX"] $ \focus -> do
                  _ <- compareRows backend runs focus 8 False (take size payloads)
                  pure ()
                putStrLn "PASS all six baseline cuts 34..39, both variants agree at samples 8..10"
              Right terminal <- restoreManifest live release
              agree n terminal original
              agree n terminal alt
              Right cold <- open backend 0
              Right warm <- open backend full
              Right drifted <- open other 0
              forM_ [live,cold,warm] $ \h -> do
                actual <- C.get h (NextPlan rid)
                unless (actual==Just proposal) (fail "canonical next plan")
              Just (Plan r f rev2 trigger2 decision2) <- C.get drifted (NextPlan rid)
              unless ((r,f,rev2,trigger2)==(rid,fmt,rev,trigger) && (decision/=decision2)==drift)
                (fail "unexpected alternate plan")
              when (at==8) $ do
                golden <- readFile ("golden-"++mode++"-"++family)
                unless (show (Just proposal)++"\n"==golden) (fail "golden")
              when (at>8) $ do
                golden <- readFile (tick++"-"++mode++"-"++show n)
                unless (show (Just proposal)++"\n"==golden) (fail "late decision differs from v16 plan")
                when drift $ unless (show (Just (Plan r f rev2 trigger2 decision2))++"\n"/=golden) (fail "unobserved drift")
                putStrLn ("PASS frozen late plan "++tick++" "++mode++" "++show n)
              mapM_ close [cold,warm,drifted]
              putStrLn (unwords ["PASS PRE",family,"cut",show n,show trigger,
                  "both self-checks matched, projections equal, divergence vs fixed replay",show drift])
        forM_ ["AI","FX"] $ \label -> do
          34 <- compareAt backend runs label 8 False
          agree 34 start (altered label)
        putStrLn "PASS CUT 34 both variants agree vs fixed replay at samples 8,9,10"
        writeIORef completed $ do
          Right terminal <- restoreManifest live release
          n <- length <$> records
          agree n terminal original
          when (at>8) $ forM_ ["AI","FX"] $ \label -> do
            Left Corrupt <- inspectPrefix full Nothing "" Manual (altered label scope (Just terminal)) dest pin
            pure ()
          close live
          putStrLn ("PASS FINAL reference replay and receipt count "++show n)
        pure (intercept check (storage live))
      marker "ReplyClock" = readIORef active >>= id
      marker _ = pure ()
  BranchDemo.exerciseObserved marker C.owner C.era (storage db)
    (\t -> advanceTo db t >>= either (fail.show) pure) handover
  readIORef completed >>= id
