//! Correspondance touche du clavier → bouton du Game Boy. Sans dépendance
//! à SDL : testé par `zig build test`.
//!
//! Les codes sont ceux de SDL3 (`SDL_Keycode`, un u32). main.zig vérifie
//! à la compilation qu'ils valent bien les constantes `SDLK_*`.
//! Ce sont des codes de *touche* (selon la disposition du clavier), pas de
//! position : en AZERTY, « Z » est bien la touche marquée Z.

const gb = @import("gb");
const Button = gb.joypad.Button;

pub const Keycode = u32;

pub const keys = struct {
    pub const right: Keycode = 0x4000004F;
    pub const left: Keycode = 0x40000050;
    pub const down: Keycode = 0x40000051;
    pub const up: Keycode = 0x40000052;
    pub const x: Keycode = 'x';
    pub const z: Keycode = 'z';
    pub const @"return": Keycode = '\r';
    pub const backspace: Keycode = 0x08;
    /// Pas un bouton : l'accélération, tant qu'elle est maintenue.
    pub const tab: Keycode = 0x09;
};

/// Le bouton associé à une touche, ou null si la touche ne sert à rien.
pub fn button(key: Keycode) ?Button {
    return switch (key) {
        keys.right => .right,
        keys.left => .left,
        keys.up => .up,
        keys.down => .down,
        keys.x => .a,
        keys.z => .b,
        keys.@"return" => .start,
        keys.backspace => .select,
        else => null,
    };
}

test "button : flèches → croix, X/Z → A/B, Entrée/Retour arrière → Start/Select" {
    const std = @import("std");
    try std.testing.expectEqual(Button.right, button(keys.right));
    try std.testing.expectEqual(Button.left, button(keys.left));
    try std.testing.expectEqual(Button.up, button(keys.up));
    try std.testing.expectEqual(Button.down, button(keys.down));
    try std.testing.expectEqual(Button.a, button(keys.x));
    try std.testing.expectEqual(Button.b, button(keys.z));
    try std.testing.expectEqual(Button.start, button(keys.@"return"));
    try std.testing.expectEqual(Button.select, button(keys.backspace));
}

test "button : une autre touche ne fait rien" {
    const std = @import("std");
    try std.testing.expectEqual(@as(?Button, null), button('a'));
    try std.testing.expectEqual(@as(?Button, null), button(' '));
    try std.testing.expectEqual(@as(?Button, null), button(0x1B)); // Échap
    try std.testing.expectEqual(@as(?Button, null), button(keys.tab)); // accélération
}
