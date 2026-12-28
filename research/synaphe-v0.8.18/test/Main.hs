module Main (main) where

import qualified Approval as A
import qualified Publisher as Pub
import Bookshop
import Boundary (claimRace)
import qualified Budget as B
import qualified FX as F
import Harness
import qualified Golden
import Invoices (banks, priceA, priceB)
import qualified Purchasing as P
import Review
import qualified Saga as S
import qualified Simulator as Ref
import Synaphe
import Synaphe.Deterministic
import qualified Protocol
import qualified RuntimeSpec
import qualified StartSpec
import qualified CancellationSpec
import qualified CompletionSpec
import qualified PolicySpec
import qualified ApprovalSpec
import qualified InboxSpec
import qualified BusySpec
import qualified StorageSpec

approvalTests :: Either String Int
approvalTests = do
  (key,review) <- waitingForHuman
  let c = A.example
      approval = At 5 (Signal key (A.Approved A.Owner c))
      bad e = advance review (At 2 (Signal key e))
  (due,k) <- only "deadline" (timers (snapshot review))
  require "Approval deadline" (due == 6)
  require "Early alarm" (rejected TooEarly (advance review (At 5 (Fire k))))
  require "Skipped deadline" (rejected (TimerOverdue k) (advance review (At 7 (Signal key (A.Denied A.Owner c)))))
  require "Backdated event" (rejected ClockReversed (advance review (At 0 (Fire k))))
  require "Wrong reviewer" (rejected (Rejected A.Unauthorised) (bad (A.Approved A.Guest c)))
  require "Changed proposal" (all (\q -> rejected (Rejected A.WrongProposal) (bad (A.Approved A.Owner q)))
    [A.Proposal 42 2 "publish" ["draft-7"], A.Proposal 42 1 "publish" ["draft-8"],
     A.Proposal 42 1 "delete" ["draft-7"], A.Proposal 43 1 "publish" ["draft-7"]])
  denied <- accept (At 4 (Signal key (A.Denied A.Owner c))) review
  require "Tool after denial" (status (snapshot denied) == Finished A.Declined && null (ready (snapshot denied)))
  expired <- deadlineFirst
  require "Late approval" (status (snapshot expired) == Finished A.ExpiredApproval &&
    rejected Closed (advance expired (At 6 (Signal key (A.Approved A.Owner c)))) && null (inFlight (snapshot expired)))
  require "Exclusive decision cutoff" (rejected (Rejected A.DecisionExpired)
    (advance review (At 6 (Signal key (A.Approved A.Owner c)))))
  accepted <- accept approval review
  auth <- toolGrant accepted
  require "Double approval" (rejected Duplicate (advance accepted approval))
  require "Conflicting reply" (rejected Conflict (advance accepted (At 6 (Signal key (A.Denied A.Owner c)))))
  require "One tool, disarmed timer" (map snd (ready (snapshot accepted)) == [A.RunTool auth]
    && map fst (timers (snapshot accepted)) == [10] && rejected UnknownTimer (advance accepted (At 6 (Fire k))))
  (tool,running) <- approved
  (_,published) <- checked (Pub.publish 7 auth Pub.empty)
  (_,refused) <- checked (Pub.refuseOrReport c Pub.empty)
  (_,different) <- checked (Pub.refuseOrReport (A.Proposal 42 3 "publish" []) Pub.empty)
  let reply = At 7 (Reply (effectId tool) (A.Reported published))
  require "Duplicate dispatch" (rejected NotReady (advance running (At 6 (Claim (effectId tool)))))
  require "Wrong tool confirmation" (rejected (Rejected A.WrongProposal) (advance running
    (At 7 (Reply (effectId tool) (A.Reported different)))))
  done <- accept reply running
  require "Completion or late duplicate" (status (snapshot done) == Finished A.Done &&
    null (inFlight (snapshot done)) && rejected Duplicate (advance done reply))
  investigating <- fireNext running
  sig <- only "review channel" (listeners (snapshot investigating))
  let verified who proof = At 10 (Signal sig (A.Investigated who (Pub.Final proof)))
  require "Review must preserve uncertainty" (status (snapshot investigating) == Waiting (A.Investigating c 1)
    && rejected RetryForbidden (advance investigating (At 10 (Retry tool)))
    && rejected (Rejected A.Unauthorised) (advance investigating (verified A.Guest published)))
  require "Foreign evidence" (rejected (Rejected A.WrongProposal) (advance investigating (verified A.Owner different)))
  pending <- accept (At 10 (Signal sig (A.Investigated A.Owner (Pub.NoRecordYet c)))) investigating
  sig2 <- only "next investigation" (listeners (snapshot pending))
  require "Absence closed investigation" (sig2 /= sig && status (snapshot pending) == Waiting (A.Investigating c 2))
  settled <- accept (At 11 (Signal sig2 (A.Investigated A.Owner (Pub.Final refused)))) pending
  require "Late matching report" (status (snapshot settled) == Finished A.ExecutionExcluded &&
    rejected Duplicate (advance settled (At 12 (Reply (effectId tool) (A.Reported refused)))))
  ran <- accept (verified A.Owner published) investigating
  never <- accept (verified A.Owner refused) investigating
  late <- respond 10 tool (A.Reported published) investigating
  require "Review outcome" (status (snapshot ran) == Finished A.Done &&
    status (snapshot never) == Finished A.ExecutionExcluded && null (inFlight (snapshot ran)) &&
    status (snapshot late) == Finished A.Done && null (listeners (snapshot late)) &&
    rejected Conflict (advance never (At 11 (Reply (effectId tool) (A.Reported published)))))
  -- Regression 8. An upgrade or silent policy drift cannot reinterpret the log.
  let wf = A.workflow
      upgraded = wf { definition = Definition "tools.approval" 9 }
      alter f = wf { react = \t s cause -> case react wf t s cause of
                       Right (Await next work) -> Right (Await next (map f work))
                       result -> result }
      policy (Request l _ a@(A.RunTool _) limit timeout) = Request l (Policy MustResolve SameOperationKey) a limit timeout
      policy x = x
      deadline (After l n) = After l (n+1)
      deadline x = x
      h = history running
  require "Wrong definition" (rejected (WrongDefinition (definition wf) (definition upgraded)) (restore upgraded h))
  require "Silent policy change" (rejected (Diverged 6) (restore (alter policy) h))
  let detach (Request l _ a@(A.Notify _ _) limit timeout) = Request l (Policy MustResolve NoRepeat) a limit timeout
      detach x = x
  require "Silent detachment change" (rejected (Diverged 3) (restore (alter detach) h))
  require "Silent timing change" (rejected (Diverged 3) (restore (alter deadline) h))
  require "Wrong prefix" (rejected (Diverged 6) (resume denied h))
  sum <$> traverse (checkReplay wf) [denied,expired,accepted,running,done,investigating,ran,never,late,pending,settled]

