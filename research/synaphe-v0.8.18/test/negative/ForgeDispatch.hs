module ForgeDispatch where
import Synaphe.Storage
forge :: Exposure -> DispatchInfo
forge (Exposure g rev body cutoff) = DispatchInfo undefined g rev body cutoff
