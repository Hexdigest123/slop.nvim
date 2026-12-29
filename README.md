# slop.nvim

[Deutsche Version](README.md) · [English version](README.en.md)

`slop.nvim` ist ein Plugin für Neovim. Es bringt viele kleine Helfer in einem Plugin zusammen, damit du nicht für jede Funktion ein anderes Plugin installieren musst.

> **KI ist optional.** Viele Funktionen arbeiten ohne KI. Für Fragen zum Code sowie für Änderungen, Reviews oder Commit-Nachrichten musst du einen KI-Anbieter oder Agenten einrichten.

## Was ist slop.nvim?

slop.nvim besteht aus kleinen Modulen. Du kannst sie einzeln nutzen oder deaktivieren. Zum Beispiel:

- **Term** startet und verwaltet Terminal-Sitzungen für dein Projekt.
- **Command** sammelt häufig verwendete Projekt-Befehle an einem Ort.
- **Todo** zeigt und durchsucht TODO-Kommentare im Projekt.
- **Marks** speichert Dateien und Positionen, zu denen du später springen kannst.
- **Color** zeigt Farben direkt im Editor an.
- **Learn** zeigt dir Slop mit kurzen Übungen in einem eigenen Tab.
- **Ask, Edit, Review, Commit und Doc** helfen optional bei KI-gestützten Aufgaben.

Die Module werden bei Bedarf geladen. Du musst nicht alle Funktionen aktivieren.

## Wie installiere ich slop.nvim?

Du benötigst **Neovim 0.12 oder neuer** sowie `git` und `curl`. `ripgrep` ist optional und beschleunigt bestimmte Projektdurchsuchungen.

### Mit lazy.nvim oder LazyVim

Erstelle die Datei `~/.config/nvim/lua/plugins/slop.lua`:

```lua
return {
  "hexdigest123/slop.nvim",
  lazy = false, -- Die Module werden bei Bedarf geladen
  main = "slop",
  opts = {},
}
```

Führe danach in Neovim `:Lazy sync` aus und starte Neovim neu.

Prüfe die Einrichtung mit:

```vim
:Slop health
```

Mit `:Slop modules` siehst du, welche Module aktiv sind. Dass noch kein KI-Anbieter konfiguriert ist, wird dabei nur als Hinweis angezeigt.

### Alternativ mit vim.pack

Füge diese Zeilen in deine Neovim-Konfiguration ein:

```lua
vim.pack.add({ "https://github.com/hexdigest123/slop.nvim" })
require("slop").setup({})
```

## Interaktive Übungen

Starte `:Slop learn`. Drücke `x` für die erste Aufgabe. Ein ✓ zeigt dir, dass sie gelöst ist.
Mit `Enter` geht es weiter. Mit `?` bekommst du einen Tipp.

Mit `:Slop learn list` wählst du eine Lektion aus. `:Slop learn marks` führt direkt zu den Markierungen.
Mit `q` beendest du die Übung. Slop merkt sich deinen Fortschritt.

Die Übungen sind auf Englisch und funktionieren offline. Die Tastenübungen zeigen Beispielergebnisse.
Unter `:help slop-learn` siehst du, wie du eigene Lektionen hinzufügst.

## Anwendungsbeispiele

Diese Beispiele funktionieren ohne KI-Einrichtung. Zum Abspielen der kurzen Demo klicke auf das jeweilige Bild.

### Eigene Terminal-Sitzungen

Starte eine Terminal-Sitzung für Tests:

```vim
:Slop term use tests
```

Wechsle später zu einer anderen Terminal-Sitzung, ohne die Tests zu beenden:

```vim
:Slop term use server
```

Jede Sitzung behält ihre Ausgabe und ihr Arbeitsverzeichnis.

[![Terminal-Sitzungen in slop.nvim](media/previews/term.webp)](media/demos/term.mp4)

### TODOs im Projekt finden

Zeige alle TODO-Kommentare des Projekts an:

```vim
:Slop todo list
```

Du kannst die Liste auch filtern. Dieses Beispiel zeigt nur TODOs von `ada` in geänderten Dateien:

```vim
:Slop todo list author=ada changed
```

[![TODOs im Projekt durchsuchen](media/previews/todo.webp)](media/demos/todo.mp4)

### Projekt-Befehle ausführen

Speichere deine häufigen Befehle in `.nvim/commands.txt` im Projekt:

```text
git status --short
npm test
```

Öffne anschließend die Befehlsauswahl:

```vim
:Slop command
```

Wähle einen Befehl aus und drücke **Enter**. Slop legt den Befehl auf die Befehlszeile. Du kannst ihn vor dem Ausführen noch ändern. Ein erneutes **Enter** führt ihn aus, **Esc** bricht ab.

[![Projekt-Befehle in slop.nvim](media/previews/command.webp)](media/demos/command.mp4)

### Farben direkt im Editor sehen

Schreibe einfach einen Farbwert in eine Datei, zum Beispiel:

```css
color: #123AFE;
background: rgba(255, 255, 255, .5);
```

Slop zeigt die Farbe direkt an. Mit `:Slop color toggle` blendet du die Vorschau ein oder aus.

[![Farbvorschau in slop.nvim](media/previews/color.webp)](media/demos/color.mp4)

## Eigene Konfiguration

Du kannst die Standardwerte in der `opts`-Tabelle ändern. Jedes Modul wird über seinen eigenen Namen konfiguriert.

Diese komplette LazyVim-Datei zeigt einige Möglichkeiten:

```lua
return {
  "hexdigest123/slop.nvim",
  lazy = false,
  main = "slop",
  opts = {
    ui = { picker = "builtin" },

    term = {
      layout = "split", -- "float", "split" oder "vsplit"
    },

    marks = {
      keymaps = { menu = "<leader>jm" },
    },

    color = {
      keymaps = { toggle = "<leader>tc" },
      exclude = { "gitcommit" },
    },

    todo = false, -- Das Modul deaktivieren
  },
}
```

- `term.layout` legt fest, wo das Terminal geöffnet wird.
- `keymaps` ändert oder deaktiviert einzelne Tasten.
- `exclude` lässt bestimmte Dateitypen aus.
- `todo = false` deaktiviert das TODO-Modul.

Nicht genannte Optionen bleiben bei ihren Standardwerten. Wenn du keine KI-Funktionen verwenden möchtest, setze `ai = false` in `opts`. Starte Neovim nach Änderungen an der Plugin-Datei neu.

Die Übersicht und die wichtigsten Optionen findest du in Neovim unter `:h slop`. Die ausführlichen Modul-Dokumentationen liegen im Ordner [`doc/`](doc/).

> **English:** Die gleiche Übersicht findest du in der [englischen Version](README.en.md#custom-configurations).
