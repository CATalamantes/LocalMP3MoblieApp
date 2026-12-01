# Optional local workaround for Windows sessions lacking symlink privileges.
# Only ignored generated Flutter links are created; Windows settings and plugin
# source code remain unchanged. Run flutter pub get first.
$ErrorActionPreference = 'Stop'
$projectRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$manifestPath = Join-Path $projectRoot '.flutter-plugins-dependencies'
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
$linkRoot = Join-Path $projectRoot 'windows\flutter\ephemeral\.plugin_symlinks'
New-Item -ItemType Directory -Path $linkRoot -Force | Out-Null
foreach ($plugin in $manifest.plugins.windows) {
    if ($plugin.name -notmatch '^[a-z0-9_]+$') { throw 'Invalid plugin name' }
    $linkPath = Join-Path $linkRoot $plugin.name
    if (-not (Test-Path -LiteralPath $linkPath)) {
        New-Item -ItemType Junction -Path $linkPath -Value $plugin.path | Out-Null
    }
}
Write-Output 'Generated Windows plugin junctions are ready.'
