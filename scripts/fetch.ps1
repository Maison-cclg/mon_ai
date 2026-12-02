$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force
$cfg = Get-BonsaiConfig
$dest = Join-Path (Get-BonsaiRoot) 'vendor\llama.cpp'
if (Test-Path (Join-Path $dest '.git')) {
    $tag = git -C $dest describe --tags --exact-match 2>$null
    if ($tag -ne $cfg.fork.tag) { throw "vendor\llama.cpp est sur '$tag', attendu '$($cfg.fork.tag)'. Supprimer le dossier puis relancer." }
    Write-Host "Sources deja presentes au tag $tag"
    exit 0
}
git clone --depth 1 --branch $cfg.fork.tag $cfg.fork.url $dest
if ($LASTEXITCODE -ne 0) { throw 'git clone a echoue' }
Write-Host "Sources clonees au tag $($cfg.fork.tag)"
