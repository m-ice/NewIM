$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$env:WSL_UTF8 = '1'

$wsl = Join-Path $env:WINDIR 'System32\wsl.exe'
$distro = 'newim-tls-' + [Guid]::NewGuid().ToString('N')
$directory = Join-Path $env:RUNNER_TEMP $distro
$install = Join-Path $directory 'root'
$archive = Join-Path $directory 'alpine-minirootfs-3.24.4-x86_64.tar.gz'
$mirror = 'https://dl-cdn.alpinelinux.org/alpine/v3.24'
$digest = 'cdaa38cb8de3537967ee5b6c9b6cd00cc962da2b018e6eea48696bb274923012'
# WSL --exec skips Alpine's login profile. apk and Docker's helpers need the sbin directories.
$linuxPath = 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
$linux = @('--distribution', $distro, '--user', 'root', '--exec', '/usr/bin/env', $linuxPath)
$stdout = Join-Path $directory 'dockerd.stdout'
$stderr = Join-Path $directory 'dockerd.stderr'
$importStarted = $false
$sessionPassed = $false
$daemon = $null

New-Item -ItemType Directory -Path $install | Out-Null
try {
    & $wsl --version
    Invoke-WebRequest -Uri "$mirror/releases/x86_64/$(Split-Path -Leaf $archive)" -OutFile $archive -TimeoutSec 60
    if ((Get-FileHash -Algorithm SHA256 $archive).Hash -ne $digest) {
        throw 'Alpine minirootfs SHA-256 mismatch'
    }
    Write-Host "Alpine minirootfs SHA-256 $digest"
    $importStarted = $true
    & $wsl --import $distro $install $archive --version 2
    Remove-Item -LiteralPath $archive
    $distributions = (& $wsl --list --verbose) -replace "`0"
    Write-Output $distributions
    if (-not ($distributions -match "^\s*\*?\s*$distro\s+\S.*\s+2\s*$")) {
        throw 'WSL did not register the test distribution as version 2'
    }
    if ((& $wsl @linux uname -sm).Trim() -ne 'Linux x86_64') {
        throw 'The imported WSL distribution must run Linux x86_64'
    }
    & $wsl @linux apk --repositories-file /dev/null --repository "$mirror/main" --repository "$mirror/community" add --no-cache docker-engine docker-cli
    & $wsl @linux apk info -v docker-engine docker-cli

    # Keep the daemon attached to its Windows process until the session exits.
    $socket = '--host=unix:///var/run/docker.sock'
    $daemon = Start-Process -FilePath $wsl -ArgumentList ($linux + @('dockerd', $socket)) -NoNewWindow -PassThru `
        -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    $ready = $false
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        while (-not $daemon.HasExited -and [DateTime]::UtcNow -lt $deadline) {
            $null = & $wsl @linux timeout 5 docker $socket info 2>&1
            if ($LASTEXITCODE -eq 0) {
                $ready = $true
                break
            }
            Start-Sleep -Seconds 2
        }
    } finally {
        $PSNativeCommandUseErrorActionPreference = $true
    }
    if (-not $ready) { throw 'WSL Docker did not become ready on the Unix socket' }

    python -B sdk/desktop/wsl_check.py $distro

    $vswhere = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Microsoft Visual Studio\Installer\vswhere.exe'
    $installation = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $installation) { throw 'Visual Studio x64 C++ tools are missing' }
    $devShell = Join-Path $installation 'Common7\Tools\Launch-VsDevShell.ps1'
    & $devShell -Arch amd64 -HostArch amd64 -SkipAutomaticLocation
    Remove-Item -LiteralPath 'Env:CL', 'Env:_CL_', 'Env:LINK', 'Env:_LINK_' -ErrorAction SilentlyContinue

    rustup toolchain install $env:RUSTUP_TOOLCHAIN --profile minimal --no-self-update
    cargo fetch --locked --target x86_64-pc-windows-msvc
    python -B sdk/storage/sqlite/engine.py prepare
    $package = 'target/desktop-windows-tls-x64'
    python -B sdk/desktop/build.py $package
    $manifest = Get-Content "$package/manifest.json" -Raw
    if (($manifest | ConvertFrom-Json).source_commit -ne $env:GITHUB_SHA) {
        throw 'Windows SDK manifest does not identify the candidate commit'
    }
    Write-Output $manifest
    python -B sdk/desktop/check.py session --package $package --wsl-distro $distro
    $sessionPassed = $true
} finally {
    if (-not $sessionPassed -and (Test-Path -LiteralPath $stderr)) {
        Get-Content -LiteralPath $stderr -Tail 50 -ErrorAction Continue
    }
    $PSNativeCommandUseErrorActionPreference = $false
    if ($importStarted) {
        & $wsl --unregister $distro
        if ($LASTEXITCODE -ne 0) { Write-Warning "Could not unregister $distro" }
    }
    if ($null -ne $daemon -and -not $daemon.WaitForExit(5000)) {
        Stop-Process -Id $daemon.Id -ErrorAction Continue
    }
    Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction Continue
}
