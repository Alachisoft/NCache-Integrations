# NCache 5.3's Windows management module targets .NET Framework. Run these scripts
# with Windows PowerShell (the Actions "powershell" shell), rather than pwsh.
function Import-NCacheTools {
    $ncacheDirectory = Join-Path $env:ProgramFiles 'NCache'
    if ($env:NCHOME) { $ncacheDirectory = $env:NCHOME }
    $module = Join-Path $ncacheDirectory 'bin/tools/ncacheps/ncacheps.psd1'
    if (-not (Test-Path -LiteralPath $module)) {
        throw "NCache management module was not found: $module"
    }
    Import-Module $module -ErrorAction Stop
}

function Invoke-NCacheTool {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [hashtable]$Arguments = @{}
    )

    # These tools sometimes report failure as text instead of throwing.
    $output = (& $Command @Arguments *>&1 | Out-String)
    Write-Host $output
    if ($output -match '\b(error|failed|failure|exception)\b') {
        throw "NCache command '$Command' reported a failure."
    }
}
