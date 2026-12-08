# lib-guest-plan-stamp.ps1 — ORDER 2690-ac8s (Windows half of 2690-3msj).
#
# The forge image is built in the VM from sources EMBEDDED in the guest
# headless (crates/tillandsias-embed). A guest compiled before
# images/default/policy-bin/tillandsias-plan was staged builds forges with no
# plan binary, so every `tillandsias-plan script run --helper` in them is a
# silent no-op (doris 2026-12-08). scripts/build-guest-binaries.sh writes
# <guest>.policy-bin.sha256 (the sha256 of the plan binary it staged) next to
# each guest it builds; a guest without a well-formed stamp is refused here
# with the contract's name. TILLANDSIAS_FORGE_PLAN_OPTIONAL=1 downgrades the
# refusal to skip:forge-image:no-plan-binary (a named warning, not silence).
function Test-GuestPlanStamp {
    param([Parameter(Mandatory)][string]$StagedGuest)
    $stamp = "$StagedGuest.policy-bin.sha256"
    $why = $null
    if (-not (Test-Path -LiteralPath $stamp)) {
        $why = "no stamp $stamp"
    } else {
        $hash = (Get-Content -LiteralPath $stamp -Raw).Trim()
        if ($hash -notmatch '^[0-9a-fA-F]{64}$') { $why = "stamp $stamp is not a sha256" }
    }
    if (-not $why) { return 'ok' }
    $detail = "$why - the guest headless was built without images/default/policy-bin/tillandsias-plan, so its forges have no plan binary. Restage with scripts/build-guest-binaries.sh (it stages the plan binary first)."
    if ($env:TILLANDSIAS_FORGE_PLAN_OPTIONAL -eq '1') {
        Write-Warning "skip:forge-image:no-plan-binary: $detail"
        return 'skip:forge-image:no-plan-binary'
    }
    throw "refused:forge-image:no-plan-binary: $detail"
}
