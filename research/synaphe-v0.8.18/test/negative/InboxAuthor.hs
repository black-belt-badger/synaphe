-- Workflow authors should never have to know about inbox storage.
module InboxAuthor where
import Synaphe
leaked :: MessageKey
leaked = MessageKey "press" "dashboard" "1"
