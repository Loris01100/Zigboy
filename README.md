# Zigboy

[![CI](https://github.com/Loris01100/Zigboy/actions/workflows/ci.yml/badge.svg)](https://github.com/Loris01100/Zigboy/actions/workflows/ci.yml)

Émulateur Game Boy et Game Boy Color écrit en Zig.

Il fait tourner les jeux Game Boy (Tetris, Pokémon Rouge) et Game Boy Color (Pokémon Cristal), avec le son, les sauvegardes en jeu (.sav, horloge des cartouches MBC3 comprise) et les sauvegardes d'état (F5 / F9). Le cœur (src/gb) est séparé du frontend SDL3 (src/frontend).

## Version de Zig

**Zig 0.17.1**, épinglé dans `minimum_zig_version` de [build.zig.zon](build.zig.zon). La CI lit la version au même endroit.

## Commandes

```sh
zig build                   # compile l'exécutable dans zig-out/bin/
zig build run -- <rom.gb>   # lance l'émulateur sur une ROM (.gb ou .gbc)
zig build test              # lance tous les tests (voir plus bas)
zig build sst               # SingleStepTests du CPU (voir plus bas)
zig build sst -- 27 cb37    # seulement certains opcodes (ici DAA et SWAP A)
zig fmt build.zig src tests # formate le code (la CI fait --check)
```

### Tests

`zig build test` lance les tests unitaires du cœur et du frontend (seulement les fichiers sans SDL, listés dans [src/frontend/tests.zig](src/frontend/tests.zig)), puis les ROMs de test. Chaque groupe a aussi sa propre commande :

```sh
zig build blargg    # ROMs de Blargg : cpu_instrs, instr_timing, dmg_sound, cgb_sound, oam_bug (en DMG)
zig build acid2     # dmg-acid2 et cgb-acid2, comparés pixel par pixel aux images de référence
zig build mooneye   # ROMs mooneye : MBC, timer, ppu/stat_lyc_onoff
zig build tetris    # parties de Tetris rejouées (ROM dans roms/)
zig build pokemon   # intro de Pokémon Rouge rejouée (ROM dans roms/)
zig build crystal   # nouvelle partie de Pokémon Cristal rejouée, en mode GBC (ROM dans roms/)
```

Les ROMs Blargg (`cpu_instrs`, `instr_timing`, `dmg_sound`, `oam_bug`…) sont lancées par `zig build test`. Un test dont la ROM manque est sauté, sauf avec `-Drequire-test-roms` (utilisé en CI) : il échoue alors. Tetris, Pokémon Rouge et Pokémon Cristal sont toujours sautés sans leur ROM, puisque la CI ne les a pas.

Récupération des ROMs de test (les mêmes commandes que la [CI](.github/workflows/ci.yml)) :

```sh
git clone --depth 1 https://github.com/retrio/gb-test-roms test-roms/gb-test-roms

mkdir -p test-roms/dmg-acid2 test-roms/cgb-acid2
curl -fsSL -o test-roms/dmg-acid2/dmg-acid2.gb https://github.com/mattcurrie/dmg-acid2/releases/download/v1.0/dmg-acid2.gb
curl -fsSL -o test-roms/dmg-acid2/reference-dmg.png https://raw.githubusercontent.com/mattcurrie/dmg-acid2/v1.0/img/reference-dmg.png
curl -fsSL -o test-roms/cgb-acid2/cgb-acid2.gbc https://github.com/mattcurrie/cgb-acid2/releases/download/v1.1/cgb-acid2.gbc
curl -fsSL -o test-roms/cgb-acid2/reference.png https://raw.githubusercontent.com/mattcurrie/cgb-acid2/v1.1/img/reference.png

curl -fsSL -o mts.tar.gz https://gekkio.fi/files/mooneye-test-suite/mts-20240926-1737-443f6e1/mts-20240926-1737-443f6e1.tar.gz
tar -xzf mts.tar.gz -C test-roms
mv test-roms/mts-20240926-1737-443f6e1 test-roms/mooneye
```

Les tests de jeux ([tests/script.zig](tests/script.zig)) rejouent un script de touches et comparent l'écran à des empreintes (pas d'image des jeux dans le dépôt). En cas d'écart, l'image obtenue est écrite dans `<nom>-<point>.ppm` : si le changement est voulu, vérifier l'image puis remplacer l'empreinte dans le script.

### SingleStepTests

[SingleStepTests sm83](https://github.com/SingleStepTests/sm83) : 1000 cas JSON par opcode (état avant, état après, M-cycles). Les données (160 Mo) ne sont pas versionnées. Pour les récupérer :

```sh
git clone --depth 1 https://github.com/SingleStepTests/sm83.git test-roms/sm83
```

Le harnais ([tests/sst.zig](tests/sst.zig)) branche le CPU sur une mémoire plate de 64 Kio, comme le demandent ces tests. Il affiche le détail du premier cas faux de chaque opcode. STOP (`10`) et HALT (`76`) sont ignorés par défaut : les données (issues d'Ares) les modélisent autrement que les Pan Docs. `zig build sst -- 10 76` les lance quand même.

### Gameboy Doctor

[Gameboy Doctor](https://github.com/robert/gameboy-doctor) compare l'état du CPU, instruction par instruction, à celui d'un émulateur de référence sur les ROMs `cpu_instrs` de Blargg. Récupération des outils :

```sh
git clone --depth 1 https://github.com/robert/gameboy-doctor.git test-roms/gameboy-doctor
git clone --depth 1 https://github.com/retrio/gb-test-roms.git test-roms/gb-test-roms
```

Puis, pour la ROM n° 3 par exemple :

```sh
zig build doctor -- "test-roms/gb-test-roms/cpu_instrs/individual/03-op sp,hl.gb" test-roms/logs/3.log
python test-roms/gameboy-doctor/gameboy-doctor test-roms/logs/3.log cpu_instrs 3
```

Le traceur ([tests/doctor.zig](tests/doctor.zig)) fait lire 0x90 à LY (0xFF44) et affiche aussi ce que la ROM écrit sur le port série (`Passed` ou `Failed`).

## Utilisation

```sh
zig build run -- roms/jeu.gb
```

Le modèle (Game Boy ou Game Boy Color) est choisi d'après l'en-tête de la cartouche. Touches par défaut : flèches, X (A), Z (B), Entrée (Start), Retour arrière (Select), Tab (accéléré), F5 / F9 (sauver / recharger l'état), M (muet), F1 (palette), F11 (plein écran). Le bandeau de menus en haut de la fenêtre met le jeu en pause.

Les options (volume, échelle, palette, touches…) sont dans `zigboy.ini`, dans le dossier courant. Il est créé au premier lancement et réécrit à chaque changement fait depuis les menus. Le supprimer remet les valeurs par défaut.

Fichiers écrits à côté de la ROM :

- `<rom>.sav` : la RAM des cartouches à pile, réécrite environ 2 s après chaque modification et à la fermeture. L'horloge des cartouches MBC3 (Pokémon Or, Argent, Cristal) y est aussi, et rattrape au lancement le temps passé.
- `<rom>.state` : la sauvegarde d'état (F5 / F9).

## Structure

```
src/
├── gb/             # cœur de l'émulateur, module `gb`
│   ├── gameboy.zig # racine du module : GameBoy (CPU + bus), sauvegardes d'état
│   ├── cpu.zig     # processeur SM83
│   ├── bus.zig     # carte mémoire, interruptions, DMA, HDMA, banques GBC
│   ├── cartridge.zig, rtc.zig  # en-tête, MBC1/2/3/5, horloge MBC3
│   ├── ppu.zig, apu.zig, timer.zig, joypad.zig
│   ├── model.zig   # DMG ou CGB
│   └── state.zig   # encodage des sauvegardes d'état
└── frontend/       # frontend SDL3 (fenêtre, son, menus, fichiers)
    ├── main.zig    # boucle principale
    ├── config.zig  # zigboy.ini
    ├── menu.zig    # bandeau de menus
    └── save.zig    # .sav et .state
tests/              # harnais : Blargg, acid2, mooneye, jeux, SingleStepTests, Gameboy Doctor
```

Le cœur (`src/gb/`) ne dépend que de `std` : ni bibliothèque graphique, ni accès au disque (le frontend lui passe les octets à charger et où écrire). Il se teste donc sans fenêtre et pourra plus tard être compilé en WebAssembly. Le frontend importe `gb`, jamais l'inverse. Seul le frontend utilise SDL ; `zig build test` ne le compile pas, la CI n'a donc besoin d'aucun affichage.

Le format des sauvegardes d'état suit l'ordre des champs : ajouter, retirer ou réordonner un champ sauvegardé demande d'augmenter `version` dans [src/gb/state.zig](src/gb/state.zig).

## ROMs

Aucune ROM commerciale n'est versionnée : `roms/`, les sauvegardes `*.sav` et les sauvegardes d'état `*.state` sont dans le `.gitignore`. Les ROMs de test (Blargg, mooneye, dmg-acid2…) vont dans `test-roms/`, lui aussi ignoré : elles se téléchargent (voir [Tests](#tests)).
