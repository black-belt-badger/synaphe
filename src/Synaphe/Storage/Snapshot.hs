{-# LANGUAGE ExistentialQuantification, DeriveGeneric, DeriveAnyClass #-}
-- Internal shadow-only typed state. No Session or Machine decoder is
-- exported by a public module. Images alone omit retired labels and timers.
module Synaphe.Storage.Snapshot
  (ShadowCodec(..), Frozen, freeze, typedCheck, rebuild, agreeAt) where

import Control.Monad (unless)
import Data.Binary (Binary)
import qualified Data.Map.Strict as Map
import qualified Data.Sequence as Seq
import GHC.Generics (Generic)
import Numeric.Natural (Natural)
import qualified Synaphe as S
import qualified Synaphe.Deterministic.Internal as D
import Synaphe.Storage
import Synaphe.Storage.Kernel
import Synaphe.Storage.Program

-- Optional trusted-host registration. Workflow and Spec stay unchanged.
data ShadowCodec = forall i s e a err r. Eq e => ShadowCodec
  (Spec i s e a err r) (Frame -> Either Failure s) (Frame -> Either Failure a)
  (Frame -> Either Failure err) (Frame -> Either Failure r)

data Frozen = Frozen Image S.Time S.Time Natural (D.Status Frame Frame Frame)
              [(D.EffectId,S.Effect Frame Frame,D.Phase Frame)] [(D.TimerKind,Natural)]
              deriving (Eq,Generic,Binary)

phaseValues :: Applicative f => (a -> f b) -> D.Phase a -> f (D.Phase b)
phaseValues f p = case p of
  D.Answered x -> D.Answered <$> f x
  D.Resolved x -> D.Resolved <$> f x
  D.Queued -> pure D.Queued
  D.Claimed x -> pure (D.Claimed x)
  D.RetryPending x y -> pure (D.RetryPending x y)
  D.PossibleExecution x y -> pure (D.PossibleExecution x y)
  D.Uncertain x -> pure (D.Uncertain x)
  D.Scheduled t -> pure (D.Scheduled t)
  D.Listening -> pure D.Listening
  D.Elapsed -> pure D.Elapsed
  D.Unsent -> pure D.Unsent
  D.Withdrawn -> pure D.Withdrawn
  D.Detached -> pure D.Detached

-- Installed entries never contain cleanup instructions.
effectValues :: (a -> Either Failure b) -> S.Effect a e -> Either Failure (S.Effect b f)
effectValues f x = case x of
  S.Listen k -> Right (S.Listen k)
  S.After k t -> Right (S.After k t)
  S.Request k p a l u -> (\b -> S.Request k p b l u) <$> f a
  S.Clean _ -> Left Corrupt

statusValues :: (s -> Either Failure u) -> (e -> Either Failure f) -> (r -> Either Failure v)
             -> D.Status s e r -> Either Failure (D.Status u f v)
statusValues state err result value = case value of
  D.Waiting x -> D.Waiting <$> state x
  D.Finished x -> D.Finished <$> result x
  D.Faulted x (D.InvalidDecision y) -> D.Faulted <$> state x <*> pure (D.InvalidDecision y)
  D.Faulted x (D.InternalRejection y) -> D.Faulted <$> state x <*> (D.InternalRejection <$> err y)

freeze :: Machine -> Either Failure Frozen
freeze (Machine spec _ (D.Session _ run started _ _ _) _ v) = do
  let encodeEntry (D.Entry k x p) = (,,) k <$> effectValues (Right . putAction spec) x
                                         <*> phaseValues (Right . putEvent spec) p
  entries <- mapM encodeEntry (D.allEntries (D.entries run))
  state <- statusValues (Right . putState spec) (Right . putError spec) (Right . putResult spec) (D.status run)
  pure (Frozen v started (D.now run) (D.revision run) state entries (D.activations run))

-- Compare actual typed values while the original machine is still available.
-- Re-encoding alone cannot reveal an encoder that collapses two states.
typedCheck :: Machine -> Either Failure ()
typedCheck (Machine _ Nothing _ _ _) = Left Incompatible
typedCheck (Machine spec (Just (Inverse state action err result)) (D.Session _ run _ input _ _) _ v) = do
  let Start _ _ body _ = binding v
  decoded <- inputOf spec body
  unless (decoded==input) (Left Corrupt)
  received <- statusValues (state . putState spec) (err . putError spec) (result . putResult spec) (D.status run)
  unless (received==D.status run) (Left Corrupt)
  let check (D.Entry _ eff ph) = do
        value <- effectValues (action . putAction spec) eff
        event <- phaseValues (eventOf spec . putEvent spec) ph
        unless (value==eff && event==ph) (Left Corrupt)
  mapM_ check (D.allEntries (D.entries run))

-- Private diagnostic reconstruction. No decoder or Machine escapes the kernel.
rebuild :: Authority -> [ShadowCodec] -> S.Time -> Frozen -> Either Failure Machine
rebuild (Authority auth) codecs at frozen@(Frozen v started t rev state entries births) = do
  let Start _ fmt body _ = binding v
      Run rid = runId v
      owner = D.RegisteredRun auth rid
      matches (ShadowCodec spec _ _ _ _) = formatOf spec == fmt
  case filter matches codecs of
    [ShadowCodec spec readState readAction readError readResult] -> do
      input <- inputOf spec body
      unless (identify spec input==binding v && at>=clockFloor v && Rev rev==workflowRev v) (Left Corrupt)
      initialSession <- either (const (Left Incompatible)) Right (D.start (workflow spec) owner started input)
      let D.Session wf _ _ _ first _ = initialSession
          decodeEntry (k@(D.EffectId parent _),x,p) = do
            unless (owner==parent) (Left Corrupt)
            D.Entry k <$> effectValues readAction x <*> phaseValues (eventOf spec) p
      decoded <- mapM decodeEntry entries
      position <- statusValues readState readError readResult state
      let numbered = zip [0..] decoded
          labels = Map.fromList [(k,(i,item)) | (i,item@(D.Entry k _ _)) <- numbered]
          live = Map.fromAscList [(i,item) | (i,item@(D.Entry _ _ p)) <- numbered, D.isLive p]
          run = D.Run owner t rev position (D.Entries labels live) births
          session = D.Session wf run started input first []
          rows = mailbox v
          keys = Map.fromList [(k,i) | (i,(Envelope _ k _ _,_)) <- zip [0..] rows]
          done (_,Resolved _ _) = True
          done _ = False
          ix = Index (Seq.fromList rows) keys (length (takeWhile done rows)) (reverse (turns v))
          rebuilt = Machine spec Nothing session ix (indexed ix v)
      unless (Map.size labels==length entries && Map.size keys==length rows) (Left Corrupt)
      roundTrip <- freeze rebuilt
      unless (roundTrip==frozen) (Left Corrupt)
      pure rebuilt
    _ -> Left Incompatible

-- A sampled host clock can cross a timer without a new durable receipt.
-- Compare both machines at each identical time, never sample them separately.
agreeAt :: S.Time -> Machine -> Machine -> Either Failure ()
agreeAt at original rebuilt = do
  let decide m = do
        let current = age at m
        proposal <- candidate current
        pure (work (front current),fmap (\(p,_,r) -> (p,r)) proposal)
  expected <- decide original
  actual <- decide rebuilt
  unless (actual==expected) (Left Corrupt)
