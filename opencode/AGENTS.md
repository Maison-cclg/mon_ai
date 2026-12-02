# Consignes communes (Windows, modèle local)

## Terminal : PowerShell 5.1, pas bash

- Pas de `&&` ni `||` (erreur en PowerShell 5.1) : une commande par appel, ou `;` si l'échec de la première ne
  gêne pas la suivante.
- Équivalents : `tail -n 20 f` → `Get-Content f -Tail 20` ; `head -n 20 f` → `Get-Content f -TotalCount 20` ;
  `cmd | head` → `cmd | Select-Object -First 20` ; `grep motif f` → `Select-String -Pattern motif -Path f` ;
  `cat` → `Get-Content` ; `ls -la` → `Get-ChildItem -Force` ; `rm -rf d` → `Remove-Item d -Recurse -Force` ;
  `mkdir -p d` → `New-Item -ItemType Directory -Force d` ; `touch f` → `New-Item f` ; `which x` → `Get-Command x` ;
  `export X=1` → `$env:X = '1'`.
- `git`, `node`, `npm`, `npx` s'utilisent normalement.
- Pour modifier un fichier, utiliser l'outil d'édition, pas une redirection du terminal (`>` et `Set-Content`
  changent l'encodage).

## Git

- Travailler sur une branche dédiée, jamais directement sur `main`.
- Ajouter les fichiers un par un (`git add chemin\du\fichier`), jamais `git add .` ni `git add -A`. Relire
  `git status` et `git diff --cached --stat` avant de commiter.
- Ne jamais pousser, fusionner dans `main`, forcer (`--force`), réécrire l'historique (`rebase`, `--amend` d'un
  commit poussé) sans accord explicite de l'utilisateur.

## Fichiers générés

- Ne pas modifier à la main ni commiter les fichiers générés (`routeTree.gen.ts`, `*.gen.*`, lockfiles, `dist`,
  `build`) sauf demande. Si un outil les a modifiés, le signaler dans le résumé sans les inclure.

## Avant de finir

- Lancer les tests et la vérification des types du projet, et donner le résultat exact (y compris les échecs).
- Terminer par un résumé court : fichiers modifiés, ce qui a changé, résultat des tests, ce qui reste à faire.
