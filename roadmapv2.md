# Feuille de route V2 — Persistance & Historique PostgreSQL

Ce document récapitule les fonctionnalités et l'architecture prévues pour la version 2 (V2) de la plateforme locale, avec centralisation des données dans une base de données PostgreSQL (conteneur Docker).

---

## 1. Objectifs de la V2

- **Remplacer le stockage `localStorage` du navigateur** par une base relationnelle robuste et pérenne.
- **Conserver l'historique complet** sans risque de perte au rechargement de page (`F5`) ou au nettoyage du cache.
- **Centraliser les 3 modes de l'application** :
  1. 💬 **Discussions (Chat)**
  2. 🌐 **Traductions**
  3. 🎨 **Générations d'images**
- **Permettre la recherche, le filtrage et l'analyse** (galerie d'images, recherche plein texte dans les chats et traductions, métriques de performance des modèles).

---

## 2. Schéma de Base de Données proposé (PostgreSQL)

### A. Conversations & Messages (`chat`)
```sql
CREATE TABLE conversations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    title VARCHAR(255) NOT NULL,
    model_name VARCHAR(100) NOT NULL,
    system_prompt TEXT,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE messages (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    conversation_id UUID REFERENCES conversations(id) ON DELETE CASCADE,
    role VARCHAR(20) NOT NULL CHECK (role IN ('user', 'assistant', 'system')),
    content TEXT NOT NULL,
    tokens_prompt INT,
    tokens_completion INT,
    duration_s NUMERIC(6, 2),
    tokens_per_sec NUMERIC(6, 2),
    created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
);
```

### B. Traductions (`translations`)
```sql
CREATE TABLE translations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    model_name VARCHAR(100) NOT NULL,
    source_lang VARCHAR(10) DEFAULT 'auto',
    target_lang VARCHAR(10) NOT NULL,
    source_text TEXT NOT NULL,
    translated_text TEXT NOT NULL,
    char_count INT,
    duration_s NUMERIC(6, 2),
    speed_tps NUMERIC(6, 2),
    created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
);
```

### C. Images générées (`images`)
```sql
CREATE TABLE images (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    model_name VARCHAR(100) NOT NULL,          -- ex: qwen-image-turbo, z-image-turbo
    prompt TEXT NOT NULL,
    negative_prompt TEXT,
    width INT NOT NULL,
    height INT NOT NULL,
    steps INT NOT NULL,
    cfg_scale NUMERIC(4, 2),
    seed BIGINT,
    duration_s NUMERIC(6, 2),
    it_per_sec NUMERIC(6, 2),
    file_path VARCHAR(500),                    -- Chemin sur disque (ex: storage/images/...)
    image_base64 TEXT,                         -- Ou stockage direct en base
    is_ref BOOLEAN DEFAULT FALSE,              -- Si utilisée comme référence img2img
    created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
);
```

### D. Métriques de performance (`benchmarks`)
```sql
CREATE TABLE performance_logs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    model_name VARCHAR(100) NOT NULL,
    action_type VARCHAR(50) NOT NULL,          -- 'chat', 'translate', 'image'
    prompt_tokens INT,
    completion_tokens INT,
    duration_s NUMERIC(6, 2),
    tokens_per_sec NUMERIC(6, 2),
    backend VARCHAR(50),                       -- 'vulkan', 'hip', 'cpu'
    created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
);
```

### E. Pièces jointes & Documents analysés (OCR / Vision)
```sql
CREATE TABLE message_attachments (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    message_id UUID REFERENCES messages(id) ON DELETE CASCADE,
    filename VARCHAR(255) NOT NULL,
    mime_type VARCHAR(100) NOT NULL,            -- 'image/png', 'image/jpeg', 'application/pdf', 'text/plain'
    file_size_bytes BIGINT NOT NULL,
    file_path VARCHAR(500),                     -- Chemin sur disque (ex: storage/attachments/...)
    extracted_text TEXT,                        -- Texte extrait via OCR ou parseur de documents
    created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
);
```

---

## 3. Support Multimodal & OCR (Gemma 4 12B) ✅ FAIT

Dans `config/gemma.json`, Gemma dispose déjà de son projecteur de vision configuré :
```json
"mmprojPath": "C:\\models_ai\\gemma-4-12B-it-qat-mmproj-BF16.gguf"
```

### Formats supportés & Stratégies :

1. ✅ **Images pures (`.png`, `.jpg`, `.jpeg`, `.webp`)** :
   - Sélection via bouton **📎**, glisser-déposer ou **`Ctrl+V`** direct.
   - Envoyées directement à Gemma via son projecteur vision `mmproj` en base64 (`image_url`).

