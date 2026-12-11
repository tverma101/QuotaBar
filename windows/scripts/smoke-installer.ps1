param(
    [Parameter(Mandatory = $true)]
    [string]$Installer
)

$ErrorActionPreference = 'Stop'
$setup = (Resolve-Path -LiteralPath $Installer).Path
$installDir = Join-Path $env:LOCALAPPDATA 'QuotaBar'
$appData = Join-Path $env:APPDATA 'com.tverma101.quotabar'
$uninstall = Join-Path $installDir 'uninstall.exe'

if ((Test-Path -LiteralPath $installDir) -or (Test-Path -LiteralPath $appData) -or
    (Get-Process -Name quotabar -ErrorAction SilentlyContinue)) {
    throw 'Use a disposable Windows user profile with no existing QuotaBar installation or data.'
}

function Invoke-Silent([string]$Executable) {
    $process = Start-Process -FilePath $Executable -ArgumentList '/S' -PassThru -Wait
    if ($process.ExitCode -ne 0) {
        throw "$Executable failed (exit $($process.ExitCode))."
    }
}

$app = $null
try {
    Invoke-Silent $setup
    $desktop = Join-Path $installDir 'quotabar.exe'
    $cli = Join-Path $installDir 'quotabar-cli.exe'
    $provider = Join-Path $installDir 'resources\bundled_plugins\codex\plugin.json'
    foreach ($file in @($desktop, $cli, $provider, $uninstall)) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            throw "Installer did not stage $file."
        }
    }

    $help = & $cli --help | Out-String
    if ($LASTEXITCODE -ne 0 -or $help -notmatch 'Usage: quotabar-cli') {
        throw 'The installed CLI could not run.'
    }
    New-Item -ItemType Directory -Path $appData | Out-Null
    @{
        version = 1
        snapshots = @{
            codex = @{
                providerId = 'codex'
                displayName = 'Codex'
                plan = 'Installer Smoke Fixture'
                fetchedAt = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
                lines = @()
            }
        }
    } | ConvertTo-Json -Depth 5 | Set-Content -Encoding Ascii (Join-Path $appData 'usage-api-cache.json')
    $limits = & $cli read codex | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or $limits.providers.codex.plan -ne 'Installer Smoke Fixture' -or
        $limits.providers.codex.stale -ne $false) {
        throw 'The installed CLI did not reuse the seeded fresh snapshot.'
    }
    Write-Host 'Installed desktop app, provider resources, and CLI; verified fresh cached limits.'
    $pluginIds = @(Get-ChildItem -LiteralPath (Join-Path $installDir 'resources\bundled_plugins') -Directory | ForEach-Object { $_.Name })
    @{
        startHidden = $true
        onboardingCompleteV1 = $true
        plugins = @{
            order = $pluginIds
            disabled = $pluginIds
        }
    } | ConvertTo-Json -Depth 4 | Set-Content -Encoding Ascii (Join-Path $appData 'settings.json')

    $logDir = Join-Path $env:LOCALAPPDATA 'com.tverma101.quotabar\logs'
    $app = Start-Process -FilePath $desktop -PassThru
    $startupDeadline = [DateTime]::UtcNow.AddSeconds(45)
    do {
        if ($app.HasExited) {
            throw "Installed QuotaBar exited during startup (exit $($app.ExitCode))."
        }
        $listener = Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort 6736 -State Listen -OwningProcess $app.Id -ErrorAction SilentlyContinue
        $hiddenLaunch = Get-ChildItem -LiteralPath $logDir -Filter '*.log' -File -ErrorAction SilentlyContinue |
            Select-String -SimpleMatch 'startHidden is set; leaving the main window in the tray' -Quiet
        if ($listener -and $hiddenLaunch) {
            break
        }
        Start-Sleep -Milliseconds 500
    } while ([DateTime]::UtcNow -lt $startupDeadline)
    if (-not $listener -or -not $hiddenLaunch) {
        throw 'The installed desktop app did not initialize its hidden tray and loopback API.'
    }

    $runningLimits = Invoke-RestMethod -Uri 'http://127.0.0.1:6736/v1/limits/codex' -TimeoutSec 5 -NoProxy
    if ($runningLimits.providers.codex.plan -ne 'Installer Smoke Fixture' -or
        $runningLimits.providers.codex.stale -ne $false) {
        throw 'The desktop app did not serve the seeded snapshot while hidden.'
    }
    Write-Host 'Started the installed desktop app hidden; verified its loopback API and cached limits.'

    $customization = & $cli customize list | ConvertFrom-Json
    $muse = @($customization.providers | Where-Object { $_.id -eq 'muse' })
    if ($LASTEXITCODE -ne 0 -or $customization.schema -ne 'quotabar.customize.v1' -or
        $muse.Count -ne 1 -or $muse[0].enabled -ne $false) {
        throw 'The bundled CLI did not list the disabled Muse Code provider.'
    }
    $updated = & $cli customize metric 'muse::Last 30 Days' hide | ConvertFrom-Json
    $metric = @($updated.providers[0].metrics | Where-Object { $_.id -eq 'muse::Last 30 Days' })
    if ($LASTEXITCODE -ne 0 -or $metric.Count -ne 1 -or $metric[0].visible -ne $false) {
        throw 'The bundled CLI did not change the Muse Code dashboard metric.'
    }
    Write-Host 'Verified the installed CLI can customize a disabled provider in the running tray app.'

} finally {
    try {
        if ($null -ne $app -and -not $app.HasExited) {
            Stop-Process -InputObject $app
            if (-not $app.WaitForExit(5000)) {
                throw 'Installed app did not exit before uninstall.'
            }
        }
    } finally {
        try {
            if (Test-Path -LiteralPath $uninstall -PathType Leaf) {
                Invoke-Silent $uninstall
            }
        } finally {
            if (Test-Path -LiteralPath $appData) {
                Remove-Item -LiteralPath $appData -Recurse -Force
            }
        }
    }
}

if ((Test-Path -LiteralPath $desktop) -or (Test-Path -LiteralPath $cli)) {
    throw 'Uninstall left an installed app or CLI executable.'
}
Write-Host 'Uninstall removed both executables.'
