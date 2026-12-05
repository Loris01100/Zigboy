//! Correspondance touche du clavier → action : un bouton du Game Boy ou
//! un raccourci de l'émulateur. Sans dépendance à SDL : testé par
//! `zig build test`.
//!
//! Les codes sont ceux de SDL3 (`SDL_Keycode`, un u32). Ceux par défaut
//! sont recopiés ici, et main.zig vérifie à la compilation qu'ils valent
//! bien les constantes `SDLK_*`. Ceux de zigboy.ini sont des noms, que
//! main.zig convertit avec `SDL_GetKeyFromName`.
//! Ce sont des codes de *touche* (selon la disposition du clavier), pas de
//! position : en AZERTY, « Z » est bien la touche marquée Z.

const std = @import("std");
const gb = @import("gb");
const Button = gb.joypad.Button;

pub const Keycode = u32;

pub const Action = enum {
    // Les huit boutons, sous les mêmes noms que `Button`.
    right,
    left,
    up,
    down,
    a,
    b,
    select,
    start,
    /// Accélération, tant que la touche est maintenue.
    turbo,
    /// Coupe ou rétablit le son.
    mute,
    /// Baisse le volume (maintenir pour continuer).
    volume_down,
    /// Monte le volume (maintenir pour continuer).
    volume_up,
    /// Passe à la palette suivante.
    palette,
    /// Bascule entre fenêtre et plein écran.
    fullscreen,
    /// Sauvegarde d'état : fige toute la machine dans <rom>.state.
    save_state,
    /// Recharge l'état de <rom>.state.
    load_state,

    /// Le bouton du Game Boy, si l'action en est un.
    pub fn button(self: Action) ?Button {
        return switch (self) {
            inline .right, .left, .up, .down, .a, .b, .select, .start => |b| @field(Button, @tagName(b)),
            .turbo, .mute, .volume_down, .volume_up, .palette, .fullscreen, .save_state, .load_state => null,
        };
    }

    /// La répétition automatique du clavier (touche maintenue) relance-t-elle
    /// l'action ? Oui pour le volume, qui défile ; non pour le reste.
    pub fn repeats(self: Action) bool {
        return self == .volume_down or self == .volume_up;
    }
};

pub const keys = struct {
    pub const right: Keycode = 0x4000004F;
    pub const left: Keycode = 0x40000050;
    pub const down: Keycode = 0x40000051;
    pub const up: Keycode = 0x40000052;
    pub const x: Keycode = 'x';
    pub const z: Keycode = 'z';
    pub const m: Keycode = 'm';
    pub const minus: Keycode = '-';
    pub const equals: Keycode = '=';
    pub const @"return": Keycode = '\r';
    pub const backspace: Keycode = 0x08;
    pub const tab: Keycode = 0x09;
    pub const f1: Keycode = 0x4000003A;
    pub const f5: Keycode = 0x4000003E;
    pub const f9: Keycode = 0x40000042;
    pub const f11: Keycode = 0x40000044;
};

pub const Keymap = struct {
    codes: std.EnumArray(Action, Keycode) = .init(.{
        .right = keys.right,
        .left = keys.left,
        .up = keys.up,
        .down = keys.down,
        .a = keys.x,
        .b = keys.z,
        .select = keys.backspace,
        .start = keys.@"return",
        .turbo = keys.tab,
        .mute = keys.m,
        .volume_down = keys.minus,
        .volume_up = keys.equals,
        .palette = keys.f1,
        .fullscreen = keys.f11,
        .save_state = keys.f5,
        .load_state = keys.f9,
    }),

    /// L'action d'une touche, ou null si la touche ne sert à rien. Si
    /// plusieurs actions partagent une touche, la première (dans l'ordre
    /// de `Action`) l'emporte.
    pub fn action(self: *const Keymap, key: Keycode) ?Action {
        for (self.codes.values, 0..) |code, i| {
            if (code == key) return std.EnumArray(Action, Keycode).Indexer.keyForIndex(i);
        }
        return null;
    }
};

test "Action.button : les huit boutons, pas les raccourcis" {
    try std.testing.expectEqual(Button.start, Action.start.button());
    try std.testing.expectEqual(Button.a, Action.a.button());
    try std.testing.expectEqual(@as(?Button, null), Action.turbo.button());
    try std.testing.expectEqual(@as(?Button, null), Action.fullscreen.button());
}

test "Keymap par défaut : flèches → croix, X/Z → A/B, Entrée/Retour arrière → Start/Select" {
    const map: Keymap = .{};
    try std.testing.expectEqual(Action.right, map.action(keys.right));
    try std.testing.expectEqual(Action.left, map.action(keys.left));
    try std.testing.expectEqual(Action.up, map.action(keys.up));
    try std.testing.expectEqual(Action.down, map.action(keys.down));
    try std.testing.expectEqual(Action.a, map.action(keys.x));
    try std.testing.expectEqual(Action.b, map.action(keys.z));
    try std.testing.expectEqual(Action.start, map.action(keys.@"return"));
    try std.testing.expectEqual(Action.select, map.action(keys.backspace));
    try std.testing.expectEqual(Action.turbo, map.action(keys.tab));
    try std.testing.expectEqual(Action.mute, map.action(keys.m));
    try std.testing.expectEqual(Action.volume_down, map.action(keys.minus));
    try std.testing.expectEqual(Action.volume_up, map.action(keys.equals));
    try std.testing.expectEqual(Action.palette, map.action(keys.f1));
    try std.testing.expectEqual(Action.fullscreen, map.action(keys.f11));
    try std.testing.expectEqual(Action.save_state, map.action(keys.f5));
    try std.testing.expectEqual(Action.load_state, map.action(keys.f9));
}

test "Action.repeats : seul le volume défile quand on maintient" {
    try std.testing.expect(Action.volume_down.repeats());
    try std.testing.expect(Action.volume_up.repeats());
    try std.testing.expect(!Action.mute.repeats());
    try std.testing.expect(!Action.a.repeats());
}

test "Keymap : une autre touche ne fait rien" {
    const map: Keymap = .{};
    try std.testing.expectEqual(@as(?Action, null), map.action('a'));
    try std.testing.expectEqual(@as(?Action, null), map.action(' '));
    try std.testing.expectEqual(@as(?Action, null), map.action(0x1B)); // Échap
}

test "Keymap : touche réassignée, et la première action l'emporte" {
    var map: Keymap = .{};
    map.codes.set(.a, 'k');
    try std.testing.expectEqual(Action.a, map.action('k'));
    try std.testing.expectEqual(@as(?Action, null), map.action(keys.x));
    map.codes.set(.mute, 'k');
    try std.testing.expectEqual(Action.a, map.action('k'));
}
