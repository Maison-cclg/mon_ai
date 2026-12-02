$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$root = Get-BonsaiRoot
$src = Join-Path $root 'vendor\llama.cpp'
if (-not (Test-Path (Join-Path $src '.git'))) { throw 'Sources absentes : lancer scripts\fetch.ps1' }

# Liste des correctifs appliques, dans .git pour que git checkout ne l'efface pas.
# Un correctif retouche par un suivant (0007 puis 0008) ne se reconnait plus en appliquant a l'envers.
$state = Join-Path $src '.git\bonsai-patches.txt'
$applied = @()
if (Test-Path $state) { $applied = @(Get-Content $state) }

# git ecrit sur stderr quand un controle echoue ; sous 'Stop', PS 5.1 en ferait une erreur fatale.
function Test-GitApply {
    param([string[]]$GitArgs)
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & git -C $src apply --ignore-whitespace @GitArgs 2>&1 | Out-Null } finally { $ErrorActionPreference = $old }
    $LASTEXITCODE -eq 0
}

$patches = @(Get-ChildItem (Join-Path $root 'patches\*.patch') | Sort-Object Name)
for ($k = 0; $k -lt $patches.Count; $k++) {
    $p = $patches[$k]
    if ($applied -contains $p.Name) { Write-Host "Deja applique : $($p.Name)"; continue }
    if (Test-GitApply @('--reverse', '--check', $p.FullName)) {
        Write-Host "Deja applique : $($p.Name)"
    } elseif (Test-GitApply @('--check', $p.FullName)) {
        if (-not (Test-GitApply @($p.FullName))) { throw "Echec de l'application : $($p.Name)" }
        Write-Host "Applique : $($p.Name)"
    } else {
        # Ni a l'endroit ni a l'envers : deja applique puis retouche par un correctif suivant, si l'un d'eux est en place.
        $later = @($patches | Select-Object -Skip ($k + 1) | Where-Object { Test-GitApply @('--reverse', '--check', $_.FullName) })
        if ($later.Count -eq 0) { throw "Le correctif ne s'applique pas : $($p.Name)" }
        Write-Host "Deja applique : $($p.Name) (retouche par $($later[0].Name))"
    }
    $applied += $p.Name
    Set-Content -Path $state -Value $applied -Encoding ASCII
}
