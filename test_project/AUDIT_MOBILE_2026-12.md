# Audit mobile — 3 décembre 2026

But : savoir ce qui reste à optimiser dans le plugin pour les téléphones, depuis
la dernière mesure sur le Tecno (commit 8a7c76b, 28 novembre). Depuis, trois
commits ont changé le plugin : l'eau de rivière qui coule, `get_water_level`,
les modifications en jeu sur des threads.

Méthode :
- banc `tools/audit_perf.gd --phone=1 --mobile_water=1` (rendu Mobile, ombres
  comme sur téléphone, eau sans réfraction comme sur téléphone), nouveau code
  contre 8a7c76b dans un worktree temporaire, 2 passes alternées chacun ;
- `tools/profile_stream_frames.gd` (monde ouvert, 10 m/s, 20 s), 2 passes
  alternées ;
- relecture du code orientée mobile, puis vérification des points principaux
  dans le code.

Pas de mesure sur le téléphone cette fois (voir la fin).

## Ce qui est mesuré

**Rendu : pas de régression.** Mêmes appels de dessin (69 à 155 selon la vue),
mêmes triangles, même mémoire vidéo (75-78 Mo). Le temps GPU reste dans le bruit
du portable (± 0,5 ms), y compris la vue rivière : 1,60-1,83 ms (nouveau)
contre 1,79-1,88 ms (ancien). La nouvelle eau ne coûte rien de plus.

**Monde ouvert, thread principal : pas de régression, mais trop haut pour un
téléphone.**

| passe | moyenne | p99 | pire | images > 4 ms | images > 8 ms |
|---|---|---|---|---|---|
| nouveau 1 | 0,47 ms | 4,52 | 19,2 | 97 | 3 |
| ancien 1 | 0,46 ms | 4,51 | 17,2 | 97 | 2 |
| nouveau 2 | 0,44 ms | 4,63 | 19,5 | 94 | 9 |
| ancien 2 | 0,47 ms | 4,58 | 18,4 | 90 | 4 |

Le budget prévu est `stream_budget_ms` = 2,5 ms, mais certaines étapes ne se
coupent pas : un morceau de sol posé, une couche de détails appliquée. Elles
prennent 4 à 6 ms sur le portable. Avec un processeur de téléphone environ 3 fois
plus lent, cela fait 13 à 18 ms : une image ratée à 60 fps, une centaine de fois
en 20 s de marche rapide.

**Chargement : peut-être un peu plus long.** Fin du chargement en 3,4-3,7 s
(nouveau) contre 2,9-3,3 s (ancien), et 15-24 images de plus de 33 ms contre
10-13. Ce n'est que 2 passes sur un portable bruité : à confirmer.

## Ce que le code montre (vérifié dans le code, pas encore mesuré)

1. **Le sol est dessiné deux fois quand « Ground Casts Shadows » est coupé.**
   `mesh/terrain_builder.gd:506` passe l'enfant `_GroundShadow` (le sol à
   l'envers, 10 cm plus bas) en `SHADOW_CASTING_SETTING_OFF`, mais le laisse
   visible. Il est alors dessiné comme un objet normal : un appel de dessin de
   plus par morceau et tous les sommets du sol traités une 2e fois. Le
   matériau par défaut peut aussi faire apparaître des taches grises sous les
   falaises. C'est un bug.
   Correctif : le cacher ou le supprimer quand le réglage est coupé, et ne pas
   le construire. Le rendu devient seulement plus juste.

2. **Étapes trop longues pendant le streaming** (le tableau ci-dessus).
   - `mesh/detail_scatter.gd:692-694` construit la moitié lointaine de chaque
     couche dense (une instance sur deux) avec un `slice()` + `append_array`
     par instance, dans `apply()`, sur le thread principal. Correctif :
     préparer cette moitié pendant les étapes découpées (`build_step`).
   - Le reste des pires images vient de la pose d'un morceau de sol et des
     lancements de tâches. Il faut regarder ce qui peut aller sur le thread de
     travail.

3. **Après une modification en jeu, un gros coût d'un coup.**
   - `commit_edits` jette la copie de requête (`runtime/terrain_runtime.gd:633`).
     Le prochain `get_water_level` refait donc tout l'index de l'eau : 7 ms sur
     une carte 256 sur PC, environ 20 ms ou plus sur téléphone, plus sur une
     carte 1024. Correctif : garder l'index de l'eau si aucune rivière n'est
     proche de la modification (déjà calculé juste après, `:642`).
   - `MaterialFactory.built_in_water_material` (`materials/material_factory.gd:547`)
     crée un nouveau matériau à chaque appel. Probable conséquence, à
     confirmer par une mesure : après une modification, tous les morceaux
     avec une rivière perdent et reprennent leurs routes et leur eau dans la
     même image (`terrain_runtime.gd:950-956`). Correctif : garder ce matériau
     en cache par apparence, comme celui des routes.

4. **Mémoire.**
   - `TerrainEdits.base_of` (`runtime/terrain_edits.gd:115`) garde une copie
     complète des hauteurs et des styles dès la première modification : environ
     8 Mo sur une carte 1024. Correctif : copier seulement les blocs touchés.
   - `_far_data` (blocs lointains) n'est jamais vidé dans `_free_far_block` :
     il grossit avec la zone explorée, jusqu'à environ 2,5 Mo sur 1024.

