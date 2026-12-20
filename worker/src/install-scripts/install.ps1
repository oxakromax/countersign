# Installs csign in %LOCALAPPDATA%\Programs\csign and adds it to your user PATH.
# Does not need administrator rights.
#   irm __ORIGIN__/install.ps1 | iex
function Install-Csign {
  $ErrorActionPreference = 'Stop'
  $ProgressPreference = 'SilentlyContinue'
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

  $arch = $env:PROCESSOR_ARCHITEW6432
  if (-not $arch) { $arch = $env:PROCESSOR_ARCHITECTURE }
  switch ($arch) {
    'AMD64' { $target = 'windows-amd64'; $sum = '__SHA_WINDOWS_AMD64__' }
    'ARM64' { $target = 'windows-arm64'; $sum = '__SHA_WINDOWS_ARM64__' }
    default { throw "There is no csign build for $arch." }
  }

  $dir = Join-Path $env:LOCALAPPDATA 'Programs\csign'
  $exe = Join-Path $dir 'csign.exe'
  $new = Join-Path $dir 'csign.new.exe'
  $old = Join-Path $dir 'csign.old.exe'
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  try {
    Write-Host "Downloading csign __VERSION__ ($target)..."
    Invoke-WebRequest -UseBasicParsing -Uri "__ORIGIN__/csign-$target.exe" -OutFile $new
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $new).Hash -ne $sum) {
      throw 'The download does not match its SHA-256. Nothing was installed; try again.'
    }
    $version = & $new version
    if ($LASTEXITCODE -ne 0) { throw 'csign does not run on this system.' }
    # Windows does not replace a program in use, but it can rename it.
    if (Test-Path -LiteralPath $old) { Remove-Item -Force -LiteralPath $old -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $exe) { Move-Item -Force -LiteralPath $exe -Destination $old }
    try {
      Move-Item -Force -LiteralPath $new -Destination $exe
    } catch {
      if (Test-Path -LiteralPath $old) { Move-Item -Force -LiteralPath $old -Destination $exe }
      throw
    }
    Remove-Item -Force -LiteralPath $old -ErrorAction SilentlyContinue
  } finally {
    Remove-Item -Force -LiteralPath $new -ErrorAction SilentlyContinue
  }

  # Read without expanding, so entries such as %USERPROFILE%\bin stay as they are.
  $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
  try {
    $path = [string]$key.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
    if (($path -split ';') -notcontains $dir) {
      $key.SetValue('Path', (($path.TrimEnd(';'), $dir) -ne '' -join ';'), 'ExpandString')
      # Changing any variable this way tells open programs to read PATH again.
      [Environment]::SetEnvironmentVariable('CSIGN_INSTALL', $null, 'User')
    }
  } finally {
    $key.Close()
  }
  if (($env:Path -split ';') -notcontains $dir) { $env:Path = "$env:Path;$dir" }

  Write-Host "Installed $version in $exe"
  Write-Host 'Next, pair your phone: csign emparejar'
  Write-Host 'If another terminal does not find csign, open a new one.'
}

Install-Csign