2. ✅ **Fichiers PDF (`.pdf`) — Deux cas traités automatiquement** :
   - **PDF numérique / textuel** (texte sélectionnable) :
     - Extraction instantanée du texte (via la librairie standard et légère `pdf.js` de Mozilla intégrée au navigateur).
     - Le texte extrait est injecté dans le prompt avec le nom du document. Avantage : 100 % fidèle, instantané, ne consomme aucun calcul vision et fonctionne sur des dizaines de pages (Gemma et Bonsai ayant 32k à 65k tokens de contexte).
   - **PDF scanné / image** (facture papier, document imprimé numérisé sans couche texte) :
     - La ou les pages du PDF sont converties en images PNG en mémoire (via `pdf.js` / canvas).
     - Gemma effectue alors l'**OCR visuel direct** page par page via son `mmproj` pour retranscrire fidèlement tout le texte, les montants et les tableaux.

3. ✅ **Format d'envoi vers le serveur Vision (OpenAI Vision standard)** :
   - Encodage base64 de l'image (ou page de PDF scanné) transmis dans le tableau `content` de l'API :
     ```json
     {
       "role": "user",
       "content": [
         { "type": "text", "text": "Transcris tout le texte et les tableaux visibles dans ce document (OCR précis) :" },
         { "type": "image_url", "image_url": { "url": "data:image/png;base64,..." } }
       ]
     }
     ```

4. ✅ **Cas d'usage ciblés** :
   - **OCR de documents & factures (PDF ou image)** : extraction fidèle de tableaux, montants et textes scannés.
   - **Question/Réponse sur des rapports PDF** : synthèse, recherche de clauses, résumé exécutif.
   - **Explication de graphiques / schémas** : analyse de diagrammes d'architecture, courbes de données, captures d'écrans de logs ou d'erreurs.

---

## 4. Architecture technique & Interface

1. **Connexion PostgreSQL** :
   - Fichier de configuration dédié : `config/database.json` (ou variables d'environnement).
   - Accès direct via PowerShell (driver `Npgsql.dll`) ou via un micro-service API dédié.
2. **Stockage des fichiers** :
   - Fichiers générés (`storage/images/YYYY/MM/`) et fichiers reçus (`storage/attachments/`).
   - La base stocke le chemin, les métadonnées de rendu et le prompt complet.
3. **Évolution de l'interface (`ui/index.html`)** :
   - ✅ **Bouton Trombone 📎** : import image/document dans la barre de discussion avec support `Ctrl+V`.
   - **Onglet Galerie Image** : affichage de toutes les images passées avec un bouton *"Réutiliser ce prompt & paramètres"*.
   - **Historique de traduction persistant** : recherche par mot-clé ou par date.
   - **Reprise de chat multi-sessions** : rechargement instantané d'une ancienne conversation depuis la base.

---

## 5. Détourage IA Avancé & Suppression d'Arrière-Plan (BiRefNet / RMBG-2.0)

Actuellement en V1, la transparence est gérée de manière ultra-rapide côté client (navigateur) via : ✅ FAIT
- ✅ Une contrainte au prompt (`isolated on pure flat white background, no drop shadow...`).
- ✅ Un algorithme BFS Canvas avec dé-multiplication colorimétrique (*Color Unmultiply*) pour retirer le blanc sans liseré.

### Objectifs pour la V2 :
Intégrer un véritable modèle de vision neuronale spécialisé dans la segmentation d'arrière-plan haute résolution :

1. **Modèles cibles** :
   - **BiRefNet** (Bilateral Reference Network) : état de l'art actuel en segmentation et conservation des détails fins (cheveux, poils, bordures translucides).
   - **RMBG-2.0** (Bria AI) : modèle compact, extrêmement précis et très rapide, sous licence permissive pour usage local.

2. **Architecture d'exécution** :
   - Exécution locale via **ONNX Runtime** (DirectML / GPU ou CPU léger) ou via un micro-service local intégré au serveur de modèles.
   - Entrée : image générée par n'importe quel modèle (ou importée par l'utilisateur).
   - Sortie : masque alpha 8-bit ultra-précis générant un PNG transparent parfait, même sur des arrière-plans complexes ou des objets transparents/réfléchissants.

3. **Bénéfices** :
   - Suppression du besoin de forcer un fond blanc pur au prompt : l'utilisateur peut générer n'importe quelle scène et en extraire le sujet principal.
   - Détourage parfait du verre dépoli, des éclats de lumière et des contours complexes (fourrure, feuillages, micro-détails).

