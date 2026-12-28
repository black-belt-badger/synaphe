-- Private to the trusted demo host and its restart codecs.
module Budget.Internal where


newtype ReservationId = ReservationId Integer deriving (Eq, Ord, Show)
data State = Held | Declined | Booked | Released deriving (Eq, Show)
data Command = Reserve ReservationId Integer | Book ReservationId | Release ReservationId
  deriving (Eq, Show)
data Receipt = Receipt ReservationId Integer State deriving (Eq, Show)
data Error = InvalidAmount | Stale | ConflictingAmount | UnknownHold | ClosedHold
  deriving (Eq, Show)

-- Retain even refusals and releases so an old message cannot reopen a hold.
data Budget = Budget Integer Integer [(ReservationId,(Integer,State))]
  deriving (Eq, Show)

open :: Integer -> Either Error Budget
open n | n < 0 = Left InvalidAmount
       | otherwise = Right (Budget n 0 [])

version, limit, available, reserved, spent :: Budget -> Integer
version (Budget _ v _) = v
limit (Budget n _ _) = n
available b = limit b - reserved b - spent b
reserved = total Held
spent = total Booked

total :: State -> Budget -> Integer
total s (Budget _ _ entries) = sum [n | (_, (n,st)) <- entries, st == s]

status :: ReservationId -> Budget -> Maybe (Integer,State)
status k (Budget _ _ entries) = lookup k entries

-- Compare the expected revision on every actual write. An exact repeated
-- operation can safely return the CURRENT receipt even after the revision moves.
apply :: Integer -> Command -> Budget -> Either Error (Budget,Receipt)
apply expected cmd b@(Budget cap v entries) =
  case cmd of
    Reserve k n
      | n <= 0 -> Left InvalidAmount
      | Just (original,s) <- status k b ->
          if original == n then unchanged k n s else Left ConflictingAmount
      | otherwise -> write k n (if n <= available b then Held else Declined)
    Book k -> finish k Booked
    Release k -> finish k Released
  where
    unchanged k n s = Right (b,Receipt k n s)
    write k n s
      | expected /= v = Left Stale
      | otherwise =
          let entries' = (k,(n,s)) : filter ((/= k) . fst) entries
          in Right (Budget cap (v+1) entries', Receipt k n s)
    finish k target = case status k b of
      Nothing -> Left UnknownHold
      Just (n,Held) -> write k n target
      Just (n,s) | s == target -> unchanged k n s
      _ -> Left ClosedHold
