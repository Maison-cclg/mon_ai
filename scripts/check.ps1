param(
    [ValidateSet('cpu', 'vulkan', 'hip')][string]$Backend = 'hip',
    [string]$ModelPath = ''
)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$cases = @(
    @{ Prompt = 'Combien font 17 fois 23 ? Reponds uniquement par le nombre.'; Pattern = '\b391\b' },
    @{ Prompt = 'Quelle est la capitale de la France ? Reponds en un seul mot.'; Pattern = '\bParis\b' },
    @{ Prompt = 'Ecris en Python une fonction add(a, b) qui renvoie la somme. Donne uniquement le code.'; Pattern = 'def add\(a, b\):\s*\n\s+return a \+ b' }
)

$cfg = Get-BonsaiConfig
if ($ModelPath) {
    if (-not (Test-Path $ModelPath)) { throw "Modele introuvable : $ModelPath" }
    $cfg.modelPath = $ModelPath
}
$logDir = Join-Path (Get-BonsaiRoot) "build\$Backend\logs"
$proc = Start-BonsaiServer -Config $cfg -Backend $Backend -CtxSize 8192 -LogDir $logDir
$fail = 0
try {
    if (-not (Wait-ServerReady -Process $proc -Port $cfg.port)) {
        Get-Content (Join-Path $logDir 'server.err.log') -Tail 20
        Write-Host "ECHEC $Backend : le serveur n'a pas demarre"
        exit 1
    }
    if ($Backend -ne 'cpu') {
        $off = Get-OffloadInfo -LogText (Get-Content (Join-Path $logDir 'server.err.log') -Raw)
        if ($null -eq $off) { Write-Host "ECHEC $Backend : placement GPU introuvable dans le journal"; exit 1 }
        if ($off.Offloaded -ne $off.Total) { Write-Host "ECHEC $Backend : $($off.Offloaded)/$($off.Total) couches sur le GPU"; exit 1 }
        Write-Host "Placement GPU : $($off.Offloaded)/$($off.Total) couches"
    }
    foreach ($c in $cases) {
        $r = Invoke-BonsaiChat -Port $cfg.port -Prompt $c.Prompt
        $text = "$($r.choices[0].message.content)"
        if ($text -match $c.Pattern) { Write-Host "OK    $($c.Prompt)" }
        else { $fail++; Write-Host "FAUX  $($c.Prompt)"; Write-Host "      recu : $text" }
    }
} finally {
    Stop-BonsaiServer -Process $proc
}
if ($fail -gt 0) { Write-Host "ECHEC $Backend : $fail reponse(s) fausse(s) sur $($cases.Count)"; exit 1 }
Write-Host "VALIDE $Backend"