quoteTests :: Either String Int
quoteTests = do
  let who = F.ClientId "Ben"
      key = F.RequestId who 7
      terms = F.Terms F.BuyEUR 10000
      (a,b) = banks
      quote bankId price = F.Quote (F.QuoteId bankId key) terms price (F.Tick 7)
      qa = quote a (priceA F.BuyEUR)
      qb = quote b (priceB F.BuyEUR)
      winner q = Finished (Just (F.Order (F.OrderId key) q))
      open n = checked (start P.collect (RunId n) 0 (who,7,terms,[a,b]))
      invitation bank s = only "invitation" [k | (k,(issuer,_)) <- ready (snapshot s), issuer == bank]
  session <- open 90
  ka <- invitation a session
  kb <- invitation b session
  foreignId <- open 91 >>= invitation a
  require "Cross-run claim" (rejected NotReady (advance session (At 0 (Claim foreignId))))
  (first,mx) <- checked (advance session (At 0 (Claim ka)))
  x <- maybe (Left "missing quote attempt") Right mx
  firstSent <- beginAttempt 0 x first
  (_,_,both) <- dispatch 0 firstSent
  require "Reply on wrong channel" (rejected (Rejected F.WrongRecipient)
    (advance both (At 1 (Reply ka (P.Offered qb)))))
  waiting <- accept (At 2 (Reply kb (P.Offered qb))) both
  require "Other pending effects were erased" (map fst (timers (snapshot waiting)) == [5]
    && map (effectId . fst) (inFlight (snapshot waiting)) == [ka])
  let offerA = At 5 (Reply ka (P.Offered qa))
  aWins <- accept offerA waiting >>= fireNext
  bWins <- fireNext waiting
  require "Tie order ignored" (status (snapshot aWins) == winner qa && status (snapshot bWins) == winner qb)
  require "Reopened collection" (rejected Closed (advance bWins offerA) && null (inFlight (snapshot bWins)))
  sum <$> traverse (checkReplay P.collect) [aWins,bWins]

