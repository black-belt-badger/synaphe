module EnqueueAtFinish where
import Synaphe

bad :: Decision () Bool () ()
bad = Finish () [send (Label "book") (Policy MustResolve SameOperationKey) ()]
