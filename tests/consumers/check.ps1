# Run a fresh application outside the checkout. For Mir, populate the DUB cache first.
param(
    [Parameter(Mandatory)][ValidateSet('core', 'mir')][string]$Consumer,
    [string]$Compiler = $env:DC
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$project = [System.IO.Directory]::CreateTempSubdirectory('cmdstand-consumer-')
try {
    $dependency = if ($Consumer -eq 'core') { 'cmdstand' } else { 'cmdstand:mir' }
    $recipe = @{
        name = 'consumer'
        targetType = 'executable'
        dependencies = @{ $dependency = @{ path = $repo } }
    }
    $recipe | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $project.FullName 'dub.json')
    $src = New-Item -ItemType Directory -Path (Join-Path $project.FullName 'source')
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot "$Consumer.d") -Destination (Join-Path $src.FullName 'app.d')

    Push-Location -LiteralPath $project.FullName
    try {
        $flags = @('--skip-registry=all')
        if ($Compiler) { $flags += "--compiler=$Compiler" }
        if ($Consumer -eq 'core') {
            $graph = dub describe @flags | ConvertFrom-Json
            if ($LASTEXITCODE) { throw "dub describe exited with $LASTEXITCODE" }
            $active = @($graph.packages | Where-Object active | ForEach-Object name | Sort-Object)
            if (($active -join ',') -cne 'cmdstand,consumer') {
                throw "Unexpected standalone consumer packages: $active"
            }
        }
        dub run @flags -- (Join-Path $repo 'tests/fixtures/matrix.csv')
        if ($LASTEXITCODE) { throw "dub run exited with $LASTEXITCODE" }
    } finally {
        Pop-Location
    }
} finally {
    $project.Delete($true)
}
