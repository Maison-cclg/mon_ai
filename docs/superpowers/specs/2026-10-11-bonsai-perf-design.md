# Accélérer Bonsai sur la RX 9060 XT — design (sous-projet 2)

Date : 2026-10-11
Statut : en attente de relecture

## Objectif

Réduire le temps d'attente d'OpenCode sur les longs contextes, sans perdre en
justesse. Le sous-projet 1 a atteint ses critères (33,8 tokens/s en
génération sur prompt court, objectif 15) ; ce sous-projet part donc d'une
configuration qui marche et ne la remplace que par une configuration mesurée
plus rapide.

## Référence à battre

Mesures du 11 octobre 2026, variante ROCm, contexte 65 536, carte presque vide
(rapport « Audit de performance — Bonsai 27B en local ») :

| Tokens dans le prompt | Lecture (t/s) | Délai avant le premier token (s) | Génération (t/s) |
|---|---|---|---|
| 974 | 624 | 1,6 | 33,7 |
| 4 112 | 639 | 6,4 | 33,1 |
| 16 943 | 527 | 32,1 | 30,2 |
| 54 544 | 334 | 163,2 | 24,9 |

Ces chiffres viennent du serveur. La référence de ce sous-projet est refaite
avec `scripts/profile.ps1` (llama-bench), qui mesure lecture et génération à
plusieurs profondeurs de contexte, répétées, avec écart-type. Elle est figée
dans `bench/profile/` avant toute modification.

## Ce que dit le code du fork

Lu dans `PrismML-Eng/llama.cpp`, tag `prism-b10770-6684606` :

- La variante ROCm passe par le code CUDA de ggml (`ggml/src/ggml-cuda/`).
  PQ2_0 y a ses propres noyaux : produit matrice-vecteur
  `mmvq-pq2_0.cuh` (réglé sur une RTX 4070, d'après son commentaire) et
  produit matrice-matrice `mmq` avec une configuration RDNA4 dédiée
  (`mmq-config-rdna4.cuh`). Il n'y a donc pas de noyau manquant : la
  justesse et les 33,8 t/s le confirment.
- Le modèle (`src/models/qwen35.cpp`) est hybride : la plupart des blocs sont
  des couches d'attention linéaire (gated delta net), à état de taille fixe ;
  seul un bloc sur quatre par défaut (16 sur 64, sauf si le GGUF fixe un
  autre `full_attention_interval`) a une attention classique avec cache KV. Le
  ralentissement à contexte plein vient de ces blocs-là.
- Le serveur est lancé sans `-fa` ni `-ctk`/`-ctv` : flash attention en
  `auto` et cache KV en f16.

## Plafond estimé de la génération

En génération, chaque token relit tous les poids, soit 7,2 Go (6,7 Gio,
taille relevée par llama-bench). À 35,1 t/s (profondeur 0), cela fait environ
252 Go/s, pour une bande passante annoncée de 320 Go/s sur la RX 9060 XT (bus
128 bits, GDDR6 à 20 Gbit/s). La génération sur prompt court tourne donc à
environ 80 % du plafond matériel, soit au mieux environ 44 t/s. Le gain possible y est limité ; il est plus grand sur la
lecture des longs prompts et sur la génération à contexte plein.

## Démarche

Une étape à la fois, chacune mesurée contre la référence avec
`profile.ps1`, et validée par `check.ps1` avant d'être retenue.

### Étape 1 : réglages sans toucher au moteur

Sur la branche du projet, seulement `config/model.json` et les arguments du
serveur :

| Essai | Commande | Ce qu'on attend |
|---|---|---|
| Flash attention forcée | `profile.ps1 -FlashAttn on` puis `off` | Savoir ce que `auto` choisit et lequel est le plus rapide à 49 152 |
| Cache KV en q8_0 | `profile.ps1 -FlashAttn on -CacheType q8_0` | Moins de lecture mémoire à contexte plein, VRAM libérée |
| Taille de lot de lecture | `-ub 1024` ou `2048` dans llama-bench | Lecture des longs prompts plus rapide si la VRAM le permet |

Un réglage n'est retenu que s'il améliore une mesure d'au moins 5 %, sans
dégrader les autres de plus de 2 %, et si `check.ps1` reste juste. Le cache
q8_0 demande en plus un essai OpenCode de bout en bout, car il peut changer
les réponses.

#### Résultats du 11 octobre 2026

`profile.ps1`, lecture de 512 tokens et génération de 128 après la
profondeur indiquée, en tokens/s :

| Profondeur | Lecture ROCm | Lecture Vulkan | Génération ROCm | Génération Vulkan | Génération ROCm fa on + q8_0 |
|---|---|---|---|---|---|
| 0 | 699 | 465 | 35,1 | 33,7 | 34,1 |
| 4 096 | 600 | 449 | 33,9 | 32,9 | 32,4 |
| 16 384 | 423 | 411 | 30,8 | 30,3 | 28,2 |
| 49 152 | 234 | 335 | 25,4 | 25,1 | 20,2 |

- Cache q8_0 écarté : -20 % en génération à 49 152, rien en lecture.
- Vulkan lit 43 % plus vite que ROCm à 49 152. Mêmes poids, donc l'écart
  vient de l'attention sous ROCm.
- Hypothèse à vérifier : dans `ggml/src/ggml-cuda/fattn.cu`
  (`ggml_cuda_get_best_fattn_kernel`), RDNA4 n'obtient le noyau WMMA que si
  la taille de tête est d'au plus 128. Avec une tête de 256, la lecture
  tombe sur le noyau générique `TILE`. Confirmer `n_embd_head_k` dans le
  journal du serveur. Confirmé le 11 octobre : `n_embd_head_k = 256`,
  24 têtes de requête pour 4 de clés-valeurs.
- Premier correctif : `patches/0001-hip-fattn-wmma-d256.patch`. Il autorise
  le noyau WMMA pour une tête de 256 sur RDNA4, seulement si la variable
  d'environnement `GGML_HIP_FATTN_WMMA_D256=1` est posée. La configuration
  RDNA de ce noyau et ses instances pour 256 existent déjà dans le fork ;
  seul le choix du noyau les écartait. Comparaison avec
  `profile.ps1 -WmmaD256`, sur le même binaire.

#### Essai du noyau WMMA pour une tête de 256 (11 octobre 2026, 15 h 58)

- Le patch 0001 seul ne suffit pas : option activée, le moteur s'arrête avec
  « HIP kernel flash_attn_ext_f16 has no device code compatible with HIP arch
  1300 ». `fattn-mma-f16.cuh` exclut `DKQ > 128` à la compilation pour AMD.
  Le patch 0003 lève cette exclusion.
- L'essai `20261011-1546-…-wmma256` ne compte pas : son binaire datait de
  10 h 47 et ne contenait aucun patch (`patch.ps1` plantait sous PS 5.1).
- Avec 0001 + 0003, le journal confirme le noyau WMMA (`kernel=400 D=256`).
  Contre la référence de 15 h 41, en tokens/s :

| Profondeur | Mesure | Référence (noyau TILE) | WMMA 256 | Écart |
|---|---|---|---|---|
| 0 | lecture | 698,5 | 682,8 | -2,3 % |
| 0 | génération | 34,9 | 34,2 | -2,0 % |
| 49 152 | lecture | 235,5 | 143,1 | -39,2 % |
| 49 152 | génération | 25,7 | 25,3 | -1,8 % |

- Conclusion : WMMA à 256 avec la configuration RDNA du fork est écarté.
  L'option reste désactivée par défaut ; la justesse de ce chemin n'a pas
  été vérifiée.
- Décomposition d'un lot de 512 tokens à 49 152 de profondeur, en retirant
  le temps du même lot à profondeur 0 : ROCm passe environ 1,45 s dans
  l'attention (0,73 s pour le reste), Vulkan environ 0,43 s (1,10 s pour le
  reste). L'attention de Vulkan est donc environ 3,4 fois plus rapide, et
  son reste 1,5 fois plus lent. Cible de l'étape 3 : le noyau TILE de ROCm
  pour une tête de 256.

