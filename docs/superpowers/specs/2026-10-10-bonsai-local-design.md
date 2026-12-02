# Bonsai en local comme assistant de code — design

Date : 2026-10-10
Statut : en attente de relecture

## Objectif

Faire tourner le modèle `C:\models_ai\Ternary-Bonsai-2-27B-PQ2_0.gguf` entièrement
sur la machine, avec un moteur compilé depuis les sources, et l'utiliser comme
assistant de code dans le terminal via OpenCode.

Ce document couvre le sous-projet 1 (compiler, mesurer, servir, brancher).
Le sous-projet 2 (modifier le moteur pour l'accélérer) n'est ouvert que si les
mesures le justifient ; il aura sa propre spec.

## Contexte établi

### Le modèle

Lu dans l'en-tête du fichier GGUF :

- Architecture `qwen35`, 27B, 64 blocs, contexte maximal 262 144 tokens.
- 402 tenseurs de type ggml `142` (`PQ2_0`, ternaire sur 2 bits), `file_type` 141.
- Métadonnées `prism.hadamard.*` : une transformée de Hadamard est appliquée
  aux poids et doit être inversée par le moteur.
- Gabarit de chat Jinja intégré, avec prise en charge des appels d'outils.

Conséquence : llama.cpp standard, Ollama et LM Studio ne peuvent pas le charger.
La fiche du modèle indique que seul le fork `PrismML-Eng/llama.cpp` (branche
`prism`) l'exécute, et n'annonce des noyaux ternaires dédiés que pour CUDA et
Metal. Le comportement sur GPU AMD est donc à mesurer.

### La machine

- Windows 11 Pro, Ryzen 7 7700X (8 cœurs, AVX-512), 32 Go de RAM.
- Radeon RX 9060 XT, 16 Go de VRAM.
- Visual Studio 2022 Community avec MSVC 14.44, CMake 3.31 et Ninja intégrés.
- SDK AMD ROCm 6.4 installé (`HIP_PATH=C:\Program Files\AMD\ROCm\6.4\`).
- SDK Vulkan absent (`glslc` introuvable) : à installer pour la variante Vulkan.
- OpenCode installé. Git installé.
- Espace libre : 15,5 Go sur `D:`, 192 Go sur `C:`.

### Contraintes de l'utilisateur

- Pas de dépendance à un programme non maîtrisé : le moteur est compilé
  localement à partir d'une copie des sources conservée dans le projet.
- Partir d'un existant et l'adapter est accepté.
- Usage : agent de code en terminal.
- Le modèle doit tourner sur le GPU. La variante CPU ne sert que de
  référence de justesse et de vitesse, pas de solution finale.

### Budget mémoire GPU

16 Go de VRAM, dont 6,7 Go pour les poids. Il reste environ 9 Go pour le
cache de contexte, les tampons de calcul et l'affichage Windows. La taille de
contexte retenue est la plus grande qui se charge en gardant au moins 1 Go de
VRAM libre, pour éviter le débordement vers la RAM partagée, qui effondre la
vitesse.

## Structure du projet

Racine : `D:\boulot\ai_local`

| Élément | Rôle |
|---|---|
| `vendor/llama.cpp/` | Clone du fork PrismML, figé sur le tag `prism-b10770-6684606` |
| `scripts/build.ps1` | Compile une variante dans `build/<variante>/` |
| `scripts/check.ps1` | Vérifie qu'une variante répond correctement |
| `scripts/bench.ps1` | Mesure chaque variante, écrit `bench/results.csv` |
| `scripts/serve.ps1` | Démarre le serveur avec la variante et les réglages retenus |
| `config/model.json` | Chemin du modèle, variante retenue, contexte, échantillonnage |
| `opencode.json` | Déclare le serveur local comme fournisseur OpenCode |

`vendor/` et `build/` sont exclus du dépôt git. Le tag et l'URL du fork sont
consignés dans `config/model.json` pour pouvoir reconstruire à l'identique.

Les scripts sont en PowerShell 5.1 (présent d'origine, aucune installation).

## Composants

### `build.ps1 -Backend cpu|vulkan|hip`

Charge l'environnement MSVC (`vcvars64.bat`), configure avec le CMake et le
Ninja de Visual Studio, compile en `Release` dans `build/<backend>/`.

- `cpu` : options par défaut, optimisations natives du processeur.
- `vulkan` : `-DGGML_VULKAN=ON`, exige le SDK Vulkan.
- `hip` : `-DGGML_HIP=ON`, compilé avec le `clang` de ROCm 6.4.

Sortie attendue : `llama-server.exe`, `llama-cli.exe`, `llama-bench.exe`.
En cas d'échec, le script s'arrête avec un code non nul et conserve le journal
dans `build/<backend>/build.log`. Une variante qui ne compile pas n'empêche pas
de continuer avec les autres.

### `check.ps1 -Backend <b>`

Pose au modèle une question à réponse connue, à température 0 et graine fixe,
et compare la réponse à la valeur attendue. Ce format produit du texte
incohérent quand un noyau est incorrect ; une variante qui échoue à ce test
est écartée, quelle que soit sa vitesse.

### `bench.ps1`

Pour chaque variante compilée et validée par `check.ps1`, avec le même prompt
et la même longueur de génération :

- tokens par seconde en lecture du prompt ;
- tokens par seconde en génération ;
- mémoire utilisée (RAM et VRAM) ;
- plus grand contexte qui se charge sans erreur parmi 32 768, 65 536, 131 072.

Pour les variantes GPU, la mesure est faite avec toutes les couches sur la
carte (`-ngl 99`). Le script vérifie dans le journal de chargement que toutes
les couches ont bien été placées sur le GPU et relève la VRAM dédiée et la
mémoire GPU partagée : une variante dite GPU qui retombe en réalité sur le
processeur ou sur la RAM partagée est signalée comme telle. Résultats ajoutés à `bench/results.csv` avec la date, le tag
du fork et la variante.

### `serve.ps1`

Lit `config/model.json` et lance `llama-server.exe` de la variante GPU
retenue :

- toutes les couches sur le GPU (`-ngl 99`) ;
- écoute sur `127.0.0.1:8080` uniquement ;
- `--jinja` pour les appels d'outils au format OpenAI ;
- contexte initial de 32 768 tokens, relevé selon les mesures ;
- échantillonnage du mode réflexion de la fiche du modèle : température 1,0,
  top-p 0,95, top-k 20, min-p 0,05 ;
- effort de raisonnement `medium`.

Le script échoue clairement si le modèle, le binaire ou le port est
indisponible.

### `opencode.json`

Fournisseur de type compatible OpenAI pointant sur `http://127.0.0.1:8080/v1`,
avec la taille de contexte déclarée égale à celle du serveur.

## Critères de réussite

1. Au moins une variante GPU (Vulkan ou ROCm) passe `check.ps1` avec toutes
   les couches sur la carte et sans débordement vers la RAM partagée.
2. `bench/results.csv` contient une ligne par variante compilée et validée,
   dont la référence CPU.
3. OpenCode, branché sur le serveur local en variante GPU, lit un fichier du
   projet et y applique une modification demandée, par appel d'outil.
4. Seuil de confort : 15 tokens par seconde en génération sur la variante GPU
   retenue. Ce seuil est une estimation de ce qui reste utilisable pour un
   agent, pas une donnée du modèle.

Le sous-projet 2 (modification du moteur) est ouvert si le critère 1 ou le
critère 4 n'est pas atteint : soit aucune variante GPU ne donne de réponses
justes sur la carte AMD, soit elle est trop lente. Il cible alors le goulot
montré par les mesures, par exemple un noyau ternaire absent du backend.

## Actions soumises à accord

Chacune est demandée séparément au moment de l'exécuter :

- `git clone` du fork `PrismML-Eng/llama.cpp` depuis GitHub ;
- téléchargement et installation du SDK Vulkan (LunarG).

## Hors périmètre

- Modification du code du moteur (sous-projet 2).
- Entrée image (fichier `mmproj` séparé, non présent).
- Autocomplétion en ligne dans un éditeur.
- Interface graphique.
- Exposition du serveur sur le réseau.
