# Contributing

Agree on the observable result in a Synaphe issue on Arkalos. Before editing, create or reuse its numbered branch through GitHub’s Development link. Open a pull request against main with the issue, tested revision and results.

## Local verification

Edit package.yaml and regenerate the Cabal file with Stack. Run `stack test` and `git diff --check`. Name Hspec modules *Spec.hs and export spec so hspec-discover can find them. Use QuickCheck for laws with a meaningful input domain.

Update the [architecture](docs/developer/architecture/README.md) and affected diagrams in the same change as a boundary or recovery decision. Follow the [shared harness](.agents/HARNESS.md) for recording decisions, current state and closeout.
