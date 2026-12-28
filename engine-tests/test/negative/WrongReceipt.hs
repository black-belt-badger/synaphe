-- Negative fixture. A transport receipt cannot stand in for permission to start.
module WrongReceipt where
import Synaphe.Storage
wrong :: Grant -> Command (Either Denial Exposure)
wrong g = Finish g Delivered
