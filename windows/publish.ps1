# Builds the single-file Windows download and prints its checksum. Run from anywhere.
param([string]$Output = (Join-Path $PSScriptRoot 'dist'))
$ErrorActionPreference = 'Stop'

dotnet run -c Release --project (Join-Path $PSScriptRoot 'ReserveGauge.Tests')
if ($LASTEXITCODE -ne 0) { throw 'Tests failed.' }

$stage = Join-Path $Output 'stage'
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
# PathMap keeps the build machine's folders out of the binary.
dotnet publish (Join-Path $PSScriptRoot 'ReserveGauge.Windows') -c Release -r win-x64 --self-contained -o $stage `
    -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true -p:EnableCompressionInSingleFile=true `
    -p:DebugType=none -p:DebugSymbols=false -p:ContinuousIntegrationBuild=true "-p:PathMap=$(Split-Path $PSScriptRoot)=/src"
if ($LASTEXITCODE -ne 0) { throw 'Publish failed.' }

Rename-Item (Join-Path $stage 'ReserveGauge.Windows.exe') 'ReserveGauge.exe'
$zip = Join-Path $Output 'ReserveGauge-Windows-preview.zip'
if (Test-Path $zip) { Remove-Item $zip -Force }
# The download carries the licences for the app and the .NET runtime bundled inside it.
$dotnet = Split-Path (Get-Command dotnet).Source
Copy-Item (Join-Path $dotnet 'LICENSE.txt') (Join-Path $stage 'DOTNET-LICENSE.txt')
Copy-Item (Join-Path $dotnet 'ThirdPartyNotices.txt') (Join-Path $stage 'DOTNET-THIRD-PARTY-NOTICES.txt')
$repository = Split-Path $PSScriptRoot
foreach ($name in 'LICENSE', 'NOTICE') {
    if (Test-Path (Join-Path $repository $name)) { Copy-Item (Join-Path $repository $name) (Join-Path $stage "$name.txt") }
}
$contents = Get-ChildItem $stage -File | Where-Object { $_.Name -eq 'ReserveGauge.exe' -or $_.Extension -eq '.txt' }
Compress-Archive -Path $contents.FullName -DestinationPath $zip
Get-ChildItem $stage | Select-Object Name, Length | Format-Table -AutoSize | Out-String
"$((Get-FileHash $zip -Algorithm SHA256).Hash.ToLower())  $(Split-Path $zip -Leaf)  $((Get-Item $zip).Length) bytes"
