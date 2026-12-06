//! Test de non-régression sur Pokémon Cristal, en mode Game Boy Color :
//! rejoue au joypad l'intro, une nouvelle partie (réglage de l'horloge,
//! discours du Prof. Orme, nom), la chambre, la scène du POKéGEAR au
//! rez-de-chaussée, et la sortie dans Bourg Geon, en comparant l'écran à
//! des points de contrôle (moteur et syntaxe du script dans script.zig).
//!
//! Couvre ce que seul un vrai jeu GBC sollicite ensemble : MBC3 avec
//! horloge (le jeu demande l'heure, puis le jour, et les relit), HDMA
//! (transferts de tuiles), double vitesse, palettes couleur des tuiles et
//! des sprites, banques de VRAM et de WRAM.
//!
//! L'horloge MBC3 part de zéro et n'avance qu'avec les cycles émulés
//! (l'heure de l'hôte n'entre en jeu que dans le frontend) : le test reste
//! déterministe.
//!
//! ROM attendue : roms/Pokemon - Crystal Version (USA, Europe) (Rev 1).gbc
//! (ignoré par git, un dump de ta cartouche). Absente, le test est sauté,
//! y compris en CI. La RAM de la cartouche part de zéro : le .sav posé à
//! côté de la ROM n'est ni lu ni modifié. En cas d'écart, l'écran est
//! écrit dans crystal-<point>.ppm.
//!
//! Usage : zig build crystal (ou zig build test, qui l'inclut)
//!
//! Macro propre à Cristal :
//!   next            A, puis 150 images : le texte suivant a le temps de
//!                   s'afficher en entier

const script = @import("script.zig");

const rom_path = "roms/Pokemon - Crystal Version (USA, Europe) (Rev 1).gbc";

const macros = [_]script.Macro{
    .{ .name = "next", .body = "tap a; wait 150" },
};

/// Intro sans appui : copyright, logo GAME FREAK, Marill et Pichu dans
/// la forêt ; Start passe la suite et mène à l'écran titre (Suicune).
const intro =
    \\wait 120
    \\check copyright 43D262FFC6533AED
    \\wait 360
    \\check gamefreak 95580593821E0A28
    \\wait 1020
    \\check foret D018438C6C757BBC
    \\tap start; wait 120
    \\check titre 98A6F522DC4CFD46
;

/// Menu NOUVEAU JEU / OPTION (pas de CONTINUER : pas de sauvegarde),
/// garçon ou fille, réveil et réglage de l'heure (10:00 proposé, gardé),
/// discours du Prof. Orme, choix du nom (CHRIS, le premier nom tout fait),
/// chambre.
const new_game = intro ++
    \\
    \\tap start; wait 90
    \\check menu 2A76AE61E607694D
    \\tap a; wait 150
    \\check garcon-fille 14456F5ABA3C1A01 # question encore en train de s'écrire
    \\next; next; next; next; next; next
    \\check heure CD24CC59BE14470A
    \\next; next; next; next; next; next; next; next; next; next
    \\next; next; next; next; next; next; next; next; next; next
    \\next; next; next; next; next; next
    \\check nom F0769385885C9334
    \\tap down; tap a; wait 150
    \\next; next; next; next; next; next; next; wait 150
    \\check chambre 88C6A3AD5B88C286
;

/// Escalier, rez-de-chaussée : la mère donne le POKéGEAR, demande le jour
/// (DIMANCHE proposé, gardé) et l'heure d'été ; puis la porte et
/// Bourg Geon.
const first_steps = new_game ++
    \\
    \\hold right; wait 64; rel right; wait 20
    \\hold up; wait 64; rel up; wait 60
    \\check rez-de-chaussee 79574B975FEDA5FD
    \\hold down; wait 16; rel down; wait 30
    \\hold down; wait 16; rel down; wait 30
    \\hold down; wait 16; rel down; wait 30
    \\hold down; wait 16; rel down; wait 60
    \\check maman 842BB241E1D04D9B
    \\next; next; next; next; next; next; next; next
    \\check pokegear 989542956045A9DB
    \\next; next; next; next; next; next; next
    \\check jour 6F4727C468D01F66
    \\next; next; next; next; next; next; next; next; next; next
    \\next; next; next
    \\wait 60
    \\hold down; wait 48; rel down; wait 20
    \\hold left; wait 32; rel left; wait 20
    \\hold down; wait 32; rel down; wait 240
    \\check bourg-geon 77C0AAC90AA354F2
;

test "Pokémon Cristal : intro, nouvelle partie, POKéGEAR, sortie dans Bourg Geon" {
    try script.play("crystal", rom_path, first_steps, &macros);
}
