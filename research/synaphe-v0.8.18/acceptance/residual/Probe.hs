{-# LANGUAGE OverloadedStrings #-}
-- A constant, exact four-run terminal with two similarly sized counter histories.
module Main where
import Control.Exception (bracket)
import Control.Monad (unless, forM, forM_)
import qualified Data.ByteString as B
import Data.IORef
import qualified Common as C
import qualified Database.PostgreSQL.Simple as Q
import Codecs (counterRegistration,businessRegistrations)
import Synaphe.Storage
import Synaphe.Storage.Backend (RunHead(..))
import Synaphe.Storage.PostgreSQL
import Synaphe.Storage.PostgreSQL.Shadow
import qualified Synaphe.Storage.PostgreSQL.Testing as T
import qualified WorkerDemo
import System.Environment (getArgs)
import System.IO (hSetBuffering,BufferMode(..),stdout)

sizes :: IO [(Integer,Int,Integer)]
sizes=bracket (Q.connectPostgreSQL "") Q.close $ \c -> Q.query_ c
  "SELECT rid,count(*),8*greatest(320*count(*),sum(octet_length(body))) FROM synaphe08.receipt WHERE rid IS NOT NULL GROUP BY rid ORDER BY 1"

main :: IO ()
main=do
  hSetBuffering stdout LineBuffering
  [mode] <- getArgs
  ((1,firstN,firstBytes):(2,secondN,secondBytes):_) <- sizes
  let release=Deployment "synaphe-review14-constant"
      req=PrefixRequest C.owner C.era release "business/1" (counterRegistration:businessRegistrations)
      backend=registeredBackend (req Original Nothing)
      dest="dbname=shadow"
      rotation=ActivationId "rotate"
      final=151592
      full=firstBytes+secondBytes+final
      roomy=512*1024*1024
      business=[Run 3,Run 4]
      opener cap=openActivatedWithSharedCache cap business "" backend Manual release
      describe stage handles = do
        charges <- mapM T.cacheEstimate handles
        heads <- mapM T.cacheHeads handles
        total <- T.retainedBytes
        unless (sum charges==total && total<=full) (fail "accounting")
        putStrLn (unwords ["RESIDENT",stage,show total,show heads])
      whenBound stage copies
        | take 4 stage=="fit-" = unless (copies==0) (fail ("exact budget "++stage))
        | stage=="grown" || take 7 stage=="handle-" || take 8 stage=="process-" =
            unless (copies<=3) (fail ("residual budget "++show (stage,copies)))
        | otherwise = pure ()
      whenFull stage placement
        | take 4 stage=="fit-" = unless (null (omittedHeads placement) && null (differentHeads placement)) (fail "exact placement")
        | stage=="grown" || take 7 stage=="handle-" || take 8 stage=="process-" =
            unless (null (omittedHeads placement) && length (differentHeads placement)==1) (fail "partial placement")
        | otherwise = pure ()
      probe stage terminal handles route order = do
        describe stage handles
        let requested=zipWith (\r n -> RunHead (Run r) (fromIntegral n)) [1..] [firstN,secondN,17,22]
        placement <- cachePlacement (route (Run 1)) requested
        putStrLn ("PLACEMENT "++stage++" "++show placement)
        whenFull stage placement
        results <- forM order $ \rid -> do
          copied <- newIORef (0::Int)
          let trace (T.Copied _ k)=modifyIORef' copied (+k)
              trace _=pure ()
          work <- C.get (T.instrument (route rid) trace) (NextWork rid)
          unless (work == (if rid `elem` business then RunComplete else NoWork)) (fail "wrong work")
          total <- T.retainedBytes
          charges <- mapM T.cacheEstimate handles
          unless (sum charges==total && total<=full) (fail "changing charge")
          readIORef copied
        whenBound stage (sum results)
        Right after <- restoreManifest (route (Run 1)) release
        unless (terminal==after) (fail "changed terminal")
        putStrLn (unwords ["COPIES",stage,show results,show (sum results)])
        Right (Page [] Nothing Nothing) <- discover (storage (route (Run 1))) Nothing 10
        mapM_ close handles
        0 <- T.retainedBytes
        pure ()
      inspect tag cap token terminal = do
        Right pin <- readPin <$> B.readFile "cut"
        before <- T.retainedBytes
        Right (PrefixReport (PrefixAgrees 4 n 7) Nothing (Just preview)) <-
          inspectSharedPrefix cap business (Just 7) "" Manual (req (Activated token) (Just terminal)) dest pin
        unless (n==34+fromIntegral (firstN+secondN)) (fail "cut")
        after <- T.retainedBytes
        unless (before==after) (fail "diagnostic retained capacity")
        putStrLn (unwords ["PREVIEW",tag,"handle",show cap,"process-in-use",show before,show preview])
      alternate=concat (replicate 3 [Run 1,Run 3,Run 2,Run 4])
      reverseOrder=concat (replicate 3 [Run 2,Run 4,Run 1,Run 3])
      grouped=concatMap (replicate 3) [Run 1,Run 3,Run 2,Run 4]
  True <- configureRecovery roomy roomy
  putStrLn (unwords ["CASE",mode,"full",show full,"counters",show firstN,show secondN])
  case mode of
    name | name `elem` ["active","pressure","control"] -> do
      Right db <- reopen "" backend Manual
      Right () <- installShadow dest
      ref <- newIORef []
      copiedRows <- newIORef (0::Int)
      let tally (T.Copied _ k)=modifyIORef' copiedRows (+k)
          tally _=pure ()
          marker stage=do
            [(_,handle)] <- readIORef ref
            describe stage [handle]
            n <- readIORef copiedRows
            putStrLn (unwords ["WORK",stage,"copied",show n])
          handover ids = do
            unless (ids==business) (fail "business ids")
            Right (point,plan) <- prepareStop db release
            B.writeFile "point" (manifestBytes point)
            Right () <- takeOfflinePrepared plan point
            Right permit <- verifyOffline "" backend Manual release point
            Right token <- activate permit rotation
            Left Fenced <- checkReady db
            close db
            Right pin <- capturePrefix "" Manual (req (Activated token) Nothing) dest
            B.writeFile "cut" (pinBytes pin)
            sizes >>= \shape -> putStrLn ("INITIAL "++show shape)
            live <- if mode=="active" then do
                Right handle <- opener (full-1) token
                pure handle
              else do
                available <- sum . map (\(_,_,w) -> w) <$> sizes
                True <- configureRecovery roomy available
                Right competing <- opener available token
                Right exact <- restoreManifest competing release
                describe "first-owner" [competing]
                Right handle <- if mode=="control" then close competing >> opener available token
                                else opener available token
                unless (mode=="control") $ do
                  describe "target-open" [competing,handle]
                  close competing
                let checkPreview = do
                      Right (PrefixReport (PrefixAgrees 4 _ 0) Nothing (Just preview)) <-
                        inspectSharedPrefix available business (Just 0) "" Manual
                          (req (Activated token) (Just exact)) dest pin
                      print preview
                describe "live-at-inspection" [handle]
                checkPreview
                Right unchanged <- restoreManifest handle release
                unless (unchanged==exact) (fail "changed worker terminal")
                pure handle
            writeIORef ref [(token,live)]
            marker "Ready"
            pure (storage (T.instrument live tally))
      WorkerDemo.exerciseObserved marker C.owner C.era (storage db) (\t -> advanceTo db t >>= either (fail.show) pure) handover
      marker "IntentsResolved"
      [(token,live)] <- readIORef ref
      shape <- sizes
      putStrLn ("FINAL "++show shape)
      unless (sum [w | (_,_,w)<-shape]==full) (fail "unexpected final charge")
      Right terminal <- restoreManifest live release
      B.writeFile "terminal" (manifestBytes terminal)
      if mode=="active" then do
        probe "grown" terminal [live] (const live) alternate
        inspect "grown" (full-1) token terminal
      else do
        close live
        0 <- T.retainedBytes
        pure ()
    "sample" -> do
      Right point <- readManifest <$> B.readFile "point"
      Right terminal <- readManifest <$> B.readFile "terminal"
      Right (Active token) <- checkActivation "" backend Manual release point rotation
      forM_ [("fit",full,roomy),("handle",full-1,roomy),("process",full,full-1)] $ \(tag,cap,process) -> do
        True <- configureRecovery roomy process
        inspect tag cap token terminal
        forM_ [("alternate",alternate),("reverse",reverseOrder),("grouped",grouped)] $ \(patternName,order) -> do
          Right live <- opener cap token
          probe (tag++"-"++patternName) terminal [live] (const live) order
      True <- configureRecovery roomy (full-1)
      Right mainHandle <- openActivatedWithHints (firstBytes+final) (business++[Run 1]) "" backend Manual release token
      Right secondHandle <- openActivatedWithHints (secondBytes-1) [Run 2] "" backend Manual release token
      probe "routed" terminal [mainHandle,secondHandle] (\r -> if r==Run 2 then secondHandle else mainHandle) alternate
      True <- configureRecovery roomy full
      inspect "before-other-user" full token terminal
      Right competing <- opener full token
      inspect "while-other-user" full token terminal
      Right target <- opener full token
      describe "two-handles" [competing,target]
      close competing
      inspect "after-other-user" full token terminal
      probe "late-room" terminal [target] (const target) alternate
    _ -> fail "mode"
