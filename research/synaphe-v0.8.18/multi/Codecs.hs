-- Trusted example hosts. No change to either workflow definition.
module Codecs (codecs,fixtureCodec,counterCodec,fixtureRegistration,counterRegistration,businessRegistrations) where
import qualified Saga.Internal as F
import qualified Approval as A
import qualified Authorization.Internal as Auth
import Synaphe.Storage
import Synaphe.Storage.Conformance (fixture)
import Synaphe.Storage.Program
import Synaphe.Storage.PostgreSQL.Shadow
import qualified Counter
import StoragePrograms

fixtureRegistration, counterRegistration :: Registration
fixtureRegistration = Registration fixture (Inverse (unframe "state") (unframe "action") (unframe "fault") (unframe "result"))
counterRegistration = Registration (Counter.spec (-1)) (Inverse (unframe "state") (unframe "action") (unframe "fault") (unframe "result"))

fixtureCodec :: ShadowCodec
fixtureCodec = ShadowCodec fixture (unframe "state") (unframe "action") (unframe "fault") (unframe "result")

counterCodec :: ShadowCodec
counterCodec = ShadowCodec (Counter.spec (-1)) (unframe "state") (unframe "action") (unframe "fault") (unframe "result")

codecs :: [ShadowCodec]
codecs = counterCodec : [ShadowCodec spec s a err r | Registration spec (Inverse s a err r)<-businessRegistrations]

businessRegistrations :: [Registration]
businessRegistrations = [Registration fx (Inverse saga readAction (unframe "fx-refusal") (unframe "fx-result")),
                         Registration ai (Inverse stage action (unframe "ai-refusal") (unframe "ai-result"))]
  where
    saga f = do
      (i,o,s,r) <- unframe "saga" f
      pure (F.Saga i o s r)
    stage f@(Frame tag _ _) = case tag of
      "thinking" -> A.Thinking <$ (unframe "thinking" f :: Either Failure ())
      "review" -> do
        (p,t,n) <- unframe "review" f
        pure (A.Reviewing p t n)
      "authorized" -> do
        (p,t,end) <- unframe "authorized" f
        if t+5==end then Right (A.Authorized (Auth.Authorization p t end)) else Left Corrupt
      "investigate" -> uncurry A.Investigating <$> unframe "investigate" f
      _ -> Left Incompatible
    action f@(Frame tag _ _) = case tag of
      "ask" -> A.AskModel <$> unframe "ask" f
      "notify" -> uncurry A.Notify <$> unframe "notify" f
      "authorized-tool" -> A.RunTool <$> readTool f
      _ -> Left Incompatible
