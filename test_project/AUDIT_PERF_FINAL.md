# Audit performance final (2026-11-27)

**Question :** le plugin est-il prêt pour un vrai jeu, après le plan qualité (phases 1 à 5, commits befdad4 à 8472faa) ?

## Méthode

- **Comparaison A/B :** le code d'avant le plan (1946b7e, copié dans le dossier temporaire) contre le code actuel. Mêmes outils, lancés en alternance (nouveau, ancien, nouveau, ancien), car ce PC varie d'environ ×1,5 d'une exécution à l'autre.
- **Machine :** PC portable (Iris Xe), Godot 4.7.2, rendu Mobile, fenêtre hors écran.
- **Téléphone :** mesuré le 2026-11-28, après les corrections 1 à 3 (voir « Téléphone » en bas). Un téléphone de milieu de gamme (Tecno, Helio G99) est environ 3× plus lent que ce PC côté CPU.
- **Outils :**
  - `profile_stream_frames`, `profile_memory`, `audit_perf` et `profile_load_steps` (existants) ;
  - `tools/profile_game_api.gd`, nouveau : il mesure l'API de jeu des phases 2 et 3.

## Verdict

**Pour un jeu qui ne modifie pas le terrain en cours de partie, c'est prêt.** Rien n'a régressé : le GPU, la mémoire et le chargement sont identiques, ou un peu meilleurs.

**Pour un jeu qui creuse ou construit en cours de partie, il reste trois saccades à corriger** (constats 1 à 3). Elles gèlent l'image 0,1 à 0,3 s sur PC, donc environ 0,3 à 0,9 s sur téléphone.

## Rien n'a régressé (A/B)

| Mesure | Avant le plan | Maintenant | Lecture |
|---|---|---|---|
| GPU par vue, savane 192 (9 vues) | 2,5 – 5,0 ms | 2,4 – 4,1 ms | égal (bruit ±0,5 ms) |
| Triangles à l'écran | 108 k – 213 k | 108 k – 206 k | −3 à −7 % (herbe lointaine allégée) |
| Draw calls | 69 – 155 | 69 – 155 | identique |
| Travail du chargement (177 étapes) | 743 ms | 749 ms | identique |
| Collision au chargement (36 chunks) | 49 ms | 48 ms | identique |
| Streaming, monde ouvert 10 m/s : moyenne / p99 | 0,41 – 0,43 / 4,0 – 4,2 ms | 0,44 – 0,47 / 4,3 – 4,6 ms | **+8 %**, léger |
| RAM, monde ouvert construit | +21,4 Mo | +22,4 Mo | +1 Mo |
| Mémoire vidéo, monde ouvert construit | 79,7 Mo | 79,9 Mo | +0,3 Mo |
| Temps de construction du monde ouvert | 9,8 s | 9,7 s | identique |

**Deux nuances :**
- **Le chargement complet** paraît plus lent : 2,25 – 2,74 s contre 2,0 – 2,1 s. Mais le travail de chaque étape est le même (749 contre 743 ms). L'écart vient du rythme des images sur ce PC, pas du plugin.
- **Le +8 % du streaming** est le seul écart constant d'une passe à l'autre. Il vient probablement de la seconde MultiMesh de l'herbe lointaine (phase 4b). En échange, l'image affiche moins de triangles.

## Gains de l'éditeur (phase 1, mesurés)

- **Collision après un coup de pinceau :** 1 forme sur 37 est refaite, en **3,6 ms au lieu de 1 501 ms**.
- **Undo :** un trait ne garde que la zone touchée, soit **0,3 à 0,5 %** de la copie complète (4 Ko au lieu de 1 Mo). La végétation en garde 10 %.
- **Herbe lointaine :** 3,7 ms pour toute la carte, +0,9 Mo.

## L'API de jeu (phases 2 et 3)

**Ce qui va bien :**
- **Les questions sont rapides :**
  - `get_height` : 2,6 – 3,3 µs ;
  - `get_normal` : 3,2 – 4,0 µs ;
  - `get_ground_style_name` : 2,4 – 3,3 µs ;
  - `get_intersection` : 50 – 83 µs.

  1 000 PNJ par image coûtent environ 3 ms.
