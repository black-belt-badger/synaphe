module PolicySpec (tests) where

import Control.Monad (forM_, unless)
import qualified Cancellation as C
import StartDemo (right)
import Synaphe
import Synaphe.Deterministic
import Synaphe.Runtime

work, stop :: Label
work = Label "work"
stop = Label "stop"

type Fixture = Workflow () () Bool String String ()

fixture :: Policy -> Policy -> Fixture
fixture available requested = Workflow (Definition "policy" 1)
  (\_ () -> Right (Await () [send work requested "fixed payload",Listen stop]))
  (\_ _ _ -> Right (Complete ())) noSettlement (const available)

check :: String -> Bool -> IO ()
check message result = unless result (fail message)

-- An independent table of the four capability sets, including stricter requests.
strict, keyed, optional, both :: Policy
strict = Policy MustResolve NoRepeat
keyed = Policy MustResolve SameOperationKey
optional = Policy MayDetach NoRepeat
both = Policy MayDetach SameOperationKey

permissions :: IO ()
permissions = do
  forM_ [(strict,[strict]),(keyed,[strict,keyed]),(optional,[strict,optional]),
         (both,[strict,keyed,optional,both])] $ \(available,allowed) ->
    forM_ [strict,keyed,optional,both] $ \requested -> do
      let result = start (fixture available requested) (RunId 10) 0 ()
      case result of
        Left (InvalidStart (UnsupportedPolicy l a b)) ->
          check "wrong unsupported policy" (notElem requested allowed && (l,a,b)==(work,requested,available))
        Right _ -> check "permission escalation" (elem requested allowed)
        _ -> fail "unexpected start result"
  let wf :: Fixture
      wf = (fixture strict strict)
        { initialise = \_ () -> Right (Await () [Listen stop])
        , react = \_ _ _ -> Right (Await () [send (Label "valid") strict "a",send work both "b"]) }
  store <- openIsolated wf (RunId 11) 0 () >>= right
  Saved (Receipt 1 (DefinitionFault (InvalidDecision (UnsupportedPolicy _ _ _))) Nothing) <-
    C.turn store (Signal (EffectId (RunId 11) stop) True)
  v <- readView store
  check "invalid batch leaked work" (null (outbox v) && length (lifecycle (inspect v)) == 1)

-- The adapter supports both. Check that the *chosen* contract governs
-- takeover as well as a fresh logical retry, even after an unknown send.
exercise :: Policy -> Bool -> Bool -> IO ()
exercise policy mayRepeat mayDetach = do
  let wf = fixture both policy
  store <- openIsolated wf (RunId 12) 0 () >>= right
  [(k,_)] <- ready . inspect <$> readView store
  Saved (Receipt 1 Continuing (Just x)) <- C.turn store (Claim k)
  lease <- acquire store (Worker "A") x 1 >>= right
  Unconfirmed Unknown <- dispatch lease (const (pure Unknown))
  True <- tick store 1
  takeover <- acquire store (Worker "B") x 1
  case (mayRepeat,takeover) of
    (True,Right grant) -> do
      Unconfirmed Unknown <- dispatch grant $ \d -> do
        check "takeover identity" (deliveryKey d == k && deliveryAttempt d == x && payload d == "fixed payload")
        pure Unknown
      pure ()
    (False,Left NeedsReview) -> pure ()
    _ -> fail "takeover followed detachment instead of repeat policy"
  before <- readView store
  case (mayRepeat,propose before (Retry x)) of
    (True,Right candidate) -> do
      Saved (Receipt 3 Continuing (Just y)) <- commit candidate
      check "retry identity" (effectId y == k && attemptNumber y == 2)
    (False,Left RetryForbidden) -> pure ()
    _ -> fail "retry permissions crossed"
  [slot] <- listeners . inspect <$> readView store
  Saved receipt <- C.turn store (Signal slot True)
  final <- readView store
  if mayDetach then check "detaching a pending retry lost old exposure"
      (committedOutcome receipt == Completed () && null (outbox final)
       && lookup k (lifecycle (inspect final)) == Just Detached)
    else check "required effect abandoned"
      (committedOutcome receipt == DefinitionFault (InvalidDecision (Unresolved work))
       && inFlight (inspect final) == [(x,"fixed payload")])
  restored <- right (restore wf (journal final))
  check "policy replay" (snapshot restored == inspect final)

tests :: IO ()
tests = do
  permissions
  exercise strict False False
  exercise keyed True False
  exercise optional False True
  exercise both True True
  putStrLn "Policy passed: 16 capability checks, independent retry, takeover and detachment, atomic rejection."
