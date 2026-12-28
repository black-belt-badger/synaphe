{-# LANGUAGE OverloadedStrings #-}
-- Lab-only bulk fixture for fresh, private databases. Never a storage driver.
module Main where
import Counter (cfg,initialise)
import Inputs
import Common (write,get)
import Control.Monad (forM_)
import Common (req)
import Data.ByteString (ByteString)
import qualified Data.Binary as Bin
import qualified Data.ByteString.Lazy as BL
import Control.Monad (unless, void)
import System.Environment (getArgs)
import Synaphe.Storage
import qualified Synaphe.Storage.Backend as K
import Synaphe.Storage.PostgreSQL
import qualified Database.PostgreSQL.Simple as Q

blob :: Bin.Binary a => a -> Q.Binary ByteString
blob = Q.Binary . BL.toStrict . Bin.encode

-- Unique, consecutive IDs and message labels. Only the first command starts
-- a run. Every step consumes a new operation and lives at manual time zero.
access :: Int -> Maybe K.StoredRun -> K.Access IO
access j current = K.Access (const (pure Nothing)) (const (pure Nothing))
  (const (pure False)) (const (pure Nothing)) (\r -> if r == run j then pure current else fail "run")
  (pure (run j)) (pure 0)

type Row = (Int, Q.Binary ByteString, Q.Binary ByteString, Maybe (Q.Binary ByteString))
advance :: Int -> Maybe K.StoredRun -> Int -> String -> Command a -> Maybe Message -> IO (a,K.StoredRun,Row)
advance j old h opKey cmd msg = do
  prepared <- either (fail . show) pure $ K.prepare cfg (req opKey cmd)
  Right (K.CommitNeeded b) <- K.decide (access j old) prepared
  Just current <- pure (K.changedRun b)
  let row = K.record b
  unless (K.runHead current == K.RunHead (run j) (fromIntegral h) && K.recordTime row==0) (fail "step")
  pure (K.answer b,current,(h,blob (K.recordId row),Q.Binary (K.encodeRecord row),blob <$> msg))

generate :: Q.Connection -> Int -> Int -> IO ()
generate conn j n = do
  let Start business _ _ resources = (start j)
  unless (null resources) (fail "fixture must be resource free")
  void $ Q.execute conn "INSERT INTO public.initial VALUES(?,?,?,?)" (j,blob business,blob (start j),blob ([] :: [Reason]))
  (Created rid,first,row) <- advance j Nothing 1 (key j "start") (StartOrLoad (start j)) Nothing
  unless (rid==run j) (fail "binding")
  let flush rows = void $ Q.executeMany conn "INSERT INTO public.seed VALUES(?,?,?,?,?)" [(j,h,op,b,m) | (h,op,b,m)<-reverse rows]
      go i old rows
        | i == n = flush rows
        | otherwise = do
            let env@(Envelope _ msg _ _) = event j i
            (Inserted _,admitted,a) <- advance j (Just old) (2*i+2) (key j ("admit/"++show i)) (Admit env) (Just msg)
            Right (Found (Just p)) <- K.query cfg (access j (Just admitted)) (NextPlan (run j))
            (Saved (Accepted (Turn rev _ _ _)),next,b) <- advance j (Just admitted) (2*i+3) (key j ("publish/"++show i)) (Publish p) Nothing
            unless (rev==Rev (fromIntegral i+1) && K.workSchedule next == [(0,[])]) (fail "turn or schedule")
            let batch = b:a:rows
            if i `mod` 256 == 255 then flush batch >> go (i+1) next [] else go (i+1) next batch
  go 0 first [row]

main :: IO ()
main = getArgs >>= \args -> case args of
  ["init"] -> initialise >>= close
  ["init",width] -> do
    Right () <- installSchema ""
    Right db <- initialize "" cfg Manual (read width)
    close db
  "stage":ns -> do
    db <- Q.connectPostgreSQL ""
    void $ Q.execute_ db "CREATE TABLE public.seed(r integer,h bigint,op bytea,body bytea,msg bytea,PRIMARY KEY(r,h))"
    void $ Q.execute_ db "CREATE TABLE public.initial(r integer PRIMARY KEY,k bytea,b bytea,reason bytea)"
    forM_ (zip [1..] (map read ns)) $ \(j,n) -> Q.withTransaction db (generate db j n)
    Q.close db
  "normal":ns -> do
    db <- initialise
    forM_ (zip [1..] (map read ns)) $ \(j,n) -> do
      Created rid <- write db (key j "start") (StartOrLoad (start j))
      unless (rid==run j) (fail "id")
      forM_ [0..n-1] $ \i -> do
        Inserted _ <- write db (key j ("admit/"++show i)) (Admit (event j i))
        Just p <- get db (NextPlan rid)
        Saved (Accepted _) <- write db (key j ("publish/"++show i)) (Publish p)
        pure ()
    close db
  _ -> fail "mode"