- **Navigation :** un bake de toute la savane prend 0,8 s, et un carré de 128 m sur le monde ouvert 0,22 s. Le runtime le fait sur un fil séparé (`bake_navigation`), donc sans saccade.
- **Heightmap :** export et import en 20 ms sur 192, et en 0,45 s sur 1 024. C'est un outil d'éditeur.

### 1 · [Majeur] · Monde ouvert : chaque `commit_edits` recopie toute la carte pour les questions

- **Ce qui se passe :** après un commit, le premier `get_height` refait la copie des hauteurs, des cases et des styles. C'est une boucle GDScript sur 1 048 576 sommets.
- **Coût :** 90 – 274 ms sur PC, à chaque modification. Le tout premier appel coûte aussi 88 – 103 ms.

```
open world 1024 streamed commit steps (ms): … | query: carve 0.0 + copy 273.7
open world 1024 streamed questions: first call 103.0 ms (+5.7 MB RAM)
```

- **Correction :** mettre à jour la copie seulement dans le rectangle modifié, en place, ce qui prend environ 1 ms. Le runtime ne prête jamais cette copie (`get_query()` en fait une nouvelle), donc c'est sûr. Pour le premier appel, préparer la copie sur un fil séparé à `terrain_ready`.

### 2 · [Majeur] · Monde ouvert : le lit des rivières est recalculé pour un trou loin de l'eau

- **Ce qui se passe :** `RiverMesher.any_river_near` teste le rectangle qui englobe toute la rivière. Sur 1 024 cases, les rivières serpentent, donc ce rectangle couvre presque toute la carte. 3 trous sur 4 relancent `compute_carve`, qui refait toute la carte sur le fil principal, même quand rien ne change.
- **Coût :** 105 – 138 ms, avec « +0 chunks » changés.

```
open world 1024 streamed commit steps (ms): river near true 0.1 | river carve 106.5 (+0 chunks) | …
```

- **Correction :** tester la distance aux segments de la rivière, pas le rectangle englobant. Quand la rivière est vraiment touchée, recalculer seulement son réseau, ou le faire sur un fil séparé comme le reste du streaming.

### 3 · [Majeur] · Terrain construit entier : un trou près d'une route refait toutes les routes dans l'image

**Coût de `commit_edits` avec les réglages par défaut du runtime** (sol entier, végétation différée) :

| Cas | Coût |
|---|---|
| Trou sans route | 30 – 63 ms (2 chunks, collision, mares) |
| Trou sur une route | 112 – 142 ms, dont 69 – 78 ms pour le maillage des routes |

```
savanna 192 runtime defaults commit steps (ms): … roads near true | … | roads mesh 78.1 | …
```

- **Correction :** reprendre le chemin du streaming, où les routes sont recoupées sur un fil séparé (`_start_edit_roads`). Ou ne refaire que les morceaux de route proches du rectangle.
- **Remarque :** le premier trou paie aussi les mares (23 ms, une seule fois).

### 4 · [Note] · `export_edits` grossit avec l'écart entre les trous

- **Ce qui se passe :** l'export garde un seul rectangle qui englobe toutes les modifications. Cinq petits trous éparpillés sur le monde ouvert pèsent donc **724 Ko**, et 45 Ko sur la savane.
- **Correction :** un rectangle par bloc touché (par exemple 32 × 32). La sauvegarde suivrait alors la surface réellement modifiée.

## Non vérifié

- **Le téléphone :** mesuré depuis, voir « Téléphone » en bas. Seul le shader du sol texturé (phases 1a et 4a) n'y a pas été mesuré seul.
- **Le sol texturé sur PC :** cet audit a mesuré la savane non texturée. `check_splat_reads` prouve seulement que l'image ne change pas.

## Ordre conseillé

1. Constat 1 (copie des questions) : petit, et le plus gros gain sur le monde ouvert.
2. Constat 2 (test des rivières) : petit, il supprime 105 – 138 ms sur la plupart des trous.
3. Constat 3 (routes sur un fil séparé) : moyen.
4. Le bench du téléphone.
5. Constat 4 (taille de la sauvegarde) : seulement si le jeu sauvegarde beaucoup de modifications.

## Appliqué (2026-11-27) : constats 1 à 3

