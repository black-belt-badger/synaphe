module ForgeStage where
import qualified Saga as S

forge :: S.Saga -> S.Saga
forge s = s { S.stage = S.Purchased }
