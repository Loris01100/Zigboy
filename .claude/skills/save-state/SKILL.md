---
name: save-state
description: Règles pour garder les save states (.state) compatibles quand on modifie l'état de la machine. À utiliser dès qu'on ajoute, retire, renomme, réordonne ou change le type d'un champ d'une struct sauvegardée (Cpu, Bus, Ppu, Apu, Timer, Joypad, Cartridge et MBC, Hdma, Rtc...), ou qu'on touche à src/gb/state.zig, GameBoy.saveState ou GameBoy.loadState.
---

# Modifier l'état sauvegardé sans casser les .state existants

## Pourquoi c'est piégeux

`state.writeFields` / `readFields` (src/gb/state.zig) parcourent les champs
d'une struct **à la compilation**, dans l'ordre de déclaration. Ajouter un
champ à `Ppu`, changer `u8` en `u16`, ou déplacer une déclaration change
donc le format **sans aucune erreur de compilation** : les anciens fichiers
se décalent et se chargent de travers (ou sont refusés avec `InvalidState`).

## Avant de toucher à une struct

1. Trouver si elle est sauvegardée : Grep `serialize` / `writeFields` dans
   `src/gb/`, puis remonter la chaîne depuis `GameBoy.saveState`
   (src/gb/gameboy.zig). L'ordre actuel : en-tête (magic, version, CRC ROM,
   modèle), `cpu`, `bus` (wram, hram, registres, cart, joypad, timer, ppu,
   apu), `cpu.speed_switch_pause`, `bus.serializeCgb`, `cart.serializeRtc`,
   `cpu.locked`.
2. Repérer sa liste de champs exclus (`unsaved`, `not_saved`,
   `output_fields`, `&.{"pressed"}`...).

## Le champ ne fait pas partie de l'état de la machine

(cache, sortie audio, option de diagnostic, pointeur, slice) : l'ajouter à
la liste d'exclusion de sa struct. Le format ne change pas, pas de bump.
Un pointeur ou une slice non exclus donnent une `@compileError`.

## Le champ fait partie de l'état : méthode du projet

Garder le bloc existant identique et **ajouter les nouvelles données à la
fin du fichier**, comme l'ont fait la v4 (`serializeCgb`) et la v5
(`serializeRtc`) :

1. Mettre le nouveau champ dans la liste d'exclusion de sa struct (pour que
   le bloc générique ne bouge pas).
2. Augmenter `state.version` dans src/gb/state.zig.
3. Dans `saveState`, écrire le champ **après** tout le reste
   (`state.write(w, &...)`).
4. Dans `loadState`, le relire seulement `if (version >= N)` ; sinon il
   garde sa valeur actuelle (ou une valeur par défaut choisie et
   commentée). Les versions anciennes (3, 4...) doivent continuer à se
   charger.
5. Si certaines valeurs relues sont impossibles (banque hors bornes,
   adresse hors VRAM, état CGB en mode DMG), renvoyer `error.InvalidState`
   comme `Bus.deserializeCgb`. Le chargement doit rester tout ou rien
   (décodage dans la copie `next`).
6. Mettre à jour le commentaire de tête de la fonction concernée
   (« Ce qu'ajoute la version N du format »).

Ne réordonner ou retirer un champ du bloc générique que si c'est
inévitable : il faut alors reconstruire l'ancien format à la main pour les
anciennes versions. En parler à l'utilisateur d'abord.

## Tests à ajouter ou adapter (src/gb/gameboy.zig)

- L'aller-retour existant (« recharger puis rejouer redonne exactement le
  même état ») doit passer : il vérifie que le nouveau champ est bien relu.
- Un test qui fabrique un fichier de l'ancienne version et vérifie qu'il
  se charge encore. Modèle : « la version 3 se charge encore, en DMG
  seulement ». Il retire des octets à des positions calculées
  (`header`, `cgb_tail`) : **mettre à jour ces tailles** si la fin du
  fichier grandit.
- Si de nouvelles valeurs peuvent être refusées, un test `InvalidState`.

Puis `zig build test`.
