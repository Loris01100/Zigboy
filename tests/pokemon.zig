//! Test de non-régression sur Pokémon Rouge (version française) : rejoue
//! au joypad l'intro, l'écran titre, une nouvelle partie jusqu'à la
//! sortie de la maison dans Bourg Palette, et compare l'écran à des
//! points de contrôle (moteur et syntaxe du script dans script.zig).
//!
//! Couvre ce qu'un jeu à MBC5 + RAM sollicite : changements de banque,
//! sprites, fenêtre (boîtes de dialogue, menus), défilement de la carte,
//! changements de carte (escalier, porte).
//!
//! ROM attendue : roms/Pokemon - Version Rouge (France) (SGB Enhanced).gb
//! (ignoré par git, un dump de ta cartouche). Absente, le test est sauté,
//! y compris en CI. La RAM de la cartouche part de zéro : le .sav posé à
//! côté de la ROM n'est ni lu ni modifié. En cas d'écart, l'écran est
//! écrit dans pokemon-<point>.ppm.
//!
//! Usage : zig build pokemon (ou zig build test, qui l'inclut)
//!
//! Macro propre à Pokémon :
//!   next            A, puis 150 images : le texte suivant a le temps de
//!                   s'afficher en entier (un appui pendant l'affichage
//!                   ne ferait que l'accélérer, et décalerait le compte)

const script = @import("script.zig");

const rom_path = "roms/Pokemon - Version Rouge (France) (SGB Enhanced).gb";

const macros = [_]script.Macro{
    .{ .name = "next", .body = "tap a; wait 150" },
};

/// Intro sans appui : copyright, logo GAME FREAK et étoiles filantes,
/// combat Ectoplasma contre Nidorino, écran titre.
const intro =
    \\wait 180
    \\check copyright 7AEE6012B10D5106
    \\wait 240
    \\check gamefreak 1D48BD26426BD9D0
    \\wait 420
    \\check combat CB2632317A10586F
    \\wait 480
    \\check titre D51933164030BB23
;

/// Start (menu NOUVEAU JEU / OPTIONS, sans CONTINUER : pas de
/// sauvegarde), A, discours du Prof. Chen, noms (RED, BLUE), chambre,
/// Super Nintendo, escalier, rez-de-chaussée, porte, Bourg Palette.
const new_game = intro ++
    \\
    \\tap start; wait 120
    \\check menu B325A4019F31E526
    \\tap a; wait 300
    \\next; next
    \\check chen A13DA20FA7F6F08A
    \\next; next; next; next; next; next; next; next
    \\next; next; next; next; next; next; next; next
    \\next; next
    \\check nom 9A1435C359319F21
    \\tap down; tap a; wait 150
    \\next; next; next; next; next; next; next
    \\check rival 0D0C2BCD916AA0F7
    \\tap down; tap a; wait 150
    \\next; next; next; next; next; next; next; next; next; next
    \\check chambre 1FA6564410FF961E
    \\next
    \\check console 77C0295FDFBD7839
    \\next; next; next
    \\hold right; wait 70; rel right; wait 20
    \\hold up; wait 90; rel up; wait 30
    \\hold right; wait 40; rel right; wait 90
    \\check rez-de-chaussee A185E097DB2A93DF
    \\hold down; wait 100; rel down; wait 20
    \\hold left; wait 70; rel left; wait 20
    \\hold down; wait 40; rel down; wait 140
    \\check bourg-palette BDFB86DDBA1FA630
;

test "Pokémon Rouge : intro, nouvelle partie, sortie dans Bourg Palette" {
    try script.play("pokemon", rom_path, new_game, &macros);
}
