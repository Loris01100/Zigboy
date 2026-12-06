# Vérification complète de Zigboy — 6 décembre 2026

Commit vérifié : `b73ae3e` (arbre propre), Zig 0.17.1, Windows 11.

## Résumé

| Vérification | Résultat |
|---|---|
| `zig fmt --check build.zig src tests` | OK |
| `zig build` (Debug) et `-Doptimize=ReleaseSafe` | OK, aucun avertissement |
| `zig build test -Drequire-test-roms` (comme la CI) | **OK : 16/16 étapes, 54/54 tests** |
| `zig build sst` (SingleStepTests CPU) | **OK : 498/498 opcodes, 498 000/498 000 cas** (STOP et HALT ignorés) |
| Lancement réel de `Zigboy.exe` : Tetris, Pokémon Rouge, Pokémon Cristal, dmg-acid2, cgb-acid2 | OK : les 5 démarrent, **59,7 FPS**, ~47 Mo de RAM, ~5 % d'un cœur, rien sur stderr |
| Endurance cœur (30 000 images ≈ 8 min émulées, touches aléatoires, ReleaseSafe) sur Tetris, Rouge, Cristal, Cristal + votre `.state` | OK : aucune panique, aucun opcode inconnu, aller-retour `saveState`/`loadState` identique à l'octet |
| Votre `.state` de Cristal et vos `.sav` (Rouge, Cristal) | Rechargés sans erreur par le code actuel |
| Cas d'erreur en ligne de commande (fichier absent, dossier, ROM vide/tronquée/trop grosse, MBC2, `.sav` de mauvaise taille) | OK : message clair et code de sortie 1 (petites remarques en §4) |
| **Toutes** les ROMs de test présentes dans `test-roms/` (173), y compris celles hors suite | 85 réussies ; les échecs sont détaillés ci-dessous |

**Conclusion** : rien n'est cassé. Tout ce que la suite de tests couvre passe, et les jeux tournent correctement. Les problèmes trouvés sont des **limites de précision** (timing au cycle près, cas matériels rares), un **contrôleur manquant (MBC2)**, un **arrêt brutal sur opcode illégal**, et quelques **incohérences de documentation**.

Méthode : un harnais temporaire (hors du dépôt) a lancé chaque ROM de `test-roms/gb-test-roms` et `test-roms/mooneye`, avec le modèle détecté par l'octet 0x0143. Fin du test : « Passed »/« Failed » sur le port série, signature `DE B0 61` en RAM de cartouche (Blargg), ou `LD B,B` avec les registres de Fibonacci (mooneye). Délai : 300 M de M-cycles. L'exécutable a été lancé depuis une copie dans un dossier temporaire : vos `.sav`, `.state` et `zigboy.ini` n'ont pas été modifiés. Ni clic ni capture d'écran : seuls la sortie console et le titre de la fenêtre (FPS) ont été lus.

Bilan par famille de ROMs :

| Famille | Réussies | Remarque |
|---|---|---|
| Blargg (`gb-test-roms`) | 34/58 | ROMs individuelles et ROMs groupées comptées séparément |
| mooneye `emulator-only` | 20/28 | les 8 échecs : MBC2 (7) et MBC1M (1) |
| mooneye `acceptance` | 30/75 | une partie des échecs vise d'autres modèles (SGB, DMG0, MGB) |
| mooneye `misc`, `madness`, `manual-only`, `utils` | 1/12 | surtout des tests GBC/GBA ou sans verdict automatique |

---

## 1. Problèmes importants

