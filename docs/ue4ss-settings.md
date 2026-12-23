# UE4SS settings for Dead as Disco

With UE4SS 4.0.0's default settings, Dead as Disco (Unreal Engine 5.8) crashes shortly after
UE4SS logs `Event loop start`. Turning off these five hooks fixes it. DiscoFetch does not need
any of them.

In `Pagoda\Binaries\Win64\ue4ss\UE4SS-settings.ini`, under `[Hooks]`:

```ini
HookProcessInternal = 0
HookProcessLocalScriptFunction = 0
HookUStructLink = 0
HookAActorTick = 0
HookGameViewportClientTick = 0
```

Optional, under `[General]`. These let DiscoFetch pick up script edits without restarting the game:

```ini
EnableHotReloadSystem = 1
EnableAutoReloadingLuaMods = 1
```

The UE4SS GUI console isn't needed; you can leave `GuiConsoleEnabled = 0`.

## mods.txt

Add DiscoFetch above the `Keybinds` line in `ue4ss\Mods\mods.txt`:

```
DiscoFetch : 1
Keybinds : 1
```

The bundled example mods (CheatManagerEnablerMod, ConsoleEnablerMod, and so on) aren't needed.
If the game is unstable, set them to `0`.
