<#
.SYNOPSIS
  Install the codelantern CLI on Windows from a GitHub Release, assuming the
  repository's releases are PUBLIC (no authentication).

.DESCRIPTION
  For the private repository use ..\install.ps1 instead, which authenticates via
  the GitHub CLI (gh). This variant uses Invoke-WebRequest against the public
  /releases/latest/download/ (or /releases/download/<tag>/) URLs and needs no gh
  and no token. It fails with a download error if the release is not public.

.PARAMETER Version
  Release tag to install (e.g. v0.1.0). Defaults to $env:VERSION, else the latest release.

.PARAMETER InstallDir
  Install directory. Defaults to %LOCALAPPDATA%\Programs\codelantern (no elevation).
  The directory is added to the current user's PATH (never the machine PATH).

.EXAMPLE
  .\install.ps1
  .\install.ps1 -Version v0.1.0
#>
[CmdletBinding()]
param(
  [string]$Version = "$env:VERSION",
  [string]$InstallDir = "$(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Programs\codelantern' } else { Join-Path $HOME '.codelantern-bin' })"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Repo = if ($env:REPO) { $env:REPO } else { 'codelantern-ai/codelantern-cli' }

function Get-TargetArch {
  # PROCESSOR_ARCHITECTURE reflects the *process*, not the OS. A 32-bit
  # PowerShell host on 64-bit Windows (WOW64) reports 'x86' there and exposes
  # the real OS architecture in PROCESSOR_ARCHITEW6432, so prefer that.
  $osArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
  switch ($osArch) {
    'AMD64' { 'amd64' }
    'ARM64' { 'arm64' }
    default { throw "install.ps1: unsupported architecture '$osArch' (need amd64 or arm64)." }
  }
}

function Get-Asset {
  param([string]$Uri, [string]$OutFile)
  try { Invoke-WebRequest -Uri $Uri -OutFile $OutFile -UseBasicParsing }
  catch { throw "install.ps1: could not download $Uri (is the release public?). $($_.Exception.Message)" }
}

function Test-Checksum {
  param([string]$Archive, [string]$ChecksumsFile)
  $name = Split-Path $Archive -Leaf
  $line = Get-Content $ChecksumsFile | Where-Object { ($_ -split '\s+')[-1] -eq $name } | Select-Object -First 1
  if (-not $line) { return $false }
  $expected = ($line -split '\s+')[0]
  $actual = (Get-FileHash -Algorithm SHA256 -Path $Archive).Hash
  return ($actual -ieq $expected)
}

function Get-NormalizedPathEntry {
  # Compare PATH entries the way Windows resolves them: variables expanded,
  # case-insensitive, trailing '\' ignored.
  param([string]$Entry)
  [Environment]::ExpandEnvironmentVariables($Entry.Trim()).TrimEnd('\')
}

function Test-PathListContains {
  param([string]$PathList, [string]$Dir)
  $target = Get-NormalizedPathEntry $Dir
  foreach ($entry in ($PathList -split ';')) {
    if ($entry.Trim() -and ((Get-NormalizedPathEntry $entry) -ieq $target)) { return $true }
  }
  return $false
}

function Send-EnvironmentChange {
  # Tell running apps (Explorer in particular) that the environment changed, so
  # terminals opened from now on see the new PATH. Best-effort: the registry
  # change has already been made, so a failure here is not fatal.
  try {
    if (-not ('CodeLantern.NativeMethods' -as [type])) {
      Add-Type -Namespace CodeLantern -Name NativeMethods -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
'@
    }
    $result = [UIntPtr]::Zero
    # HWND_BROADCAST = 0xffff, WM_SETTINGCHANGE = 0x1a, SMTO_ABORTIFHUNG = 0x2
    [void][CodeLantern.NativeMethods]::SendMessageTimeout([IntPtr]0xffff, 0x1a, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$result)
  } catch {
    Write-Verbose "install.ps1: could not broadcast the environment change: $($_.Exception.Message)"
  }
}

function Add-UserPathEntry {
  # Append $Dir to the current user's PATH (HKCU\<SubKey>\Path). Returns
  # 'added' or 'present'; throws if the PATH can't be updated.
  #
  # Reads and writes the raw registry value rather than using
  # [Environment]::Get/SetEnvironmentVariable(..., 'User'): that API expands
  # entries like %USERPROFILE%\bin and would write them back expanded.
  param([string]$Dir, [string]$SubKey = 'Environment')
  $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($SubKey)
  if (-not $key) { throw "could not open HKCU\$SubKey" }
  try {
    $raw = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    if (Test-PathListContains -PathList $raw -Dir $Dir) { return 'present' }

    # Keep the existing value's type (REG_EXPAND_SZ for most users) so entries
    # that use variables keep working; a brand-new value is REG_EXPAND_SZ.
    $kind = if ($key.GetValueNames() -contains 'Path') { $key.GetValueKind('Path') } else { [Microsoft.Win32.RegistryValueKind]::ExpandString }
    $new = if (-not $raw) { $Dir } elseif ($raw.EndsWith(';')) { "$raw$Dir" } else { "$raw;$Dir" }
    $key.SetValue('Path', $new, $kind)
  } finally {
    $key.Dispose()
  }
  Send-EnvironmentChange
  return 'added'
}

# -- main -----------------------------------------------------------------------
$arch = Get-TargetArch
$base = if ($Version) {
  "https://github.com/$Repo/releases/download/$Version"
} else {
  "https://github.com/$Repo/releases/latest/download"
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("cl-install-" + [System.IO.Path]::GetRandomFileName())
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
try {
  # checksums.txt has a version-independent URL; fetch it, then read the real
  # (version-stamped) archive name for this host from it.
  $checksums = Join-Path $tmp 'checksums.txt'
  Get-Asset -Uri "$base/checksums.txt" -OutFile $checksums

  $name = Get-Content $checksums |
    ForEach-Object { ($_ -split '\s+')[-1] } |
    Where-Object { $_ -match "_windows_${arch}\.zip$" } |
    Select-Object -First 1
  if (-not $name) { throw "install.ps1: no release asset found for windows/${arch}." }

  $archive = Join-Path $tmp $name
  Get-Asset -Uri "$base/$name" -OutFile $archive

  if (-not (Test-Checksum -Archive $archive -ChecksumsFile $checksums)) {
    throw "install.ps1: checksum verification failed for $name - aborting, nothing installed."
  }

  $extract = Join-Path $tmp 'extract'
  # Use the .NET API rather than Expand-Archive: some modules (e.g. PSCX) ship a
  # shadowing Expand-Archive with different parameters (no -DestinationPath), and
  # this also works on Windows PowerShell 5.1 and PowerShell 7 alike.
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  [System.IO.Compression.ZipFile]::ExtractToDirectory($archive, $extract)
  $bin = Get-ChildItem -Path $extract -Filter 'codelantern.exe' -Recurse | Select-Object -First 1
  if (-not $bin) { throw "install.ps1: codelantern.exe not found in $name." }

  New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
  # PATH entries must be absolute, so resolve a relative -InstallDir.
  $InstallDir = (Resolve-Path -LiteralPath $InstallDir).ProviderPath.TrimEnd('\')
  $exe = Join-Path $InstallDir 'codelantern.exe'
  Copy-Item -Path $bin.FullName -Destination $exe -Force

  Write-Host "install.ps1: installed codelantern.exe to $InstallDir"

  try {
    $result = Add-UserPathEntry -Dir $InstallDir
    if ($result -eq 'added') {
      Write-Host "install.ps1: added $InstallDir to your user PATH. Restart any terminals that were already open to pick it up."
    } else {
      Write-Host "install.ps1: $InstallDir is already on your user PATH."
    }
    # Make it usable in this session too.
    if (-not (Test-PathListContains -PathList $env:PATH -Dir $InstallDir)) {
      $env:PATH = if ($env:PATH) { "$($env:PATH.TrimEnd(';'));$InstallDir" } else { $InstallDir }
    }
  } catch {
    Write-Warning ("install.ps1: could not add $InstallDir to your user PATH ($($_.Exception.Message)).`n" +
      "  To add it permanently: open Start, search for 'Edit environment variables for your account',`n" +
      "  select 'Path' under 'User variables', click Edit > New, enter $InstallDir, click OK,`n" +
      "  then open a new terminal.")
  }

  & $exe --version
}
finally {
  Remove-Item -Path $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
