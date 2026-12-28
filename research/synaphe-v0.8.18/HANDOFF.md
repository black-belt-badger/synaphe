# Fenced reference owner, protocol 18

Use one trusted primary per tenant and one current, independently durable
SQLite authority ledger. Fence direct writers and predecessor executables.
Protect the ledger, executable, dependencies, configuration and endpoint.
Preserve the complete base and resolution history in every supported backup.
Only these deterministic PostgreSQL effects share a transaction with the
provider receipt. Real banks and publishers need separate finality evidence.

## Establish a checkpoint

For a fresh disposable installation, set SYNAPHE_EFFECT_DSN to the private
provider database. After building the receiver, run from the release directory
with LEDGER pointing outside the provider and workflow backups.

```sh
export SYNAPHE_EFFECT_LEDGER="$LEDGER"
SYNAPHE_EFFECT_OWNER=$(recovery/receivers/.build/IndependentReceiver install-owner)
export SYNAPHE_EFFECT_OWNER
python3 recovery/handoff.py "$LEDGER" init
SYNAPHE_EFFECT_OWNER=$(python3 recovery/handoff.py "$LEDGER" enroll)
```

The controller requires the original running source and exact initial budget,
clock, booking count and empty transport and decision tables. Registration
alone does not authorize service. Enrollment closes the old grant under
exclusive locks. Its durable UUID makes interrupted checkpoint creation
retryable with the original token.

For a native v0.8.17 enrolled primary, drain traffic and keep the original
binary. Use its registered endpoint, ledger, current grant and original live
boot. Run the following in place of fresh setup.

```sh
python3 recovery/handoff.py "$LEDGER" upgrade-v17 --previous-binary "$OLD_RECEIVER"
```

Keep the returned grant. An interrupted attempt uses the same command with
the old token. The original full-image classifier and tables stay authoritative
through resolution. Missing data, drift and gaps between committed resolutions
and the confirmed generation block conversion. Earlier migrations with gaps
need operator reconciliation. Finish any existing transfer using its original
version. Keep original backups intact. A validated quiescent checkpoint
installs the new tip and SQLite rows before service resumes. Pre-upgrade
receipts retain their original encoding and retirement eligibility.

## Operate and recover

Launch from the workflow host with `python3 /path/to/recovery/authorized_worker.py
"$LEDGER" recover fx after ok inquiry` or the AI equivalent. The launcher
requires the registered build and Active phase. Direct lab clients must use
the same grant, ledger and provider. Use the commands below for observation
and bounded retirement.

```sh
python3 recovery/handoff.py "$LEDGER" status --details
python3 recovery/handoff.py "$LEDGER" readiness --require-ready
python3 recovery/handoff.py "$LEDGER" compact --batch 32
```

SQLite takes the writer lock first. The receiver drains earlier provider
transactions by locking the authority row. With the gate held, it verifies
the lineage, tip, complete inventory and any outstanding receipt. The
readiness sample can report a hold but never resolves an abort. A verified
operation captures final rows inside the provider transaction. Comparing
the complete keyed predecessor and successor coalesces repeated writes and
represents a missing side by JSON null. Empty changes create no attempt.

The receipt is a canonical PostgreSQL JSONB text array. In order it contains
version 18, attempt UUID, predecessor UUID, proposed generation, database
lineage, source boot, grant, verb, exact packet hex and sorted edits. Each
edit gives table, key, old row text and new row text. The independent pending
slot commits first. PostgreSQL commits the exact receipt and successor tip
with the business effect. The next gated inquiry or seal checks all rows and
the receipt before one SQLite transaction applies the edits, records the
resolution and clears the slot. A proven abort requires a drained transaction,
the original live boot and grant, no matching receipt and the exact complete
predecessor. Its generation can recur with a different UUID. Unknown outcomes
hold all delivery obligations. Recover by inquiry without sending again.

Retirement accepts 1–128 confirmed receipts at a time. It checks every
candidate's grant and digest and never retires the pending receipt. An absent
eligible row permits a lost-acknowledgement retry. Keep the independent ledger
including resolutions, predecessor chain and digests. Repeat until
`batch_eligible` is zero.

## Controlled restart and physical promotion

1. Drain workers. With the source token, run `python3 recovery/handoff.py
   "$LEDGER" seal`. Retry Closing with the same grant and marker.
2. Keep the old source fenced. Verify storage, membership, timeline ancestry,
   and replay through the seal before promoting. For an unexpected restart at
   the same endpoint, use `recover-seal --target "$BOOT"` with the original
   grant. A missing receipt on a new boot always holds the pending operation.
3. Independently determine BOOT from the PostgreSQL system identifier,
   database OID and postmaster start epoch separated by slashes. Set
   SYNAPHE_EFFECT_DSN to the candidate. Run `python3 recovery/handoff.py
   "$LEDGER" activate --target "$BOOT"` with the old token. The controller
   verifies seal, lineage, tip and complete inventory before assignment and
   again under lock when issuing the new grant. Retry with the original token
   and identical target after acknowledgement loss.
4. An Assigned candidate that restarted before Active may use
   `recover-assignment --target "$BOOT"` on its recorded endpoint. Recheck
   the returned Sealed state before activation. Resume by exact inquiry under
   the new token and verify all prior decisions.

The independent ledger is the root of trust. A wrong revision or changed row
causes a hold. No two-store comparison can detect both stores coherently
restored to the same earlier checkpoint or recover a lost independent record
of an unknown operation. Stop and reconcile such incidents externally.
