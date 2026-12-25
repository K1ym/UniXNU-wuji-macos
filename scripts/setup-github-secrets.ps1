# SPDX-License-Identifier: BSD-2-Clause-Patent
# Safe interactive helper to set GitHub Actions secrets for K1ym/UniXNU-wuji-macos.
# Never writes, echoes, or logs any secret value.
param(
    [string]$TargetRepo = "K1ym/UniXNU-wuji-macos",
    [string]$ArtifactsRepo = "K1ym/UniXNU-wuji-artifacts",
    [string]$Proxy = "http://127.0.0.1:7897",
    [switch]$AlsoSetNativeMetal
)

$ErrorActionPreference = "Stop"

if (-not $env:HTTP_PROXY -and $Proxy) { $env:HTTP_PROXY = $Proxy }
if (-not $env:HTTPS_PROXY -and $Proxy) { $env:HTTPS_PROXY = $Proxy }

function ConvertFrom-SecurePlain([Security.SecureString]$sec) {
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

Write-Host "=== 1. Checking gh auth & private artifacts repo ===" -ForegroundColor Cyan
gh auth status | Out-Null
$isPrivate = (gh api "repos/$ArtifactsRepo" --jq .private).Trim()
if ($isPrivate -ne "true") {
    throw "SAFETY ABORT: $ArtifactsRepo is NOT private (got: $isPrivate)"
}
Write-Host "Verified private repo: $ArtifactsRepo" -ForegroundColor Green

Write-Host ""
Write-Host "=== 2. Setting ARTIFACTS_TOKEN (input hidden) ===" -ForegroundColor Cyan
Write-Host "Use a Fine-grained PAT with 'Contents: Read and write' scoped ONLY to $ArtifactsRepo."
Write-Host "Press Enter directly to skip ARTIFACTS_TOKEN."
$secTok = Read-Host -Prompt "Paste ARTIFACTS_TOKEN" -AsSecureString
$plainTok = (ConvertFrom-SecurePlain $secTok).Trim()
if ($plainTok.Length -gt 0) {
    $plainTok | gh secret set ARTIFACTS_TOKEN -R $TargetRepo
    Write-Host "Set ARTIFACTS_TOKEN on $TargetRepo" -ForegroundColor Green
    if ($AlsoSetNativeMetal) {
        $plainTok | gh secret set ARTIFACTS_TOKEN -R "K1ym/NativeMetal-wuji"
        Write-Host "Set ARTIFACTS_TOKEN on K1ym/NativeMetal-wuji" -ForegroundColor Green
    }
    $plainTok = $null
} else {
    Write-Host "Skipped ARTIFACTS_TOKEN." -ForegroundColor Yellow
}

Write-Host ""
Write-Host "=== 3. Setting UNIXNU_UNIQUE_CHIP_ID (input hidden) ===" -ForegroundColor Cyan
Write-Host "Enter 8-16 hex characters (optional 0x prefix will be stripped)."
Write-Host "Press Enter directly to skip UNIXNU_UNIQUE_CHIP_ID."
$secCid = Read-Host -Prompt "Paste UNIXNU_UNIQUE_CHIP_ID" -AsSecureString
$plainCid = (ConvertFrom-SecurePlain $secCid).Trim()
if ($plainCid.Length -gt 0) {
    if ($plainCid.StartsWith("0x", [StringComparison]::OrdinalIgnoreCase)) {
        $plainCid = $plainCid.Substring(2)
    }
    if ($plainCid -notmatch '^[0-9a-fA-F]{8,16}$') {
        throw "Invalid UNIXNU_UNIQUE_CHIP_ID format: expected 8-16 hex characters."
    }
    $plainCid.ToUpperInvariant() | gh secret set UNIXNU_UNIQUE_CHIP_ID -R $TargetRepo
    Write-Host "Set UNIXNU_UNIQUE_CHIP_ID on $TargetRepo" -ForegroundColor Green
    $plainCid = $null
} else {
    Write-Host "Skipped UNIXNU_UNIQUE_CHIP_ID." -ForegroundColor Yellow
}

Write-Host ""
Write-Host "=== 4. Configured secret names on $TargetRepo ===" -ForegroundColor Cyan
gh secret list -R $TargetRepo