#### Réglage du noyau TILE pour une tête de 256 (11 octobre 2026, 16 h 05 à 16 h 55)

Sous ROCm, la lecture par lots passe par `flash_attn_tile` avec 32 colonnes
par bloc ; sa ligne de réglage RDNA dans `fattn-tile.cuh` est
`(256, 256, 32)` : fils, occupation, lots de cache (`nbatch_fa`), lots de
clés (`nbatch_K`). Balayage d'un paramètre à la fois, lecture de 512 tokens
à profondeur 49 152, 2 répétitions, en tokens/s (la lecture à profondeur 0
reste entre 672 et 697 partout) :

| Fils | Occupation | nbatch_fa | nbatch_K | Lecture à 49 152 |
|---|---|---|---|---|
| 256 | 3 | 64 | 128 (origine) | 231,1 |
| 256 | 3 | 64 | 64 | 253,5 |
| 256 | 3 | 64 | 32 | 259,6 |
| 256 | 3 | 64 | 16 | 105,9 |
| 256 | 3 | 64 | 256 | 215,0 |
| 256 | 3 | 32 | 128 | 238,2 |
| 256 | 3 | 32 | 64 | 242,5 |
| 256 | 3 | 32 | 32 | 204,4 |
| 256 | 3 | 128 | 128 | 219,1 |
| 256 | 2 | 64 | 128 | 232,8 |
| 256 | 4 | 64 | 128 | 233,4 |
| 128 | 3 | 64 | 128 | 184,2 |
| 512 | 3 | 64 | 64 | 236,0 |

- Retenu : `nbatch_K = 32`, patch
  `patches/0004-hip-fattn-tile-rdna-d256-nbatch-k32.patch`.
- `check.ps1 -Backend hip` : juste, 65 couches sur 65.
- Profil complet `20261011-1650-hip-faauto-f16` contre la référence de
  15 h 41 : lecture à 49 152 de 235,5 à 257,9 t/s (+9,5 %), lecture aux
  autres profondeurs dans le bruit (-0,6 % à +1,7 %).
- Génération : comparaison directe avec et sans le patch, 5 répétitions,
  même séance : 34,56 et 34,61 contre 34,58 et 34,49 t/s à profondeur 0,
  33,51 et 33,56 contre 33,48 et 33,60 à 4 096. Aucun effet. L'écart
  d'environ -2 % entre le profil de 16 h 50 et celui de 15 h 41 est une
  dérive entre séances.
- Bilan face aux critères : le critère 2 (délai avant le premier token à
  49 152 réduit de 20 %) n'est pas atteint, le gain en temps est d'environ
  9 %. Le réglage du noyau TILE est épuisé ; l'écart avec Vulkan (335 t/s)
  demande un noyau à cœurs matriciels. Piste suivante : balayer de la même
  façon la ligne RDNA `(256, 256, 64)` du noyau WMMA dans
  `fattn-mma-f16.cuh`, mesuré à 143 t/s avec ses valeurs d'origine.

#### Réglage du noyau WMMA pour une tête de 256 (11 octobre 2026, 17 h 00 à 18 h 05)

Le noyau WMMA lit les lots avec 64 colonnes par bloc ; sa ligne RDNA dans
`fattn-mma-f16.cuh` est `(256, 256, 64)` : fils, occupation, `nbatch_fa`,
`nbatch_K2`, `nbatch_V2`, `nbatch_combine`. Lecture de 512 tokens à
profondeur 49 152, 2 répétitions, en tokens/s (lecture à profondeur 0 entre
683 et 699 partout) :

| Fils | Occupation | nbatch_fa | nbatch_K2 | nbatch_V2 | nbatch_combine | Lecture à 49 152 |
|---|---|---|---|---|---|---|
| 128 | 2 | 64 | 128 | 128 | 64 (origine) | 143,1 |
| 128 | 2 | 64 | 64 | 128 | 64 | 144,8 |
| 128 | 2 | 64 | 256 | 128 | 64 | échec de la mesure |
| 128 | 2 | 64 | 128 | 64 | 64 | 164,3 |
| 128 | 2 | 32 | 128 | 128 | 64 | 163,4 |
| 128 | 2 | 64 | 128 | 128 | 128 | 143,8 |
| 256 | 2 | 64 | 128 | 128 | 64 | 231,2 |
| 256 | 2 | 64 | 128 | 64 | 64 | 271,6 |
| 256 | 2 | 32 | 128 | 64 | 64 | 313,1 |
| 256 | 2 | 32 | 128 | 128 | 64 | 317,2 |
| 256 | 2 | 32 | 64 | 64 | 64 | 311,8 |
| 256 | 3 | 32 | 128 | 128 | 64 | 316,5 |
| 256 | 1 | 32 | 128 | 128 | 64 | 317,8 |
| 512 | 2 | 64 | 128 | 64 | 64 | échec de la mesure |
| 256 | 2 | 16 | 128 | 128 | 64 | ne compile pas |

- Retenu : 256 fils et `nbatch_fa = 32`, patch
  `patches/0005-hip-fattn-mma-rdna-d256-config.patch`.
- Profil complet `20261011-1746-hip-faauto-f16-wmma256` contre la
  référence de 15 h 41, lecture en tokens/s : 698,5 → 693,0 à
  profondeur 0 (-0,8 %), 601,0 → 639,0 à 4 096 (+6,3 %), 423,4 → 500,2 à
  16 384 (+18,1 %), 235,5 → 317,5 à 49 152 (+34,8 %).
- Justesse : `check.ps1` juste avec le noyau activé. Sur un prompt de
  16 914 tokens, deux questions à réponse connue donnent des réponses
  justes et identiques, noyau activé ou non, sur deux alternances.
- Génération : même séance, noyau désactivé puis activé, deux fois :
  34,42 et 34,42 contre 34,39 et 34,06 t/s sur prompt court ; 30,50 et
  30,41 contre 30,29 et 30,38 après le long prompt. Aucun effet mesurable.
- Activation : clé `hipWmmaD256` de `config/model.json`, lue par
  `Get-ServerEnv`, qui pose `GGML_HIP_FATTN_WMMA_D256` au lancement du
  serveur. Serveur final : 16 914 tokens lus à 586 t/s (545 noyau
  désactivé).
- Essai OpenCode de bout en bout, contexte 65 536 : fichier lu et modifié
  en 26 s. Un premier lancement est resté 400 s sans envoyer de requête au
  serveur ; cause non établie, non reproduite aux deux lancements suivants.

Bilan face aux critères de réussite :

1. Justesse sur ROCm : atteint.
2. Délai avant le premier token à 49 152 réduit d'au moins 20 % : atteint,
   environ -26 % (lecture de 235,5 à 317,5 t/s).
3. Génération à 49 152 améliorée d'au moins 10 % : non atteint, inchangée
   (25,7 puis 25,3 t/s). Aucun des essais n'agit sur elle.