Mesuré avec `tools/profile_game_api.gd` sur le même PC, avant et après.

| Cas | Avant | Après |
|---|---|---|
| Première question (`get_height`), monde ouvert | 88 – 103 ms, +5,7 Mo | **0,1 ms**, +0 Mo |
| Question après un commit, monde ouvert | 90 – 274 ms | **0,1 ms** |
| `commit_edits`, monde ouvert, trou loin de l'eau | 110 – 214 ms | **1,2 – 1,5 ms** |
| `commit_edits`, savane entière (défauts), trou sur une route | 112 – 142 ms | **32 – 62 ms**, puis une image de 13 – 25 ms quand les routes arrivent |
| `commit_edits`, savane entière (défauts), trou sans route | 30 – 63 ms | inchangé (bruit ±1,5×) |

**Ce qui a changé dans le plugin :**
1. **Questions sans recopie** (`core/terrain_query.gd`) :
   - les hauteurs, les cases et les styles sont copiés avec `duplicate()`, où Godot ne copie la mémoire qu'à la prochaine écriture du terrain ;
   - le creusement des rivières est partagé, car le builder le remplace mais ne l'écrit jamais ;
   - la hauteur dessinée (hauteur − creusement + décalage) est calculée à chaque réponse ;
   - la plage de hauteurs est cherchée au premier `get_height_range()`.
2. **Rivière proche par segments** (`RiverMesher.any_river_near`, Liang-Barsky sur la zone agrandie de la portée des berges + une case). Sur 90 trous du monde ouvert, 60 sont jugés loin, contre 14 avec le rectangle englobant. Aucun trou jugé loin n'a changé le lit. 21 trous proches l'ont changé, et passent bien par le recalcul. Le test prend 0,25 ms.
3. **Routes sur un fil séparé, sol construit entier** (`_start_edit_roads` / `_step_edit_roads`, version non découpée). `_process` reste actif le temps du calcul, et `is_streaming_idle` vaut false pendant ce temps.

**Contrôles :**
- nouveau `check_river_near.gd`, ajouté à `run_checks` ;
- `run_checks` : tout passe, empreintes comprises, smoke 193/0, typage 0. Restent les 2 échecs habituels : la scène locale `savanna_128` et l'ordre du brouillard.

**Reste :**
- un trou **sur** une rivière recalcule toujours son lit (environ 105 ms sur 1 024 cases) ;
- sur une savane construite entière, la reconstruction des chunks prend environ 15 ms par chunk ;
- le constat 4 (taille de la sauvegarde).

## Téléphone (2026-11-28, après les corrections)

**Appareil :** Tecno CL6k (Mali-G57 MC2, 2436 × 1080), APK de debug du code actuel, `bench/phone_bench.gd`.

**Pas de vrai A/B :** la série avec le code d'avant le plan n'a pas tourné, car le téléphone s'est débranché, et on a décidé de s'arrêter là. La comparaison ci-dessous utilise la série `final` du 2026-11-23, faite avant le plan. D'autres commits ont eu lieu entre les deux (sol texturé, thème dans le biome), et la chaleur du téléphone varie d'un jour à l'autre. Elle montre donc une tendance, pas une mesure exacte.

**Savane 192, série `final` (moyenne des 9 vues) :**

| Run | GPU 2026-11-23 | GPU maintenant | Image maintenant | Triangles maintenant |
|---|---|---|---|---|
| Référence | 26,5 ms | **22,9 ms** | 25,4 ms | 182 k (−3 %) |
| Échelle de rendu 1 | 22,7 ms | **19,7 ms** | 22,4 ms | 182 k |
| Sans glow | 28,7 ms | **24,0 ms** | 26,4 ms | 182 k |
| Sans ombres | 20,4 ms | **17,8 ms** | 22,7 ms | 116 k |
| Référence (dérive) | 26,9 ms | **22,9 ms** | 25,3 ms | 182 k |

- **Le GPU baisse de 13 à 16 %** sur chaque run. Les draw calls sont identiques (153, ou 112 sans ombres).
- **Le chargement ne change pas :** sol prêt en 3,8 – 7,5 s (le premier run paie le cache des shaders), tout fini en 19 – 23 s, contre 18 – 24 s avant.
- **La dérive est nulle :** les deux runs de référence donnent 22,9 ms, donc le téléphone n'a pas chauffé pendant la série.

