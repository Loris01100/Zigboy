---
name: zig-std
description: Vérifie une API de Zig 0.17.1 (bibliothèque standard, builtins, build.zig) dans les sources installées localement, au lieu de se fier à la mémoire. À utiliser avant d'écrire ou de corriger du code Zig qui appelle std (Io, Reader/Writer, Dir, process, ArrayList, Build...), un builtin (@Int, @backingInt, @typeInfo...), ou quand une erreur de compilation évoque une fonction ou un champ inconnu.
---

# Documentation Zig 0.17.1, en local

Zig n'est pas en 1.0 : la bibliothèque standard change à chaque version, et
ce que Claude sait de Zig date souvent de la 0.13 à la 0.15 (ancien
`std.io`, `std.fs.File.reader()` sans `io`, `std.heap.GeneralPurposeAllocator`,
`@Type(.{ .int = ... })`...). La seule référence fiable est celle de la
version épinglée dans `build.zig.zon` (`minimum_zig_version`), installée sur
la machine.

## Où chercher

Trouver les chemins (ne pas les supposer) :

```sh
zig env    # .std_dir = sources de std ; .lib_dir/../doc/langref.html = référence du langage
zig version
```

Si `zig version` ne correspond pas à `minimum_zig_version`, le signaler à
l'utilisateur avant de continuer.

- **Bibliothèque standard** : les sources de `std_dir` sont la doc (`//!`
  pour un module, `///` pour un élément). Chercher avec Grep dans
  `std_dir`, par exemple `pub fn readFileAlloc` ou `pub const Writer`, puis
  lire la fonction et ses commentaires.
- **Langage et builtins** : `doc/langref.html` à côté de `lib/`. Le fichier
  est gros : Grep sur le nom du builtin (`@backingInt`) puis lire autour.
- **Système de build** : `std_dir/Build.zig` et `std_dir/Build/Step/*.zig`.

Ne pas utiliser `ziglang.org/documentation/master` ni la branche `master` du
dépôt Zig : c'est la version de développement, pas la 0.17.1.

## Idiomes 0.17 déjà employés dans ce dépôt

Avant d'inventer une forme, regarder comment le dépôt fait déjà
(Grep dans `src/` et `tests/`) :

| Besoin | Forme utilisée | Exemple |
|---|---|---|
| Point d'entrée | `pub fn main(init: std.process.Init) !void`, `init.arena`, `init.io`, `init.minimal.args` | `src/frontend/main.zig` |
| Lire un fichier | `std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max))` | `tests/script.zig` |
| Écrire un fichier | `createFile(io, ...)`, `file.writer(io, &buf)`, `.interface`, `flush()` | `tests/script.zig` |
| Flux en mémoire | `std.Io.Writer.fixed(&buf)` / `std.Io.Reader.fixed(bytes)`, `std.Io.Writer.Allocating` | `src/gb/state.zig` |
| E/S dans les tests | `std.testing.io`, `std.testing.allocator` | `tests/script.zig` |
| Réflexion | `@typeInfo(T).@"struct".field_names`, `@Int(signedness, bits)`, `@backingInt(e)` | `src/gb/state.zig` |
| Remplir un tableau | `@splat(0)` | partout |

Le cœur (`src/gb/`) ne dépend que de `std` et ne fait aucune E/S fichier :
pas de `std.Io.Dir` ni de `io` dedans.

## Après une modification

```sh
zig build test
zig fmt --check build.zig src tests
```

Si le compilateur rejette un appel, relire la signature dans `std_dir`
plutôt que d'essayer des variantes au hasard.