4. Essai OpenCode de bout en bout : atteint.

#### Profilage de la génération et décodage spéculatif (11 octobre 2026, 18 h 15 à 19 h 15)

Le patch `patches/0006-hip-profile-nodes-and-graphs.patch` ajoute un
profileur au moteur, inactif sans la variable `GGML_HIP_PROFILE` :

- `GGML_HIP_PROFILE=1` : temps par opération du graphe, avec une
  synchronisation après chacune (les petites opérations sont gonflées,
  seules les proportions comptent) ;
- `GGML_HIP_PROFILE=2` : par graphe, temps d'émission des commandes par le
  processeur puis temps d'attente de la carte, sans rien changer d'autre.

`GGML_HIP_EXPORT_METRICS` n'est pas un profileur : c'est un rapport statique
du compilateur sur les ressources des noyaux.

Génération à profondeur 0, 385 tokens :

- mode 2 : 34,3 t/s (non perturbé), graphe rejoué pour 379 passes sur 385,
  émission 1,89 ms par token, attente de la carte 26,80 ms par token ;
- mode 1 : environ 1 750 noyaux par token, dont 361 produits
  matrice-vecteur PQ2_0 (47 % du temps mesuré), 96 produits bf16 (4 %),
  48 `GATED_DELTA_NET` (3 %), le reste en petites opérations.

Lecture : le processeur et le nombre de lancements ne limitent pas la
génération. Les 26,8 ms correspondent à la relecture des 6,86 Go de poids
placés sur la carte, soit au moins 256 Go/s pour 320 Go/s annoncés. La
génération sur prompt court est donc limitée par le débit mémoire, et le
réglage des noyaux n'y apportera au mieux que quelques pour cent. Pour
aller plus vite il faut lire moins d'octets par token, ou produire
plusieurs tokens par passe.

Décodage spéculatif sans modèle brouillon (`--spec-type`), présent dans le
fork avec prise en charge des modèles hybrides. Serveur à 32 768 de
contexte, température 0, même graine :

| Mode | Réécriture de 120 lignes de code avec un renommage (2 124 tokens) | Texte libre (700 tokens) |
|---|---|---|
| aucun | 63,2 s, 33,6 t/s | 34,3 t/s |
| `ngram-simple` | 8,9 s, 239,1 t/s, 1 998 tokens de brouillon acceptés sur 2 016 | 34,3 t/s |
| `ngram-map-k` | 8,9 s, 239,3 t/s | 34,3 t/s |
| `ngram-mod` | 9,1 s, 233,4 t/s | 34,4 t/s |
| `--spec-default` | 9,1 s, 233,5 t/s | 34,4 t/s |

- La réponse à la réécriture est identique octet pour octet dans les cinq
  cas, et correcte. Pour le texte libre, la réponse visible était vide dans
  les cinq cas (les 700 tokens sont partis en réflexion) : seule la vitesse
  y est comparée.
- Retenu : `ngram-simple`, clé `specType` de `config/model.json`, passée au
  serveur par `Get-ServerArgs`. `check.ps1` reste juste.
- Essais OpenCode avec cette configuration : édition d'un fichier en 22 s ;
  création d'un fichier de 80 lignes copié avec un renommage en 72 s, exact.
  Dans ces essais les générations sont courtes (450 tokens au plus), le
  taux d'acceptation des brouillons va de 6 % à 56 % et la vitesse reste
  entre 30 et 35 t/s : le gain de la réécriture ne s'y retrouve pas, et
  aucune perte nette n'est mesurée.
- Deux lancements d'`opencode run` depuis mes scripts sont restés bloqués
  après `init` sans rien envoyer au serveur ; avec l'entrée standard fermée
  (`< /dev/null`) les lancements suivants sont passés. Je n'ai pas vérifié
  que c'est bien la cause.

### Étape 2 : profilage

Seulement si l'étape 1 ne suffit pas. Mesurer, à profondeur 0 et 49 152, la
part de temps de chaque noyau GPU (`rocprofv3 --kernel-trace` ou Radeon GPU
Profiler) pendant `llama-bench`. Résultat attendu : un tableau noyau, part du
temps, débit atteint. C'est ce tableau qui choisit la cible de l'étape 3.

### Étape 3 : modification du moteur

Une seule cible à la fois, sur une branche dédiée du fork vendu dans
`vendor/llama.cpp`, avec une spec courte propre à la cible. Pistes à
confirmer par le profilage :

- réglage de `mmvq-pq2_0.cuh` pour RDNA4 (nombre de lignes par warp,
  occupation), puisqu'il a été réglé sur Ada ;
- tailles de tuiles PQ2_0 dans `mmq-config-rdna4.cuh` pour la lecture ;
- noyaux de flash attention ou du delta net, si ce sont eux qui dominent à
  contexte plein ; en tête de liste depuis les résultats de l'étape 1 :
  permettre le chemin WMMA pour une tête de 256 sur RDNA4, ou à défaut
  servir avec Vulkan quand le contexte dépasse environ 16 000 tokens.

Chaque modification est gardée sous forme de patch dans le projet, pour que
la reconstruction depuis le tag reste reproductible.

## Critères de réussite

1. `check.ps1` juste sur ROCm après chaque changement retenu.
2. Délai avant le premier token à 49 152 tokens de contexte réduit d'au
   moins 20 % par rapport à la référence `profile.ps1`.
3. Génération à profondeur 49 152 améliorée d'au moins 10 %, sans perte à
   profondeur 0.
4. Essai OpenCode de bout en bout réussi avec la configuration finale.

## Préalables

À faire sur la machine avant l'étape 1 :

- relancer `check.ps1` sur cpu, hip et vulkan (justesse depuis le redémarrage) ;
- remesurer Vulkan carte vide : `bench.ps1 -Backends vulkan` puis
  `profile.ps1 -Backend vulkan` ;
- refaire l'essai OpenCode avec le contexte de 65 536 ;
- figer la référence : `profile.ps1` avec les réglages actuels.

## Hors périmètre

- Changer de modèle ou de quantification.
- Toute modification qui baisse la justesse, même plus rapide.
- Exposition réseau, multi-utilisateur (`-np` > 1).

#### Format PTQ1_0 sous ROCm (11 octobre 2026, soir)

PTQ1_0 (5,95 Go, 1,75 bit par poids) génère plus vite que PQ2_0 (37,5
contre environ 34,5 t/s à profondeur 0), mais lit 2,2 fois moins vite
(312 contre environ 690 t/s). Ajouter des lignes PTQ1_0 à
`mmq-config-rdna4.cuh` n'a rien changé.

Cause, lue dans le code du fork : sous HIP, PTQ1_0 est exclu du chemin MMQ
(`#if !defined(GGML_USE_HIP)` dans `mmq.cu`, `mmq.cuh`,
`mmq-load-tiles.cuh` et `mmq-instance-ptq1_0.cu`, et
`ggml_cuda_should_use_mmq` le refuse). Chaque lot de lecture décompresse
donc tous les poids en f16 puis passe par hipBLAS ; les réglages MMQ
n'étaient jamais utilisés.

Correctif `patches/0007-hip-ptq1_0-mmq.patch` :

- lève ces exclusions et autorise MMQ pour PTQ1_0 sur RDNA4 seulement ;
- porte le chargeur de tuiles NVIDIA : `__byte_perm` (routine logicielle
  sous HIP) remplacé par `__builtin_amdgcn_perm`, opérandes inversés ;
  `__vsub4` remplacé par une soustraction par octet sans retenue
  (biais 0x80) ; mise en page MMA activée pour WMMA ;
