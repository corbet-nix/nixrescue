# Run the table-driven test for lib/esp-verify.sh. The very same file is embedded into all three
# ESP writers of lib/mkReconciler.nix, so this check tests the production guard, not a copy.
{ pkgs, lib }:

pkgs.runCommand "nixrescue-esp-verify-test"
  {
    nativeBuildInputs = [ pkgs.bash pkgs.coreutils ];
  }
  ''
    # The stand-ins the test writes start with /usr/bin/env, which the build sandbox does not have.
    sed 's|^#!/usr/bin/env bash|#!${pkgs.runtimeShell}|' ${../checks/esp-verify-test.sh} > test.sh
    bash test.sh ${../lib/esp-verify.sh} ${../lib/mkReconciler.nix}
    touch "$out"
  ''