lifecycleTests :: Either String Int
lifecycleTests = do
  ((_,bankB),(s,_),_) <- Ref.prepare Ref.Printer
  let order@(F.Order oid@(F.OrderId key) _) = S.order s
      hold = S.hold s
      release = S.Change (B.Release hold)
      book = S.Change (B.Book hold)
      outgoing = map snd . ready . snapshot
      pending = map snd . inFlight . snapshot
      deadlines = map fst . timers . snapshot
      phases = map snd . lifecycle . snapshot
      invalid = P.Purchase (S.Invoice 101 5) key order
  require "Unvalidated input" (rejected (Rejected S.InvalidInvoice) (start P.purchase (RunId 31) 5 invalid))
  b <- checked (B.open 200000)
  initial <- beginPurchase (RunId 31) s
  (reservation,action,asked) <- dispatch 5 initial
  require "Must reserve first" (action == S.Change (B.Reserve hold 110300))
  (held,receipt) <- checked (B.apply 0 (B.Reserve hold 110300) b)
  saved <- respond 5 reservation (S.BudgetReply receipt) asked
  lateGrant <- respond 7 reservation (S.BudgetReply receipt) asked
  require "Late grant must release immediately" (outgoing lateGrant == [release])
  (orderKey,_) <- only "order" (ready (snapshot saved))
  require "Only the send-by timer before claim" (deadlines saved == [7] && null (pending saved))
  require "Exclusive limit" (rejected PastLimit (advance saved (At 7 (Claim orderKey))))
  expired <- fireNext saved
  require "Unclaimed expiry" (outgoing expired == [release] && Unsent `elem` phases expired &&
    null (pending expired) && rejected NotReady (advance expired (At 9 (Claim orderKey))))
  (rel,_,releasing) <- dispatch 9 expired
  (free,released) <- checked (B.apply (B.version held) (B.Release hold) held)
  returned <- respond 9 rel (S.BudgetReply released) releasing
  require "Release after proven non-dispatch" (status (snapshot returned) == Finished S.Returned &&
    B.available free == 200000 && null (pending returned))
  (submission,_,handed) <- dispatch 6 saved
  require "Relative timer starts at dispatch" (deadlines handed == [9] && B.available held == 89700 &&
    rejected RetryForbidden (advance handed (At 7 (Retry submission))))
  (changed,report) <- checked (F.execute (F.Tick 6) order bankB)
  let fill = S.BankReply report
  require "Two histories for one checkpoint" (F.outcome oid bankB == Nothing && F.outcome oid changed == Just report)
  checking <- fireNext handed
  require "Uncertain order" (Uncertain submission `elem` phases checking && outgoing checking == [S.Enquire oid])
  direct <- respond 9 submission fill checking
  require "Withdraw stale inquiry" (outgoing direct == [book] && null (pending direct)
    && null (deadlines direct) && Withdrawn `elem` phases direct)
  (query,_,inquiring) <- dispatch 9 checking
  require "FX contracts" (requestContract (effectId reservation) (snapshot initial) ==
    Just (Policy MustResolve SameOperationKey,NoLimit) &&
    requestContract orderKey (snapshot saved) == Just (Policy MustResolve NoRepeat,Before 7) &&
    requestContract (effectId query) (snapshot checking) == Just (Policy MayDetach SameOperationKey,NoLimit))
  (again,lookupAction,repeated) <- retry 10 query inquiring
  require "Repeating status changed the order" (effectId again == effectId query &&
    attemptNumber again == 2 && lookupAction == S.Enquire oid && B.reserved held == 110300)
  lateFill <- respond 11 submission fill repeated
  require "Repeated status outlived fill" (outgoing lateFill == [book] && null (pending lateFill) &&
    lookup (effectId query) (lifecycle (snapshot lateFill)) == Just Detached &&
    rejected NotInFlight (advance lateFill (At 11 (Reply (effectId again) (S.NoRecord oid)))))
  raced <- respond 10 submission fill inquiring
  require "Detach claimed inquiry" (outgoing raced == [book] && null (pending raced) && Detached `elem` phases raced)
  known <- respond 10 query fill inquiring
  require "Reconciliation" (outgoing known == [book] && null (pending known) &&
    Resolved fill `elem` phases known && null (deadlines known))
  (booking,_,recording) <- dispatch 10 known
  (paid,booked) <- checked (B.apply (B.version held) (B.Book hold) held)
  finished <- respond 10 booking (S.BudgetReply booked) recording
  require "Purchased has no active submission" (status (snapshot finished) == Finished S.Purchased &&
    null (pending finished) && B.spent paid == 110300 &&
    rejected Duplicate (advance finished (At 11 (Reply orderKey fill))))
  unknown <- respond 10 query (S.NoRecord oid) inquiring
  require "No record preserves hold" (null (outgoing unknown) && pending unknown == [S.Submit order] &&
    deadlines unknown == [13] && B.reserved held == 110300)
  escalated <- fireNext unknown
  channel <- only "manual reconciliation" (listeners (snapshot escalated))
  require "Escalation does not release" (null (outgoing escalated) && pending escalated == [S.Submit order])
  verified <- accept (At 14 (Signal channel fill)) escalated
  late <- respond 14 submission fill escalated
  require "Either resolution books once" (all (\x -> outgoing x == [book] &&
    null (pending x) && null (listeners (snapshot x))) [verified,late])
  sum <$> traverse (checkReplay P.purchase)
    [saved,lateGrant,expired,returned,handed,checking,direct,repeated,lateFill,raced,known,finished,unknown,escalated,verified,late]

main :: IO ()
main = do
  StorageSpec.tests
  BusySpec.tests
  InboxSpec.tests
  PolicySpec.tests
  ApprovalSpec.tests
  CompletionSpec.tests
  CancellationSpec.tests
  StartSpec.tests
  RuntimeSpec.tests
  either fail pure Golden.check
  race <- either fail pure claimRace
  either fail pure (require "Single-writer boundary" (race == (2,1,1)))
  putStrLn "Passed fixed approval history and reproduced the two-worker boundary."
  fx <- either fail pure (traverse checkAgainstReference Ref.schedules)
  putStrLn ("Passed " ++ show (length fx) ++ " FX comparisons at " ++ show (sum fx) ++ " replay splits.")
  extra <- either fail pure (sequence [approvalTests,quoteTests,lifecycleTests,Protocol.tests])
  putStrLn ("Passed approval, timer, lifecycle and protocol regressions at " ++ show (sum extra) ++ " additional splits.")
  putStrLn "Covered 140 deadline, queue delay and reply timeout combinations."