- ajoute les lignes RDNA4 de PTQ1_0, copiées de PQ2_0.

Vérifié hors machine : une simulation du décodage ROCm donne les mêmes
valeurs que le décodage de référence de `vec_dot_ptq1_0_q8_1` sur 20 000
blocs aléatoires. Non compilé ici. À valider sur la machine : compilation,
`check.ps1` avec le modèle PTQ1_0, puis `profile.ps1 -ModelPath` avec et
sans `-NoPtq1Mmq` (qui pose `GGML_CUDA_PTQ1_0_MMQ_MAX_BATCH=0` et rend le
chemin hipBLAS, pour comparer sur le même binaire).

Résultats sur la machine (11 octobre 2026, 19 h 56 à 20 h 05) :

- Compilation et application de 0007 : sans erreur.
- Même binaire, PTQ1_0, avec et sans `-NoPtq1Mmq` : lecture à 0 de 314 à
  609 t/s (+94 %), à 16 384 de 269 à 451 t/s (+68 %) ; génération
  inchangée (38,5 et 34,0 t/s).
- `check.ps1 -ModelPath` PTQ1_0 : juste, 65 couches sur 65.
- Profil complet PTQ1_0 contre PQ2_0 (`20261011-1746`), tous deux avec le
  noyau WMMA d'attention, en tokens/s :

| Profondeur | Lecture PQ2_0 | Lecture PTQ1_0 | Génération PQ2_0 | Génération PTQ1_0 |
|---|---|---|---|---|
| 0 | 693 | 609 (-12 %) | 33,9 | 38,0 (+12 %) |
| 4 096 | 639 | 566 (-11 %) | 33,0 | 36,8 (+11 %) |
| 16 384 | 500 | 450 (-10 %) | 30,6 | 33,7 (+10 %) |
| 49 152 | 318 | 297 (-7 %) | 25,3 | 27,4 (+8 %) |

- Retenu : PTQ1_0 dans `config/model.json`. En usage d'agent, le cache de
  prompt évite de relire l'historique et la génération domine le temps
  d'attente. Fichier plus petit de 1,2 Go.
- Reste à faire : balayer les réglages RDNA4 de PTQ1_0 (copiés de PQ2_0)
  pour réduire l'écart de lecture.

#### Réglages RDNA4 de PTQ1_0 (11 octobre 2026, 20 h 08)

`scripts/sweep-ptq1.ps1`, ligne PTQ1_0 J=128 de `mmq-config-rdna4.cuh`,
lecture de 512 tokens, 2 répétitions, en tokens/s :

| Fils | Occupation | I | Stream-k | Lecture à 0 | Lecture à 16 384 |
|---|---|---|---|---|---|
| 256 | 2 | 128 | non (copie de PQ2_0) | 606,8 | 448,6 |
| 256 | 1 | 128 | non | 605,5 | 449,1 |
| 256 | 3 | 128 | non | 607,7 | 449,2 |
| 512 | 1 | 128 | non | 693,8 | 497,2 |
| 128 | 2 | 128 | non | 483,3 | 387,9 |
| 256 | 2 | 64 | non | 674,4 | 486,7 |
| 256 | 1 | 128 | oui | 423,5 | 346,8 |

- Retenu : 512 fils, occupation 1, patch
  `patches/0008-hip-ptq1_0-rdna4-n512.patch` (+14 % à 0, +11 % à 16 384).
  La lecture PTQ1_0 rejoint celle de PQ2_0 (693 et 500 t/s).
- Validé le 12 octobre 2026 à 18 h 29 : `check.ps1` juste, profil complet
  `20261012-1829-…-PTQ1_0`. Bilan du moteur contre la référence ROCm du
  11 octobre (PQ2_0, noyau TILE), en tokens/s :

| Profondeur | Lecture avant | Lecture après | Génération avant | Génération après |
|---|---|---|---|---|
| 0 | 699 | 688 (-2 %) | 35,1 | 37,5 (+7 %) |
| 4 096 | 600 | 648 (+8 %) | 33,9 | 37,1 (+9 %) |
| 16 384 | 423 | 500 (+18 %) | 30,8 | 34,1 (+11 %) |
| 49 152 | 234 | 317 (+35 %) | 25,4 | 27,4 (+8 %) |

#### Génération PTQ1_0 : géométrie du produit matrice-vecteur (12 octobre 2026)

À 37,5 t/s, PTQ1_0 (5,95 Go) lit environ 223 Go/s, soit 70 % des 320 Go/s
de la carte ; PQ2_0 atteignait environ 80 %. Le même niveau donnerait
environ 43 t/s.

Lu dans `mmvq.cu` : sous HIP, la génération PTQ1_0 passe par le noyau
générique avec 1 warp et 1 ligne par bloc (tables RDNA4 sans entrée
PTQ1_0), et chaque fil traite un bloc entier de 128 poids
(`VDR_PTQ1_0_Q8_1_MMVQ = 4`), contre un quart de bloc pour PQ2_0. Une ligne
de 5 120 poids donne 40 tâches pour 32 fils : un second tour où 24 fils
sur 32 attendent.