### 1.1 Opcode illégal = fermeture immédiate de l'émulateur
[src/gb/cpu.zig:616](src/gb/cpu.zig#L616) renvoie `error.UnimplementedOpcode` pour les 11 opcodes illégaux (`D3 DB DD E3 E4 EB EC ED F4 FC FD`). [main.zig:698-701](src/frontend/main.zig#L698-L701) le propage avec `try`, donc la fenêtre se ferme et le programme quitte avec une trace d'erreur. Le `.sav` est bien écrit grâce au `defer`.
- Sur le vrai matériel, le CPU se **bloque** : l'écran se fige, mais le son et la fenêtre continuent.
- Risque réel : un jeu buggé ou un glitch volontaire (objets glitchés, MissingNo dans Pokémon Rouge, sauts dans la RAM) peut l'atteindre.
- Le nom de l'erreur est aussi trompeur : ces opcodes ne sont pas « pas encore implémentés », ils n'existent pas.
- Piste : un état `locked` dans le CPU (comme `halted`, sans réveil possible), sérialisé dans l'état (**donc nouvelle version de `.state`**, voir le skill save-state). Le frontend peut afficher « CPU bloqué » dans le titre.

### 1.2 MBC2 non pris en charge
Les 7 ROMs `mooneye/emulator-only/mbc2/*` sont refusées (`UnsupportedCartridge`), et le lancement réel affiche « cartouche non prise en charge ». Tout jeu MBC2 (types 0x05 et 0x06) est donc injouable. Le MBC2 est simple : 512 × 4 bits de RAM intégrée, et le bit 8 de l'adresse choisit entre RAMG et ROMB.

### 1.3 Son GBC : la mise hors tension de l'APU n'efface pas les compteurs de longueur
`cgb_sound` : tests 08 et 11 en échec, alors que les mêmes tests DMG (`dmg_sound` 08 et 11) passent.
- `11-regs after power` : « Powering off should clear NR41 ».
- `08-len ctr during power` : le compteur de longueur survit à l'extinction.

Sur DMG, NRx1 garde sa longueur quand l'APU est éteint (NR52 bit 7 à 0). Sur GBC, tout est remis à zéro. Il manque ce cas, gardé par `model == .cgb`, dans [src/gb/apu.zig](src/gb/apu.zig). La correction est probablement courte.

---

## 2. Précision : timing au cycle près (cause commune)

Le CPU exécute une instruction d'un bloc, puis `bus.tick(m_cycles)` fait avancer les périphériques ([gameboy.zig:66-76](src/gb/gameboy.zig#L66-L76)). Les **durées totales** sont justes (`instr_timing` et SST passent), mais le **moment** de chaque accès mémoire dans l'instruction ne l'est pas. C'est déjà noté pour `dmg_sound` 09/10/12 dans [tests/blargg.zig](tests/blargg.zig). Échecs qui en découlent :

| Domaine | ROMs en échec |
|---|---|
| Accès mémoire dans l'instruction | Blargg `mem_timing` 01/02/03 et `mem_timing-2` 01/02/03 ; mooneye `call_timing`, `call_timing2`, `call_cc_timing`, `call_cc_timing2`, `jp_timing`, `jp_cc_timing`, `ret_timing`, `ret_cc_timing`, `reti_timing`, `rst_timing`, `push_timing`, `pop_timing`, `add_sp_e_timing`, `ld_hl_sp_e_timing` |
| RAM d'onde du canal 3 | `dmg_sound` 09, 10, 12 (déjà connus et exclus de la suite) |
| DMA OAM | `oam_dma_start`, `oam_dma_restart`, `oam_dma_timing` |
| Interruptions et HALT | `di_timing-GS`, `halt_ime0_nointr_timing`, `halt_ime1_timing2-GS`, `interrupts/ie_push` |
| Timer | `timer/tima_reload`, `timer/tima_write_reloading`, `timer/tma_write_reloading` : le délai d'un M-cycle entre le débordement de TIMA et le rechargement depuis TMA (TIMA vaut 00 pendant ce cycle, et une écriture dans ce cycle annule le rechargement) n'est pas émulé, ou pas au bon cycle |
| PPU | `ppu/stat_lyc_onoff`, `hblank_ly_scx_timing-GS`, `intr_1_2_timing-GS`, `intr_2_0_timing`, `intr_2_oam_ok_timing`, `intr_2_mode0_timing_sprites`, `lcdon_timing-GS`, `lcdon_write_timing-GS`, `vblank_stat_intr-GS` ; Blargg `oam_bug/1-lcd_sync` : « Turning LCD on starts too early in scanline » |

Impact sur les jeux : faible pour la plupart, comme le montrent Tetris et Pokémon. Certains jeux et démos sensibles au timing (effets raster, moteurs son qui écrivent la RAM d'onde) peuvent s'afficher ou sonner faux. Le correctif de fond est un CPU qui avance les périphériques **à chaque accès mémoire** (« M-cycle accurate »). C'est un gros chantier qui toucherait aussi les SST (le format des cycles par bus).

Les échecs timer et `stat_lyc_onoff` peuvent sans doute se corriger à part, sans refonte.

## 3. Précision : autres écarts matériels

- **Bug d'OAM (DMG) non émulé** : `oam_bug` 2, 4, 5, 7, 8 en échec (`INC/DEC rp pattern is wrong`, `Should corrupt at beginning of first scanline`…). Seuls 3 et 6 passent (cas sans corruption). Peu de jeux en dépendent.
- **État au démarrage (DMG)** :
  - `boot_div-dmgABCmgb` : la valeur interne de DIV au lancement n'est pas exacte.
  - `boot_hwio-dmgABCmgb` : un registre E/S n'a pas sa valeur d'après boot (et lit un registre non implémenté).
  - `serial/boot_sclk_align-dmgABCmgb` : l'horloge série n'est pas alignée.

  Ces trois tests visent bien la DMG, ce sont donc de vrais écarts. `boot_regs-dmgABC` passe.
- **MBC1M (multicart)** : `multicart_rom_8Mb` échoue, comme l'indique [tests/mooneye.zig](tests/mooneye.zig).
- **Registres E/S non implémentés touchés** (compteur `unimplemented_io_accesses`), identifiés (2026-12-06) :
  - Tetris : une écriture `0xFF7F = 0x00` à chaque démarrage (et à chaque reset). La boucle d'initialisation en 0x028A (`ld hl, 0xFFFE ; ld b, 0x80 ; ld [hl-], a ; dec b ; jr nz`) efface 128 octets alors que la HRAM n'en a que 127 : le dernier tombe sur 0xFF7F, adresse inutilisée. Sans conséquence, rien à émuler.
  - Pokémon Cristal : une écriture `0xFF56 = 0x00` au démarrage (0x0183, juste après IF et IE). C'est RP, le port infrarouge de la GBC, non implémenté. Le jeu ne s'en sert ensuite que pour le Cadeau Mystère. L'implémenter demande un champ sauvegardé de plus, donc une version 9 du format des save states.
  - Pokémon Rouge : aucun.

**Échecs attendus (hors périmètre, pas des bugs)** : les ROMs qui visent un autre modèle que DMG ou GBC (`-S`, `-sgb`, `-sgb2`, `-dmg0`, `-mgb`, `-A`, `-cgb`, `-C` dans `misc/`, qui tournent ici en mode DMG faute de drapeau GBC), et `madness/`, `manual-only/`, `utils/` (sans verdict automatique).

**Non concluants** (résultat affiché seulement à l'écran, pas de verdict lisible automatiquement) : Blargg `halt_bug.gb` et `interrupt_time.gb`. Il faudrait les comparer à une capture de référence, comme acid2.

## 4. Frontend (mineur)

- Sans argument, `Zigboy.exe` affiche l'usage mais quitte avec le code **0** ([main.zig:79-82](src/frontend/main.zig#L79-L82)). Un code 1 (ou 2) serait plus juste.
- `zigboy.ini` est **créé avant** la lecture de la ROM ([main.zig:84](src/frontend/main.zig#L84)). Une commande avec un mauvais chemin laisse donc un `zigboy.ini` dans le dossier courant.
- ROM de plus de 8 Mio : le message est `impossible de lire big.gb : StreamTooLong`, peu parlant. Mieux : « ROM trop grosse (8 Mio au plus) ».
- Une ROM de 336 octets (en-tête seul) est acceptée et tourne. Ce n'est pas dangereux (les lectures hors ROM ne plantent pas), mais une ROM plus petite que 32 Kio pourrait être refusée.

## 5. Documentation et commentaires incohérents

- [CLAUDE.md](CLAUDE.md) dit que les étapes « narrower » font toutes partie de `zig build test`. **Faux pour `sst` et `doctor`** : ni `zig build test` ni la CI ([ci.yml](.github/workflows/ci.yml)) ne lancent les SingleStepTests.
- [build.zig](build.zig) : la description de l'étape `mooneye` dit « (MBC1) », alors qu'elle couvre aussi MBC5 et `boot_regs-dmgABC`. Même chose pour le commentaire au-dessus.
- [main.zig:227](src/frontend/main.zig#L227) : « l'état pèse ~40 Kio ». Mesuré : **~116 Kio** pour une cartouche sans RAM (Tetris, cgb-acid2) et ~148 Kio pour Pokémon. La limite de 1 Mio reste suffisante, seul le commentaire est faux.

## 6. Trous de couverture des tests (recommandations)

- **30 ROMs mooneye `acceptance` passent déjà, mais aucune n'est dans la suite** (sauf `boot_regs-dmgABC`). Aucune protection contre une régression pour : `timer/*` (tim00…tim11, `div_write`, `rapid_toggle`), `ei_sequence`, `ei_timing`, `rapid_di_ei`, `halt_ime0_ei`, `halt_ime1_timing`, `intr_timing`, `reti_intr_timing`, `if_ie_registers`, `div_timing`, `instr/daa`, `bits/*`, `oam_dma/basic`, `reg_read`, `sources-GS`, `ppu/intr_2_mode0_timing`, `intr_2_mode3_timing`, `stat_irq_blocking`. Les ajouter à [tests/mooneye.zig](tests/mooneye.zig) ne coûte presque rien.
- `cgb_sound` (01–07, 09, 10, 12 passent) et `oam_bug` 3 et 6 ne sont pas testés non plus.
- **Aucun test de jeu GBC** : Cristal (MBC3 + horloge, HDMA, double vitesse dans un vrai jeu) n'a pas de script comme `tests/pokemon.zig`. Seul cgb-acid2 vérifie le rendu couleur.
- Les SST ne sont pas lancées en CI (voir §5).

## Priorités suggérées

1. §1.3 Son GBC à l'extinction de l'APU : correction courte.
2. §6 Ajouter les 30 ROMs mooneye qui passent déjà : gratuit, et protège contre les régressions.
3. §1.1 Opcode illégal → CPU bloqué au lieu de quitter.
4. §1.2 MBC2.
5. §5 Corriger la documentation.
6. §2 Délai de rechargement de TIMA et `stat_lyc_onoff`, puis, à plus long terme, un CPU précis au M-cycle.
