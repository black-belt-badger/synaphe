module ForgeAuthorization where
import Authorization
fake :: Proposal -> Authorization
fake p = Authorization p 0 999