**Monde ouvert 1 024, série `big_world` (marche puis course, avec les ombres) :**

| Run | GPU | Image | p50 | p99 | Images > 33 ms | Blocages | Terrain prêt | RAM |
|---|---|---|---|---|---|---|---|---|
| Référence | 23,2 ms | 27,3 ms | 31,1 ms | 41,0 ms | 38 % | 0 | 4,3 s | 85 Mo |
| `ready_budget_ms` 50 | 23,2 ms | 27,4 ms | 31,2 ms | 41,9 ms | 38 % | 0 | 2,6 s | 85 Mo |
| `ready_budget_ms` 0 | 23,2 ms | 27,2 ms | 31,3 ms | 42,9 ms | 38 % | 0 | 2,7 s | 85 Mo |
| Échelle 0,75 | 20,1 ms | 25,1 ms | 23,4 ms | 38,8 ms | 31 % | 0 | 2,5 s | 85 Mo |
| Référence (dérive) | 23,1 ms | 27,1 ms | 31,1 ms | 41,2 ms | 39 % | 0 | 2,7 s | 85 Mo |

- **Environ 37 fps avec les ombres**, sans aucun blocage du joueur sur un chunk pas encore prêt. Le jeu de test coupe les ombres sur téléphone, ce qui donnait 52 – 54 fps lors du travail sur le monde ouvert.
- **Le streaming ne fait pas de saccade :** le p99 reste à 41 – 43 ms quel que soit le budget de chargement.
- **La limite est le GPU** (remplissage des pixels sur Mali). Baisser l'échelle de rendu à 0,75 aide plus que tout réglage du terrain.

**Verdict téléphone :** pas de régression. La tendance est même meilleure qu'avant le plan, et le monde ouvert tient sans blocage. Le sol texturé (phases 1a et 4a) n'a pas été mesuré seul : ces deux scènes utilisent le sol non texturé.

## Suite sur PC (2026-11-28)

Les points restants, traités ou mesurés sur PC seulement (le téléphone attendra que le PC soit optimisé).

### Trou sur une rivière : lit recalculé autour de l'endroit modifié

- **Avant :** le lit des rivières et des mares était refait sur toute la carte : 60 ms pour les 2 rivières, 37 ms pour les 63 mares et 30 ms pour chercher ce qui avait changé, soit environ 100 ms sur 1 024 cases.
- **Maintenant :** `TerrainBuilder.rebuild_river_carve_near` ne refait que les points qui peuvent changer :
  - les points modifiés ;
  - les tronçons de rivière dont le niveau d'eau a bougé (`RiverMesher.changed_windows`). Le niveau ne fait que descendre depuis chaque bout, donc creuser peut abaisser un long tronçon.
  - Ces tronçons donnent de petites fenêtres le long de la rivière (une tous les 8 points), réunies en un masque de blocs 8 × 8, et non plus un seul rectangle qui couvrait presque toute la carte quand la rivière serpente.

  Les mares ne dépendent pas des hauteurs, donc elles ne changent jamais avec un trou.
- **Résultat identique au calcul complet,** vérifié par le nouveau `check_river_carve_near.gd` (dans `run_checks`) : 64 modifications sur des rivières et des mares, et chaque chunk modifié est bien rendu.