5. **Renderer Compatibility (GLES3) : jamais testé.** Beaucoup de téléphones
   d'entrée de gamme tournent mieux avec lui. Trois risques probables :
   - le sol texturé convertit les couleurs sans la garde `OUTPUT_IS_SRGB`
     (l'herbe l'a) et pourrait sortir plus sombre ;
   - `phone_water()` ne regarde que la fonction `mobile` : un jeu PC ou web en
     Compatibility garde l'eau avec réfraction ;
   - la variante PBR du sol utilise 15 textures, ce qui est trop pour GLES3.

6. **Petits gains GPU.**
   - Sol texturé seulement : `to_linear` (un `pow` sur vec3) est fait 2 fois par
     pixel (`terrain_splat.gdshader:199`, `:206`). On peut le faire par sommet,
     comme le fait le matériau standard.
   - Eau : `diffuse_burley` → `diffuse_lambert`, quasi identique.
   - Sommets des routes et rivières jamais compressés, et CUSTOM0 en float 32
     (on pourrait passer en demi-float). Faible gain : le Mali est limité par
     les pixels, pas par les sommets.

## Ordre conseillé

| # | quoi | effet attendu sur téléphone | effort | rendu |
|---|---|---|---|---|
| 1 | cacher le sol-ombre quand les ombres du sol sont coupées | un passage de sol en moins | très petit | plus juste |
| 2 | index de l'eau gardé après une modif + matériau d'eau en cache | moins d'à-coups après une modif | petit | identique |
| 3 | moitié lointaine des détails préparée hors du thread principal | moins d'images ratées en marchant | moyen | identique |
| 4 | `base_of` par bloc, `_far_data` vidé | −8 à −10 Mo sur 1024 | moyen | identique |
| 5 | `to_linear` par sommet, eau en Lambert | un peu de GPU (sol texturé) | petit | quasi identique |
| 6 | Compatibility : garde sRGB, eau sans réfraction, pas de PBR | fonctionne sur bas de gamme | moyen | à tester |

Le reste du coût sur téléphone est hors plugin (mesuré le 24 novembre) : le
ciel, le brouillard et le post-traitement prennent environ 16 ms. Le terrain sans
ombres du soleil coûte environ 0,4 ms.

## Appliqué (3 décembre, « corrige tout »)

| # | changement | mesuré sur PC (A/B alterné contre 2a051e7) |
|---|---|---|
| 1 | `_GroundShadow` caché et vidé quand les ombres du sol sont coupées, refait quand on les remet (`TerrainBuilder._update_ground_caster`, `apply_ground_shadows`) | réglages téléphone, ombres du sol coupées : appels de dessin 180→145 (vue d'ensemble), 108→95 (mare), 71→61 (rivière), 131→114 (forêt) ; triangles −20 à −30 % ; GPU du portable dans le bruit |
| 2a | index de l'eau gardé après une modification loin des rivières (`LowpolyTerrainQuery.share_water`, runtime `_water_source`) | 1er `get_water_level` après la modif : 14-15 ms → 0,4 ms ; mêmes niveaux (écart 0) |
| 2b | eau intégrée partagée par apparence (`built_in_water_material` en cache, `editable_water_material` en fait une copie) ; morceaux de routes et rivières modifiés reposés via `_road_queue` dans le budget, l'ancien gardé jusqu'à l'échange | pas de mesure isolée |
| 3 | moitié lointaine de l'herbe écrite pendant la dispersion (`Rule.half`, `ENTRY_HALF`) | streaming : identique (p99 4,2-4,5 ms des deux côtés) : les pires images viennent d'autres étapes |
| 4 | données d'avant les modifs gardées par bloc 32×32 (`TerrainEdits.base_of` / `keep_heights` / `keep_styles` / `base_arrays`) ; `_far_data` vidé avec son bloc | −8 Mo environ sur une carte 1024 modifiée (calcul, pas mesuré) |
| 5 | Compatibility : eau sans réfraction (`phone_water`), pas de variante PBR (`splat_pbr_layers`), garde `OUTPUT_IS_SRGB` sur le sol texturé | pas testé sur un appareil Compatibility |
| 6 | sol texturé : conversion des couleurs par sommet ; eau mobile en Lambert | `check_splat_reads` OK |

Vérifié : run_checks (empreintes identiques, smoke 193/193, typecheck 0),
`check_ground_shadow` étendu (coupé = caché et vide, remis = refait, carte
construite avec le réglage coupé). Les seuls échecs restants
(`check_environment`, la scène sauvée de `check_ground_shadow`) viennent des
fichiers locaux non commités `savanna_environment.tres` et `savanna_128.tscn`.

Changement de comportement : `export_edits()` ne voit plus que les
modifications faites par l'API du runtime (avant, toute différence avec la
carte chargée, même écrite à la main dans les métadonnées).

## Pas fait

- Aucune mesure sur le téléphone. Une série `big_world` (environ 5-8 min)
  montrerait le gain réel des points 1 et 2.
- Les pires images du streaming (4-6 ms sur PC) restent : pose d'un morceau
  de sol et lancement des tâches. Il faudrait les découper davantage.
- Le chargement un peu plus long depuis la nouvelle eau reste à confirmer.