Correctif `patches/0009-hip-ptq1_0-mmvq-rdna4-geometry.patch` : rend ces
deux valeurs réglables pour PTQ1_0 sur RDNA4 (fichier
`mmvq-ptq1_0-rdna4.h`, valeurs d'origine 1 et 1, donc sans effet seul).
Balayage : `scripts/sweep-mmvq-ptq1.ps1` (génération de 128 tokens à
profondeur 0 et 4 096).

Résultats du balayage (12 octobre 2026, 18 h 43), génération de 128
tokens, 3 répétitions, en tokens/s :

| Warps | Lignes | Profondeur 0 | Profondeur 4 096 |
|---|---|---|---|
| 1 | 1 (origine) | 37,91 | 37,18 |
| 2 | 1 | 37,22 | 36,72 |
| 4 | 1 | 24,70 | 24,33 |
| 8 | 1 | 23,02 | 22,68 |
| 1 | 2 | 38,33 | 37,28 |
| 1 | 4 | 36,22 | 35,26 |
| 2 | 2 | 39,27 | 38,11 |
| 4 | 2 | 28,58 | 28,09 |

- Retenu : 2 warps, 2 lignes, patch
  `patches/0010-hip-ptq1_0-mmvq-rdna4-w2-r2.patch` (+3,6 % à 0, +2,5 % à
  4 096, au-delà de l'écart-type de 0,1 à 0,3).
- Le gain reste loin des +15 % visés : la géométrie n'est pas le goulot
  principal. Au-delà de 2 warps, la vitesse s'effondre (réduction entre
  warps et lignes trop courtes pour les découper).
- Piste suivante : faire traiter un bloc de 128 poids par 4 fils au lieu
  d'un (`VDR_PTQ1_0_Q8_1_MMVQ` de 4 à 1, comme PQ2_0), ce qui demande de
  réécrire `vec_dot_ptq1_0_q8_1` pour ROCm.
- Validé le 12 octobre 2026 à 19 h 40 : `check.ps1` juste ; profil
  complet PTQ1_0 avec 0010, génération 39,3 / 38,1 / 34,2 / 27,6 t/s à
  0 / 4 096 / 16 384 / 49 152 (avant : 37,5 / 37,1 / 34,1 / 27,4), lecture
  inchangée (694 / 659 / 499 / 317).

#### Correction : le patch 0008 calculait faux (15 octobre 2026)

Le banc du décodage spéculatif a montré des réponses dégénérées (`////…`)
et des fichiers inventés sur les longs prompts. `scripts/check-long.ps1`
(un secret caché dans environ 6 000 tokens de fichiers du projet) le
confirme : PTQ1_0 répond faux, PTQ1_0 sans chemin MMQ
(`GGML_CUDA_PTQ1_0_MMQ_MAX_BATCH=0`) répond juste, PQ2_0 aussi.
`check.ps1` ne le voyait pas : ses prompts d'une trentaine de tokens
utilisent les tuiles J=32, pas J=128.

Cause : sur AMD, `rows_per_warp()` vaut 16 (`mmq.cuh`) ; une tuile de
I=128 lignes demande donc 8 warps, soit 256 fils. Le réglage à 512 fils de
0008 lançait 16 warps, dont 8 calculaient des lignes hors tuile. Son gain
de 14 % en lecture était un calcul faux ; même chose pour la ligne
« 256 fils, I=64 » du balayage. Les trois réglages valides à 256 fils
donnaient tous environ 607 t/s.

- `patches/0011-hip-ptq1_0-revert-n512.patch` annule 0008.
- `scripts/sweep-ptq1.ps1` n'essaie plus que des réglages à 2*I fils.
- Chiffres PTQ1_0 valides en lecture : ceux du profil `20261011-2001`
  (609 / 566 / 450 / 297 t/s à 0 / 4 096 / 16 384 / 49 152), sous réserve
  de `check-long.ps1` avec 0011. Les chiffres de génération (0009, 0010)
  ne sont pas concernés : `check-long.ps1 -NoPtq1Mmq` génère juste avec eux.
- Règle ajoutée : tout changement de noyau passe `check.ps1` et
  `check-long.ps1` avant d'être retenu.
- Validé le 16 octobre 2026 avec 0011 : `check-long.ps1` juste
  (5 928 tokens lus, secret retrouvé ; question sur `build.ps1` juste),
  `check.ps1` juste. Le portage 0007 à 256 fils est correct ; seul 0008
  était faux.

#### Décodage spéculatif sur le moteur corrigé (16 octobre 2026)

`scripts/spec-bench.ps1`, échantillonnage de la config (température 1,0),
4 tâches d'agent × 3 passages, PTQ1_0 avec 0011, en tokens/s de
génération :

| Réglage | Toutes tâches | Réécriture | Outil edit | Nouvelle fonction | Explication | Acceptation | Valides |
|---|---|---|---|---|---|---|---|
| aucun | 38,3 | 38,5 | 38,3 | 37,9 | 38,4 | — | 12/12 |
| ngram-simple 12/48 | 41,0 | 43,5 | 39,4 | 41,8 | 38,3 | 32 % | 12/12 |
| ngram-mod | 45,2 | 65,6 | 37,9 | 40,1 | 38,2 | 43 % | 11/12 |
| ngram-mod 16/16-32 | 43,2 | 55,8 | 39,3 | 39,0 | 38,3 | 52 % | 12/12 |

- `ngram-mod` apprend d'une requête à l'autre : réécriture à 38 t/s au
  premier passage, puis 104 et 99 t/s. C'est le cas d'un agent qui relit
  et réécrit les mêmes fichiers.
- Aucune perte mesurable sur les autres tâches (pire cas 37,9 contre 38,3).
- La réponse invalide (`outil-edit` 1) n'a accepté aucun brouillon : le
  décodage spéculatif vérifie chaque token et ne change pas la réponse ;
  c'est l'échantillonnage à température 1.
- Retenu : `specType = ngram-mod` dans `config/model.json`.

#### Qualité des calculs : divergence avec une référence CPU (16 octobre 2026)

`scripts/quality.ps1` : probabilités de PTQ1_0 sur la documentation du
projet (4 blocs de 512 tokens) calculées sur CPU, noyaux indépendants des
patches ROCm, puis comparées :

| Essai | KLD | Même token préféré | Perplexité |
|---|---|---|---|
| Référence CPU | — | — | 4,8973 |
| hip PTQ1_0 par lots (0007, 0011) | 0,000168 | 99,31 % | 4,8964 |
| hip PTQ1_0 par lots sans MMQ | 0,000094 | 99,61 % | 4,8969 |
| hip PTQ1_0 token par token (0009, 0010) | 0,000152 | 99,31 % | 4,8940 |
| hip PQ2_0 par lots | 0,000168 | 99,31 % | 4,8964 |

- Tous les écarts sont environ 60 fois sous le seuil de 0,01 : les
  patches ne dégradent pas le calcul.
- PQ2_0 et PTQ1_0 donnent des résultats identiques : mêmes poids
  ternaires, réemballés sans perte.
- Les erreurs observées dans l'interface (jours fériés, IBM Planning
  Analytics) viennent du modèle lui-même.

#### Plafond de réflexion (17 octobre 2026)

Premier essai réel avec OpenCode : à la tâche 3, le modèle a réfléchi
plus de 10 700 tokens sans répondre (boucle de réflexion, environ
10 minutes). Ajouté `reasoningBudget = 6144` dans `config/model.json` :
le serveur reçoit `--reasoning-budget 6144` et un message de clôture
(« I have thought enough. I must now write the final answer. ») qui
force la réponse quand le plafond est atteint.

#### Essai de bout en bout avec OpenCode (17 octobre 2026)

Tâche : créer `joursFeries.js` et `test.js` (11 jours fériés français,
dates 2025 exactes vérifiées par assertions), puis lancer `node test.js`
jusqu'à ce que le test passe. PTQ1_0 avec 0001 à 0011, `ngram-mod`,
plafond de réflexion 6 144.

- Résultat : test réussi, les 11 dates sont justes (Pâques 2025 bien
  calculée : lundi 21 avril, Ascension 29 mai, Pentecôte 9 juin).
- Le modèle a écrit un bug (`TypeError: Spread syntax requires ...iterable`),
  l'a vu en lançant `node`, puis l'a corrigé seul. La boucle de l'agent
  compense les erreurs d'exécution du modèle relevées dans l'interface.
- Durée : 7 min 55 s, 31,7 tokens/s en moyenne affichés par OpenCode
  (contre 38 à 45 au banc : contexte plus long, environ 6 300 tokens de
  prompt système OpenCode lus à environ 600 t/s à chaque nouvelle
  conversation).
- Plus de boucle de réflexion : le plafond a joué son rôle.

#### Mémoire vive : points de reprise du contexte

La RAM du serveur augmente pendant une session : le serveur garde des
points de reprise du contexte (état des couches à mémoire récurrente,
nécessaire pour réutiliser un préfixe avec ce modèle hybride), environ
150 Mio chacun, jusqu'à 32, soit près de 4,8 Go. C'est normal ; si la
mémoire manque, `--ctx-checkpoints N` réduit ce nombre, au prix de
relectures plus fréquentes du prompt.

#### Reprise du prompt entre requêtes OpenCode (17 octobre 2026)

`scripts/cache-report.ps1` sur le journal de l'essai OpenCode : dans une
même conversation, le serveur reprend tout le début du prompt (6 000 à
21 000 tokens) grâce aux points de reprise ; il ne relit que les résultats
d'outils et la réponse visible du tour précédent (la réflexion n'est pas
renvoyée). 45 s de lecture sur environ 8 minutes, dont 11,3 s pour la
première requête (6 351 tokens, rien en mémoire).

