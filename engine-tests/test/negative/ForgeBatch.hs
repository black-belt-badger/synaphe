module ForgeBatch where
import Synaphe.Storage.Backend
forge :: a -> Record -> Batch a
forge x row = Batch x row Nothing
