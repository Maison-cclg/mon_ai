# AI Local — Hub Multi-Modèles haute performance

Plateforme locale pour modèles d'**IA générative texte, code et image** optimisée pour une **Radeon RX 9060 XT 16 Go** (ROCm/HIP & Vulkan sous Windows 11).

Le projet s'appuie sur un fork haute performance de **llama.cpp** (tag PrismML `prism-b10770-6684606`) enrichi de **patchs noyau RDNA4** (attention WMMA D=256, poids ternaires PTQ1_0, géométrie MMVQ), couplé à un serveur de diffusion **sd-server** (Vulkan) et orchestré par un **Model Manager** avec interface web complète.

| Modèle / Tâche | Débit / Temps | Rôle principal |
|---|---|---|
| **Bonsai 27B** (PTQ1_0 + MTP) | 62 t/s (reprise prompt : 0,4 s) | Agent de code OpenCode — réflexion & analyse complexe |
| **KAT-Coder V2.5** (APEX + MTP) | ~65–75 t/s (jusqu'à 140 t/s en copie) | Spécialiste du code & développement rapide |
| **Gemma 4 12B** (QAT Q4_0 + MTP + Vision) | 65 à 138 t/s | Conversations en français & coach Nutrizio (vision + macros) |
| **z-image-turbo** (Diffusion Vulkan) | ~47 s (1024×512) | Génération d'images ultra-rapide (paysages) |
| **qwen-image-turbo** (Diffusion Vulkan) | ~65 s (1024×1024) | Rendu réaliste haute fidélité & cohérence de personnage |
| **MADLAD-400 10B** (Q4_K_M Vulkan) | Rapide & sans bavardage | Traduction multilingue spécialisée (200+ langues) |

---

## Les modèles disponibles

Tous les modèles et leurs poids résident dans `C:\models_ai\` et sont configurés dans `config\<modèle>.json` :

### 1. Code & Développement (pour OpenCode)

- **Bonsai 27B** (`config\bonsai.json`) :
  - Fichier : `Ternary-Bonsai-2-27B-PTQ1_0-MTP-Q8_0.gguf` (corps 5,5 Gio en poids ternaires assemblé avec tête MTP par `scripts\merge-mtp.py`).
  - Décodage spéculatif MTP (2 tokens) vérifié en une passe par le modèle.
  - Contexte : 65 536 tokens, 2 slots sur cache unifié (`--kv-unified --no-cache-idle-slots`).
  - Réflexion : effort `medium` plafonné à 6 144 tokens pour éviter les boucles infinies.
  - Usage : Idéal pour l'architecture logicielle, les refactorings lourds et les tâches de raisonnement approfondi.
- **KAT-Coder V2.5** (`config\katcoder.json`) :
  - Fichier : `Kwaipilot_KAT-Coder-V2.5-Dev-MTP-APEX-I-Mini.gguf`.
  - Décodage spéculatif hybride : tête MTP combinée avec recherche dans le texte déjà écrit (`draft-mtp,ngram-mod`).
  - Contexte : 65 536 tokens, 2 slots unifiés, échantillonnage direct sans budget de réflexion (`reasoningBudget = 0`).
  - Usage : Spécialiste de la programmation réactive, génération de fonctions et dev itératif au quotidien.

### 2. Conversation & Multimodalité (pour Nutrizio)

- **Gemma 4 12B** (`config\gemma.json`) :
  - Fichier : `gemma-4-12b-it-qat-q4_0.gguf` (QAT Q4_0 de Google), tête MTP `gemma-4-12B-it-qat-assistant-MTP-Q8_0.gguf` (brouillon de 3 tokens) et projecteur de vision `gemma-4-12B-it-qat-mmproj-BF16.gguf`.
  - Spéculatif : MTP + `ngram-mod` (33 → 92 t/s en moyenne, jusqu'à 138 t/s lors des recopies).
  - Réflexion plafonnée à 512 tokens côté serveur pour garantir des calculs de plans alimentaires et macros justes sans faire exploser la latence.
  - Vision : Compréhension directe des images envoyées dans les messages (`image_url` format OpenAI / Nutrizio).

### 3. Génération d'Images (Diffusion Vulkan via `sd-server`)

- **z-image-turbo** (`config\z-image-turbo.json`) :
  - Modèle : `z_image_turbo-Q8_0.gguf`, VAE `ae.safetensors`, encodeur LLM `Qwen3-4B-Instruct-2507-Q4_K_M.gguf`.
  - Format natif : Paysage 1024×512 en ~47 secondes (20 steps, échantillonnage Euler).
  - Usage : Génération rapide d'arrière-plans, concepts visuels et paysages.
- **qwen-image-turbo** (`config\qwen-image-turbo.json`) :
  - Modèle : `Qwen-Image-2.1-Turbo-Q8_0.gguf`, VAE `qwen_image_2.1_vae_bf16.safetensors`, LLM `Qwen-Image-2.1-Turbo-Uncensored-Q8_0.gguf`, Vision `mmproj-Qwen3VL-8B-Instruct-F16.gguf`.
  - Format natif : Carré 1024×1024 en ~65 secondes (flowShift 3, sigmas optimisés).
  - **Mode référence de personnage (`refMode: true`)** : Permet de verrouiller un personnage à partir d'une image générée ou importée pour le réutiliser fidèlement dans les scènes suivantes.

### 4. Traduction Multilingue Spécialisée (Google MADLAD-400)

- **MADLAD-400 10B** (`config\madlad-400.json`) :
  - Fichier : `C:\models_ai\model-q4_k_m.gguf` (Google MADLAD-400-10B-MT, architecture T5 quantifiée en Q4_K_M).
  - Backend : Vulkan (ou CPU), contexte de 1 024 tokens, température 0 pour une fidélité absolue sans hallucinations.
  - **Format d'invite (prompting)** : MADLAD-400 attend le code de la langue cible entre balises `<2xx>` au tout début du texte à traduire :
    - `<2fr> Hello, how are you?` ➔ *Bonjour, comment vas-tu ?*
    - `<2en> Ceci est un test de traduction rapide.` ➔ *This is a quick translation test.*
    - Plus de 200 langues supportées (`<2es>`, `<2de>`, `<2it>`, `<2zh>`, `<2ja>`, `<2ru>`, etc.).
  - Usage : Traduction de documentation, chaînes d'internationalisation et textes techniques sans ajout de bavardage d'assistant conversationnel.

---

## Architecture & Organisation

```text
├── config/             # Configurations JSON par modèle (bonsai, katcoder, gemma, madlad-400, z-image, qwen-image)
├── patches/            # Correctifs C++/HIP RDNA4 (WMMA D=256, PTQ1_0, MMVQ, logs)
├── scripts/
│   ├── model-manager.ps1 # Superviseur HTTP (port 8081) pour permuter les modèles à chaud
│   ├── serve.ps1       # Lanceur direct llama-server (interactif ou -Model <nom>)
│   ├── build.ps1       # Compilation du backend HIP / Vulkan
│   ├── fetch.ps1       # Clone du tag exact de llama.cpp
│   ├── patch.ps1       # Application ordonnée des patchs
│   ├── merge-mtp.py    # Fusion sécurisée du modèle de base et de la tête MTP
│   ├── *-bench.ps1     # Bancs de mesure (vitesse, spéculatif, cache, réflexion)
│   └── sweep-*.ps1     # Balayage des géométries de kernels GPU RDNA4
├── ui/
│   └── index.html      # Interface web moderne (Chat, Pensée, Diffusion, Switch de modèle)
└── tests/
    └── Bonsai.Tests.ps1 # Suite de tests unitaires Pester (62 tests)
```

---

## Prérequis & Installation

- **OS** : Windows 11, PowerShell 5.1.
- **Outils** : Visual Studio 2022 (compilateur C++), SDK AMD HIP / ROCm 6.4 (`HIP_PATH` défini), Git, Vulkan SDK.
- **Environnements** : Python avec `numpy` (pour `merge-mtp.py`), Node.js (pour `budget-bench.ps1`), Pester 3.4+ (pour les tests).
- **Binaires diffusion** : `sd-server.exe` et `sd-cli.exe` placés dans `C:\models_ai\build\sd-vulkan\bin\`.

### Compilation initiale de llama.cpp

```powershell
.\scripts\fetch.ps1                 # Clone le fork au tag de config\bonsai.json dans vendor\llama.cpp
.\scripts\patch.ps1                 # Applique patches\0001 à 0016
.\scripts\build.ps1 -Backend hip    # Compile dans build\hip
```

### Assemblage du modèle Bonsai avec tête MTP

```powershell
python scripts\merge-mtp.py --base C:\models_ai\Ternary-Bonsai-2-27B-PTQ1_0.gguf --mtp C:\models_ai\Ternary-Bonsai-2-27B-PQ2_0-MTP-Q8_0.gguf --out C:\models_ai\Ternary-Bonsai-2-27B-PTQ1_0-MTP-Q8_0.gguf --check-only
python scripts\merge-mtp.py --base C:\models_ai\Ternary-Bonsai-2-27B-PTQ1_0.gguf --mtp C:\models_ai\Ternary-Bonsai-2-27B-PQ2_0-MTP-Q8_0.gguf --out C:\models_ai\Ternary-Bonsai-2-27B-PTQ1_0-MTP-Q8_0.gguf
```

Valider la configuration :
```powershell
Invoke-Pester tests\Bonsai.Tests.ps1
```

---

## Utilisation au quotidien

### Méthode 1 : Avec le Model Manager (Recommandé)

Le Model Manager supervise l'écoute sur le port **8081**, lance automatiquement le serveur requis (llama-server sur le port 8080 ou sd-server) et libère la VRAM lors des permutations.

```powershell
.\scripts\model-manager.ps1
# ou via le raccourci :
.\"lance serv choix model.ps1"
```

1. Ouvrez l'interface web sur **http://127.0.0.1:8081/**.
2. Choisissez le modèle souhaité dans le menu déroulant :
   - Sélectionnez **bonsai** ou **katcoder** pour coder avec OpenCode.
   - Sélectionnez **gemma** pour échanger avec le coach Nutrizio ou analyser des images.
   - Sélectionnez **madlad-400** pour traduire un texte de/vers plus de 200 langues.
   - Sélectionnez **qwen-image-turbo** ou **z-image-turbo** pour générer des images.
3. Cliquez sur **Charger** : le manager arrête le modèle précédent, nettoie la mémoire et démarre le nouveau en quelques secondes.

### Méthode 2 : Lancement direct en ligne de commande (`serve.ps1`)

Pour lancer directement un modèle texte sans passer par le manager :

```powershell
.\scripts\serve.ps1                    # Menu interactif (1: Bonsai, 2: Gemma, 3: KAT-Coder, 4: MADLAD-400)
.\scripts\serve.ps1 -Model katcoder    # Lancement direct de KAT-Coder
.\scripts\serve.ps1 -Model gemma       # Lancement direct de Gemma 4 12B
.\scripts\serve.ps1 -Model bonsai      # Lancement direct de Bonsai 27B
.\scripts\serve.ps1 -Model madlad-400  # Lancement direct de MADLAD-400
```

Attendre la bannière verte **`=== SERVEUR PRET ===`** avant d'envoyer la première requête.

---

## Intégrations applicatives

### 1. OpenCode (Agent de développement)

Le fichier `opencode.json` configure OpenCode pour consommer le serveur local sur `http://127.0.0.1:8080/v1` :

- Copiez `opencode.json` à la racine de votre projet ou dans `%USERPROFILE%\.config\opencode\opencode.json`.
- Sélectionnez le modèle *« Modèle local (port 8080, Bonsai ou Gemma selon serve.ps1) »*.
- **Consignes communes d'agent** : installer `opencode\AGENTS.md` dans `%USERPROFILE%\.config\opencode\AGENTS.md` (interdiction des syntaxes shell Linux `&&`, commits atomiques, etc.).
- Le prompt d'accueil d'OpenCode (~6 000 tokens) est mis en cache dès la première requête (~11 s), puis repris quasi instantanément (~0,4 s) sur toutes les requêtes suivantes.

### 2. Nutrizio (Coach nutritionnel & santé)

- Connecter l'application à `http://<ip-serveur>:8080/v1` avec le modèle `gemma`.
- Prise en charge des photographies de repas via la vision multimodale.
- Le serveur applique automatiquement un plafond de réflexion de 512 tokens pour des calculs d'apports nutritionnels rapides et rigoureux.

### 3. Accès réseau local (Docker, WSL, machine distante)

Par défaut, le serveur n'écoute que sur `127.0.0.1`. Pour autoriser l'accès depuis le réseau local ou des conteneurs :

```powershell
# Définir la clé d'API une seule fois :
[Environment]::SetEnvironmentVariable('BONSAI_API_KEY', [guid]::NewGuid().ToString('N'), 'User')

# Lancer en mode LAN :
.\scripts\serve.ps1 -Lan -Model katcoder
```

- Depuis Docker Desktop, viser `http://host.docker.internal:8080/v1` avec le header `Authorization: Bearer <BONSAI_API_KEY>`.

---

## Génération d'images via l'Interface Web

Lorsque **qwen-image-turbo** ou **z-image-turbo** est actif dans l'interface web :

1. Le panneau central passe automatiquement en mode création d'images.
2. **Paramètres ajustables** : Dimensions (largeur / hauteur), nombre d'étapes (steps), échelle de guidage CFG.
3. **Conservation du personnage (Ref-Image / img2img)** :
   - Cliquez directement sur une image préalablement générée dans le fil pour la définir comme référence.
   - Avec **qwen-image-turbo**, le mode référence préserve l'identité visuelle et les traits du sujet dans les prompts suivants.
   - Vous pouvez également importer une image personnalisée depuis votre disque (`Image de référence`).

---

## Bancs de test et profilage

Toutes les optimisations sont mesurées et comparées dans `bench\` :

| Script | Rôle |
|---|---|
| `Invoke-Pester tests\Bonsai.Tests.ps1` | Validation unitaire complète des scripts et des configurations |
| `scripts\check.ps1` | Validation rapide du serveur sur des questions courtes |
| `scripts\check-long.ps1` | Validation de justesse sur prompt long (6 000 tokens) après modification de noyau |
| `scripts\spec-bench.ps1` | Mesure du décodage spéculatif (débit et taux d'acceptation MTP) |
| `scripts\perf-bench.ps1` | Benchmark comparatif flash-attention et quantification de cache KV |
| `scripts\cache-bench.ps1` | Mesure de reprise de contexte multi-slots |
| `scripts\quality.ps1` | Mesure de divergence KL par rapport à une référence CPU |
| `scripts\sweep-mmvq-q4_0.ps1` | Balayage des géométries de calcul GPU RDNA4 pour les noyaux MMVQ Q4_0 |

---

## Dépannage rapide

- **« Port 8080 déjà utilisé »** : un serveur tourne en arrière-plan. Exécutez :
  ```powershell
  Get-Process llama-server, sd-server -ErrorAction SilentlyContinue | Stop-Process -Force
  ```
- **Échec de compilation avec `build.ps1`** : vérifiez qu'aucune instance de `llama-server.exe` ou de banc de test n'est en cours d'exécution.
- **OpenCode : « Invalid API Key »** : vérifiez que `BONSAI_API_KEY` est bien présente dans votre environnement (`$env:BONSAI_API_KEY`) et renseignée dans l'interface ou dans `opencode.json`.
- **Mémoire GPU / VRAM saturée** : avant de lancer un modèle volumineux en CLI, utilisez le bouton *Décharger* dans l'interface ou quittez les processus `llama-server` / `sd-server`.
