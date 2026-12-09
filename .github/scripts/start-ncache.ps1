[CmdletBinding()]
param(
    [uri]$InstallerUri = 'https://download.alachisoft.com/ncache/ncache-oss-5.3.603.msi'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ncache-tools.ps1')

if ([string]::IsNullOrWhiteSpace($env:NCACHE_REGISTRATION_KEY)) {
    throw 'NCACHE_REGISTRATION_KEY is not set.'
}
if ($env:NCACHE_REGISTRATION_KEY.Contains('"')) {
    throw 'NCACHE_REGISTRATION_KEY contains an invalid quote character.'
}
if (Get-Service -Name NCacheSvc -ErrorAction SilentlyContinue) {
    throw 'NCache is already installed. This setup script requires a fresh Windows runner.'
}

$cacheName = 'defaultCache'
if ($env:NCACHE_CACHE_NAME) { $cacheName = $env:NCACHE_CACHE_NAME }
$temporaryDirectory = $env:TEMP
if ($env:RUNNER_TEMP) { $temporaryDirectory = $env:RUNNER_TEMP }
$installerPath = Join-Path $temporaryDirectory 'ncache-oss-5.3.603.msi'
$installerLog = Join-Path $temporaryDirectory 'ncache-install-errors.log'

Write-Host "Downloading NCache Open Source from $InstallerUri"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ProgressPreference = 'SilentlyContinue'
Invoke-WebRequest -Uri $InstallerUri -OutFile $installerPath -UseBasicParsing

# Unlike Docker, the Windows MSI registers Open Source during installation using
# KEY. Reuse the existing GitHub secret; no separate registration key is needed.
# https://www.alachisoft.com/resources/docs/ncache/getting-started/ncache-oss.html
$installerArguments = '/i "{0}" KEY="{1}" /qn /norestart /le "{2}"' -f `
    $installerPath, $env:NCACHE_REGISTRATION_KEY, $installerLog
Write-Host 'Installing and registering NCache Open Source...'
$installation = Start-Process -FilePath msiexec.exe -ArgumentList $installerArguments `
    -WindowStyle Hidden -Wait -PassThru
if ($installation.ExitCode -notin @(0, 3010)) {
    if (Test-Path -LiteralPath $installerLog) { Get-Content -LiteralPath $installerLog }
    throw "NCache installation failed with exit code $($installation.ExitCode)."
}

$env:NCHOME = Join-Path $env:ProgramFiles 'NCache'
$service = Get-Service -Name NCacheSvc
if ($service.Status -ne 'Running') { Start-Service -Name NCacheSvc }
$service.WaitForStatus('Running', [TimeSpan]::FromSeconds(60))
Import-NCacheTools

# Use the address written by the installer, since NCache advertises its bound
# address to clients. Do not assume that the service bound to localhost.
[xml]$clientConfiguration = Get-Content -LiteralPath (Join-Path $env:NCHOME 'config/client.ncconf') -Raw
$server = [string]$clientConfiguration.configuration.'ncache-server'.'local-server-ip'
if ([string]::IsNullOrWhiteSpace($server)) {
    throw 'Could not read local-server-ip from the installed client.ncconf.'
}

Write-Host 'Waiting for the NCache management service...'
for ($attempt = 1; $attempt -le 30; $attempt++) {
    try {
        Invoke-NCacheTool -Command Get-Caches -Arguments @{ Server = $server }
        break
    }
    catch {
        if ($attempt -eq 30) { throw }
        Start-Sleep -Seconds 2
    }
}

Write-Host "Starting cache '$cacheName'..."
Invoke-NCacheTool -Command Start-Cache -Arguments @{ Name = $cacheName; Server = $server }

# An actual client write/read checks registration and cache availability, beyond
# the management tools' status messages. This uses the SDK loaded by the module.
$cache = [Alachisoft.NCache.Client.CacheManager]::GetCache($cacheName)
$probeKey = 'ci-ready-' + [Guid]::NewGuid().ToString('N')
try {
    $cache.Insert($probeKey, 'ready')
    if (-not $cache.Contains($probeKey)) { throw 'NCache readiness check failed.' }
    $cache.Remove($probeKey)
}
finally {
    $cache.Dispose()
}

$env:NCACHE_SERVER = $server
$env:NCACHE_CACHE_NAME = $cacheName
if ($env:GITHUB_ENV) {
    @("NCHOME=$env:NCHOME", "NCACHE_SERVER=$server", "NCACHE_CACHE_NAME=$cacheName") |
        Out-File -FilePath $env:GITHUB_ENV -Encoding utf8 -Append
}
Write-Host "NCache is ready at ${server}:9800 (cache: $cacheName)."
