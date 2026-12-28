#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
common=(-XHaskell2010 -v0 -isrc -iengine-tests/examples -iengine-tests/domain -hide-all-packages -package base -package binary -package bytestring -package containers)
reject_fixture() {
  if stack exec -- ghc "${common[@]}" -fno-code -outputdir "$tmp/negative" "engine-tests/test/negative/$1.hs" > "$tmp/log" 2>&1; then
    echo "$1 should not compile" >&2
    exit 1
  fi
  grep -Eq "$2" "$tmp/log" || { cat "$tmp/log" >&2; exit 1; }
  echo "Rejected $1 as expected."
}
reject_fixture ForgeStage 'record field .*stage|not a record selector'
reject_fixture InjectOrder 'expected type .*Purchase'
reject_fixture SendProposal 'expected type .*Lease|expected.*Lease'
reject_fixture ForgeFence 'Illegal term-level use.*Fence|not in scope.*Fence'
reject_fixture ForgeProof 'Illegal term-level use.*Proof|not in scope.*Proof'
reject_fixture EnqueueAtFinish 'Cleanup.*Bool|expected.*Cleanup'
reject_fixture ForgeAuthorization 'Illegal term-level use.*Authorization|not in scope.*Authorization'
reject_fixture InboxAuthor 'Not in scope: type constructor or class .*MessageKey|not in scope.*MessageKey'
reject_fixture ForgeStore 'Illegal term-level use.*Store|not in scope.*Store'
reject_fixture WrongReceipt 'Exposure'
reject_fixture ForgeDispatch 'Illegal term-level use.*DispatchInfo|not in scope.*DispatchInfo'
reject_fixture ForgeBatch 'Illegal term-level use.*Batch|not in scope.*Batch'
reject_fixture ReuseExposure 'DispatchInfo'
