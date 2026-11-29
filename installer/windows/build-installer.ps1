param(
    [Parameter(Mandatory = $true)][string]$ExtensionId,
    [Parameter(Mandatory = $true)][string]$BundleArchive,
    [ValidateSet('x64', 'x86')][string]$Architecture = 'x64'
)
$ErrorActionPreference = 'Stop'
if ($ExtensionId -notmatch '^[a-p]{32}$') { throw 'Invalid Chrome extension ID.' }
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$archive = (Resolve-Path -LiteralPath $BundleArchive).Path
$dist = Join-Path $root 'dist'
$payload = Join-Path $dist 'windows-payload'
$unpacked = Join-Path $payload 'unpacked'
$runtime = Join-Path $payload 'runtime\bundle'
Remove-Item -LiteralPath $payload -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $unpacked, $runtime | Out-Null
tar.exe -xzf $archive -C $unpacked
if ($LASTEXITCODE -ne 0) { throw 'Could not extract the Tor Expert Bundle.' }
Copy-Item -Path (Join-Path $unpacked '*') -Destination $runtime -Recurse -Force
$tor = Get-ChildItem -LiteralPath $runtime -Filter 'tor.exe' -File -Recurse | Select-Object -First 1
$transport = Get-ChildItem -LiteralPath $runtime -Filter 'lyrebird.exe' -File -Recurse | Select-Object -First 1
if (-not $tor -or -not $transport) { throw 'The bundle does not contain tor.exe and lyrebird.exe.' }

Copy-Item (Join-Path $PSScriptRoot 'Register-NativeHost.ps1') (Join-Path $payload 'Register-NativeHost.ps1')
$python = (Get-Command python.exe -ErrorAction Stop).Source
$pythonBitness = (& $python -c "import struct; print(struct.calcsize('P') * 8)").Trim()
if ($LASTEXITCODE -ne 0) { throw 'Could not determine the selected Python interpreter bitness.' }
$expectedPythonBitness = if ($Architecture -eq 'x86') { '32' } else { '64' }
if ($pythonBitness -ne $expectedPythonBitness) {
    throw "The selected Python interpreter is $pythonBitness-bit, but the requested helper architecture is $Architecture."
}
& $python -m pip install --user pyinstaller
if ($LASTEXITCODE -ne 0) { throw 'Could not install PyInstaller.' }
& $python -m PyInstaller --onefile --clean --noconfirm --name tor-chrome-helper `
    --distpath $payload --workpath (Join-Path $dist 'pyinstaller-work') `
    (Join-Path $root 'native\tor-chrome-helper.py')
if ($LASTEXITCODE -ne 0) { throw 'Could not build the Windows native helper.' }
Remove-Item -LiteralPath $unpacked -Recurse -Force

$version = (Invoke-RestMethod 'https://aus1.torproject.org/torbrowser/update_3/release/downloads.json').version
Write-Host "Latest stable Tor Expert Bundle version: $version"
$compiler = Get-Command ISCC.exe -ErrorAction SilentlyContinue
$compilerPath = if ($compiler) { $compiler.Source } else {
    $innoPath = Join-Path ([Environment]::GetEnvironmentVariable('ProgramFiles(x86)')) 'Inno Setup 6\ISCC.exe'
    if (Test-Path -LiteralPath $innoPath) { $innoPath } else { $null }
}
if (-not $compilerPath) { throw 'Inno Setup 6 is required to create the Windows installer.' }
& $compilerPath "/DExtensionId=$ExtensionId" "/DPayloadDir=$payload" "/DAppVersion=$version" `
    "/DOutputBaseFilename=Tor-Connect-Setup-Windows-$Architecture" `
    (Join-Path $PSScriptRoot 'TorConnectSetup.iss')
if ($LASTEXITCODE -ne 0) { throw 'Inno Setup could not build the Windows installer.' }
