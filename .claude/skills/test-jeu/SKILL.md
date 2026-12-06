---
name: test-jeu
description: Ajoute ou met à jour un test de jeu rejoué au joypad (tests/tetris.zig, tests/pokemon.zig, tests/crystal.zig, ou un nouveau jeu) : script, macros, points de contrôle « check NOM HASH » et leur empreinte Wyhash. À utiliser quand l'utilisateur veut couvrir un nouvel écran ou un nouveau jeu, ou quand un check échoue après une modification du PPU, du CPU ou du timing.
---

# Tests de jeux rejoués (tests/script.zig)

Le moteur est tests/script.zig : il rejoue un script de joypad image par
image et compare l'écran à des empreintes. Sa syntaxe (`wait`, `tap`,
`hold`, `rel`, `check`, `#`, `;`, macros) est décrite dans son en-tête :
la relire plutôt que la supposer.

Règle absolue : **aucune image, ROM, .sav ou .state de jeu commercial dans
le dépôt**. Seules les empreintes de 64 bits sont commitées. Les fichiers
`<nom>-<point>.ppm` écrits en cas d'écart ne doivent pas être commités.

## Ajouter un point de contrôle

1. Écrire le script jusqu'à l'écran voulu, terminé par
   `check NOM 0` (empreinte volontairement fausse).
2. Lancer la cible du jeu (`zig build tetris`, `zig build pokemon`, `zig build crystal`) : la
   ROM doit être dans `roms/`, sinon le test est sauté sans rien dire.
3. Le message donne l'empreinte réelle, le numéro d'image et le chemin du
   `.ppm`. **Demander à l'utilisateur de regarder l'image** et de
   confirmer que c'est le bon écran. Ne pas valider une empreinte sans
   cette vérification visuelle ; ne pas piloter l'écran de l'utilisateur
   pour le faire.
4. Remplacer `0` par l'empreinte (hexadécimal, 16 chiffres), relancer :
   le test doit passer. Supprimer le `.ppm`.
5. Commenter dans le script ce que montre l'écran à ce point.

Les scripts sont déterministes : changer un `wait` ou un `tap` avant un
check change en général tous les écrans suivants (le hasard des jeux vient
de DIV). Recaler les checks suivants de la même façon.

## Un check échoue après une modification

- Si la modification ne devait pas changer l'image : c'est une régression,
  chercher le bug, ne pas toucher à l'empreinte.
- Si elle devait la changer (correction du PPU par exemple) : faire
  vérifier le `.ppm` par l'utilisateur, puis remplacer l'empreinte.
  Vérifier aussi que acid2 (`zig build acid2`) passe toujours.

## Ajouter un nouveau jeu

1. Créer `tests/<jeu>.zig` sur le modèle de tests/tetris.zig : en-tête en
   français (ROM attendue dans `roms/`, révision utilisée, macros),
   `rom_path`, `macros`, scripts, et des `test` qui appellent
   `script.play("<jeu>", rom_path, ..., &macros)`.
2. Dans build.zig, copier le bloc de Tetris : `addTest` avec
   `.optimize = safe_optimize` et l'import `gb` = `gb_safe`,
   `addRunArtifact`, `setCwd(b.path("."))`, `has_side_effects = true`,
   `test_step.dependOn`, et une étape
   `b.step("<jeu>", "<description en français>")`.
3. Mettre à jour la liste des commandes dans CLAUDE.md et le README.

Modèle : `script.play` lit l'en-tête de la ROM (`Model.detect`). Un jeu
Game Boy Color tourne en mode GBC et l'empreinte porte sur
`color_framebuffer` (RGB555) ; un jeu Game Boy, sur `framebuffer` (nuances
`u2`). Exemple GBC : tests/crystal.zig.
