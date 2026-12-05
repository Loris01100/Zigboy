//! Racine des tests du frontend : seulement les fichiers sans SDL.

test {
    _ = @import("palette.zig");
    _ = @import("keymap.zig");
    _ = @import("pacing.zig");
    _ = @import("save.zig");
    _ = @import("audio.zig");
    _ = @import("config.zig");
    _ = @import("menu.zig");
}
