[CmdletBinding()]
param(
    [string]$Configuration = 'Release',
    [string[]]$Project = @(),
    [switch]$ListProjects
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ncache-tools.ps1')
$repository = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$frameworks = @('net8.0', 'net10.0', 'net48')

# Use tracked files so generated projects, package folders and temporary builds
# cannot accidentally become part of the test suite.
if ($Project.Count -eq 0) {
    $Project = @(& git -C $repository ls-files -- '*.csproj')
    if ($LASTEXITCODE -ne 0) { throw 'Could not enumerate tracked projects.' }
}
$projects = @(foreach ($path in ($Project | Sort-Object)) {
    $fullPath = Join-Path $repository $path
    [xml]$projectXml = Get-Content -LiteralPath $fullPath -Raw
    if (-not $projectXml.SelectSingleNode("//*[local-name()='PackageReference' and @Include='Microsoft.NET.Test.Sdk']")) {
        continue
    }
    $targetNode = $projectXml.SelectSingleNode("//*[local-name()='TargetFramework' or local-name()='TargetFrameworks']")
    if (-not $targetNode) { throw "No target frameworks found in $path" }
    $targets = @($targetNode.InnerText.Split(';') | ForEach-Object { $_.Trim() })
    $framework = $frameworks | Where-Object { $_ -in $targets } | Select-Object -First 1
    if (-not $framework) {
        throw "Unsupported test frameworks in ${path}: $($targets -join ', '). Update run-tests.ps1."
    }
    [PSCustomObject]@{
        Path = $fullPath
        RelativePath = $path
        Name = [IO.Path]::GetFileNameWithoutExtension($fullPath)
        Framework = $framework
        IntegrationDirectory = Join-Path $repository ($path -split '[/\\]')[0]
    }
})
if ($projects.Count -eq 0) { throw 'No test projects were discovered.' }
if ($ListProjects) {
    $projects | Format-Table RelativePath, Framework -AutoSize
    return
}

foreach ($variable in @('NCACHE_SERVER', 'NCACHE_CACHE_NAME')) {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($variable))) {
        throw "$variable is not set. Run start-ncache.ps1 first."
    }
}
Get-Command msbuild.exe, dotnet.exe -ErrorAction Stop | Out-Null
Import-NCacheTools
$resultsDirectory = Join-Path $repository 'TestResults'
New-Item -ItemType Directory -Path $resultsDirectory -Force | Out-Null
$passed = @()
$failed = @()

foreach ($testProject in $projects) {
    Write-Host "::group::$($testProject.Name) ($($testProject.Framework))"
    $stage = 'cache clear'
    try {
        # Shared caches must be cleared between projects, including types left by
        # Hangfire/Quartz that the next project's process cannot deserialize.
        Invoke-NCacheTool -Command Clear-Cache -Arguments @{
            Name = $env:NCACHE_CACHE_NAME; Server = $env:NCACHE_SERVER; Force = $true
        }

        $stage = 'build'
        $properties = @(
            "-p:Configuration=$Configuration"
        )
        if ($testProject.Framework -eq 'net48') {
            # Legacy references use packages.config and integration-local hint paths.
            $properties += @(
                "-p:CustomBeforeDirectoryBuildProps=$(Join-Path $PSScriptRoot 'framework-test-build.props')"
                "-p:SolutionDir=$($testProject.IntegrationDirectory)/"
                "-p:RestoreRepositoryPath=$($testProject.IntegrationDirectory)/packages"
                '-p:RestorePackagesConfig=true'
                '-p:PostBuildEvent='
            )
            & msbuild.exe $testProject.Path -restore -nologo -verbosity:minimal @properties
        }
        else {
            # Use the installed SDK for modern targets, including .NET 10, which
            # may be newer than the SDK supported by Visual Studio's MSBuild.
            & dotnet.exe build $testProject.Path --configuration $Configuration --framework $testProject.Framework
        }
        if ($LASTEXITCODE -ne 0) { throw "Build exited with code $LASTEXITCODE." }

        if ($testProject.Framework -eq 'net48') {
            $output = (& msbuild.exe $testProject.Path -nologo '-getProperty:TargetDir' @properties | Out-String).Trim()
        }
        else {
            $output = (& dotnet.exe msbuild $testProject.Path -nologo '-getProperty:TargetDir' `
                "-p:TargetFramework=$($testProject.Framework)" @properties | Out-String).Trim()
        }
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $output -PathType Container)) {
            throw "Could not resolve test output directory for $($testProject.RelativePath)."
        }
        # Escape attribute values rather than interpolating arbitrary XML.
        $cacheName = [Security.SecurityElement]::Escape($env:NCACHE_CACHE_NAME)
        $server = [Security.SecurityElement]::Escape($env:NCACHE_SERVER)
        @"
<?xml version="1.0" encoding="UTF-8"?>
<configuration>
  <ncache-server connection-retries="5" retry-connection-delay="0" retry-interval="1" client-request-timeout="90" connection-timeout="5" port="9800" />
  <cache id="$cacheName" enable-client-logs="False" log-level="error">
    <server name="$server" />
  </cache>
</configuration>
"@ | Set-Content -LiteralPath (Join-Path $output 'client.ncconf') -Encoding UTF8

        $stage = 'test'
        & dotnet.exe test $testProject.Path --configuration $Configuration --framework $testProject.Framework `
            --no-build --no-restore --logger "trx;LogFileName=$($testProject.Name).trx" `
            --results-directory $resultsDirectory @properties
        if ($LASTEXITCODE -ne 0) { throw "Tests exited with code $LASTEXITCODE." }
        $passed += $testProject.Name
    }
    catch {
        Write-Host "::error::$($testProject.Name) ($stage): $($_.Exception.Message)"
        $failed += "$($testProject.Name) ($stage)"
    }
    finally {
        Write-Host '::endgroup::'
    }
}

$summary = @('### Integration test results', '')
$summary += @($passed | ForEach-Object { "- :white_check_mark: $_" })
$summary += @($failed | ForEach-Object { "- :x: $_" })
if ($env:GITHUB_STEP_SUMMARY) {
    $summary | Out-File -FilePath $env:GITHUB_STEP_SUMMARY -Encoding utf8 -Append
}
if ($failed.Count -gt 0) {
    throw "Failed: $($failed -join ', ')"
}
Write-Host "All $($passed.Count) test projects passed."
