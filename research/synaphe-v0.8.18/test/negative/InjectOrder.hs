module InjectOrder where
import qualified Saga as S
import Purchasing (purchase)
import Synaphe (initialise)

forge s = initialise purchase 5 (s,S.Submit (S.order s))
