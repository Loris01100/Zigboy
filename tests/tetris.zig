//! Test de non-régression sur Tetris : rejoue des parties au joypad et
//! compare l'écran à des points de contrôle (moteur et syntaxe du script
//! dans script.zig).
//!
//! ROM attendue : roms/tetris.gb (ignoré par git, un dump de ta
//! cartouche). Absente, le test est sauté, y compris en CI : la ROM n'y
//! sera jamais. Les empreintes valent pour la révision utilisée ici
//! (« TETRIS », ROM ONLY) ; une autre révision donnera d'autres écrans.
//! En cas d'écart, l'écran est écrit dans tetris-<point>.ppm.
//!
//! Usage : zig build tetris (ou zig build test, qui l'inclut)
//!
//! Macro propre à Tetris :
//!   drop            hold down, 70 images, rel down, 20 images : la pièce
//!                   descend vite et se pose, la suivante apparaît

const script = @import("script.zig");

const rom_path = "roms/tetris.gb";

const macros = [_]script.Macro{
    .{ .name = "drop", .body = "hold down; wait 70; rel down; wait 20" },
};

/// Du démarrage au niveau 0 d'une partie A-TYPE : copyright, Start
/// (titre), Start (1PLAYER), A (A-TYPE), droite puis A (musique B),
/// Start (niveau 0).
const menu =
    \\wait 400
    \\check copyright 40FF7A0A4ADF0CDB
    \\tap start; wait 30
    \\check titre BF0428004E4E426E
    \\tap start; wait 20
    \\tap a; wait 10; tap right; wait 10; tap a; wait 30
    \\tap start; wait 20
    \\check depart C4EAC8FAE271577E
;

/// Deux J retournés à plat à gauche, puis un I couché à droite : la
/// rangée du bas est complète, elle disparaît, LINES passe à 1 et le
/// score à 87 (47 de descente rapide, +40 pour une ligne au niveau 0).
const line_clear = menu ++
    \\
    \\tap a; tap a; tap left; tap left; tap left; drop
    \\tap a; tap a; drop
    \\tap right; tap right; tap right; hold down; wait 70; rel down
    \\wait 90
    \\check ligne 00A44BA3E14349C1
;

/// Une partie empilée jusqu'au game over, puis Start : tableau des scores
/// (148), Start pour valider le nom, Start : nouvelle partie, terrain vide.
const game_over = menu ++
    \\
    \\wait 30; tap a; wait 2; tap left; tap left; wait 2; hold down; wait 60; rel down; wait 20
    \\tap left; drop
    \\tap a; tap right; tap right; drop
    \\tap a; tap right; tap right; tap right; tap right; drop
    \\drop
    \\tap right; tap right; drop
    \\tap left; tap left; drop
    \\tap right; drop
    \\tap left; tap left; drop
    \\tap a; tap right; tap right; tap right; tap right; tap right; drop
    \\tap right; tap right; tap right; drop
    \\tap right; drop
    \\tap left; tap left; drop
    \\tap left; tap left; drop
    \\tap right; tap right; tap right; tap right; drop
    \\tap right; drop
    \\tap right; tap right; tap right; tap right; drop
    \\tap left; tap left; drop
    \\tap right; tap right; tap right; tap right; drop
    \\tap left; tap left; drop
    \\drop; drop; drop; drop
    \\check gameover CB81F64BDBD158EC
    \\wait 320; tap start; wait 60
    \\check scores 1BB444FD9F84F9E4
    \\tap start; wait 60; tap start; wait 60
    \\check relance 1427306A54982DB1
;

test "Tetris : menus, pièces, ligne complète" {
    try script.play("tetris", rom_path, line_clear, &macros);
}

test "Tetris : game over puis nouvelle partie" {
    try script.play("tetris", rom_path, game_over, &macros);
}