`scripts/cache-bench.ps1` rejoue une session (prompt système et outils
d'environ 10 200 tokens, session de 30 600 tokens), une requête de titre,
la suite de la session, puis une nouvelle conversation (B1) :

| Requête | Un slot : repris / lus | Deux slots : repris / lus |
|---|---|---|
| A3 (suite après le titre) | 30 562 / 48 | 30 562 / 48 |
| B1 (nouvelle conversation) | 10 182 / 23 | 10 182 / 23 |

Avec un slot, la requête de titre remplace le contexte ; le serveur le
recharge depuis son cache en RAM, mais seulement si le nouveau prompt en
réutilise au moins 25 % (`server_prompt_cache::load`). Ici 33 % : la
reprise fonctionne. Au-delà d'environ 4 fois la taille du prompt système
(25 000 tokens pour les 6 300 d'OpenCode), une nouvelle conversation
relirait tout. Mesure avec `-SessionChars 150000` (session de 60 000
tokens, le prompt système en fait 17 %) :

| Requête | Un slot : repris / lus / lecture | Deux slots : repris / lus / lecture |
|---|---|---|
| A3 (suite après le titre) | 60 127 / 48 / 0,6 s | 60 127 / 48 / 0,6 s |
| B1 (nouvelle conversation) | 0 / 10 205 / 18,4 s | 10 182 / 23 / 0,4 s |

- Avec un slot, une nouvelle conversation après une longue session relit
  tout son prompt (environ 11 s pour les 6 300 tokens d'OpenCode).
- Avec deux slots sur un cache KV commun, les requêtes de titre prennent
  l'autre slot et la conversation garde le sien : reprise quelle que soit
  la longueur de la session. Aucune autre requête ne change.
- Retenu : `slots = 2` dans `config/model.json` (`-np 2 --kv-unified
  --no-cache-idle-slots`). Chaque slot garde les 65 536 tokens de contexte,
  partagés entre les deux.

#### Décodage spéculatif par la tête MTP (17 octobre 2026)

Fichier communautaire `Ternary-Bonsai-2-27B-PQ2_0-MTP-Q8_0.gguf`
(`ProCreations/Ternary-Bonsai-2-27B-MTP`, 7,13 Gio) : les poids PQ2_0 du
modèle (mêmes poids ternaires que PTQ1_0) plus une tête de prédiction
multi-tokens en Q8_0. Le fork b10770 la prend en charge
(`--spec-type draft-mtp`). `scripts/spec-bench.ps1 -ModelPath ...`, deux
slots, mêmes tâches que plus haut, en tokens/s de génération :

| Réglage | Toutes tâches | Réécriture | Outil edit | Nouvelle fonction | Explication | Acceptation | Valides |
|---|---|---|---|---|---|---|---|
| aucun (PQ2_0) | 33,2 | 33,8 | 33,4 | 32,8 | 32,7 | — | 12/12 |
| ngram-mod | 39,1 | 63,4 | 34,8 | 35,3 | 32,7 | 42 % | 12/12 |
| MTP, 1 token | 48,2 | 52,6 | 49,5 | 45,9 | 44,1 | 85 % | 11/12 |
| MTP, 2 tokens | 52,1 | 61,8 | 54,5 | 49,2 | 44,5 | 77 % | 12/12 |
| MTP, 3 tokens | 41,7 | 56,1 | 37,8 | 38,2 | 36,3 | 63 % | 11/12 |
| MTP 2 + ngram-mod | 51,7 | 91,0 | 42,4 | 43,4 | 43,9 | 55 % | 12/12 |
| Rappel : PTQ1_0 + ngram-mod | 45,2 | 65,6 | 37,9 | 40,1 | 38,2 | 43 % | 11/12 |

- MTP à 2 tokens : +57 % sur le même fichier sans accélération, +15 % sur
  le réglage précédent (PTQ1_0 + ngram-mod), et le gain porte sur toutes
  les tâches, y compris la réflexion et l'explication, pas seulement sur
  le texte répété.
- À 3 tokens, le troisième est trop souvent rejeté : la passe de
  vérification plus large coûte plus qu'elle ne rapporte.
- MTP + ngram-mod gagne beaucoup sur une réécriture répétée (jusqu'à
  136 t/s) mais perd sur le reste : les deux brouillons se concurrencent.
- Les réponses invalides isolées (outil edit, 1 sur 12) relèvent de
  l'échantillonnage à température 1 : le modèle principal vérifie chaque
  token proposé.
- Le corps PQ2_0 génère moins vite que PTQ1_0 (33,2 contre 38,3 t/s sans
  accélération, les réglages 0009 et 0010 ne visent que PTQ1_0). Un fichier
  PTQ1_0 avec la même tête MTP gagnerait encore environ 15 %.
- Retenu : `modelPath` = le fichier MTP, `specType = draft-mtp`,
  `specArgs = --spec-draft-n-max 2`.

#### Second essai OpenCode avec MTP (17 octobre 2026)

Même tâche des jours fériés, MTP à 2 tokens, deux slots. OpenCode affiche
14 min 54 s à 34,9 tok/s (premier essai : 7 min 55 s à 31,7 tok/s), mais
le modèle a fait trois recherches web et une vérification sur d'autres
années non demandées. `scripts/cache-report.ps1` sur le journal :

- Génération réelle : 30 578 tokens en 774 s, soit 39,5 t/s sur toute la
  session ; 45 t/s à 6 000 tokens de contexte, 40 t/s à 22 000, 36 t/s à
  30 000, 30 t/s à 38 000. Acceptation des tokens MTP de 65 à 86 %.
- Lecture de prompt : 128 s au total, dont 86 s pour 7 relectures de plus
  de 2 000 tokens (résultats de recherches web surtout).
- Une requête de 89 110 tokens (page web lue en entier) dépassait les
  65 536 tokens du contexte : refusée par le serveur, OpenCode a compacté
  la conversation. La requête suivante a repris le prompt système
  (5 835 tokens) grâce au second slot.
- Trois requêtes ont produit plus de 6 100 tokens, soit le plafond de
  réflexion de 6 144 : sur cette tâche, le temps passe à réfléchir
  (774 s de génération pour 128 s de lecture), plus à attendre le serveur.

#### Plafond de réflexion : justesse contre durée (17 octobre 2026)

`scripts/budget-bench.ps1` : quatre tâches de code (jours fériés, chiffres
romains, semaine ISO, lecture de durée), chaque réponse exécutée par node
contre des assertions, 2 passages, MTP à 2 tokens, plafond passé à chaque
requête (`reasoning_budget_tokens`) :

| Plafond | Justes | Durée totale | Tokens |
|---|---|---|---|
| 6 144 (actuel) | 6/8 | 814 s | 42 536 |
| 3 072 | 5/8 | 727 s (dont 259 s pour une réponse qui a bouclé jusqu'à 12 000 tokens sans code) | 36 965 |
| 1 536 | 2/8 | 316 s | 16 584 |
| sans réflexion | 0/8 | 153 s | 7 888 |

- La réflexion fait la justesse : 0/8 sans, 2/8 à 1 536, 6/8 à 6 144.
  Les erreurs sans réflexion sont grossières (erreurs de syntaxe,
  variables déclarées deux fois, expression régulière invalide).
- 3 072 contre 6 144 : écart d'une réponse sur 8, dans le bruit de mesure,
  et le gain de temps est en partie perdu par une réponse qui boucle.
- Retenu : plafond inchangé à 6 144. Même à ce plafond, 2 réponses sur 8
  sont fausses du premier coup : la boucle d'agent (tester, lire l'erreur,
  corriger) reste nécessaire.
- Vitesse de génération sur ces prompts courts : 50 à 59 t/s.

#### Requête de titre d'OpenCode (17 octobre 2026)

OpenCode génère le titre d'une nouvelle session avec le modèle principal,
avec réflexion, en même temps que la première réponse. Mesuré avec deux
slots : le titre (557 tokens de prompt, 167 générés) est lu et généré en
parallèle de la question (6 041 tokens), qui ne génère plus qu'à
29,9 t/s. Avec `"agent": { "title": { "disable": true } }` dans
`opencode.json`, OpenCode 1.19.3 n'envoie plus de requête de titre ; la
question suivante reprend 6 037 tokens et n'en lit que 4 (1,1 s).

- Retenu : titre désactivé dans `opencode.json`.
- Une requête en double observée plus tôt venait d'une question posée
  pendant le démarrage du serveur (arrivée 0,8 s après « prêt ») : attendre
  « Pret » avant d'utiliser OpenCode.
- Sur une réponse conversationnelle en français (recette), l'acceptation
  MTP tombe à 42 % (36 t/s) contre 77 % sur les tâches de code : la tête
  MTP accélère surtout le code et la réflexion technique.

#### Tête MTP sur le corps PTQ1_0 (17 octobre 2026)

`scripts/merge-mtp.py` a greffé le bloc MTP (15 tenseurs, 430 Mio) du
fichier PQ2_0-MTP sur le fichier PTQ1_0 : 449 tenseurs non ternaires
identiques octet pour octet, 402 poids ternaires réemballés, une seule
métadonnée en plus (`nextn_predict_layers`). `check.ps1` et
`check-long.ps1` justes. `spec-bench.ps1` :

| Fichier | Sans accélération | MTP à 2 tokens | Acceptation |
|---|---|---|---|
| PQ2_0-MTP (actuel) | 33,2 t/s | 52,1 t/s | 77 % |
| PTQ1_0-MTP (greffé) | 37,9 t/s | 46,0 t/s | 80 % |

- La tête MTP fonctionne avec les poids PTQ1_0 (acceptation 80 %), mais
  la vérification de 3 tokens à la fois est plus lente en PTQ1_0.
- Cause dans le fork : sur ROCm, le produit matrice-vecteur à plusieurs
  colonnes redécode les poids pour chaque colonne. C'est bon marché pour
  PQ2_0 (2 bits), coûteux pour PTQ1_0 (base 3). Le chemin PTQ1_0 qui
  décode une fois pour toutes les colonnes (`mmvq-ptq1_0.cuh`,
  `mul_mat_vec_ptq1_0_pt`) est réservé à CUDA.
- Retenu : on garde le fichier PQ2_0-MTP. Piste : porter ce chemin
  multi-colonnes PTQ1_0 sur ROCm (produit scalaire mixte
  `__builtin_amdgcn_sudot4` au lieu du repli scalaire).

#### Patch 0012 : chemin multi-colonnes PTQ1_0 sur ROCm (17 octobre 2026)

`patches/0012-hip-ptq1_0-mmvq-multicol.patch` active sur RDNA3/RDNA4 le
noyau dédié `mul_mat_vec_ptq1_0_pt` pour les produits PTQ1_0 de 2 à 8
colonnes (vérification MTP) :

- `ggml_cuda_q8_1_layout_host` choisit la disposition planaire des
  activations pour ces appels (2D simples, sans ids) ; un seul token reste
  sur le chemin réglé par 0009 et 0010.
- Octets réarrangés par `__builtin_amdgcn_perm` (mêmes conversions que
  0007), produit scalaire mixte non signé × signé par
  `__builtin_amdgcn_sudot4` au lieu du repli octet par octet.
- Un appel en disposition planaire qui n'atteindrait pas ce noyau s'arrête
  (`GGML_ABORT`) au lieu de lire les activations de travers.
- `GGML_HIP_PTQ1_0_PT=0` revient à l'ancien chemin pour comparer.

Validé le 17 octobre 2026 : compilation sans erreur, `check.ps1` et
`check-long.ps1` justes avec le fichier PTQ1_0-MTP (MTP actif, donc
vérification par le nouveau noyau). `spec-bench.ps1 -Only mtp-d2` :

| Fichier et moteur | Toutes tâches | Réécriture | Outil edit | Nouvelle fonction | Explication | Acceptation | Valides |
|---|---|---|---|---|---|---|---|
| PQ2_0-MTP (réglage précédent) | 52,1 | 61,8 | 54,5 | 49,2 | 44,5 | 77 % | 12/12 |
| PTQ1_0-MTP, ancien chemin | 46,0 | 53,1 | 47,6 | 41,7 | 39,8 | 80 % | 11/12 |
| PTQ1_0-MTP avec 0012 | 62,4 | 74,7 | 62,6 | 59,8 | 52,4 | 75 % | 12/12 |

- +36 % sur l'ancien chemin, +20 % sur le réglage précédent, gain sur
  toutes les tâches.
- Retenu : `modelPath` = `Ternary-Bonsai-2-27B-PTQ1_0-MTP-Q8_0.gguf`
  (fabriqué par `scripts/merge-mtp.py`), MTP à 2 tokens.

#### Effort de réflexion : medium contre xhigh (17 octobre 2026)

Le modèle de conversation de Bonsai accepte `reasoning_effort` = low,
medium ou xhigh (xhigh par défaut) ; la config impose medium.
`scripts/budget-bench.ps1 -Settings medium/6144,xhigh/6144,xhigh/12288` :
4 tâches de code vérifiées par node et 3 questions en français à réponse
vérifiable (jours entre deux dates, horaire de train, portions), 2
passages, fichier PTQ1_0-MTP avec 0012 :

| Réglage | Justes | Durée totale | Tokens |
|---|---|---|---|
| medium, plafond 6 144 (actuel) | 11/14 | 761 s | 44 126 |
| xhigh, plafond 6 144 | 10/14 | 1 101 s | 54 896 |
| xhigh, plafond 12 288 | 7/14 | 1 892 s | 93 304 |

- xhigh réfléchit plus longtemps sans répondre plus juste : même nombre de
  réponses justes sur le code, 45 % de temps en plus.
- xhigh à 12 288 : 6 réponses sur 14 ont atteint la limite du banc
  (12 000 tokens) avant d'écrire le code. La limite est plus basse que le
  plafond, ce qui pénalise ce réglage, mais la tendance est la même.
- Les trois questions en français sont justes dans tous les réglages : les
  défauts vus en conversation (portions, contradictions) relèvent du
  cadrage de la réponse, pas du calcul.
- `semaine-iso` reste fausse partout (0/6) : limite du modèle.
- Retenu : effort medium et plafond 6 144 inchangés.

#### Consignes pour les questions du quotidien (17 octobre 2026)

L'interface de test (`ui/index.html`) envoie désormais par défaut une
instruction système en français qui vise les erreurs de cadrage vues en
conversation : réponse pour une personne, « rapide » = 15 minutes au plus,
pas de conseils contradictoires, quantités cohérentes, pas d'invention,
concision. Préréglages « Assistant du quotidien », « Aucune » et
« Personnalisées » ; le texte est gardé dans le navigateur. Nouveau mode
« Comparer : avec ou sans consignes » pour juger l'effet sur une même
question. OpenCode n'est pas concerné (il envoie son propre prompt
système).

#### Taille des lots de lecture (18 octobre 2026)

Constat d'une journée d'usage (Nutrizio et OpenCode) : 35 relectures de plus
de 2 000 tokens ont pris 835 s sur 1 063 s de lecture de prompt. Seul réglage
simple de la lecture pas encore mesuré : la taille des lots (`-ub`, 512 par
défaut). `profile.ps1 -WmmaD256 -PromptTokens 2048 -UBatch 512,1024,2048
-Depths 0,16384,49152 -Repetitions 2`, fichier PTQ1_0-MTP, 3 Go de VRAM déjà
pris par d'autres programmes, lecture de 2 048 tokens en tokens/s :

| Profondeur | Lot 512 | Lot 1 024 | Lot 2 048 |
|---|---|---|---|
| 0 | 605,9 | 597,5 | 580,7 |
| 16 384 | 449,3 | 450,2 | 447,1 |
| 49 152 | 296,4 | 297,5 | 161,8 |

- Lot 1 024 : identique à 512, à 1 % près.
- Lot 2 048 : un peu plus lent, et deux fois plus lent à 49 152 (génération
  aussi en baisse, 25,2 contre 27,8 t/s) : la mémoire de travail déborde
  probablement de la carte.
- Retenu : lots de 512 inchangés. Les poids sont déjà bien réutilisés par
  lot de 512 (noyau MMQ du patch 0007) ; ce qui reste, c'est l'attention sur
  long contexte (lecture divisée par deux entre 0 et 49 152), seul chantier
  restant pour la lecture, et un chantier de noyau.

#### Gemma 4 12B pour le coach de Nutrizio (18 octobre 2026)

Bonsai calcule juste mais écrit un français approximatif. Essai de
`gemma-4-12b-it-qat-q4_0.gguf` (Google, QAT Q4_0, ≈ 6,7 Go) avec le même
binaire : le fork le charge (`chat format: peg-gemma4`). Coach de Nutrizio
sur la DEMO, trois questions (petit-déjeuner, glucides restants, deux repas
pour finir la journée) :

| Réglage | Durée par réponse | Calculs |
|---|---|---|
| Réflexion libre | délai de 60 s de Nutrizio dépassé (plus de 1 900 tokens) | - |
| Sans réflexion | 5 à 15 s | une étape juste ; plan de journée à ≈ 1 280 kcal sur 1 800 annoncé comme atteignant les objectifs |
| Réflexion plafonnée à 1 024 | 33 à 50 s | justes à ±10 % ; plan à ≈ 1 560 kcal, l'écart est signalé |

- Génération ≈ 34 t/s, lecture du prompt 0,4 à 0,8 s pour 950 tokens
  (Bonsai : 3 s).
- Français nettement meilleur que Bonsai, peu de fautes.
- Retenu : `config/gemma.json` (réflexion 1 024, même port et même nom que
  Bonsai, un seul serveur à la fois), lancé par `serve.ps1 -Model gemma`.
  À suivre : le délai de 60 s de Nutrizio est juste pour ce réglage.

#### Tête MTP de Gemma 4 (18 octobre 2026)

Sans aide, Gemma plafonne par la bande passante mémoire : ≈ 6,7 Go relus
par token, soit ≈ 48 t/s au mieux sur ≈ 320 Go/s, 33 t/s mesurés. Le fork
reconnaît le brouillon MTP publié par Google (architecture
`gemma4-assistant`, cache partagé avec le modèle principal, `-md … --spec-type
draft-mtp`). Fichier `gemma-4-12B-it-qat-assistant-MTP-Q8_0.gguf` (465 Mo,
préparé pour la version QAT). `spec-bench.ps1 -Model gemma -DraftPath …
-Repetitions 2`, génération en tokens/s :

| Réglage | Moyenne | Réécriture | Outil edit | Nouvelle fonction | Explication | Acceptation |
|---|---|---|---|---|---|---|
| sans brouillon | 33,1 | 34,0 | 32,9 | 32,7 | 32,7 | – |
| brouillon 2 | 67,0 | 74,0 | 69,5 | 59,7 | 59,9 | 85 % |
| brouillon 3 | 74,7 | 88,3 | 76,2 | 66,6 | 64,6 | 78 % |
| brouillon 4 | 73,4 | 91,9 | 76,8 | 62,6 | 61,4 | 71 % |
| brouillon 6 | 62,7 | 77,5 | 69,5 | 51,3 | 50,8 | 59 % |

- Retenu : brouillon de 3 tokens, le plus rapide en moyenne et sur le texte
  (`explication`, le plus proche des réponses du coach).
- `outil-edit` échoue 2 fois sur 2 avec brouillon, 1 sur 2 sans : le
  brouillon ne change pas les tokens retenus ; Gemma recopie mal le texte à
  remplacer. Bonsai reste le modèle du code.

#### MTP + recherche dans le texte déjà écrit, après 0012 (20 octobre 2026)

Piste d'un article (RTX 3090, Qwen 27B) : compléter le brouillon MTP par un
brouillon qui cherche la suite dans le texte déjà présent. Essayé sur
Bonsai avant le patch 0012 (les deux brouillons se gênaient), remesuré.
`spec-bench.ps1`, 2 passages, génération en tokens/s :

| Réglage | Moyenne | Réécriture | Outil edit | Nouvelle fonction | Explication | Acceptation |
|---|---|---|---|---|---|---|
| Bonsai, MTP 2 | 64,0 | 76,0 | 63,7 | 59,3 | 54,5 | 75 % |
| Bonsai, MTP 2 + ngram-mod | 63,5 | 82,7 | 61,1 | 54,3 | 57,0 | 59 % |
| Gemma, MTP 3 | 75,7 | 90,1 | 78,7 | 65,2 | 61,8 | 78 % |
| Gemma, MTP 3 + ngram-mod | 92,5 | 138,4 | 114,6 | 63,9 | 64,8 | 53 % |

- Bonsai : rien de gagné en moyenne, -8 % sur la nouvelle fonction.
  Inchangé (MTP seul).
- Gemma : +22 % en moyenne, +54 % sur la réécriture, +46 % sur l'outil
  edit, texte libre inchangé (-2 % et +5 %, dans le bruit de mesure).
  Retenu : `specType = draft-mtp,ngram-mod` dans `config/gemma.json`.
- Le brouillon de Gemma (3 tokens) laisse plus de place que celui de
  Bonsai (2 tokens) à la recherche dans le texte, et le noyau multi-colonnes
  du patch 0012 ne concerne que Bonsai : une piste pour expliquer l'écart.

#### Plafond de réflexion de Gemma ramené à 512 (20 octobre 2026)

Le serveur lit un plafond par requête (`reasoning_budget_tokens` ou
`thinking_budget_tokens`, `server-common.cpp`) qui remplace celui du
serveur. Nutrizio passé de 2048 à 512 : la réponse du coach génère toujours
≈ 1 700 tokens (1 570 avant), donc le plafond de `ai.chat()` n'arrive pas au
serveur et c'est celui de la config (1 024) qui s'applique. Réponse du coach :
≈ 27 s côté serveur, dont ≈ 17 s de réflexion. `config/gemma.json` :
`reasoningBudget` de 1 024 à 512, à valider sur la justesse des totaux.
