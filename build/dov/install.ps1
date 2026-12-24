# Install dov, Dover's command-line collection runner, on Windows. usedover.app serves this file
# as /dov/install.ps1:
#
#   powershell -c "irm https://usedover.app/dov/install.ps1 | iex"
#
# It reads the release list the app's updater reads, picks the Windows dov archive, checks its
# size and SHA-256 against the list, and checks that dov.exe carries a valid Authenticode
# signature from our certificate. PowerShell can't check the list's own Ed25519 signature, so
# that last check is what proves the file is ours.
#
# dov goes to %LOCALAPPDATA%\dov\bin, or $env:DOV_INSTALL\bin, and that folder is added to your
# user PATH. In GitHub Actions it is added to $env:GITHUB_PATH instead.
# Everything runs inside Install-Dov, so a download cut short runs nothing.

function Install-Dov {
  $ErrorActionPreference = 'Stop'
  $ProgressPreference = 'SilentlyContinue'
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

  $Feed = 'https://updates.usedover.app'
  $Channel = 'stable'
  # The certificate that signs dov.exe: its subject and its issuer, both exact.
  $Signer = '@WINDOWS_SIGNER@'
  $Issuer = '@WINDOWS_ISSUER@'

  function Fail($msg) { throw "dov install: $msg" }

  if (-not [Environment]::Is64BitOperatingSystem) { Fail 'dov needs a 64-bit version of Windows' }
  # Windows on Arm runs the x86_64 build.
  $platform = 'windows-x86_64'

  $tmp = Join-Path ([IO.Path]::GetTempPath()) ("dov-" + [Guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $tmp | Out-Null
  try {
    $list = Invoke-RestMethod -UseBasicParsing -Uri "$Feed/v1/$Channel/manifest.json"
    # PowerShell 7 reads the date into a DateTime itself; 5.1 leaves the string.
    $expires = $list.expires
    if ($expires -isnot [DateTime]) {
      $expires = [DateTime]::Parse($expires, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
    }
    if ($expires.ToUniversalTime() -le (Get-Date).ToUniversalTime()) {
      Fail 'the release list has expired; try again later'
    }
    $entry = $list.artifacts.cli.$platform
    if (-not $entry) { Fail "no dov build for $platform in the current release" }
    $path = [string]$entry.url
    if ($path -notmatch '^/v1/artifacts/[^/]+/dov-[^/]+-windows-x86_64\.zip$' -or $path.Contains('..')) {
      Fail 'unexpected download path in the release list'
    }
    $size = [long]$entry.size
    $want = [string]$entry.sha256
    if ($want -notmatch '^[0-9a-f]{64}$') { Fail 'the release list is missing the checksum' }

    $file = Split-Path -Leaf $path
    $zip = Join-Path $tmp $file
    Write-Host "Downloading $file"
    Invoke-WebRequest -UseBasicParsing -Uri "$Feed$path" -OutFile $zip -MaximumRedirection 0
    if ((Get-Item $zip).Length -ne $size) { Fail 'the download has the wrong size' }
    if ((Get-FileHash -Algorithm SHA256 $zip).Hash.ToLower() -ne $want) { Fail "the download's checksum does not match" }

    # Only dov.exe comes out of the archive, to a fixed name, before its signature is checked:
    # nothing else in an unproven archive is unpacked.
    if ($Signer.StartsWith('@') -or $Issuer.StartsWith('@')) { Fail "this copy of the script doesn't name the certificate that signs dov" }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $want_entry = [IO.Path]::GetFileNameWithoutExtension($file) + '/dov.exe'
    $exe = Join-Path $tmp 'dov.exe'
    $archive = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
      $entry = $archive.Entries | Where-Object { ($_.FullName -replace '\\', '/') -eq $want_entry } | Select-Object -First 1
      if (-not $entry) { Fail 'the download holds no dov.exe' }
      [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $exe)
    } finally {
      $archive.Dispose()
    }

    $sig = Get-AuthenticodeSignature -FilePath $exe
    if ($sig.Status -ne 'Valid') { Fail "dov.exe is not properly signed ($($sig.Status))" }
    if ($sig.SignerCertificate.Subject -ne $Signer -or $sig.SignerCertificate.Issuer -ne $Issuer) {
      Fail "dov.exe is signed by someone else ($($sig.SignerCertificate.Subject))"
    }

    $root = if ($env:DOV_INSTALL) { $env:DOV_INSTALL } else { Join-Path $env:LOCALAPPDATA 'dov' }
    $dest = Join-Path $root 'bin'
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Copy-Item -Force $exe (Join-Path $dest 'dov.exe')
    $ver = & (Join-Path $dest 'dov.exe') --version
    Write-Host "dov is installed: $(Join-Path $dest 'dov.exe') ($ver)"

    if ($env:GITHUB_PATH) {
      Add-Content -Path $env:GITHUB_PATH -Value $dest
    } else {
      # The user PATH as stored, with any %VARIABLES% left unexpanded, and written back the same
      # way, so the entries already there keep working as they did.
      $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
      try {
        $userPath = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $parts = @($userPath -split ';' | Where-Object { $_ -ne '' })
        if ($parts -notcontains $dest) {
          $key.SetValue('Path', (($parts + $dest) -join ';'), [Microsoft.Win32.RegistryValueKind]::ExpandString)
          # Tell open programs that the environment changed, as Settings does.
          [Environment]::SetEnvironmentVariable('DOV_INSTALL_PATH_SET', '1', 'User')
          [Environment]::SetEnvironmentVariable('DOV_INSTALL_PATH_SET', $null, 'User')
          Write-Host "Added $dest to your PATH. Open a new terminal to use dov."
        }
      } finally {
        $key.Dispose()
      }
      if (($env:Path -split ';') -notcontains $dest) { $env:Path = "$env:Path;$dest" }
    }
    Write-Host "Run dov --help to start. To remove it, delete $root and take it out of your PATH in Settings."
  } finally {
    Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
  }
}

Install-Dov
