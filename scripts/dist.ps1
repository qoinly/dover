# Windows packaging for a Windows host, where `zig build dist` runs this instead of
# scripts/dist.sh. Builds the portable zip and, with makensis, the NSIS installer from the
# ReleaseSmall binary zig passes in. Linux and macOS artifacts need dist.sh on a Unix host.
# The NSIS template lives under build/windows/.
#   dist.ps1 <version> <os> <arch> <binary-path>
param(
  [Parameter(Mandatory = $true)][string]$Version,
  [Parameter(Mandatory = $true)][string]$OS,
  [Parameter(Mandatory = $true)][string]$Arch,
  [Parameter(Mandatory = $true)][string]$Bin
)
$ErrorActionPreference = 'Stop'
$Root = if ($env:DOVER_ROOT) { $env:DOVER_ROOT } else { '.' }
$Out  = Join-Path $Root 'dist'
$Tpl  = Join-Path $Root 'build'
$Stem = "dover-$Version-$OS-$Arch"
# The app id (the installer's registry key): build.zig passes app.usedover.dover for a release.
$AppId = if ($env:DOVER_APP_ID) { $env:DOVER_APP_ID } else { 'app.usedover.dover.dev' }
# The build number (-Dbuild): a release must carry one.
$Build = if ($env:DOVER_BUILD) { $env:DOVER_BUILD } else { '0' }
if ($Version -match '^\d+\.\d+\.\d+$' -and $Build -eq '0') {
  throw "dist: $Version is a release: pass its build number, -Dbuild=<n>"
}
New-Item -ItemType Directory -Force -Path $Out | Out-Null
Write-Host "dist: dover $Version for $OS/$Arch (ReleaseSmall)"

switch ($OS) {
  'windows' {
    # The zip and the installer carry the same staged folder: dover.exe and the license
    # notices listed in scripts/notices.txt, which every copy must include.
    $stage = Join-Path $Out $Stem
    Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    Copy-Item -Force $Bin (Join-Path $stage 'dover.exe')
    Get-Content (Join-Path $Root 'scripts/notices.txt') | Where-Object { $_ } | ForEach-Object {
      Copy-Item -Recurse -Force (Join-Path $Root $_) $stage
    }
    # Two downloads, both per-arch: a portable zip (dover.exe at the root), always built, and the
    # NSIS -setup.exe installer, which needs makensis.
    $zip = Join-Path $Out "$Stem.zip"
    Compress-Archive -Force -Path (Join-Path $stage '*') -DestinationPath $zip
    Write-Host "  -> dist/$Stem.zip (portable)"
    Write-Host ("     sha256: " + (Get-FileHash -Algorithm SHA256 $zip).Hash.ToLower())
    if (Get-Command makensis -ErrorAction SilentlyContinue) {
      $nsi   = Join-Path $Tpl 'windows/dover.nsi'
      $setup = Join-Path $Out "$Stem-setup.exe"
      & makensis "/DSTAGE=$stage" "/DOUTFILE=$setup" "/DVERSION=$Version" "/DAPPID=$AppId" $nsi | Out-Null
      # Authenticode sign when a cert is provided (DOVER_WIN_CERT = .pfx path, DOVER_WIN_CERT_PW).
      if ($env:DOVER_WIN_CERT -and (Get-Command signtool -ErrorAction SilentlyContinue)) {
        & signtool sign /fd sha256 /td sha256 /tr http://timestamp.digicert.com `
          /f $env:DOVER_WIN_CERT /p $env:DOVER_WIN_CERT_PW $setup | Out-Null
        Write-Host "  signed (Authenticode)"
      }
      Write-Host "  -> dist/$Stem-setup.exe (installer)"
    } else {
      Write-Host "  (makensis absent; installer skipped, the zip is still built)"
    }
    Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue
  }
  default {
    Write-Host "  '$OS' packaging needs a Unix host (bash, and hdiutil for macOS); run scripts/dist.sh there."
  }
}