| Monde ouvert 1 024 | Avant | Maintenant |
|---|---|---|
| Petite bosse sur la rivière | ~100 ms | **7 ms** (dont 3,5 ms pour relire le niveau de l'eau) |
| Bosse, moyenne de 8 | ~115 ms | **9 ms** (au pire 15 ms) |
| Creux, moyenne de 8 | ~115 ms | **18 – 20 ms** (au pire 47 ms ; 23 et 68 ms avec un seul rectangle) |
| Trou profond de 8 m, moyenne de 8 | ~115 ms | **38 – 43 ms** (au pire 56 – 69 ms ; 55 et 114 ms avec un seul rectangle) |
| Savane 192, moyenne | 10,7 ms | **2,8 ms** (trou profond au pire 11 – 12 ms) |

Ce qui reste dans un trou profond est du vrai travail : relire le niveau de l'eau des 2 rivières (environ 4 ms) et recreuser les quelque 38 000 points dont le niveau a baissé.

Le même calcul sert dans l'éditeur, à la fin d'un coup de pinceau près d'une rivière.

### Sauvegarde (`export_edits`) : seulement les points modifiés

- **Nouveau format « LTE2 » :** pour chaque bloc de 32 × 32 qui contient une modification, un masque des points modifiés, puis leurs valeurs actuelles. Le tout est compressé en zstd.
- **Les anciennes sauvegardes « LTE1 » se chargent toujours** (vérifié).

| Cas | LTE1 (un rectangle) | LTE2 |
|---|---|---|
| Une zone modifiée (savane 128) | 7,5 Ko | **0,96 Ko** |
| 5 petits trous éloignés (monde 256) | 100 Ko | **1,1 Ko** |

### Sol texturé : +1 ms de GPU sur PC

Mesure faite avec `audit_perf --no_details=1`, avec ou sans `--textured=1`. Les 3 styles les plus utilisés reçoivent des photos Poly Haven. Savane 192, 9 vues, 1 280 × 720, 3 passes de chaque.

| Sol seul (sans végétation) | GPU par vue (médiane) |
|---|---|
| Couleurs | 2,1 – 2,2 ms |
| Texturé | 3,0 – 3,4 ms |

- **Draw calls et triangles identiques** (37 et 87 k) : l'écart vient seulement du shader du sol, qui lit les textures.
- **Dans une vraie scène,** la végétation saute par défaut les sols texturés (« Skip Textured »). Le texturé dessine donc moins d'herbe, et le total GPU reste proche : environ 4,4 ms dans les deux cas.

### Sol construit entier : chunks d'une modification sur des fils séparés

- **Avant :** `commit_edits` maillait les chunks touchés sur le fil principal, environ 20 ms par chunk. Il prenait 44 – 89 ms pour 2 à 4 chunks, avec les réglages par défaut.
- **Maintenant :**
  - `_start_edit_chunks` lance une tâche par chunk sur un fil séparé : `build_chunk_arrays` puis `pack_chunk`, sur une copie des données, ce qui donne les mêmes tableaux que `rebuild_chunk`.
  - `_step_edit_chunks` pose ensuite un chunk par image, avec sa végétation et sa forme de collision.
  - Un chunk modifié de nouveau pendant sa tâche est refait avec les nouvelles données.
  - Les questions (`get_height`, etc.) répondent tout de suite avec le nouveau sol. La collision suit quelques images plus tard, comme sur le monde ouvert.
  - Avec `ground_threads` désactivé, ou dans l'éditeur, les chunks sont faits dans l'appel, comme avant.

| Savane 192, réglages par défaut | Avant | Maintenant |
|---|---|---|
| `commit_edits`, trou sans route | 44 – 89 ms | **0,8 – 1,1 ms** |
| `commit_edits`, trou sur une route | 50 – 89 ms | **2,1 – 2,2 ms** |
| Pire image ensuite, sans route | 2,6 – 2,8 ms | 1,6 – 1,8 ms |
| Pire image ensuite, avec route | 13 – 15 ms | **4,9 – 6,0 ms** |

**Arrivée des routes :** la collision des routes était une seule forme pour tout le réseau, refaite d'un coup (`set_faces`, environ 9 ms). Maintenant elle est découpée par chunk sur un fil séparé (`_start_road_shapes`). `_step_road_shapes` remplace ensuite une forme de chunk modifié par image. La forme unique du chargement disparaît dès que chaque chunk a la sienne. Les 4 – 6 ms qui restent viennent de l'assemblage du maillage des routes sur le fil principal.

**Contrôle :** le nouveau `check_edit_chunks_threaded.gd` (dans `run_checks`) vérifie trois choses :
- 0 chunk sur 16 diffère du builder du fil principal, même après deux modifications coup sur coup ;
- la collision suit ;
- avec `ground_threads` désactivé, les maillages sont identiques ;
- après deux modifications sur une route, la collision découpée contient toutes les faces du maillage des routes (27 741 sommets sur 27 741), la forme unique a disparu, et un rayon touche la route.
