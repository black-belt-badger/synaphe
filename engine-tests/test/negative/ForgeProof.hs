module ForgeProof where
import Publisher
fake :: Proposal -> Proof
fake p = Proof p Refused
